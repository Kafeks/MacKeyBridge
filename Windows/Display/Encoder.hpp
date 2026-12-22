#pragma once

#include <cstdint>
#include <memory>
#include <string>
#include <vector>

namespace display {

struct EncodedFrame {
    std::vector<uint8_t> annexB;
    bool keyframe = false;
};

// H.264 encoder on top of Media Foundation: a hardware encoder if one works, otherwise Microsoft's software one.
// Use from one thread that has initialized COM (multithreaded apartment).
class Encoder {
public:
    Encoder();
    ~Encoder();

    Encoder(const Encoder&) = delete;
    Encoder& operator=(const Encoder&) = delete;

    // width and height must be even.
    bool initialize(uint32_t width, uint32_t height, uint32_t fps, uint32_t quality, bool allowHardware, std::string& error);
    // Encodes one NV12 picture. Appends every frame that is ready to `out`: usually one, sometimes none.
    bool encode(const std::vector<uint8_t>& nv12, uint64_t timestamp100ns, std::vector<EncodedFrame>& out, std::string& error);
    void requestKeyframe();
    void shutdown();
    bool hardware() const;

private:
    class Impl;
    std::unique_ptr<Impl> impl_;
};

}  // namespace display
