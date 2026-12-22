#include "Capture.hpp"

#include <algorithm>
#include <cstring>

#ifdef _WIN32
namespace display {

namespace {

struct MonitorMatch {
    std::wstring target;
    RECT rect{};
    bool found = false;
};

BOOL CALLBACK MatchMonitor(HMONITOR monitor, HDC, LPRECT, LPARAM data) {
    auto* m = reinterpret_cast<MonitorMatch*>(data);
    MONITORINFOEXW info{};
    info.cbSize = sizeof(info);
    if (!GetMonitorInfoW(monitor, &info)) return TRUE;
    if (m->target == info.szDevice) {
        m->rect = info.rcMonitor;
        m->found = true;
        return FALSE;
    }
    return TRUE;
}

uint32_t alignEven(uint32_t v) { return (v + 1u) & ~1u; }

}  // namespace

Capture::~Capture() { shutdown(); }

bool Capture::initialize(const std::wstring& deviceName, std::string& error) {
    shutdown();
    deviceName_ = deviceName;
    srcDc_ = CreateDCW(L"DISPLAY", deviceName_.c_str(), nullptr, nullptr);
    if (!srcDc_) {
        error = "CreateDCW failed";
        return false;
    }
    const int capsW = GetDeviceCaps(srcDc_, HORZRES);
    const int capsH = GetDeviceCaps(srcDc_, VERTRES);
    if (capsW <= 0 || capsH <= 0) {
        error = "GetDeviceCaps failed";
        shutdown();
        return false;
    }
    MonitorMatch match{};
    match.target = deviceName_;
    EnumDisplayMonitors(nullptr, nullptr, MatchMonitor, reinterpret_cast<LPARAM>(&match));
    if (!match.found) {
        error = "target monitor not found";
        shutdown();
        return false;
    }
    left_ = match.rect.left;
    top_ = match.rect.top;
    const uint32_t w = static_cast<uint32_t>(match.rect.right - match.rect.left);
    const uint32_t h = static_cast<uint32_t>(match.rect.bottom - match.rect.top);
    if (w == 0 || h == 0) {
        error = "invalid monitor bounds";
        shutdown();
        return false;
    }
    if (!ensureBuffers(w, h, error)) {
        shutdown();
        return false;
    }
    return true;
}

bool Capture::ensureBuffers(uint32_t width, uint32_t height, std::string& error) {
    if (width_ == width && height_ == height && memDc_ && dib_ && bits_) return true;
    releaseBuffers();
    memDc_ = CreateCompatibleDC(srcDc_);
    if (!memDc_) {
        error = "CreateCompatibleDC failed";
        return false;
    }
    BITMAPINFO bmi{};
    bmi.bmiHeader.biSize = sizeof(BITMAPINFOHEADER);
    bmi.bmiHeader.biWidth = static_cast<LONG>(width);
    bmi.bmiHeader.biHeight = -static_cast<LONG>(height);
    bmi.bmiHeader.biPlanes = 1;
    bmi.bmiHeader.biBitCount = 32;
    bmi.bmiHeader.biCompression = BI_RGB;
    dib_ = CreateDIBSection(srcDc_, &bmi, DIB_RGB_COLORS, &bits_, nullptr, 0);
    if (!dib_ || !bits_) {
        error = "CreateDIBSection failed";
        releaseBuffers();
        return false;
    }
    SelectObject(memDc_, dib_);
    width_ = width;
    height_ = height;
    bgra_.assign(static_cast<size_t>(width_) * static_cast<size_t>(height_) * 4u, 0);
    return true;
}

void Capture::releaseBuffers() {
    if (dib_) {
        DeleteObject(dib_);
        dib_ = nullptr;
    }
    if (memDc_) {
        DeleteDC(memDc_);
        memDc_ = nullptr;
    }
    bits_ = nullptr;
    bgra_.clear();
}

bool Capture::capture(Frame& frame, std::string& error) {
    if (!srcDc_) {
        error = "capture not initialized";
        return false;
    }
    MonitorMatch match{};
    match.target = deviceName_;
    EnumDisplayMonitors(nullptr, nullptr, MatchMonitor, reinterpret_cast<LPARAM>(&match));
    if (!match.found) {
        error = "target monitor not found";
        return false;
    }
    left_ = match.rect.left;
    top_ = match.rect.top;
    const uint32_t w = static_cast<uint32_t>(match.rect.right - match.rect.left);
    const uint32_t h = static_cast<uint32_t>(match.rect.bottom - match.rect.top);
    if (!ensureBuffers(w, h, error)) return false;
    if (!BitBlt(memDc_, 0, 0, static_cast<int>(width_), static_cast<int>(height_), srcDc_, left_, top_, SRCCOPY | CAPTUREBLT)) {
        error = "BitBlt failed";
        return false;
    }
    const size_t bytes = static_cast<size_t>(width_) * static_cast<size_t>(height_) * 4u;
    std::memcpy(bgra_.data(), bits_, bytes);

    const uint32_t outW = alignEven(width_);
    const uint32_t outH = alignEven(height_);
    frame.width = outW;
    frame.height = outH;
    frame.stride = outW;
    frame.nv12.assign(static_cast<size_t>(outW) * static_cast<size_t>(outH) * 3u / 2u, 0);
    uint8_t* yPlane = frame.nv12.data();
    uint8_t* uvPlane = frame.nv12.data() + static_cast<size_t>(outW) * static_cast<size_t>(outH);
    for (uint32_t y = 0; y < outH; ++y) {
        const uint32_t sy = std::min(y, height_ - 1);
        for (uint32_t x = 0; x < outW; ++x) {
            const uint32_t sx = std::min(x, width_ - 1);
            const uint8_t* p = bgra_.data() + (static_cast<size_t>(sy) * width_ + sx) * 4u;
            const int b = p[0];
            const int g = p[1];
            const int r = p[2];
            int yy = ((66 * r + 129 * g + 25 * b + 128) >> 8) + 16;
            yPlane[static_cast<size_t>(y) * outW + x] = static_cast<uint8_t>(std::clamp(yy, 0, 255));
        }
    }
    for (uint32_t y = 0; y < outH; y += 2) {
        const uint32_t sy = std::min(y, height_ - 1);
        const uint32_t sy1 = std::min(y + 1, height_ - 1);
        for (uint32_t x = 0; x < outW; x += 2) {
            const uint32_t sx = std::min(x, width_ - 1);
            const uint32_t sx1 = std::min(x + 1, width_ - 1);
            const uint8_t* p00 = bgra_.data() + (static_cast<size_t>(sy) * width_ + sx) * 4u;
            const uint8_t* p01 = bgra_.data() + (static_cast<size_t>(sy) * width_ + sx1) * 4u;
            const uint8_t* p10 = bgra_.data() + (static_cast<size_t>(sy1) * width_ + sx) * 4u;
            const uint8_t* p11 = bgra_.data() + (static_cast<size_t>(sy1) * width_ + sx1) * 4u;
            const int r = (p00[2] + p01[2] + p10[2] + p11[2]) / 4;
            const int g = (p00[1] + p01[1] + p10[1] + p11[1]) / 4;
            const int b = (p00[0] + p01[0] + p10[0] + p11[0]) / 4;
            int uu = ((-38 * r - 74 * g + 112 * b + 128) >> 8) + 128;
            int vv = ((112 * r - 94 * g - 18 * b + 128) >> 8) + 128;
            const size_t uvIndex = static_cast<size_t>(y / 2) * outW + x;
            uvPlane[uvIndex] = static_cast<uint8_t>(std::clamp(uu, 0, 255));
            uvPlane[uvIndex + 1] = static_cast<uint8_t>(std::clamp(vv, 0, 255));
        }
    }
    return true;
}

void Capture::shutdown() {
    releaseBuffers();
    if (srcDc_) {
        DeleteDC(srcDc_);
        srcDc_ = nullptr;
    }
    width_ = 0;
    height_ = 0;
    left_ = 0;
    top_ = 0;
    deviceName_.clear();
}

}  // namespace display
#else
namespace display {
Capture::~Capture() = default;
bool Capture::initialize(const std::wstring&, std::string& error) { error = "Windows only"; return false; }
bool Capture::capture(Frame&, std::string& error) { error = "Windows only"; return false; }
void Capture::shutdown() {}
}  // namespace display
#endif
