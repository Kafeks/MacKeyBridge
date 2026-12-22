#pragma once

#include <cstddef>
#include <cstdint>
#include <utility>
#include <vector>

namespace display {

// Rewrites encoder output (Annex B, 3- or 4-byte start codes) into uniform access units: 4-byte start codes, and
// SPS + PPS in front of every keyframe, so the Mac can start decoding at any keyframe. No platform dependencies.
class AnnexBWriter {
public:
    // Appends one access unit to `out`; returns true if it is a keyframe (contains an IDR slice).
    bool append(const uint8_t* data, size_t size, std::vector<uint8_t>& out);
    // Remembers SPS / PPS found in `data` (encoders that publish them outside the stream).
    void setParameterSets(const uint8_t* data, size_t size);
    bool hasParameterSets() const { return !sps_.empty() && !pps_.empty(); }
    void reset() { sps_.clear(); pps_.clear(); }

private:
    static std::vector<std::pair<size_t, size_t>> split(const uint8_t* data, size_t size);  // (offset, length)
    std::vector<uint8_t> sps_, pps_;
};

// 32-bit BGRA (top-down) -> NV12, BT.709 limited range. Odd sizes are rounded up by repeating the last pixel.
void bgraToNv12(const uint8_t* bgra, size_t stride, uint32_t width, uint32_t height, std::vector<uint8_t>& nv12);

inline uint32_t evenSize(uint32_t v) { return (v + 1u) & ~1u; }

}  // namespace display
