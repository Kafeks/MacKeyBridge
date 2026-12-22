#pragma once

#include <cstdint>

namespace display::helper {

constexpr wchar_t kPipeName[] = L"\\\\.\\pipe\\MacKeyBridgeDisplayHelper";
constexpr uint32_t kMagic = 0x4D424448;  // MBDH
constexpr uint16_t kVersion = 1;

enum Command : uint16_t {
    Configure = 1,
    Enable = 2,
    Disable = 3,
    Status = 4,
};

enum Result : uint16_t {
    Ok = 0,
    Malformed = 1,
    UnsupportedVersion = 2,
    UnknownCommand = 3,
    OutOfRange = 4,
    DriverMissing = 5,
    DeviceControlFailed = 6,
    ConfigWriteFailed = 7,
    AccessDenied = 8,
};

struct Request {
    uint16_t command = 0;
    uint32_t width = 0;
    uint32_t height = 0;
    uint32_t refreshMilliHz = 0;
};

struct Response {
    uint16_t result = 0;
    uint8_t installed = 0;
    uint8_t enabled = 0;
    uint8_t configured = 0;
};

}  // namespace display::helper
