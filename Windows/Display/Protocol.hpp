#pragma once

#include <cstdint>
#include <string>
#include <vector>

namespace display {

constexpr uint16_t kPacketMagic = 0x4D56;
constexpr uint8_t kPacketVersion = 1;
constexpr size_t kPacketHeader = 24;
constexpr size_t kFragmentPayload = 1100;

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

}  // namespace display
