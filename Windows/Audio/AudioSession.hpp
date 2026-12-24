#pragma once

#include "Stream.hpp"

#include <cstdint>
#include <functional>
#include <memory>
#include <string>

namespace audio {

enum class Direction : uint8_t {
    ToMac = 1,    // what this PC plays is heard on the Mac
    FromMac = 2,  // what the Mac plays is heard here
};

struct SessionConfig {
    Direction direction = Direction::ToMac;
    bool mutePc = false;  // ToMac only: silence the speakers of this PC meanwhile
    std::string peerIp;
    uint16_t peerPort = 0;
    Token token{};
};

enum class SessionState : uint8_t {
    Off = 0,
    Starting = 1,
    Running = 2,
    Error = 3,  // no usable sound device; the session keeps trying
};

struct SessionStatus {
    SessionState state = SessionState::Off;
    Direction direction = Direction::ToMac;
    std::string message;  // for Error
};

// Default sound output <-> UDP. Everything runs on one worker thread: start() and stop() only leave a request and
// return at once, so they can be called from the network thread.
class AudioSession {
public:
    explicit AudioSession(std::function<void(const SessionStatus&)> onStatus);  // called on the worker thread
    ~AudioSession();  // waits for the worker

    AudioSession(const AudioSession&) = delete;
    AudioSession& operator=(const AudioSession&) = delete;

    void start(const SessionConfig& config);  // replaces a running session
    void stop();
    SessionStatus status() const;

private:
    class Impl;
    std::unique_ptr<Impl> impl_;
};

}  // namespace audio
