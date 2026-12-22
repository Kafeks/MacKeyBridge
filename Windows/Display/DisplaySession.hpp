#pragma once

#include "Protocol.hpp"

#include <array>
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
    std::array<uint8_t, kTokenLen> token{};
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
    std::string message;  // for Error
};

struct StreamStats {
    uint8_t fps = 0;
    uint16_t bitrateKbps = 0;
    uint8_t encodeMs = 0;
    uint16_t droppedFrames = 0;
    uint16_t rttMs = 0;
};

// Virtual monitor -> capture -> encoder -> UDP. Everything slow runs on one worker thread: start(), stop() and
// requestKeyframe() only leave a request and return at once, so they can be called from the network thread.
class DisplaySession {
public:
    // Both callbacks are called on the worker thread.
    DisplaySession(std::function<void(const StreamStatus&)> onStatus, std::function<void(const StreamStats&)> onStats);
    ~DisplaySession();  // waits for the worker and switches the monitor off

    DisplaySession(const DisplaySession&) = delete;
    DisplaySession& operator=(const DisplaySession&) = delete;

    void start(const RenderConfig& config);  // replaces a running stream
    void stop();
    void requestKeyframe();
    StreamStatus status() const;

private:
    class Impl;
    std::unique_ptr<Impl> impl_;
};

}  // namespace display
