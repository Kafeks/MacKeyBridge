#include "Capture.hpp"

#include "H264.hpp"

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
    if (!GetMonitorInfoW(monitor, reinterpret_cast<LPMONITORINFO>(&info))) return TRUE;
    if (m->target != info.szDevice) return TRUE;
    m->rect = info.rcMonitor;
    m->found = true;
    return FALSE;
}

}  // namespace

void Capture::initialize(const std::wstring& deviceName) {
    shutdown();
    deviceName_ = deviceName;
}

bool Capture::ensureBuffers(int width, int height, std::string& error) {
    if (width_ == width && height_ == height && bits_) return true;
    releaseBuffers();
    memDc_ = CreateCompatibleDC(nullptr);
    if (!memDc_) {
        error = "CreateCompatibleDC failed";
        return false;
    }
    BITMAPINFO bmi{};
    bmi.bmiHeader.biSize = sizeof(BITMAPINFOHEADER);
    bmi.bmiHeader.biWidth = width;
    bmi.bmiHeader.biHeight = -height;  // top-down
    bmi.bmiHeader.biPlanes = 1;
    bmi.bmiHeader.biBitCount = 32;
    bmi.bmiHeader.biCompression = BI_RGB;
    dib_ = CreateDIBSection(memDc_, &bmi, DIB_RGB_COLORS, &bits_, nullptr, 0);
    if (!dib_ || !bits_) {
        error = "CreateDIBSection failed";
        releaseBuffers();
        return false;
    }
    oldBitmap_ = SelectObject(memDc_, dib_);
    width_ = width;
    height_ = height;
    return true;
}

void Capture::releaseBuffers() {
    if (memDc_ && oldBitmap_) SelectObject(memDc_, oldBitmap_);
    if (dib_) DeleteObject(dib_);
    if (memDc_) DeleteDC(memDc_);
    oldBitmap_ = nullptr;
    dib_ = nullptr;
    memDc_ = nullptr;
    bits_ = nullptr;
    width_ = height_ = 0;
}

// BitBlt never contains the mouse pointer.
void Capture::drawCursor(const RECT& monitor) {
    CURSORINFO ci{};
    ci.cbSize = sizeof(ci);
    if (!GetCursorInfo(&ci) || !(ci.flags & CURSOR_SHOWING) || !ci.hCursor) return;
    ICONINFO ii{};
    if (!GetIconInfo(ci.hCursor, &ii)) return;
    DrawIconEx(memDc_, ci.ptScreenPos.x - monitor.left - (int)ii.xHotspot,
               ci.ptScreenPos.y - monitor.top - (int)ii.yHotspot, ci.hCursor, 0, 0, 0, nullptr, DI_NORMAL);
    if (ii.hbmMask) DeleteObject(ii.hbmMask);
    if (ii.hbmColor) DeleteObject(ii.hbmColor);
}

bool Capture::capture(Frame& frame, std::string& error) {
    MonitorMatch match{};
    match.target = deviceName_;
    EnumDisplayMonitors(nullptr, nullptr, MatchMonitor, reinterpret_cast<LPARAM>(&match));
    const int w = match.rect.right - match.rect.left;
    const int h = match.rect.bottom - match.rect.top;
    if (!match.found || w <= 0 || h <= 0) {
        error = "The virtual monitor is gone";
        return false;
    }
    if (!ensureBuffers(w, h, error)) return false;

    HDC screen = GetDC(nullptr);  // covers all monitors, in the same coordinates as rcMonitor
    if (!screen) {
        error = "GetDC failed";
        return false;
    }
    const BOOL ok = BitBlt(memDc_, 0, 0, w, h, screen, match.rect.left, match.rect.top, SRCCOPY | CAPTUREBLT);
    ReleaseDC(nullptr, screen);
    if (!ok) {
        error = "Windows does not allow capturing the screen right now";
        return false;
    }
    drawCursor(match.rect);
    GdiFlush();

    frame.width = evenSize((uint32_t)w);
    frame.height = evenSize((uint32_t)h);
    bgraToNv12(static_cast<const uint8_t*>(bits_), (size_t)w * 4, (uint32_t)w, (uint32_t)h, frame.nv12);
    return true;
}

void Capture::shutdown() {
    releaseBuffers();
    deviceName_.clear();
}

}  // namespace display
