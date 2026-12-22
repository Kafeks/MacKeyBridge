#pragma once

#include <cstdint>
#include <string>
#include <vector>

namespace display {

struct DisplayConfig {
    uint32_t width = 1920;
    uint32_t height = 1080;
    uint32_t refreshMilliHz = 60000;
    std::string gpu = "default";
};

class VirtualDisplay {
public:
    VirtualDisplay() = default;
    ~VirtualDisplay();

    VirtualDisplay(const VirtualDisplay&) = delete;
    VirtualDisplay& operator=(const VirtualDisplay&) = delete;

    bool configure(const DisplayConfig& config, std::string& error);
    bool enable(std::string& error);
    bool disable(std::string& error);
    bool status(bool& installed, bool& enabled, bool& configured, std::string& error);
    std::string monitorDeviceName() const { return monitorDevice_; }

private:
    bool call(uint16_t command, const DisplayConfig* config, helper::Response& out, std::string& error);
    static std::wstring settingsPath();

    std::string monitorDevice_;
};

}  // namespace display
