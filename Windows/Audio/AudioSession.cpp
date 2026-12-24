#include "AudioSession.hpp"

#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <winsock2.h>
#include <ws2tcpip.h>
#include <windows.h>
#include <mmsystem.h>
#include <mmdeviceapi.h>
#include <audioclient.h>
#include <endpointvolume.h>
#include <wrl/client.h>

#include <algorithm>
#include <chrono>
#include <condition_variable>
#include <cstdio>
#include <mutex>
#include <optional>
#include <thread>

#ifdef _MSC_VER
#pragma comment(lib, "ws2_32.lib")
#pragma comment(lib, "winmm.lib")
#pragma comment(lib, "ole32.lib")
#endif

using Microsoft::WRL::ComPtr;

namespace audio {

namespace {

using Clock = std::chrono::steady_clock;
using std::chrono::milliseconds;

double seconds() { return std::chrono::duration<double>(Clock::now().time_since_epoch()).count(); }

std::string failed(const char* what, HRESULT hr) {
    char b[96];
    snprintf(b, sizeof b, "%s failed (0x%08lX)", what, (unsigned long)hr);
    return b;
}

// The Mac's end of the UDP stream. Connected, so Windows drops datagrams from anyone else, and the hellos we send
// first make the Windows firewall accept the Mac's answers without a rule of their own.
class Channel {
public:
    ~Channel() {
        if (s_ != INVALID_SOCKET) closesocket(s_);
    }

    bool open(const SessionConfig& c) {
        sockaddr_in peer{};
        peer.sin_family = AF_INET;
        peer.sin_port = htons(c.peerPort);
        s_ = ::socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP);
        if (s_ == INVALID_SOCKET || c.peerPort == 0 || inet_pton(AF_INET, c.peerIp.c_str(), &peer.sin_addr) != 1) return false;
        u_long nonBlocking = 1;
        const int buffer = 256 * 1024;
        setsockopt(s_, SOL_SOCKET, SO_RCVBUF, reinterpret_cast<const char*>(&buffer), sizeof buffer);
        return ioctlsocket(s_, FIONBIO, &nonBlocking) == 0 &&
               ::connect(s_, reinterpret_cast<const sockaddr*>(&peer), sizeof peer) == 0;
    }

    void send(const std::vector<uint8_t>& d) const {
        ::send(s_, reinterpret_cast<const char*>(d.data()), (int)d.size(), 0);
    }

    // 0 = nothing there
    size_t receive(uint8_t* buffer, size_t size) const {
        for (int tries = 0; tries < 8; ++tries) {
            const int n = ::recv(s_, reinterpret_cast<char*>(buffer), (int)size, 0);
            if (n > 0) return (size_t)n;
            // WSAECONNRESET reports that an earlier datagram was refused, WSAEMSGSIZE one that is not ours: read on.
            if (n == SOCKET_ERROR && WSAGetLastError() == WSAEWOULDBLOCK) return 0;
        }
        return 0;
    }

private:
    SOCKET s_ = INVALID_SOCKET;
};

std::wstring defaultOutputId(IMMDeviceEnumerator* devices, ComPtr<IMMDevice>* device = nullptr) {
    ComPtr<IMMDevice> d;
    if (FAILED(devices->GetDefaultAudioEndpoint(eRender, eConsole, d.GetAddressOf()))) return {};
    LPWSTR id = nullptr;
    std::wstring out;
    if (SUCCEEDED(d->GetId(&id)) && id) {
        out = id;
        CoTaskMemFree(id);
    }
    if (device) *device = d;
    return out;
}

// The default sound output, opened for playing or for recording what it plays. Windows converts to our format.
class Device {
public:
    ~Device() {
        if (client_) client_->Stop();
        if (muted_) muted_->SetMute(FALSE, nullptr);
    }

    bool open(IMMDeviceEnumerator* devices, bool loopback, bool mute, std::string& error) {
        ComPtr<IMMDevice> device;
        id_ = defaultOutputId(devices, &device);
        if (id_.empty()) {
            error = "Windows has no sound output";
            return false;
        }
        HRESULT hr = device->Activate(__uuidof(IAudioClient), CLSCTX_ALL, nullptr,
                                      reinterpret_cast<void**>(client_.GetAddressOf()));
        if (FAILED(hr)) {
            error = failed("Opening the sound output", hr);
            return false;
        }
        WAVEFORMATEX f{};
        f.wFormatTag = WAVE_FORMAT_PCM;
        f.nChannels = (WORD)kChannels;
        f.nSamplesPerSec = kSampleRate;
        f.wBitsPerSample = 16;
        f.nBlockAlign = (WORD)(kChannels * 2);
        f.nAvgBytesPerSec = kSampleRate * f.nBlockAlign;
        const DWORD flags = AUDCLNT_STREAMFLAGS_AUTOCONVERTPCM | AUDCLNT_STREAMFLAGS_SRC_DEFAULT_QUALITY |
                            (loopback ? AUDCLNT_STREAMFLAGS_LOOPBACK : 0);
        const REFERENCE_TIME length = loopback ? 2'000'000 : 500'000;  // 200 ms / 50 ms
        hr = client_->Initialize(AUDCLNT_SHAREMODE_SHARED, flags, length, 0, &f, nullptr);
        if (SUCCEEDED(hr)) hr = client_->GetBufferSize(&bufferFrames_);
        if (SUCCEEDED(hr)) {
            hr = loopback ? client_->GetService(__uuidof(IAudioCaptureClient), reinterpret_cast<void**>(capture_.GetAddressOf()))
                          : client_->GetService(__uuidof(IAudioRenderClient), reinterpret_cast<void**>(render_.GetAddressOf()));
        }
        if (SUCCEEDED(hr)) hr = client_->Start();
        if (FAILED(hr)) {
            error = failed("Starting the sound output", hr);
            return false;
        }
        if (mute) muteOutput(device.Get());
        return true;
    }

    const std::wstring& id() const { return id_; }

    // false = the device is gone or was reconfigured: open it again
    bool record(Sender& sender) {
        UINT32 waiting = 0;
        HRESULT hr = capture_->GetNextPacketSize(&waiting);
        while (SUCCEEDED(hr) && waiting > 0) {
            BYTE* data = nullptr;
            UINT32 frames = 0;
            DWORD flags = 0;
            hr = capture_->GetBuffer(&data, &frames, &flags, nullptr, nullptr);
            if (FAILED(hr) || hr == AUDCLNT_S_BUFFER_EMPTY) break;
            if (flags & AUDCLNT_BUFFERFLAGS_SILENT) {
                scratch_.assign(frames * kChannels, 0);
                sender.feed(scratch_.data(), frames, seconds());
            } else {
                sender.feed(reinterpret_cast<const int16_t*>(data), frames, seconds());
            }
            hr = capture_->ReleaseBuffer(frames);
            if (SUCCEEDED(hr)) hr = capture_->GetNextPacketSize(&waiting);
        }
        return SUCCEEDED(hr);
    }

    bool play(JitterBuffer& sound) {
        UINT32 queued = 0;
        if (FAILED(client_->GetCurrentPadding(&queued))) return false;
        const UINT32 wanted = std::min<UINT32>(bufferFrames_, kSampleRate * 25 / 1000);
        if (queued >= wanted) return true;
        const UINT32 frames = wanted - queued;
        BYTE* data = nullptr;
        if (FAILED(render_->GetBuffer(frames, &data))) return false;
        sound.pull(reinterpret_cast<int16_t*>(data), frames);
        return SUCCEEDED(render_->ReleaseBuffer(frames, 0));
    }

private:
    // Loopback records the sound before the volume control, so a muted PC still sends it. A PC that was already
    // muted stays muted afterwards.
    void muteOutput(IMMDevice* device) {
        ComPtr<IAudioEndpointVolume> volume;
        BOOL already = FALSE;
        if (SUCCEEDED(device->Activate(__uuidof(IAudioEndpointVolume), CLSCTX_ALL, nullptr,
                                       reinterpret_cast<void**>(volume.GetAddressOf()))) &&
            SUCCEEDED(volume->GetMute(&already)) && !already && SUCCEEDED(volume->SetMute(TRUE, nullptr))) {
            muted_ = volume;
        }
    }

    std::wstring id_;
    ComPtr<IAudioClient> client_;
    ComPtr<IAudioCaptureClient> capture_;
    ComPtr<IAudioRenderClient> render_;
    ComPtr<IAudioEndpointVolume> muted_;  // set only if we muted it
    UINT32 bufferFrames_ = 0;
    std::vector<int16_t> scratch_;
};

}  // namespace

class AudioSession::Impl {
public:
    explicit Impl(std::function<void(const SessionStatus&)> onStatus)
        : onStatus_(std::move(onStatus)), worker_([this] { loop(); }) {}

    ~Impl() {
        request([this] { quit_ = true; });
        worker_.join();
    }

    void start(const SessionConfig& c) {
        request([&] { wanted_ = c; });
    }
    void stop() {
        request([this] { wanted_.reset(); });
    }
    SessionStatus status() const {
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

    // true = a new request arrived meanwhile
    bool sleepFor(milliseconds t, uint64_t gen) {
        std::unique_lock<std::mutex> lk(mu_);
        return cv_.wait_for(lk, t, [&] { return generation_ != gen; });
    }

    void setStatus(const SessionStatus& s) {
        {
            std::lock_guard<std::mutex> lk(mu_);
            if (status_.state == s.state && status_.direction == s.direction && status_.message == s.message) return;
            status_ = s;
        }
        if (onStatus_) onStatus_(s);
    }

    void loop() {
        const bool com = SUCCEEDED(CoInitializeEx(nullptr, COINIT_MULTITHREADED));
        SetThreadPriority(GetCurrentThread(), THREAD_PRIORITY_TIME_CRITICAL);  // mostly asleep, but must not be late
        uint64_t seen = 0;
        while (true) {
            std::optional<SessionConfig> config;
            {
                std::unique_lock<std::mutex> lk(mu_);
                cv_.wait(lk, [&] { return generation_ != seen; });
                seen = generation_;
                if (quit_) break;
                config = wanted_;
            }
            if (!config) {
                setStatus({});
                continue;
            }
            setStatus({SessionState::Starting, config->direction, ""});
            timeBeginPeriod(1);  // the default timer resolution (15.6 ms) is too coarse
            run(*config, seen);
            timeEndPeriod(1);
        }
        if (com) CoUninitialize();
    }

    // Runs until a new request arrives. A missing or lost sound device is tried again every second.
    void run(const SessionConfig& c, uint64_t gen) {
        const bool toMac = c.direction == Direction::ToMac;
        Channel channel;
        ComPtr<IMMDeviceEnumerator> devices;
        std::string error;
        if (!channel.open(c)) {
            error = "No UDP connection to the Mac";
        } else {
            const HRESULT hr = CoCreateInstance(__uuidof(MMDeviceEnumerator), nullptr, CLSCTX_ALL, __uuidof(IMMDeviceEnumerator),
                                                reinterpret_cast<void**>(devices.GetAddressOf()));
            if (FAILED(hr)) error = failed("The Windows sound system", hr);
        }
        if (!error.empty()) {
            setStatus({SessionState::Error, c.direction, error});
            return;
        }

        Sender sender(c.token, [&](const std::vector<uint8_t>& d) { channel.send(d); });
        JitterBuffer sound;
        Packet packet;
        uint8_t datagram[2048];
        while (true) {
            Device device;
            if (!device.open(devices.Get(), toMac, toMac && c.mutePc, error)) {
                setStatus({SessionState::Error, c.direction, error});
                sender.tick(seconds());
                if (sleepFor(milliseconds(1000), gen)) return;
                continue;
            }
            setStatus({SessionState::Running, c.direction, ""});

            auto nextCheck = Clock::now() + milliseconds(1000);
            while (true) {
                sender.tick(seconds());  // when the Mac sends, our hellos show it where to
                bool ok;
                if (toMac) {
                    ok = device.record(sender);
                } else {
                    while (const size_t n = channel.receive(datagram, sizeof datagram)) {
                        if (!decodePacket(c.token, datagram, n, packet)) continue;
                        if (packet.kind == PacketKind::Hello) sound.senderIsQuiet();
                        else sound.push(packet.position, packet.samples.data(), packet.samples.size() / kChannels);
                    }
                    ok = device.play(sound);
                }
                if (ok && Clock::now() >= nextCheck) {
                    nextCheck = Clock::now() + milliseconds(1000);
                    ok = defaultOutputId(devices.Get()) == device.id();  // headphones plugged in: follow them
                }
                if (sleepFor(milliseconds(ok ? 5 : 100), gen)) return;
                if (!ok) break;
            }
        }
    }

    const std::function<void(const SessionStatus&)> onStatus_;

    mutable std::mutex mu_;
    std::condition_variable cv_;
    std::optional<SessionConfig> wanted_;
    uint64_t generation_ = 0;
    bool quit_ = false;
    SessionStatus status_;

    std::thread worker_;  // last: uses everything above
};

AudioSession::AudioSession(std::function<void(const SessionStatus&)> onStatus)
    : impl_(std::make_unique<Impl>(std::move(onStatus))) {}
AudioSession::~AudioSession() = default;
void AudioSession::start(const SessionConfig& config) { impl_->start(config); }
void AudioSession::stop() { impl_->stop(); }
SessionStatus AudioSession::status() const { return impl_->status(); }

}  // namespace audio
