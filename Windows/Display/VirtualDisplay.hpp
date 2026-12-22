#pragma once

#include "HelperProtocol.hpp"

#include <cstdint>
#include <functional>
#include <string>

namespace display {

struct DisplayConfig {
    uint32_t width = 1920;
    uint32_t height = 1080;
    uint32_t refreshHz = 60;
    bool operator==(const DisplayConfig&) const = default;
};

// The extra Windows monitor. The driver is controlled through the helper service, because that needs admin rights.
// All calls block (the driver restart takes seconds): worker thread only.
class VirtualDisplay {
public:
    VirtualDisplay() = default;
    ~VirtualDisplay() { stop(); }

    VirtualDisplay(const VirtualDisplay&) = delete;
    VirtualDisplay& operator=(const VirtualDisplay&) = delete;

    // Switches the monitor on in this mode and waits until Windows shows it. `device` = "\\.\DISPLAYn".
    bool start(const DisplayConfig& config, const std::function<bool()>& cancelled, std::wstring& device,
               std::string& error);
    void stop();

private:
    bool call(uint16_t command, const DisplayConfig* config, std::string& error);

    DisplayConfig applied_;
    bool started_ = false;
};

}  // namespace display
