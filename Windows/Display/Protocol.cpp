#include "Protocol.hpp"

#include <algorithm>
#include <cstring>

namespace display {

std::vector<uint8_t> VideoPacket::encode() const {
    std::vector<uint8_t> out(kPacketHeader + payload.size());
    auto put16 = [&](size_t at, uint16_t v) {
        out[at] = (uint8_t)(v & 0xFF);
        out[at + 1] = (uint8_t)(v >> 8);
    };
    auto put32 = [&](size_t at, uint32_t v) {
        for (int i = 0; i < 4; ++i) out[at + i] = (uint8_t)(v >> (8 * i));
    };
    auto put64 = [&](size_t at, uint64_t v) {
        for (int i = 0; i < 8; ++i) out[at + i] = (uint8_t)(v >> (8 * i));
    };
    put16(0, kPacketMagic);
    out[2] = kPacketVersion;
    out[3] = flags;
    out[4] = streamId;
    out[5] = 0;
    put32(6, frameId);
    put16(10, fragmentIndex);
    put16(12, fragmentCount);
    put64(14, timestampUs);
    put16(22, (uint16_t)payload.size());
    if (!payload.empty()) std::memcpy(out.data() + kPacketHeader, payload.data(), payload.size());
    return out;
}

bool VideoPacket::decode(const uint8_t* data, size_t size, VideoPacket& out) {
    if (!data || size < kPacketHeader) return false;
    auto get16 = [&](size_t at) -> uint16_t { return (uint16_t)(data[at] | ((uint16_t)data[at + 1] << 8)); };
    if (get16(0) != kPacketMagic || data[2] != kPacketVersion) return false;
    const uint16_t len = get16(22);
    if (kPacketHeader + len > size) return false;
    out.flags = data[3];
    out.streamId = data[4];
    out.frameId = 0;
    for (int i = 0; i < 4; ++i) out.frameId |= (uint32_t)data[6 + i] << (8 * i);
    out.fragmentIndex = get16(10);
    out.fragmentCount = get16(12);
    out.timestampUs = 0;
    for (int i = 0; i < 8; ++i) out.timestampUs |= (uint64_t)data[14 + i] << (8 * i);
    out.payload.assign(data + kPacketHeader, data + kPacketHeader + len);
    return out.fragmentCount > 0 && out.fragmentIndex < out.fragmentCount;
}

std::vector<std::vector<uint8_t>> packetize(const uint8_t token[kTokenLen], uint32_t frameId, bool keyframe,
                                            uint64_t timestampUs, const std::vector<uint8_t>& frame) {
    std::vector<std::vector<uint8_t>> out;
    const size_t count = (frame.size() + kFragmentPayload - 1) / kFragmentPayload;
    if (count == 0 || count > 0xFFFF) return out;
    out.reserve(count);
    for (size_t i = 0; i < count; ++i) {
        VideoPacket p;
        p.frameId = frameId;
        p.fragmentIndex = (uint16_t)i;
        p.fragmentCount = (uint16_t)count;
        p.flags = keyframe ? kFlagKeyframe : 0;
        p.timestampUs = timestampUs;
        const size_t off = i * kFragmentPayload;
        const size_t n = std::min(kFragmentPayload, frame.size() - off);
        p.payload.assign(frame.begin() + (ptrdiff_t)off, frame.begin() + (ptrdiff_t)(off + n));
        std::vector<uint8_t> datagram = p.encode();
        datagram.insert(datagram.begin(), token, token + kTokenLen);
        out.push_back(std::move(datagram));
    }
    return out;
}

}  // namespace display
