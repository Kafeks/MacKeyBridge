#pragma once

#include <cstddef>
#include <cstdint>
#include <string>
#include <vector>

namespace display {

constexpr uint16_t kPacketMagic = 0x4D56;
constexpr uint8_t kPacketVersion = 1;
constexpr size_t kPacketHeader = 24;
constexpr size_t kFragmentPayload = 1100;
constexpr size_t kTokenLen = 8;  // random per stream, chosen by the Mac; precedes the header of every datagram

constexpr uint8_t kFlagKeyframe = 0x01;

struct VideoPacket {
    uint32_t frameId = 0;
    uint16_t fragmentIndex = 0;
    uint16_t fragmentCount = 1;
    uint8_t flags = 0;
    uint8_t streamId = 0;
    uint64_t timestampUs = 0;
    std::vector<uint8_t> payload;

    std::vector<uint8_t> encode() const;
    static bool decode(const uint8_t* data, size_t size, VideoPacket& out);
};

// Splits one encoded frame into datagrams, each [token][24-byte header][payload]. Empty if the frame is too large.
std::vector<std::vector<uint8_t>> packetize(const uint8_t token[kTokenLen], uint32_t frameId, bool keyframe,
                                            uint64_t timestampUs, const std::vector<uint8_t>& frame);

}  // namespace display
