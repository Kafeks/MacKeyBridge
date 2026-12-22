#include "HelperProtocol.hpp"
#include "VirtualDisplay.hpp"

#ifdef _WIN32
#ifndef NOMINMAX
#define NOMINMAX
#endif
#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#include <windows.h>
#include <winreg.h>

#include <algorithm>
#include <cctype>
#include <cwctype>
#include <cstring>
#include <string>
#include <vector>

namespace display {
namespace {

DisplayConfig g_lastConfig{};
bool g_hasLastConfig = false;

std::wstring widen(const std::string& s) {
    if (s.empty()) return {};
    int len = MultiByteToWideChar(CP_UTF8, 0, s.c_str(), (int)s.size(), nullptr, 0);
    if (len <= 0) return {};
    std::wstring out((size_t)len, L'\0');
    MultiByteToWideChar(CP_UTF8, 0, s.c_str(), (int)s.size(), out.data(), len);
    return out;
}

std::string narrow(const std::wstring& s) {
    if (s.empty()) return {};
    int len = WideCharToMultiByte(CP_UTF8, 0, s.c_str(), (int)s.size(), nullptr, 0, nullptr, nullptr);
    if (len <= 0) return {};
    std::string out((size_t)len, '\0');
    WideCharToMultiByte(CP_UTF8, 0, s.c_str(), (int)s.size(), out.data(), len, nullptr, nullptr);
    return out;
}

std::wstring lower(std::wstring s) {
    std::transform(s.begin(), s.end(), s.begin(), [](wchar_t c) {
        return (wchar_t)towlower(c);
    });
    return s;
}

bool containsInsensitive(const std::wstring& haystack, const wchar_t* needle) {
    return lower(haystack).find(lower(needle)) != std::wstring::npos;
}

void putU32LE(std::vector<uint8_t>& b, uint32_t v) {
    b.push_back((uint8_t)(v & 0xFF));
    b.push_back((uint8_t)((v >> 8) & 0xFF));
    b.push_back((uint8_t)((v >> 16) & 0xFF));
    b.push_back((uint8_t)((v >> 24) & 0xFF));
}

void putU16LE(std::vector<uint8_t>& b, uint16_t v) {
    b.push_back((uint8_t)(v & 0xFF));
    b.push_back((uint8_t)((v >> 8) & 0xFF));
}

uint16_t getU16LE(const uint8_t* p) {
    return (uint16_t)p[0] | ((uint16_t)p[1] << 8);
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

bool readAll(HANDLE h, void* data, DWORD size, DWORD timeoutMs) {
    uint8_t* p = static_cast<uint8_t*>(data);
    DWORD total = 0;
    DWORD start = GetTickCount();
    while (total < size) {
        DWORD elapsed = GetTickCount() - start;
        if (elapsed >= timeoutMs) return false;
        DWORD avail = 0;
        if (!PeekNamedPipe(h, nullptr, 0, nullptr, &avail, nullptr)) return false;
        if (avail == 0) {
            Sleep(10);
            continue;
        }
        DWORD want = size - total;
        if (want > avail) want = avail;
        DWORD got = 0;
        if (!ReadFile(h, p + total, want, &got, nullptr) || got == 0) return false;
        total += got;
    }
    return true;
}

std::string resultMessage(helper::Result r) {
    switch (r) {
        case helper::Result::Ok: return {};
        case helper::Result::Malformed: return "helper protocol error";
        case helper::Result::UnsupportedVersion: return "helper protocol version mismatch";
        case helper::Result::UnknownCommand: return "helper unknown command";
        case helper::Result::OutOfRange: return "display config out of range";
        case helper::Result::DriverMissing: return "virtual display driver not installed";
        case helper::Result::DeviceControlFailed: return "virtual display device control failed";
        case helper::Result::ConfigWriteFailed: return "failed to write virtual display settings";
        case helper::Result::AccessDenied: return "access denied to display helper";
        default: return "display helper error";
    }
}

}  // namespace

std::string scanMonitorDeviceName();

VirtualDisplay::~VirtualDisplay() = default;

std::wstring VirtualDisplay::settingsPath() {
    HKEY key = nullptr;
    wchar_t value[1024] = {};
    DWORD type = 0;
    DWORD size = sizeof(value);
    LONG rc = RegOpenKeyExW(HKEY_LOCAL_MACHINE, L"SOFTWARE\\MikeTheTech\\VirtualDisplayDriver", 0, KEY_READ | KEY_WOW64_64KEY, &key);
    if (rc != ERROR_SUCCESS) {
        rc = RegOpenKeyExW(HKEY_LOCAL_MACHINE, L"SOFTWARE\\MikeTheTech\\VirtualDisplayDriver", 0, KEY_READ | KEY_WOW64_32KEY, &key);
    }
    if (rc == ERROR_SUCCESS) {
        rc = RegQueryValueExW(key, L"VDDPATH", nullptr, &type, reinterpret_cast<LPBYTE>(value), &size);
        RegCloseKey(key);
        if (rc == ERROR_SUCCESS && (type == REG_SZ || type == REG_EXPAND_SZ) && value[0] != L'\0') {
            std::wstring base = value;
            while (!base.empty() && (base.back() == L'\\' || base.back() == L'/')) base.pop_back();
            return base + L"\\vdd_settings.xml";
        }
    }
    return L"C:\\VirtualDisplayDriver\\vdd_settings.xml";
}

bool VirtualDisplay::call(uint16_t command, const DisplayConfig* config, helper::Response& out, std::string& error) {
    out = {};
    const DWORD timeoutMs = 3000;
    const wchar_t* pipe = helper::kPipeName;
    bool connected = false;
    HANDLE h = INVALID_HANDLE_VALUE;

    for (int attempt = 0; attempt < 5; ++attempt) {
        h = CreateFileW(pipe, GENERIC_READ | GENERIC_WRITE, 0, nullptr, OPEN_EXISTING, 0, nullptr);
        if (h != INVALID_HANDLE_VALUE) {
            connected = true;
            break;
        }
        DWORD err = GetLastError();
        if (err == ERROR_PIPE_BUSY || err == ERROR_FILE_NOT_FOUND) {
            if (!WaitNamedPipeW(pipe, timeoutMs)) {
                Sleep(100);
                continue;
            }
            continue;
        }
        Sleep(100);
    }

    if (!connected) {
        error = "display helper unavailable";
        return false;
    }

    DWORD mode = PIPE_READMODE_BYTE;
    SetNamedPipeHandleState(h, &mode, nullptr, nullptr);

    std::vector<uint8_t> buf;
    buf.reserve(16);
    putU32LE(buf, helper::kMagic);
    putU16LE(buf, helper::kVersion);
    putU16LE(buf, command);
    putU32LE(buf, config ? config->width : 0);
    putU32LE(buf, config ? config->height : 0);
    putU32LE(buf, config ? config->refreshMilliHz : 0);

    bool ok = writeAll(h, buf.data(), (DWORD)buf.size());
    uint8_t resp[8] = {};
    if (ok) ok = readAll(h, resp, sizeof(resp), timeoutMs);
    CloseHandle(h);

    if (!ok) {
        error = "display helper communication failed";
        return false;
    }

    out.result = getU16LE(resp + 0);
    out.installed = resp[2];
    out.enabled = resp[3];
    out.configured = resp[4];

    std::string msg = resultMessage(static_cast<helper::Result>(out.result));
    if (!msg.empty()) {
        error = msg;
        return false;
    }
    return true;
}

bool VirtualDisplay::configure(const DisplayConfig& config, std::string& error) {
    error.clear();
    g_lastConfig = config;
    g_hasLastConfig = true;
    helper::Response resp{};
    if (!call(helper::Command::Configure, &config, resp, error)) return false;
    monitorDevice_ = scanMonitorDeviceName();
    return true;
}

bool VirtualDisplay::enable(std::string& error) {
    error.clear();
    helper::Response resp{};
    bool installed = false;
    bool enabled = false;
    bool configured = false;
    std::string statusError;
    if (g_hasLastConfig && status(installed, enabled, configured, statusError) && !configured) {
        if (!call(helper::Command::Configure, &g_lastConfig, resp, error)) return false;
    }
    if (!call(helper::Command::Enable, nullptr, resp, error)) return false;
    monitorDevice_ = scanMonitorDeviceName();
    return true;
}

bool VirtualDisplay::disable(std::string& error) {
    error.clear();
    helper::Response resp{};
    if (!call(helper::Command::Disable, nullptr, resp, error)) return false;
    return true;
}

bool VirtualDisplay::status(bool& installed, bool& enabled, bool& configured, std::string& error) {
    installed = false;
    enabled = false;
    configured = false;
    error.clear();
    helper::Response resp{};
    if (!call(helper::Command::Status, nullptr, resp, error)) return false;
    installed = resp.installed != 0;
    enabled = resp.enabled != 0;
    configured = resp.configured != 0;
    if (enabled && monitorDevice_.empty()) monitorDevice_ = scanMonitorDeviceName();
    return true;
}

std::string scanMonitorDeviceName() {
    for (DWORD i = 0;; ++i) {
        DISPLAY_DEVICEW adapter{};
        adapter.cb = sizeof(adapter);
        if (!EnumDisplayDevicesW(nullptr, i, &adapter, 0)) break;
        if (adapter.StateFlags & DISPLAY_DEVICE_MIRRORING_DRIVER) continue;

        auto matches = [&](const std::wstring& s) {
            return containsInsensitive(s, L"Virtual Display Driver") ||
                   containsInsensitive(s, L"Virtual Display") ||
                   containsInsensitive(s, L"MttVDD") ||
                   containsInsensitive(s, L"ParsecVDD");
        };

        bool adapterMatch = matches(adapter.DeviceString) || matches(adapter.DeviceID);
        std::wstring chosen;
        for (DWORD m = 0;; ++m) {
            DISPLAY_DEVICEW mon{};
            mon.cb = sizeof(mon);
            if (!EnumDisplayDevicesW(adapter.DeviceName, m, &mon, 0)) break;
            if (matches(mon.DeviceString) || matches(mon.DeviceID) || adapterMatch) {
                chosen = adapter.DeviceName;
                break;
            }
        }
        if (chosen.empty() && adapterMatch) chosen = adapter.DeviceName;
        if (!chosen.empty()) return narrow(chosen);
    }
    return {};
}

}  // namespace display
#else

namespace display {

VirtualDisplay::~VirtualDisplay() = default;
std::wstring VirtualDisplay::settingsPath() { return {}; }
bool VirtualDisplay::call(uint16_t, const DisplayConfig*, helper::Response&, std::string& error) { error = "unsupported platform"; return false; }
bool VirtualDisplay::configure(const DisplayConfig&, std::string& error) { error = "unsupported platform"; return false; }
bool VirtualDisplay::enable(std::string& error) { error = "unsupported platform"; return false; }
bool VirtualDisplay::disable(std::string& error) { error = "unsupported platform"; return false; }
bool VirtualDisplay::status(bool&, bool&, bool&, std::string& error) { error = "unsupported platform"; return false; }
std::string VirtualDisplay::monitorDeviceName() const { return {}; }

}  // namespace display
#endif
