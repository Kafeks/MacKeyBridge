#include "Stream.hpp"

#include <algorithm>
#include <cmath>
#include <cstring>

namespace audio {

std::vector<uint8_t> encodePacket(const Token& token, PacketKind kind, uint32_t position, const int16_t* samples,
                                  size_t frames) {
    std::vector<uint8_t> out(kPacketHeader + frames * kChannels * 2);
    std::copy(token.begin(), token.end(), out.begin());
    uint8_t* h = out.data() + kTokenLen;
    h[0] = 'M';
    h[1] = 'A';
    h[2] = 1;
    h[3] = (uint8_t)kind;
    for (int i = 0; i < 4; ++i) h[4 + i] = (uint8_t)(position >> (8 * i));
    h[8] = (uint8_t)(frames & 0xFF);
    h[9] = (uint8_t)(frames >> 8);
    if (frames > 0) std::memcpy(out.data() + kPacketHeader, samples, frames * kChannels * 2);  // both are little-endian
    return out;
}

bool decodePacket(const Token& token, const uint8_t* data, size_t size, Packet& out) {
    if (size < kPacketHeader || !std::equal(token.begin(), token.end(), data)) return false;
    const uint8_t* h = data + kTokenLen;
    if (h[0] != 'M' || h[1] != 'A' || h[2] != 1 || h[3] > 1) return false;
    const size_t frames = (size_t)(h[8] | (h[9] << 8));
    if (size != kPacketHeader + frames * kChannels * 2) return false;
    out.kind = (PacketKind)h[3];
    out.position = 0;
    for (int i = 0; i < 4; ++i) out.position |= (uint32_t)h[4 + i] << (8 * i);
    out.samples.resize(frames * kChannels);
    if (frames > 0) std::memcpy(out.samples.data(), data + kPacketHeader, frames * kChannels * 2);
    return true;
}

// ------------------------------------------------------------------ Sender

void Sender::feed(const int16_t* samples, size_t frames, double now) {
    lastFeed_ = now;
    const bool silent = std::all_of(samples, samples + frames * kChannels, [](int16_t s) { return s == 0; });
    quietFrames_ = silent ? std::min<size_t>(quietFrames_ + frames, kSampleRate) : 0;
    if (quietFrames_ >= kSampleRate / 2) return;  // tick() tells the other side
    sounding_ = true;
    pending_.insert(pending_.end(), samples, samples + frames * kChannels);
    while (pending_.size() >= kPacketFrames * kChannels) sendSound();
}

void Sender::tick(double now) {
    if (sounding_ && (quietFrames_ >= kSampleRate / 2 || now - lastFeed_ > 0.1)) {
        sounding_ = false;
        quietFrames_ = kSampleRate;
        lastHello_ = -1;
        if (!pending_.empty()) {
            pending_.resize(kPacketFrames * kChannels, 0);
            sendSound();
        }
    }
    if (!sounding_ && (lastHello_ < 0 || now - lastHello_ >= 0.5)) {
        lastHello_ = now;
        send_(encodePacket(token_, PacketKind::Hello, position_, nullptr, 0));
    }
}

void Sender::sendSound() {
    send_(encodePacket(token_, PacketKind::Sound, position_, pending_.data(), kPacketFrames));
    position_ += (uint32_t)kPacketFrames;
    pending_.erase(pending_.begin(), pending_.begin() + (ptrdiff_t)(kPacketFrames * kChannels));
}

// ------------------------------------------------------------------ JitterBuffer

void JitterBuffer::clear(uint32_t from, uint32_t to) {
    for (; from != to; ++from) {
        for (size_t c = 0; c < kChannels; ++c) at(from, c) = 0;
    }
}

// The frame before the read position stays: the interpolation needs it.
void JitterBuffer::advance(uint32_t frames) {
    clear(read_ - 1, read_ - 1 + frames);
    read_ += frames;
}

void JitterBuffer::push(uint32_t position, const int16_t* samples, size_t frames) {
    if (frames == 0 || frames > kCapacity / 4) return;
    const int32_t ahead = (int32_t)(position - read_);
    if (!started_ || ahead < -(int32_t)kCapacity || ahead + (int64_t)frames > (int64_t)kCapacity - 4) {
        std::fill(ring_.begin(), ring_.end(), (int16_t)0);  // first packet, or the sender started over
        read_ = end_ = position;
        fraction_ = 0;
        started_ = true;
        playing_ = false;
    }
    // The sound went on while there was nothing to play, or this packet missed its turn: keep more in reserve. A missed
    // packet counts once a second, because the delay needs time to grow.
    if ((ranDry_ && !quiet_) || (playing_ && ahead < 0 && cleanFrames_ >= kSampleRate)) {
        target_ = std::min(target_ + kSampleRate * 20 / 1000, kMaxTarget);
        cleanFrames_ = 0;
    }
    ranDry_ = quiet_ = false;
    const int32_t gap = (int32_t)(position - end_);
    if (gap > 0) lost_ += gap;  // taken back if the missing packet is only late
    for (size_t i = 0; i < frames; ++i) {
        const uint32_t f = position + (uint32_t)i;
        if ((int32_t)(f - read_) < 0) continue;  // too late, already played
        if ((int32_t)(f - end_) < 0) --lost_;
        for (size_t c = 0; c < kChannels; ++c) at(f, c) = samples[i * kChannels + c];
    }
    const uint32_t end = position + (uint32_t)frames;
    if ((int32_t)(end - end_) > 0) end_ = end;
}

void JitterBuffer::pull(int16_t* out, size_t frames) {
    if (!playing_ && level() > 0 && (level() >= target_ || quiet_)) {
        playing_ = true;
        average_ = level();
        gain_ = 0;
    }
    double step = 1;
    if (playing_) {
        average_ += (level() - average_) * std::min(1.0, (double)frames / kSampleRate);  // over about a second
        if (average_ > target_ + kMaxExcess && level() > target_) {  // sound that piled up during a network hiccup
            advance(level() - target_);
            average_ = target_;
            gain_ = 0;
        }
        if (!quiet_) step += 0.005 * std::clamp((average_ - target_) / target_, -1.0, 1.0);
    }

    for (size_t i = 0; i < frames; ++i) {
        if (playing_ && level() == 0) {
            playing_ = false;
            fraction_ = 0;
            ranDry_ = true;
        }
        if (!playing_) {
            for (size_t c = 0; c < kChannels; ++c) {
                last_[c] *= 0.98;  // fades out instead of clicking
                out[i * kChannels + c] = (int16_t)last_[c];
            }
            continue;
        }
        gain_ = std::min(1.0, gain_ + 1.0 / 96);
        const double t = fraction_;
        for (size_t c = 0; c < kChannels; ++c) {  // 4-point Hermite interpolation; exact at t = 0
            const double a = at(read_ - 1, c), b = at(read_, c), d = at(read_ + 1, c), e = at(read_ + 2, c);
            const double c1 = (d - a) / 2, c2 = a - 2.5 * b + 2 * d - e / 2, c3 = (e - a) / 2 + 1.5 * (b - d);
            last_[c] = std::clamp((((c3 * t + c2) * t + c1) * t + b) * gain_, -32768.0, 32767.0);
            out[i * kChannels + c] = (int16_t)std::lrint(last_[c]);
        }
        fraction_ += step;
        const uint32_t whole = std::min((uint32_t)fraction_, level());
        fraction_ -= whole;
        advance(whole);
    }

    if (playing_ && !quiet_ && (cleanFrames_ += frames) >= kSampleRate * 30) {  // 30 good seconds: try with less delay
        cleanFrames_ = 0;
        target_ = std::max(target_ - kSampleRate * 5 / 1000, kMinTarget);
    }
}

}  // namespace audio
