#include "VirtualDisplay.hpp"

#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>

#include <algorithm>
#include <cwctype>
#include <vector>

namespace display {
namespace {

bool containsInsensitive(std::wstring haystack, std::wstring needle) {
    auto lower = [](std::wstring& s) {
        std::transform(s.begin(), s.end(), s.begin(), [](wchar_t c) { return (wchar_t)towlower(c); });
    };
    lower(haystack);
    lower(needle);
    return haystack.find(needle) != std::wstring::npos;
}

void put16(std::vector<uint8_t>& b, uint16_t v) {
    b.push_back((uint8_t)(v & 0xFF));
    b.push_back((uint8_t)(v >> 8));
}

void put32(std::vector<uint8_t>& b, uint32_t v) {
    put16(b, (uint16_t)(v & 0xFFFF));
    put16(b, (uint16_t)(v >> 16));
}

bool readReply(HANDLE h, uint8_t* p, DWORD size, DWORD timeoutMs) {
    DWORD total = 0;
    const ULONGLONG deadline = GetTickCount64() + timeoutMs;
    while (total < size) {
        DWORD avail = 0, got = 0;
        if (!PeekNamedPipe(h, nullptr, 0, nullptr, &avail, nullptr)) return false;
        if (avail == 0) {
            if (GetTickCount64() >= deadline) return false;
            Sleep(10);
            continue;
        }
        if (!ReadFile(h, p + total, std::min(size - total, avail), &got, nullptr) || got == 0) return false;
        total += got;
    }
    return true;
}

const char* resultMessage(uint16_t r) {
    switch (r) {
        case helper::OutOfRange: return "This resolution or refresh rate is not supported";
        case helper::DriverMissing: return "The Virtual Display Driver is not installed (see README)";
        case helper::DeviceControlFailed: return "Windows refused to switch the virtual display on";
        case helper::ConfigWriteFailed: return "The settings of the Virtual Display Driver cannot be written";
        case helper::AccessDenied: return "The display helper denied access";
        default: return "The display helper has a different version - reinstall it";
    }
}

// The adapter that belongs to the virtual display driver, e.g. "\\.\DISPLAY5". A driver can have several entries:
// prefer the one that is part of the desktop.
bool findDevice(std::wstring& name, bool& attached) {
    bool found = false;
    attached = false;
    for (DWORD i = 0;; ++i) {
        DISPLAY_DEVICEW d{};
        d.cb = sizeof(d);
        if (!EnumDisplayDevicesW(nullptr, i, &d, 0)) return found;
        const std::wstring text = std::wstring(d.DeviceString) + L"|" + d.DeviceID;
        if (!containsInsensitive(text, L"MttVDD") && !containsInsensitive(text, L"Virtual Display Driver")) continue;
        attached = (d.StateFlags & DISPLAY_DEVICE_ATTACHED_TO_DESKTOP) != 0;
        if (attached || !found) name = d.DeviceName;
        found = true;
        if (attached) return true;
    }
}

void selectMode(const std::wstring& device, const DisplayConfig& c) {
    DEVMODEW m{};
    m.dmSize = sizeof(m);
    if (EnumDisplaySettingsW(device.c_str(), ENUM_CURRENT_SETTINGS, &m) && m.dmPelsWidth == c.width &&
        m.dmPelsHeight == c.height && m.dmDisplayFrequency == c.refreshHz)
        return;
    m = {};
    m.dmSize = sizeof(m);
    m.dmPelsWidth = c.width;
    m.dmPelsHeight = c.height;
    m.dmDisplayFrequency = c.refreshHz;
    m.dmFields = DM_PELSWIDTH | DM_PELSHEIGHT | DM_DISPLAYFREQUENCY;
    // If Windows refuses, the stream simply has the size the monitor really has.
    ChangeDisplaySettingsExW(device.c_str(), &m, nullptr, 0, nullptr);
}

}  // namespace

bool VirtualDisplay::call(uint16_t command, const DisplayConfig* config, std::string& error) {
    HANDLE h = INVALID_HANDLE_VALUE;
    for (int attempt = 0; attempt < 20; ++attempt) {  // the helper recreates its pipe after every request
        h = CreateFileW(helper::kPipeName, GENERIC_READ | GENERIC_WRITE, 0, nullptr, OPEN_EXISTING,
                        SECURITY_SQOS_PRESENT | SECURITY_IDENTIFICATION, nullptr);
        if (h != INVALID_HANDLE_VALUE) break;
        Sleep(100);
    }
    if (h == INVALID_HANDLE_VALUE) {
        error = "The MacKeyBridge display helper is not running (see README)";
        return false;
    }
    std::vector<uint8_t> msg;
    put32(msg, helper::kMagic);
    put16(msg, helper::kVersion);
    put16(msg, command);
    put32(msg, config ? config->width : 0);
    put32(msg, config ? config->height : 0);
    put32(msg, config ? config->refreshHz * 1000 : 0);
    DWORD wrote = 0;
    uint8_t reply[8] = {};
    const bool ok = WriteFile(h, msg.data(), (DWORD)msg.size(), &wrote, nullptr) && wrote == msg.size() &&
                    readReply(h, reply, sizeof reply, 20000);  // restarting the driver takes a while
    CloseHandle(h);
    if (!ok) {
        error = "The display helper does not answer";
        return false;
    }
    const uint16_t result = (uint16_t)(reply[0] | (reply[1] << 8));
    if (result != helper::Ok) {
        error = resultMessage(result);
        return false;
    }
    return true;
}

bool VirtualDisplay::start(const DisplayConfig& config, const std::function<bool()>& cancelled, std::wstring& device,
                           std::string& error) {
    if (!started_ || !(applied_ == config)) {
        if (!call(helper::Configure, &config, error)) return false;
        started_ = true;  // Configure restarts the driver, so from here on it has to be switched off again
        if (!call(helper::Enable, nullptr, error)) return false;
        applied_ = config;
    }
    const ULONGLONG begin = GetTickCount64();
    bool extended = false;
    while (!cancelled()) {
        bool attached = false;
        const bool found = findDevice(device, attached);
        if (found && attached) {
            selectMode(device, config);
            return true;
        }
        const ULONGLONG waited = GetTickCount64() - begin;
        if (found && waited > 2000 && !extended) {  // Windows knows the monitor but does not use it: extend the desktop
            extended = true;
            SetDisplayConfig(0, nullptr, 0, nullptr, SDC_APPLY | SDC_TOPOLOGY_EXTEND);
        }
        if (waited > 10000) {
            error = "Windows did not show the virtual monitor";
            return false;
        }
        Sleep(200);
    }
    error = "cancelled";
    return false;
}

void VirtualDisplay::stop() {
    if (!started_) return;
    started_ = false;
    std::string ignored;
    call(helper::Disable, nullptr, ignored);
}

}  // namespace display
