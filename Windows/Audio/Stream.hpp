#pragma once

#include <array>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <vector>

// Sound on the wire and the buffer that plays it. No Windows API here; Mac/AudioStream.swift is the same thing in Swift,
// keep the two in step.
namespace audio {

constexpr uint32_t kSampleRate = 48000;
constexpr size_t kChannels = 2;         // interleaved, 16 bits
constexpr size_t kPacketFrames = 240;   // 5 ms = 960 bytes, fits into one Ethernet frame
constexpr size_t kTokenLen = 8;         // random per stream, chosen by the Mac
constexpr size_t kPacketHeader = kTokenLen + 10;

using Token = std::array<uint8_t, kTokenLen>;

enum class PacketKind : uint8_t {
    Hello = 0,  // "I am here and have no sound to send"
    Sound = 1,
};

// [token 8]["MA"][version 1][kind][position u32][frames u16][samples]
struct Packet {
    PacketKind kind = PacketKind::Hello;
    uint32_t position = 0;  // number of the first frame; wraps around
    std::vector<int16_t> samples;
};

std::vector<uint8_t> encodePacket(const Token& token, PacketKind kind, uint32_t position, const int16_t* samples,
                                  size_t frames);
bool decodePacket(const Token& token, const uint8_t* data, size_t size, Packet& out);

// Cuts sound into packets. Silence is not sent, only a hello every half second.
class Sender {
public:
    Sender(const Token& token, std::function<void(const std::vector<uint8_t>&)> send)
        : token_(token), send_(std::move(send)) {}

    void feed(const int16_t* samples, size_t frames, double now);
    void tick(double now);  // call often, also when there is no sound

private:
    void sendSound();

    const Token token_;
    const std::function<void(const std::vector<uint8_t>&)> send_;
    std::vector<int16_t> pending_;
    uint32_t position_ = 0;
    size_t quietFrames_ = kSampleRate;
    double lastFeed_ = -1, lastHello_ = -1;
    bool sounding_ = false;
};

// Puts the packets in order, hides network jitter, and plays a little faster or slower (at most 0.5 %) so that the
// clocks of the two computers never drift apart. Not thread-safe.
class JitterBuffer {
public:
    JitterBuffer() : ring_(kCapacity * kChannels, 0) {}

    void push(uint32_t position, const int16_t* samples, size_t frames);
    void senderIsQuiet() { quiet_ = true; }  // a hello arrived: play the rest; running dry was no fault
    void pull(int16_t* out, size_t frames);  // always fills `out`, with silence if there is nothing

    bool playing() const { return playing_; }
    uint32_t level() const { return end_ - read_; }  // frames
    uint32_t target() const { return target_; }
    uint64_t lostFrames() const { return lost_ > 0 ? (uint64_t)lost_ : 0; }

private:
    static constexpr uint32_t kCapacity = 1u << 16;  // 1.4 s
    static constexpr uint32_t kMinTarget = kSampleRate * 40 / 1000;
    static constexpr uint32_t kStartTarget = kSampleRate * 60 / 1000;
    static constexpr uint32_t kMaxTarget = kSampleRate * 200 / 1000;
    static constexpr uint32_t kMaxExcess = kSampleRate * 100 / 1000;

    int16_t& at(uint32_t frame, size_t channel) { return ring_[(frame & (kCapacity - 1)) * kChannels + channel]; }
    void clear(uint32_t from, uint32_t to);
    void advance(uint32_t frames);

    std::vector<int16_t> ring_;  // everything outside [read_ - 1, end_) is zero
    uint32_t read_ = 0, end_ = 0;
    double fraction_ = 0;
    bool started_ = false, playing_ = false, quiet_ = false, ranDry_ = false;
    double average_ = 0, gain_ = 0;
    uint32_t target_ = kStartTarget;
    size_t cleanFrames_ = 0;
    int64_t lost_ = 0;
    std::array<double, kChannels> last_{};
};

}  // namespace audio
