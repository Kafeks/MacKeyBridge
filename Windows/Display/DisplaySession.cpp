#include "DisplaySession.hpp"

#include "Capture.hpp"
#include "Encoder.hpp"
#include "Protocol.hpp"
#include "VirtualDisplay.hpp"

#ifdef _WIN32
#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <winsock2.h>
#include <ws2tcpip.h>
#include <windows.h>
#pragma comment(lib, "ws2_32.lib")
#endif

#include <atomic>
#include <chrono>
#include <cstring>
#include <mutex>
#include <thread>

namespace display {

namespace {
uint64_t nowUs() {
    using namespace std::chrono;
    return duration_cast<microseconds>(steady_clock::now().time_since_epoch()).count();
}

#ifdef _WIN32
uint64_t now100ns() {
    return nowUs() * 10ull;
}

std::wstring widen(const std::string& s) {
    if (s.empty()) return {};
    int len = MultiByteToWideChar(CP_UTF8, 0, s.c_str(), -1, nullptr, 0);
    if (len <= 0) return {};
    std::wstring out(static_cast<size_t>(len - 1), L'\0');
    MultiByteToWideChar(CP_UTF8, 0, s.c_str(), -1, out.data(), len);
    return out;
}

struct MonitorPick {
    uint32_t width = 0;
    uint32_t height = 0;
    std::wstring device;
    RECT rect{};
    bool found = false;
};

BOOL CALLBACK PickMonitor(HMONITOR monitor, HDC, LPRECT, LPARAM data) {
    auto* p = reinterpret_cast<MonitorPick*>(data);
    MONITORINFOEXW info{};
    info.cbSize = sizeof(info);
    if (!GetMonitorInfoW(monitor, &info)) return TRUE;
    const uint32_t w = static_cast<uint32_t>(info.rcMonitor.right - info.rcMonitor.left);
    const uint32_t h = static_cast<uint32_t>(info.rcMonitor.bottom - info.rcMonitor.top);
    if (w == p->width && h == p->height) {
        p->device = info.szDevice;
        p->rect = info.rcMonitor;
        p->found = true;
        if (info.rcMonitor.left > 0 || info.rcMonitor.top > 0) return FALSE;
    }
    return TRUE;
}
#endif
}

class DisplaySession::Impl {
public:
    Impl() = default;
    ~Impl() { stop(); }

    void start(const RenderConfig& config, std::string& error) {
        stop();
#ifdef _WIN32
        RenderConfig local = config;
        {
            std::lock_guard<std::mutex> lock(mu_);
            config_ = local;
            stats_ = {};
            status_ = {StreamState::Starting, local.width, local.height, local.fps, "starting"};
            keyframeRequested_ = false;
        }
        emitStatus();

        WSADATA wsa{};
        if (WSAStartup(MAKEWORD(2, 2), &wsa) != 0) {
            setError("WSAStartup failed");
            error = "WSAStartup failed";
            return;
        }
        wsaStarted_ = true;

        DisplayConfig dc{};
        dc.width = local.width;
        dc.height = local.height;
        dc.refreshMilliHz = local.fps * 1000;
        std::string vErr;
        if (!virtualDisplay_.configure(dc, vErr) || !virtualDisplay_.enable(vErr)) {
            setError(vErr.empty() ? "virtual display enable failed" : vErr);
            error = status().message;
            cleanup();
            return;
        }

        std::wstring device = widen(virtualDisplay_.monitorDeviceName());
        if (device.empty()) {
            MonitorPick pick{};
            pick.width = local.width;
            pick.height = local.height;
            EnumDisplayMonitors(nullptr, nullptr, PickMonitor, reinterpret_cast<LPARAM>(&pick));
            if (pick.found) device = pick.device;
        }
        if (device.empty()) {
            setError("failed to locate virtual display monitor");
            error = status().message;
            cleanup();
            return;
        }

        if (!capture_.initialize(device, vErr)) {
            setError(vErr.empty() ? "capture init failed" : vErr);
            error = status().message;
            cleanup();
            return;
        }
        if (!encoder_.initialize(capture_.width(), capture_.height(), local.fps, local.quality, vErr)) {
            setError(vErr.empty() ? "encoder init failed" : vErr);
            error = status().message;
            cleanup();
            return;
        }

        socket_ = ::socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP);
        if (socket_ == INVALID_SOCKET) {
            setError("socket creation failed");
            error = status().message;
            cleanup();
            return;
        }
        sockaddr_in addr{};
        addr.sin_family = AF_INET;
        addr.sin_port = htons(local.peerPort);
        if (inet_pton(AF_INET, local.peerIp.c_str(), &addr.sin_addr) != 1) {
            setError("invalid peer IP");
            error = status().message;
            cleanup();
            return;
        }
        peer_ = addr;
        peerValid_ = true;

        running_ = true;
        {
            std::lock_guard<std::mutex> lock(mu_);
            status_ = {StreamState::Streaming, capture_.width(), capture_.height(), local.fps, ""};
        }
        emitStatus();
        worker_ = std::thread([this]() { run(); });
#else
        (void)config;
        error = "Windows only";
        setError(error);
#endif
    }

    void stop() {
        bool wasRunning = false;
#ifdef _WIN32
        wasRunning = running_.exchange(false);
        if (worker_.joinable()) worker_.join();
        cleanup();
#endif
        {
            std::lock_guard<std::mutex> lock(mu_);
            if (status_.state != StreamState::Off || wasRunning) {
                status_ = {StreamState::Off, 0, 0, 0, ""};
            }
        }
        emitStatus();
    }

    void requestKeyframe() {
        std::lock_guard<std::mutex> lock(mu_);
        keyframeRequested_ = true;
    }

    StreamStatus status() const {
        std::lock_guard<std::mutex> lock(mu_);
        return status_;
    }

    StreamStats stats() const {
        std::lock_guard<std::mutex> lock(mu_);
        return stats_;
    }

    std::function<void(const StreamStatus&)> onStatus;
    std::function<void(const StreamStats&)> onStats;

private:
#ifdef _WIN32
    void cleanup() {
        if (socket_ != INVALID_SOCKET) {
            closesocket(socket_);
            socket_ = INVALID_SOCKET;
        }
        peerValid_ = false;
        encoder_.shutdown();
        capture_.shutdown();
        std::string err;
        virtualDisplay_.disable(err);
        if (wsaStarted_) {
            WSACleanup();
            wsaStarted_ = false;
        }
    }

    void run() {
        using namespace std::chrono;
        RenderConfig cfg;
        {
            std::lock_guard<std::mutex> lock(mu_);
            cfg = config_;
        }
        const uint32_t fps = cfg.fps ? cfg.fps : 60;
        const auto frameInterval = microseconds(1000000 / fps);
        auto next = steady_clock::now();
        auto statsWindowStart = steady_clock::now();
        uint32_t framesSent = 0;
        uint64_t bytesSent = 0;
        uint32_t dropped = 0;
        uint32_t encodeMsAccum = 0;
        uint32_t encodeSamples = 0;
        uint32_t frameId = 0;

        while (running_) {
            next += frameInterval;
            auto now = steady_clock::now();
            if (now > next + frameInterval) {
                dropped++;
                next = now;
            }
            std::this_thread::sleep_until(next);
            if (!running_) break;

            bool wantKeyframe = false;
            {
                std::lock_guard<std::mutex> lock(mu_);
                wantKeyframe = keyframeRequested_;
                keyframeRequested_ = false;
            }
            if (wantKeyframe) encoder_.requestKeyframe();

            Frame frame;
            std::string err;
            if (!capture_.capture(frame, err)) {
                setError(err.empty() ? "capture failed" : err);
                running_ = false;
                break;
            }
            if (frame.width != cfg.width || frame.height != cfg.height) {
                cfg.width = frame.width;
                cfg.height = frame.height;
                if (!encoder_.initialize(frame.width, frame.height, fps, cfg.quality, err)) {
                    setError(err.empty() ? "encoder reinit failed" : err);
                    running_ = false;
                    break;
                }
            }

            EncodedFrame encoded;
            const auto encStart = steady_clock::now();
            if (!encoder_.encode(frame.nv12.data(), frame.nv12.size(), now100ns(), false, encoded, err)) {
                setError(err.empty() ? "encode failed" : err);
                running_ = false;
                break;
            }
            const auto encEnd = steady_clock::now();
            const uint32_t encMs = static_cast<uint32_t>(duration_cast<milliseconds>(encEnd - encStart).count());
            encodeMsAccum += encMs;
            encodeSamples++;

            if (encoded.annexB.empty()) {
                continue;
            }

            if (peerValid_ && socket_ != INVALID_SOCKET) {
                const size_t maxPayload = kFragmentPayload;
                const size_t total = encoded.annexB.size();
                const uint16_t fragCount = static_cast<uint16_t>((total + maxPayload - 1) / maxPayload);
                const uint64_t ts = nowUs();
                bool sentAll = true;
                for (uint16_t i = 0; i < fragCount; ++i) {
                    VideoPacket pkt{};
                    pkt.frameId = frameId;
                    pkt.fragmentIndex = i;
                    pkt.fragmentCount = fragCount;
                    pkt.flags = encoded.keyframe ? 1 : 0;
                    pkt.streamId = 0;
                    pkt.timestampUs = ts;
                    const size_t off = static_cast<size_t>(i) * maxPayload;
                    const size_t n = std::min(maxPayload, total - off);
                    pkt.payload.assign(encoded.annexB.begin() + off, encoded.annexB.begin() + off + n);
                    auto buf = pkt.encode();
                    const int r = ::sendto(socket_, reinterpret_cast<const char*>(buf.data()), static_cast<int>(buf.size()), 0,
                                           reinterpret_cast<const sockaddr*>(&peer_), sizeof(peer_));
                    if (r == SOCKET_ERROR) {
                        sentAll = false;
                        dropped++;
                        break;
                    }
                    bytesSent += buf.size();
                }
                if (sentAll) {
                    framesSent++;
                    frameId++;
                }
            }

            const auto winEnd = steady_clock::now();
            const auto elapsed = duration_cast<milliseconds>(winEnd - statsWindowStart).count();
            if (elapsed >= 1000) {
                StreamStats s{};
                s.fps = static_cast<uint8_t>(std::min<uint32_t>(255, framesSent * 1000 / static_cast<uint32_t>(elapsed)));
                s.bitrateKbps = static_cast<uint16_t>(std::min<uint64_t>(65535, (bytesSent * 8) / static_cast<uint64_t>(elapsed)));
                s.encodeMs = static_cast<uint8_t>(std::min<uint32_t>(255, encodeSamples ? (encodeMsAccum / encodeSamples) : 0));
                s.droppedFrames = static_cast<uint16_t>(std::min<uint32_t>(65535, dropped));
                s.rttMs = 0;
                {
                    std::lock_guard<std::mutex> lock(mu_);
                    stats_ = s;
                }
                emitStats();
                statsWindowStart = winEnd;
                framesSent = 0;
                bytesSent = 0;
                dropped = 0;
                encodeMsAccum = 0;
                encodeSamples = 0;
            }
        }

        if (running_) {
            running_ = false;
        }
    }
#endif

    void setError(const std::string& message) {
        {
            std::lock_guard<std::mutex> lock(mu_);
            status_.state = StreamState::Error;
            status_.message = message;
        }
        emitStatus();
    }

    void emitStatus() {
        StreamStatus s;
        std::function<void(const StreamStatus&)> cb;
        {
            std::lock_guard<std::mutex> lock(mu_);
            s = status_;
            cb = onStatus;
        }
        if (cb) cb(s);
    }

    void emitStats() {
        StreamStats s;
        std::function<void(const StreamStats&)> cb;
        {
            std::lock_guard<std::mutex> lock(mu_);
            s = stats_;
            cb = onStats;
        }
        if (cb) cb(s);
    }

    mutable std::mutex mu_;
    RenderConfig config_{};
    StreamStatus status_{};
    StreamStats stats_{};
    std::atomic<bool> running_{false};
    bool keyframeRequested_ = false;
#ifdef _WIN32
    std::thread worker_;
    VirtualDisplay virtualDisplay_;
    Capture capture_;
    Encoder encoder_;
    SOCKET socket_ = INVALID_SOCKET;
    sockaddr_in peer_{};
    bool peerValid_ = false;
    bool wsaStarted_ = false;
#endif
};

DisplaySession::DisplaySession() : impl_(std::make_unique<Impl>()) {}
DisplaySession::~DisplaySession() { stop(); }

void DisplaySession::start(const RenderConfig& config, std::string& error) {
    impl_->onStatus = onStatus;
    impl_->onStats = onStats;
    impl_->start(config, error);
}

void DisplaySession::stop() {
    if (impl_) impl_->stop();
}

void DisplaySession::requestKeyframe() {
    if (impl_) impl_->requestKeyframe();
}

StreamStatus DisplaySession::status() const { return impl_->status(); }
StreamStats DisplaySession::stats() const { return impl_->stats(); }

}  // namespace display
