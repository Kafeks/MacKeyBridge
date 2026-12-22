#pragma once

#include <cstdint>
#include <string>
#include <vector>

#ifdef _WIN32
#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>
#endif

namespace display {

struct Frame {
    uint32_t width = 0;
    uint32_t height = 0;
    uint32_t stride = 0;
    std::vector<uint8_t> nv12;
};

class Capture {
public:
    Capture() = default;
    ~Capture();

    Capture(const Capture&) = delete;
    Capture& operator=(const Capture&) = delete;

    bool initialize(const std::wstring& deviceName, std::string& error);
    bool capture(Frame& frame, std::string& error);
    void shutdown();

    uint32_t width() const { return width_; }
    uint32_t height() const { return height_; }

private:
    bool ensureBuffers(uint32_t width, uint32_t height, std::string& error);
    void releaseBuffers();

#ifdef _WIN32
    HDC srcDc_ = nullptr;
    HDC memDc_ = nullptr;
    HBITMAP dib_ = nullptr;
    void* bits_ = nullptr;
#endif
    std::wstring deviceName_;
    uint32_t width_ = 0;
    uint32_t height_ = 0;
    int32_t left_ = 0;
    int32_t top_ = 0;
    std::vector<uint8_t> bgra_;
};

}  // namespace display
