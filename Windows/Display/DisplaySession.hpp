#pragma once

#include <cstdint>
#include <functional>
#include <memory>
#include <string>

namespace display {

struct RenderConfig {
    uint32_t width = 1920;
    uint32_t height = 1080;
    uint32_t fps = 60;
    uint32_t quality = 1;
    std::string peerIp;
    uint16_t peerPort = 0;
};

enum class StreamState : uint8_t {
    Off = 0,
    Starting = 1,
    Streaming = 2,
    Error = 3,
};

struct StreamStatus {
    StreamState state = StreamState::Off;
    uint32_t width = 0;
    uint32_t height = 0;
    uint32_t fps = 0;
    std::string message;
};

struct StreamStats {
    uint8_t fps = 0;
    uint16_t bitrateKbps = 0;
    uint8_t encodeMs = 0;
    uint16_t droppedFrames = 0;
    uint16_t rttMs = 0;
};

class DisplaySession {
public:
    DisplaySession();
    ~DisplaySession();

    DisplaySession(const DisplaySession&) = delete;
    DisplaySession& operator=(const DisplaySession&) = delete;

    void start(const RenderConfig& config, std::string& error);
    void stop();
    void requestKeyframe();
    StreamStatus status() const;
    StreamStats stats() const;

    std::function<void(const StreamStatus&)> onStatus;
    std::function<void(const StreamStats&)> onStats;

private:
    class Impl;
    std::unique_ptr<Impl> impl_;
};

}  // namespace display
