#include "H264.hpp"

#include <algorithm>

namespace display {

std::vector<std::pair<size_t, size_t>> AnnexBWriter::split(const uint8_t* data, size_t size) {
    std::vector<std::pair<size_t, size_t>> nals;
    size_t start = SIZE_MAX;
    auto finish = [&](size_t end) {
        if (start == SIZE_MAX) return;
        while (end > start && data[end - 1] == 0) --end;  // first zero of a 4-byte start code, or padding
        if (end > start) nals.emplace_back(start, end - start);
    };
    size_t i = 0;
    while (i + 3 <= size) {
        if (data[i] == 0 && data[i + 1] == 0 && data[i + 2] == 1) {
            finish(i);
            start = i + 3;
            i += 3;
        } else {
            ++i;
        }
    }
    finish(size);
    return nals;
}

void AnnexBWriter::setParameterSets(const uint8_t* data, size_t size) {
    for (const auto& [off, len] : split(data, size)) {
        const uint8_t type = data[off] & 0x1F;
        if (type == 7) sps_.assign(data + off, data + off + len);
        if (type == 8) pps_.assign(data + off, data + off + len);
    }
}

bool AnnexBWriter::append(const uint8_t* data, size_t size, std::vector<uint8_t>& out) {
    auto put = [&](const uint8_t* p, size_t n) {
        static const uint8_t code[4] = {0, 0, 0, 1};
        out.insert(out.end(), code, code + 4);
        out.insert(out.end(), p, p + n);
    };
    const auto nals = split(data, size);
    setParameterSets(data, size);
    const bool key = std::any_of(nals.begin(), nals.end(), [&](const auto& n) { return (data[n.first] & 0x1F) == 5; });
    if (key) {
        if (!sps_.empty()) put(sps_.data(), sps_.size());
        if (!pps_.empty()) put(pps_.data(), pps_.size());
    }
    for (const auto& [off, len] : nals) {
        const uint8_t type = data[off] & 0x1F;
        if (type == 7 || type == 8 || type == 9) continue;  // already written above; the delimiter is not needed
        put(data + off, len);
    }
    return key;
}

void bgraToNv12(const uint8_t* bgra, size_t stride, uint32_t width, uint32_t height, std::vector<uint8_t>& nv12) {
    if (width == 0 || height == 0) return;
    const uint32_t w = evenSize(width), h = evenSize(height);
    nv12.resize((size_t)w * h * 3 / 2);
    for (uint32_t y = 0; y < h; ++y) {
        const uint8_t* src = bgra + std::min(y, height - 1) * stride;
        uint8_t* dst = nv12.data() + (size_t)y * w;
        for (uint32_t x = 0; x < width; ++x) {
            const uint8_t* p = src + (size_t)x * 4;
            dst[x] = (uint8_t)(16 + ((47 * p[2] + 157 * p[1] + 16 * p[0] + 128) >> 8));
        }
        if (w != width) dst[width] = dst[width - 1];
    }
    uint8_t* uv = nv12.data() + (size_t)w * h;
    for (uint32_t y = 0; y < h; y += 2) {
        const uint8_t* a = bgra + std::min(y, height - 1) * stride;
        const uint8_t* b = bgra + std::min(y + 1, height - 1) * stride;
        uint8_t* dst = uv + (size_t)(y / 2) * w;
        for (uint32_t x = 0; x < w; x += 2) {
            const size_t l = (size_t)x * 4, r = (size_t)std::min(x + 1, width - 1) * 4;
            const int bl = a[l] + a[r] + b[l] + b[r];
            const int gr = a[l + 1] + a[r + 1] + b[l + 1] + b[r + 1];
            const int rd = a[l + 2] + a[r + 2] + b[l + 2] + b[r + 2];
            dst[x] = (uint8_t)(128 + ((-26 * rd - 86 * gr + 112 * bl + 512) >> 10));
            dst[x + 1] = (uint8_t)(128 + ((112 * rd - 102 * gr - 10 * bl + 512) >> 10));
        }
    }
}

}  // namespace display
