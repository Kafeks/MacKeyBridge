#include "HelperProtocol.hpp"

#ifdef _WIN32
#ifndef NOMINMAX
#define NOMINMAX
#endif
#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#include <windows.h>
#include <winsvc.h>
#include <wtsapi32.h>
#include <userenv.h>
#include <sddl.h>
#include <aclapi.h>
#include <setupapi.h>
#include <cfgmgr32.h>
#include <initguid.h>
#include <devguid.h>

#include <algorithm>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <cwchar>
#include <cwctype>
#include <filesystem>
#include <fstream>
#include <string>
#include <vector>

#pragma comment(lib, "advapi32.lib")
#pragma comment(lib, "wtsapi32.lib")
#pragma comment(lib, "setupapi.lib")
#pragma comment(lib, "cfgmgr32.lib")

namespace display::helper {
namespace {

constexpr wchar_t kServiceName[] = L"MacKeyBridgeDisplayHelper";
constexpr wchar_t kServiceDisplayName[] = L"MacKeyBridge Virtual Display Helper";
constexpr wchar_t kServiceDesc[] = L"Configures and controls the MacKeyBridge virtual display driver.";
constexpr wchar_t kSettingsDir[] = L"C:\\ProgramData\\MacKeyBridge";
constexpr wchar_t kSettingsFile[] = L"C:\\ProgramData\\MacKeyBridge\\display-settings.xml";
constexpr DWORD kPipeTimeoutMs = 3000;

SERVICE_STATUS_HANDLE gStatusHandle = nullptr;
SERVICE_STATUS gStatus{};
HANDLE gStopEvent = nullptr;

std::wstring widen(const std::string& s) {
    if (s.empty()) return {};
    int len = MultiByteToWideChar(CP_UTF8, 0, s.c_str(), (int)s.size(), nullptr, 0);
    if (len <= 0) return {};
    std::wstring out((size_t)len, L'\0');
    MultiByteToWideChar(CP_UTF8, 0, s.c_str(), (int)s.size(), out.data(), len);
    return out;
}

std::wstring lower(std::wstring s) {
    std::transform(s.begin(), s.end(), s.begin(), [](wchar_t c) { return (wchar_t)towlower(c); });
    return s;
}

bool containsInsensitive(const std::wstring& haystack, const wchar_t* needle) {
    return lower(haystack).find(lower(needle)) != std::wstring::npos;
}

void putU16LE(std::vector<uint8_t>& b, uint16_t v) {
    b.push_back((uint8_t)(v & 0xFF));
    b.push_back((uint8_t)((v >> 8) & 0xFF));
}

uint16_t getU16LE(const uint8_t* p) { return (uint16_t)p[0] | ((uint16_t)p[1] << 8); }
uint32_t getU32LE(const uint8_t* p) {
    return (uint32_t)p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}

bool writeAll(HANDLE h, const void* data, DWORD size) {
    const uint8_t* p = static_cast<const uint8_t*>(data);
    DWORD total = 0;
    while (total < size) {
        DWORD wrote = 0;
        if (!WriteFile(h, p + total, size - total, &wrote, nullptr) || wrote == 0) return false;
        total += wrote;
    }
    return true;
}

bool readAll(HANDLE h, void* data, DWORD size) {
    uint8_t* p = static_cast<uint8_t*>(data);
    DWORD total = 0;
    while (total < size) {
        DWORD got = 0;
        if (!ReadFile(h, p + total, size - total, &got, nullptr) || got == 0) return false;
        total += got;
    }
    return true;
}

bool isValidConfig(const Request& req) {
    if (req.width < 640 || req.width > 7680) return false;
    if (req.height < 480 || req.height > 4320) return false;
    if (req.refreshMilliHz < 30000 || req.refreshMilliHz > 240000) return false;
    return true;
}

std::wstring getActiveUserSidString() {
    DWORD session = WTSGetActiveConsoleSessionId();
    if (session == 0xFFFFFFFF) return {};
    HANDLE token = nullptr;
    if (!WTSQueryUserToken(session, &token) || !token) return {};
    DWORD len = 0;
    GetTokenInformation(token, TokenUser, nullptr, 0, &len);
    if (len == 0) {
        CloseHandle(token);
        return {};
    }
    std::vector<uint8_t> buf(len);
    std::wstring out;
    if (GetTokenInformation(token, TokenUser, buf.data(), len, &len)) {
        auto* tu = reinterpret_cast<TOKEN_USER*>(buf.data());
        LPWSTR stringSid = nullptr;
        if (tu && tu->User.Sid && ConvertSidToStringSidW(tu->User.Sid, &stringSid) && stringSid) {
            out = stringSid;
            LocalFree(stringSid);
        }
    }
    CloseHandle(token);
    return out;
}

PSECURITY_DESCRIPTOR buildSecurityDescriptor() {
    std::wstring sddl = L"D:P(A;;GA;;;SY)(A;;GA;;;BA)";
    std::wstring userSid = getActiveUserSidString();
    if (!userSid.empty()) {
        sddl += L"(A;;GA;;;";
        sddl += userSid;
        sddl += L")";
    } else {
        sddl += L"(A;;GA;;;IU)";
    }
    PSECURITY_DESCRIPTOR sd = nullptr;
    if (!ConvertStringSecurityDescriptorToSecurityDescriptorW(sddl.c_str(), SDDL_REVISION_1, &sd, nullptr)) {
        return nullptr;
    }
    return sd;
}

struct DeviceEntry {
    std::wstring instanceId;
    bool present = false;
    bool enabled = false;
};

bool isTargetDeviceString(const std::wstring& s) {
    // Only this driver: other products (Parsec, VR headsets) have virtual displays too, and those are not ours to switch.
    return containsInsensitive(s, L"MttVDD") || containsInsensitive(s, L"Virtual Display Driver");
}

std::wstring regStringProperty(HDEVINFO devs, SP_DEVINFO_DATA& data, DWORD prop) {
    DWORD type = 0;
    DWORD size = 0;
    SetupDiGetDeviceRegistryPropertyW(devs, &data, prop, &type, nullptr, 0, &size);
    if (size == 0) return {};
    std::wstring buf(size / sizeof(wchar_t) + 1, L'\0');
    if (!SetupDiGetDeviceRegistryPropertyW(devs, &data, prop, &type, reinterpret_cast<PBYTE>(buf.data()), size, nullptr)) {
        return {};
    }
    if (type != REG_SZ && type != REG_EXPAND_SZ && type != REG_MULTI_SZ) return {};  // hardware IDs are a MULTI_SZ
    size_t n = wcsnlen(buf.c_str(), buf.size());
    buf.resize(n);
    return buf;
}

bool getDeviceId(HDEVINFO devs, SP_DEVINFO_DATA& data, std::wstring& out) {
    wchar_t id[1024] = {};
    if (SetupDiGetDeviceInstanceIdW(devs, &data, id, (DWORD)(sizeof(id) / sizeof(id[0])), nullptr)) {
        out = id;
        return true;
    }
    DWORD size = 0;
    SetupDiGetDeviceInstanceIdW(devs, &data, nullptr, 0, &size);
    if (size == 0) return false;
    std::wstring buf(size + 1, L'\0');
    if (!SetupDiGetDeviceInstanceIdW(devs, &data, buf.data(), size, nullptr)) return false;
    buf.resize(wcsnlen(buf.c_str(), buf.size()));
    out = buf;
    return !out.empty();
}

std::vector<DeviceEntry> findTargetDevices(bool& anyInstalled) {
    anyInstalled = false;
    std::vector<DeviceEntry> out;
    HDEVINFO devs = SetupDiGetClassDevsW(&GUID_DEVCLASS_DISPLAY, nullptr, nullptr, DIGCF_PRESENT | DIGCF_PROFILE);
    if (devs == INVALID_HANDLE_VALUE) {
        devs = SetupDiGetClassDevsW(&GUID_DEVCLASS_DISPLAY, nullptr, nullptr, 0);
    }
    if (devs == INVALID_HANDLE_VALUE) return out;

    for (DWORD i = 0;; ++i) {
        SP_DEVINFO_DATA data{};
        data.cbSize = sizeof(data);
        if (!SetupDiEnumDeviceInfo(devs, i, &data)) break;

        std::wstring id;
        if (!getDeviceId(devs, data, id)) continue;
        std::wstring hw = regStringProperty(devs, data, SPDRP_HARDWAREID);
        std::wstring desc = regStringProperty(devs, data, SPDRP_DEVICEDESC);
        std::wstring friendly = regStringProperty(devs, data, SPDRP_FRIENDLYNAME);
        bool match = containsInsensitive(id, L"ROOT\\MTTVDD") || isTargetDeviceString(id) || isTargetDeviceString(hw) || isTargetDeviceString(desc) || isTargetDeviceString(friendly);
        if (!match) continue;

        anyInstalled = true;
        DeviceEntry e;
        e.instanceId = id;
        e.present = true;
        ULONG status = 0, problem = 0;
        CONFIGRET cr = CM_Get_DevNode_Status(&status, &problem, data.DevInst, 0);
        e.enabled = (cr == CR_SUCCESS) && ((status & DN_STARTED) != 0) && (problem == 0);
        out.push_back(std::move(e));
    }

    SetupDiDestroyDeviceInfoList(devs);

    HDEVINFO all = SetupDiGetClassDevsW(&GUID_DEVCLASS_DISPLAY, nullptr, nullptr, 0);
    if (all != INVALID_HANDLE_VALUE) {
        for (DWORD i = 0;; ++i) {
            SP_DEVINFO_DATA data{};
            data.cbSize = sizeof(data);
            if (!SetupDiEnumDeviceInfo(all, i, &data)) break;
            std::wstring id;
            if (!getDeviceId(all, data, id)) continue;
            std::wstring hw = regStringProperty(all, data, SPDRP_HARDWAREID);
            std::wstring desc = regStringProperty(all, data, SPDRP_DEVICEDESC);
            std::wstring friendly = regStringProperty(all, data, SPDRP_FRIENDLYNAME);
            bool match = containsInsensitive(id, L"ROOT\\MTTVDD") || isTargetDeviceString(id) || isTargetDeviceString(hw) || isTargetDeviceString(desc) || isTargetDeviceString(friendly);
            if (!match) continue;
            anyInstalled = true;
            bool exists = false;
            for (auto& e : out) if (_wcsicmp(e.instanceId.c_str(), id.c_str()) == 0) { exists = true; break; }
            if (!exists) {
                DeviceEntry e;
                e.instanceId = id;
                e.present = false;
                e.enabled = false;
                out.push_back(std::move(e));
            }
        }
        SetupDiDestroyDeviceInfoList(all);
    }
    return out;
}

bool doDisableEnable(const std::wstring& instanceId, bool enable) {
    DEVINST devInst = 0;
    CONFIGRET cr = CM_Locate_DevNodeW(&devInst, (DEVINSTID_W)instanceId.c_str(), CM_LOCATE_DEVNODE_NORMAL);
    if (cr != CR_SUCCESS) return false;
    cr = enable ? CM_Enable_DevNode(devInst, 0) : CM_Disable_DevNode(devInst, 0);
    return cr == CR_SUCCESS;
}

bool restartDevice(const std::wstring& instanceId) {
    DEVINST devInst = 0;
    CONFIGRET cr = CM_Locate_DevNodeW(&devInst, (DEVINSTID_W)instanceId.c_str(), CM_LOCATE_DEVNODE_NORMAL);
    if (cr != CR_SUCCESS) return false;
    CONFIGRET d = CM_Disable_DevNode(devInst, 0);
    CONFIGRET e = CM_Enable_DevNode(devInst, 0);
    return d == CR_SUCCESS && e == CR_SUCCESS;
}

std::wstring readInstalledVddPath() {
    HKEY key = nullptr;
    wchar_t value[1024] = {};
    DWORD type = 0;
    DWORD size = sizeof(value);
    LONG rc = RegOpenKeyExW(HKEY_LOCAL_MACHINE, L"SOFTWARE\\MikeTheTech\\VirtualDisplayDriver", 0, KEY_READ | KEY_WOW64_64KEY, &key);
    if (rc != ERROR_SUCCESS) rc = RegOpenKeyExW(HKEY_LOCAL_MACHINE, L"SOFTWARE\\MikeTheTech\\VirtualDisplayDriver", 0, KEY_READ | KEY_WOW64_32KEY, &key);
    if (rc != ERROR_SUCCESS) return {};
    rc = RegQueryValueExW(key, L"VDDPATH", nullptr, &type, reinterpret_cast<LPBYTE>(value), &size);
    RegCloseKey(key);
    if (rc != ERROR_SUCCESS || (type != REG_SZ && type != REG_EXPAND_SZ) || value[0] == L'\0') return {};
    std::wstring p = value;
    while (!p.empty() && (p.back() == L'\\' || p.back() == L'/')) p.pop_back();
    return p;
}

bool driverInstalled() {
    std::wstring base = readInstalledVddPath();
    if (base.empty()) base = L"C:\\VirtualDisplayDriver";
    std::error_code ec;
    return std::filesystem::exists(std::filesystem::path(base) / L"vdd_settings.xml", ec) ||
           std::filesystem::exists(std::filesystem::path(base) / L"MttVDD.dll", ec) ||
           std::filesystem::exists(std::filesystem::path(base), ec);
}

bool writeSettingsXml(const Request& req, std::string& error) {
    try {
        std::filesystem::create_directories(std::filesystem::path(kSettingsDir));
    } catch (...) {
        error = "create dir failed";
        return false;
    }

    const uint32_t hz = (req.refreshMilliHz + 500) / 1000;
    std::ofstream out(std::filesystem::path(kSettingsFile), std::ios::binary | std::ios::trunc);
    if (!out) {
        error = "open failed";
        return false;
    }
    out << "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n";
    out << "<vdd_settings>\n";
    out << "  <monitors>\n";
    out << "    <count>1</count>\n";
    out << "  </monitors>\n";
    out << "  <gpu>\n";
    out << "    <friendlyname>default</friendlyname>\n";
    out << "  </gpu>\n";
    out << "  <global>\n";
    out << "    <g_refresh_rate>" << hz << "</g_refresh_rate>\n";
    out << "  </global>\n";
    out << "  <resolutions>\n";
    out << "    <resolution>\n";
    out << "      <width>" << req.width << "</width>\n";
    out << "      <height>" << req.height << "</height>\n";
    out << "      <refresh_rate>" << hz << "</refresh_rate>\n";
    out << "    </resolution>\n";
    out << "  </resolutions>\n";
    out << "  <logging>\n";
    out << "    <SendLogsThroughPipe>true</SendLogsThroughPipe>\n";
    out << "    <logging>false</logging>\n";
    out << "    <debuglogging>false</debuglogging>\n";
    out << "  </logging>\n";
    out << "  <cursor>\n";
    out << "    <HardwareCursor>true</HardwareCursor>\n";
    out << "    <CursorMaxX>128</CursorMaxX>\n";
    out << "    <CursorMaxY>128</CursorMaxY>\n";
    out << "    <AlphaCursorSupport>true</AlphaCursorSupport>\n";
    out << "  </cursor>\n";
    out << "</vdd_settings>\n";
    out.close();
    if (!out.good()) {
        error = "write failed";
        return false;
    }

    std::wstring installBase = readInstalledVddPath();
    if (installBase.empty()) installBase = L"C:\\VirtualDisplayDriver";
    std::error_code ec;
    std::filesystem::create_directories(std::filesystem::path(installBase), ec);
    const auto target = std::filesystem::path(installBase) / L"vdd_settings.xml";
    std::filesystem::copy_file(target, std::filesystem::path(installBase) / L"vdd_settings.before-mackeybridge.xml", ec);
    ec.clear();  // no original, or already saved earlier
    std::filesystem::copy_file(std::filesystem::path(kSettingsFile), target,
                               std::filesystem::copy_options::overwrite_existing, ec);
    if (ec) {
        error = ec.message();
        return false;
    }
    return true;
}

bool anyEnabled(const std::vector<DeviceEntry>& devs) {
    for (auto& d : devs) if (d.enabled) return true;
    return false;
}

Response handleRequest(const Request& req) {
    Response resp{};
    bool installed = false;
    auto devices = findTargetDevices(installed);
    resp.installed = (installed || driverInstalled()) ? 1 : 0;
    resp.enabled = anyEnabled(devices) ? 1 : 0;
    std::error_code ec;
    resp.configured = std::filesystem::exists(std::filesystem::path(kSettingsFile), ec) ? 1 : 0;
    resp.result = Result::Ok;

    switch (req.command) {
        case Command::Status:
            return resp;
        case Command::Configure: {
            if (!resp.installed) { resp.result = Result::DriverMissing; return resp; }
            if (!isValidConfig(req)) { resp.result = Result::OutOfRange; return resp; }
            std::string err;
            if (!writeSettingsXml(req, err)) { resp.result = Result::ConfigWriteFailed; return resp; }
            devices = findTargetDevices(installed);
            for (auto& d : devices) {
                (void)restartDevice(d.instanceId);
            }
            devices = findTargetDevices(installed);
            resp.installed = (installed || driverInstalled()) ? 1 : 0;
            resp.enabled = anyEnabled(devices) ? 1 : 0;
            resp.configured = 1;
            return resp;
        }
        case Command::Enable: {
            if (!resp.installed) { resp.result = Result::DriverMissing; return resp; }
            bool ok = false;
            bool any = false;
            for (auto& d : devices) { any = true; if (doDisableEnable(d.instanceId, true)) ok = true; }
            if (!any) { resp.result = Result::DriverMissing; return resp; }
            if (!ok) { resp.result = Result::DeviceControlFailed; return resp; }
            devices = findTargetDevices(installed);
            resp.installed = (installed || driverInstalled()) ? 1 : 0;
            resp.enabled = anyEnabled(devices) ? 1 : 0;
            resp.configured = std::filesystem::exists(std::filesystem::path(kSettingsFile), ec) ? 1 : 0;
            return resp;
        }
        case Command::Disable: {
            bool ok = false;
            bool any = false;
            for (auto& d : devices) { any = true; if (doDisableEnable(d.instanceId, false)) ok = true; }
            if (any && !ok) { resp.result = Result::DeviceControlFailed; return resp; }
            devices = findTargetDevices(installed);
            resp.installed = (installed || driverInstalled()) ? 1 : 0;
            resp.enabled = anyEnabled(devices) ? 1 : 0;
            resp.configured = std::filesystem::exists(std::filesystem::path(kSettingsFile), ec) ? 1 : 0;
            return resp;
        }
        default:
            resp.result = Result::UnknownCommand;
            return resp;
    }
}

void serveClient(HANDLE pipe) {
    uint8_t header[6] = {};
    if (!readAll(pipe, header, sizeof(header))) return;
    uint32_t magic = getU32LE(header);
    uint16_t version = getU16LE(header + 4);
    if (magic != kMagic) {
        Response resp{}; resp.result = Result::Malformed;
        std::vector<uint8_t> out; out.push_back((uint8_t)(resp.result & 0xFF)); out.push_back((uint8_t)(resp.result >> 8)); out.push_back(resp.installed); out.push_back(resp.enabled); out.push_back(resp.configured); out.push_back(0); out.push_back(0); out.push_back(0);
        writeAll(pipe, out.data(), (DWORD)out.size());
        return;
    }
    if (version != kVersion) {
        Response resp{}; resp.result = Result::UnsupportedVersion;
        std::vector<uint8_t> out; out.push_back((uint8_t)(resp.result & 0xFF)); out.push_back((uint8_t)(resp.result >> 8)); out.push_back(0); out.push_back(0); out.push_back(0); out.push_back(0); out.push_back(0); out.push_back(0);
        writeAll(pipe, out.data(), (DWORD)out.size());
        return;
    }

    uint8_t body[14] = {};
    if (!readAll(pipe, body, sizeof(body))) return;
    Request req{};
    req.command = getU16LE(body + 0);
    req.width = getU32LE(body + 2);
    req.height = getU32LE(body + 6);
    req.refreshMilliHz = getU32LE(body + 10);

    Response resp = handleRequest(req);
    uint8_t out[8] = {};
    out[0] = (uint8_t)(resp.result & 0xFF);
    out[1] = (uint8_t)((resp.result >> 8) & 0xFF);
    out[2] = resp.installed;
    out[3] = resp.enabled;
    out[4] = resp.configured;
    out[5] = 0;
    out[6] = 0;
    out[7] = 0;
    writeAll(pipe, out, sizeof(out));
}

void runPipeLoop() {
    while (WaitForSingleObject(gStopEvent, 0) == WAIT_TIMEOUT) {
        PSECURITY_DESCRIPTOR sd = buildSecurityDescriptor();
        SECURITY_ATTRIBUTES sa{};
        sa.nLength = sizeof(sa);
        sa.lpSecurityDescriptor = sd;
        sa.bInheritHandle = FALSE;

        HANDLE pipe = CreateNamedPipeW(
            kPipeName,
            PIPE_ACCESS_DUPLEX,
            PIPE_TYPE_BYTE | PIPE_READMODE_BYTE | PIPE_WAIT | PIPE_REJECT_REMOTE_CLIENTS,
            PIPE_UNLIMITED_INSTANCES,
            4096,
            4096,
            kPipeTimeoutMs,
            sd ? &sa : nullptr);

        if (sd) LocalFree(sd);

        if (pipe == INVALID_HANDLE_VALUE) {
            Sleep(250);
            continue;
        }

        BOOL connected = ConnectNamedPipe(pipe, nullptr) ? TRUE : (GetLastError() == ERROR_PIPE_CONNECTED);
        if (connected) {
            serveClient(pipe);
        }
        FlushFileBuffers(pipe);
        DisconnectNamedPipe(pipe);
        CloseHandle(pipe);
    }
}

void reportStatus(DWORD state, DWORD win32Exit = NO_ERROR, DWORD waitHintMs = 0) {
    gStatus.dwServiceType = SERVICE_WIN32_OWN_PROCESS;
    gStatus.dwCurrentState = state;
    gStatus.dwWin32ExitCode = win32Exit;
    gStatus.dwWaitHint = waitHintMs;
    gStatus.dwControlsAccepted = (state == SERVICE_RUNNING) ? (SERVICE_ACCEPT_STOP | SERVICE_ACCEPT_SHUTDOWN) : 0;
    if (state == SERVICE_RUNNING || state == SERVICE_STOPPED) gStatus.dwCheckPoint = 0;
    else static_cast<void>(++gStatus.dwCheckPoint);
    if (gStatusHandle) SetServiceStatus(gStatusHandle, &gStatus);
}

void WINAPI serviceCtrlHandler(DWORD control) {
    switch (control) {
        case SERVICE_CONTROL_STOP:
        case SERVICE_CONTROL_SHUTDOWN:
            reportStatus(SERVICE_STOP_PENDING, NO_ERROR, 3000);
            if (gStopEvent) SetEvent(gStopEvent);
            {   // wake the loop out of ConnectNamedPipe
                HANDLE h = CreateFileW(kPipeName, GENERIC_READ | GENERIC_WRITE, 0, nullptr, OPEN_EXISTING, 0, nullptr);
                if (h != INVALID_HANDLE_VALUE) CloseHandle(h);
            }
            break;
        default:
            reportStatus(gStatus.dwCurrentState);
            break;
    }
}

void WINAPI serviceMain(DWORD, LPWSTR*) {
    gStatusHandle = RegisterServiceCtrlHandlerW(kServiceName, serviceCtrlHandler);
    if (!gStatusHandle) return;
    reportStatus(SERVICE_START_PENDING, NO_ERROR, 2000);
    gStopEvent = CreateEventW(nullptr, TRUE, FALSE, nullptr);
    if (!gStopEvent) {
        reportStatus(SERVICE_STOPPED, GetLastError(), 0);
        return;
    }
    reportStatus(SERVICE_RUNNING);
    runPipeLoop();
    CloseHandle(gStopEvent);
    gStopEvent = nullptr;
    reportStatus(SERVICE_STOPPED);
}

int uninstallService();

int installService() {
    wchar_t path[MAX_PATH * 2] = {};
    if (!GetModuleFileNameW(nullptr, path, (DWORD)(sizeof(path) / sizeof(path[0])))) return 1;
    // The service runs as LocalSystem, so its file must not be replaceable without admin rights: use Program Files.
    wchar_t programFiles[MAX_PATH] = {};
    if (!GetEnvironmentVariableW(L"ProgramFiles", programFiles, MAX_PATH)) return 1;
    const std::filesystem::path dir = std::filesystem::path(programFiles) / L"MacKeyBridge";
    const std::filesystem::path exe = dir / L"MacKeyBridgeDisplayHelper.exe";
    uninstallService();  // an old copy that is running cannot be overwritten
    std::error_code ec;
    std::filesystem::create_directories(dir, ec);
    for (int i = 0; i < 20; ++i) {
        std::filesystem::copy_file(path, exe, std::filesystem::copy_options::overwrite_existing, ec);
        if (!ec) break;
        Sleep(250);
    }
    if (ec) {
        std::fwprintf(stderr, L"Cannot write %ls - run this from a command prompt as administrator.\n", exe.c_str());
        return 1;
    }
    std::wstring cmd = L"\"";
    cmd += exe.wstring();
    cmd += L"\" --run";

    SC_HANDLE scm = OpenSCManagerW(nullptr, nullptr, SC_MANAGER_CREATE_SERVICE);
    if (!scm) return (int)GetLastError();
    SC_HANDLE svc = CreateServiceW(
        scm,
        kServiceName,
        kServiceDisplayName,
        SERVICE_ALL_ACCESS,
        SERVICE_WIN32_OWN_PROCESS,
        SERVICE_AUTO_START,
        SERVICE_ERROR_NORMAL,
        cmd.c_str(),
        nullptr,
        nullptr,
        nullptr,
        L"LocalSystem",
        nullptr);
    if (!svc) {
        DWORD err = GetLastError();
        CloseServiceHandle(scm);
        std::fwprintf(stderr, L"Cannot create the service (error %lu).\n", err);
        return (int)err;
    }
    SERVICE_DESCRIPTIONW desc{};
    desc.lpDescription = const_cast<LPWSTR>(kServiceDesc);
    ChangeServiceConfig2W(svc, SERVICE_CONFIG_DESCRIPTION, &desc);
    int rc = 0;
    if (!StartServiceW(svc, 0, nullptr)) rc = (int)GetLastError();
    CloseServiceHandle(svc);
    CloseServiceHandle(scm);
    std::fwprintf(stderr, rc ? L"Installed, but the service did not start.\n" : L"Installed and running.\n");
    return rc;
}

int uninstallService() {
    SC_HANDLE scm = OpenSCManagerW(nullptr, nullptr, SC_MANAGER_CONNECT);
    if (!scm) return (int)GetLastError();
    SC_HANDLE svc = OpenServiceW(scm, kServiceName, SERVICE_STOP | DELETE | SERVICE_QUERY_STATUS);
    if (!svc) {
        DWORD err = GetLastError();
        CloseServiceHandle(scm);
        return err == ERROR_SERVICE_DOES_NOT_EXIST ? 0 : (int)err;
    }
    SERVICE_STATUS st{};
    ControlService(svc, SERVICE_CONTROL_STOP, &st);
    int rc = 0;
    if (!DeleteService(svc)) {
        DWORD err = GetLastError();
        if (err != ERROR_SERVICE_MARKED_FOR_DELETE) rc = (int)err;
    }
    CloseServiceHandle(svc);
    CloseServiceHandle(scm);
    return rc;
}

int runService() {
    SERVICE_TABLE_ENTRYW table[] = {
        {const_cast<LPWSTR>(kServiceName), serviceMain},
        {nullptr, nullptr}
    };
    if (!StartServiceCtrlDispatcherW(table)) return (int)GetLastError();
    return 0;
}

int debugRun() {
    gStopEvent = CreateEventW(nullptr, TRUE, FALSE, nullptr);
    if (!gStopEvent) return (int)GetLastError();
    std::fwprintf(stderr, L"MacKeyBridgeDisplayHelper debug mode on %ls\n", kPipeName);
    runPipeLoop();
    CloseHandle(gStopEvent);
    gStopEvent = nullptr;
    return 0;
}

}  // namespace
}  // namespace display::helper

int wmain(int argc, wchar_t** argv) {
    using namespace display::helper;
    if (argc > 1) {
        if (_wcsicmp(argv[1], L"--install") == 0) return installService();
        if (_wcsicmp(argv[1], L"--uninstall") == 0) return uninstallService();
        if (_wcsicmp(argv[1], L"--run") == 0) return runService();
        if (_wcsicmp(argv[1], L"--debug") == 0) return debugRun();
    }
    return runService();
}
