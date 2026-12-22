#include "DisplaySession.hpp"

#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <winsock2.h>
#include <ws2tcpip.h>
#include <windows.h>
#include <mmsystem.h>

#include "Capture.hpp"
#include "Encoder.hpp"
#include "VirtualDisplay.hpp"

#include <algorithm>
#include <chrono>
#include <condition_variable>
#include <mutex>
#include <optional>
#include <thread>

#ifdef _MSC_VER
#pragma comment(lib, "ws2_32.lib")
#pragma comment(lib, "winmm.lib")
#endif

namespace display {

using Clock = std::chrono::steady_clock;
using std::chrono::microseconds;
using std::chrono::milliseconds;

class DisplaySession::Impl {
public:
    Impl(std::function<void(const StreamStatus&)> onStatus, std::function<void(const StreamStats&)> onStats)
        : onStatus_(std::move(onStatus)), onStats_(std::move(onStats)), worker_([this] { loop(); }) {}

    ~Impl() {
        request([this] { quit_ = true; });
        worker_.join();
    }

    void start(const RenderConfig& c) {
        request([&] { wanted_ = c; });
    }
    void stop() {
        request([this] { wanted_.reset(); });
    }
    void requestKeyframe() {
        std::lock_guard<std::mutex> lk(mu_);
        keyframe_ = true;
    }
    StreamStatus status() const {
        std::lock_guard<std::mutex> lk(mu_);
        return status_;
    }

private:
    template <class F>
    void request(F change) {
        {
            std::lock_guard<std::mutex> lk(mu_);
            change();
            ++generation_;
        }
        cv_.notify_all();
    }

    bool cancelled(uint64_t gen) const {
        std::lock_guard<std::mutex> lk(mu_);
        return generation_ != gen;
    }

    // Sleeps until `t`; true = a new request arrived meanwhile.
    bool sleepUntil(Clock::time_point t, uint64_t gen) {
        std::unique_lock<std::mutex> lk(mu_);
        return cv_.wait_until(lk, t, [&] { return generation_ != gen; });
    }

    void setStatus(StreamStatus s) {
        {
            std::lock_guard<std::mutex> lk(mu_);
            status_ = s;
        }
        if (onStatus_) onStatus_(s);
    }

    void loop() {
        const bool com = SUCCEEDED(CoInitializeEx(nullptr, COINIT_MULTITHREADED));
        uint64_t seen = 0;
        while (true) {
            std::optional<RenderConfig> config;
            {
                std::unique_lock<std::mutex> lk(mu_);
                cv_.wait(lk, [&] { return generation_ != seen; });
                seen = generation_;
                if (quit_) break;
                config = wanted_;
                keyframe_ = false;
            }
            if (config) {
                setStatus({StreamState::Starting, config->width, config->height, config->fps, ""});
                std::string error;
                timeBeginPeriod(1);  // the default timer resolution (15.6 ms) is too coarse for 60 frames per second
                const bool ok = stream(*config, seen, error);
                timeEndPeriod(1);
                if (cancelled(seen)) continue;  // the next request decides; the monitor stays on for a restart
                if (!ok) setStatus({StreamState::Error, 0, 0, 0, error});
                monitor_.stop();
            } else {
                monitor_.stop();
                if (status().state != StreamState::Off) setStatus({});
            }
        }
        monitor_.stop();
        if (com) CoUninitialize();
    }

    // Runs until a new request arrives (true) or something fails for good (false).
    bool stream(const RenderConfig& c, uint64_t gen, std::string& error) {
        DisplayConfig mode;
        mode.width = std::clamp(c.width, 640u, 7680u) & ~1u;
        mode.height = std::clamp(c.height, 480u, 4320u) & ~1u;
        mode.refreshHz = std::clamp(c.fps, 30u, 120u);
        std::wstring device;
        if (!monitor_.start(mode, [&] { return cancelled(gen); }, device, error)) return false;

        struct Socket {
            SOCKET s = ::socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP);
            ~Socket() {
                if (s != INVALID_SOCKET) closesocket(s);
            }
        } sock;
        sockaddr_in peer{};
        peer.sin_family = AF_INET;
        peer.sin_port = htons(c.peerPort);
        if (sock.s == INVALID_SOCKET || c.peerPort == 0 || inet_pton(AF_INET, c.peerIp.c_str(), &peer.sin_addr) != 1) {
            error = "No UDP connection to the Mac";
            return false;
        }
        const int sendBuffer = 2 * 1024 * 1024;  // a keyframe is sent as one burst of datagrams
        setsockopt(sock.s, SOL_SOCKET, SO_SNDBUF, reinterpret_cast<const char*>(&sendBuffer), sizeof sendBuffer);

        Capture capture;
        capture.initialize(device);
        Encoder encoder;
        Frame frame;
        uint32_t encW = 0, encH = 0, frameId = 0;
        bool allowHardware = true;
        const auto interval = microseconds(1'000'000 / mode.refreshHz);
        const auto begin = Clock::now();
        auto next = begin;
        auto lastPicture = begin;

        auto window = begin;
        uint32_t sent = 0, dropped = 0, encoded = 0;
        uint64_t bytes = 0, encodeUs = 0;

        while (true) {
            next += interval;
            const auto now = Clock::now();
            if (now > next) {  // too slow for this frame rate: skip instead of trying to catch up
                const auto behind = (now - next) / interval + 1;
                dropped += (uint32_t)std::min<long long>((long long)behind, 1000);
                next += behind * interval;
            }
            if (sleepUntil(next, gen)) return true;

            if (!capture.capture(frame, error)) {
                // Lock screen, UAC prompt, mode change: normal and temporary, the Mac keeps the last picture.
                if (error == "The virtual monitor is gone" && Clock::now() - lastPicture > std::chrono::seconds(10)) return false;
                if (sleepUntil(Clock::now() + milliseconds(200), gen)) return true;
                next = Clock::now();
                continue;
            }
            lastPicture = Clock::now();

            if (frame.width != encW || frame.height != encH) {
                if (!encoder.initialize(frame.width, frame.height, mode.refreshHz, c.quality, allowHardware, error)) return false;
                encW = frame.width;
                encH = frame.height;
                setStatus({StreamState::Streaming, encW, encH, mode.refreshHz, ""});
            }
            {
                std::lock_guard<std::mutex> lk(mu_);
                if (keyframe_) encoder.requestKeyframe();
                keyframe_ = false;
            }

            std::vector<EncodedFrame> ready;
            const auto t0 = Clock::now();
            const uint64_t timestampUs = (uint64_t)std::chrono::duration_cast<microseconds>(t0 - begin).count();
            if (!encoder.encode(frame.nv12, timestampUs * 10, ready, error)) {
                if (!encoder.hardware()) return false;
                allowHardware = false;  // some hardware encoders accept the settings and then fail: use the software one
                encW = encH = 0;
                continue;
            }
            encodeUs += (uint64_t)std::chrono::duration_cast<microseconds>(Clock::now() - t0).count();
            ++encoded;

            for (const EncodedFrame& f : ready) {
                bool ok = true;
                for (const auto& d : packetize(c.token.data(), frameId, f.keyframe, timestampUs, f.annexB)) {
                    ok = ::sendto(sock.s, reinterpret_cast<const char*>(d.data()), (int)d.size(), 0,
                                  reinterpret_cast<const sockaddr*>(&peer), sizeof peer) != SOCKET_ERROR;
                    if (!ok) break;
                    bytes += d.size();
                }
                ++frameId;  // also after a failure: the gap tells the Mac to ask for a keyframe
                ok ? ++sent : ++dropped;
            }

            const auto elapsed = std::chrono::duration_cast<milliseconds>(Clock::now() - window).count();
            if (elapsed >= 1000) {
                StreamStats s;
                s.fps = (uint8_t)std::min<uint64_t>(255, (sent * 1000ull + 500) / (uint64_t)elapsed);
                s.bitrateKbps = (uint16_t)std::min<uint64_t>(65535, bytes * 8 / (uint64_t)elapsed);
                s.encodeMs = (uint8_t)std::min<uint64_t>(255, encoded ? encodeUs / encoded / 1000 : 0);
                s.droppedFrames = (uint16_t)std::min<uint32_t>(65535, dropped);
                if (onStats_) onStats_(s);
                window = Clock::now();
                sent = dropped = encoded = 0;
                bytes = encodeUs = 0;
            }
        }
    }

    const std::function<void(const StreamStatus&)> onStatus_;
    const std::function<void(const StreamStats&)> onStats_;

    mutable std::mutex mu_;
    std::condition_variable cv_;
    std::optional<RenderConfig> wanted_;
    uint64_t generation_ = 0;
    bool quit_ = false;
    bool keyframe_ = false;
    StreamStatus status_;

    VirtualDisplay monitor_;  // worker thread only
    std::thread worker_;      // last: uses everything above
};

DisplaySession::DisplaySession(std::function<void(const StreamStatus&)> onStatus,
                               std::function<void(const StreamStats&)> onStats)
    : impl_(std::make_unique<Impl>(std::move(onStatus), std::move(onStats))) {}
DisplaySession::~DisplaySession() = default;
void DisplaySession::start(const RenderConfig& config) { impl_->start(config); }
void DisplaySession::stop() { impl_->stop(); }
void DisplaySession::requestKeyframe() { impl_->requestKeyframe(); }
StreamStatus DisplaySession::status() const { return impl_->status(); }

}  // namespace display
