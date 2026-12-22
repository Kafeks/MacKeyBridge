#pragma once

#include <cstdint>
#include <string>
#include <vector>

#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>

namespace display {

struct Frame {
    uint32_t width = 0;   // always even
    uint32_t height = 0;  // always even
    std::vector<uint8_t> nv12;
};

// Copies one monitor, including the mouse pointer, with GDI. Call from one thread only.
class Capture {
public:
    Capture() = default;
    ~Capture() { shutdown(); }

    Capture(const Capture&) = delete;
    Capture& operator=(const Capture&) = delete;

    void initialize(const std::wstring& deviceName);
    // false = no picture right now (mode change, lock screen, UAC prompt, monitor gone); trying again later is fine.
    bool capture(Frame& frame, std::string& error);
    void shutdown();

private:
    bool ensureBuffers(int width, int height, std::string& error);
    void releaseBuffers();
    void drawCursor(const RECT& monitor);

    HDC memDc_ = nullptr;
    HBITMAP dib_ = nullptr;
    HGDIOBJ oldBitmap_ = nullptr;
    void* bits_ = nullptr;
    std::wstring deviceName_;
    int width_ = 0;
    int height_ = 0;
};

}  // namespace display
