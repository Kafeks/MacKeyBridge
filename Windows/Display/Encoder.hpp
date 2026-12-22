#pragma once

#include <cstdint>
#include <string>
#include <vector>

#ifdef _WIN32
#include <mfapi.h>
#include <mfidl.h>
#include <mftransform.h>
#include <mferror.h>
#include <codecapi.h>
#include <strmif.h>
#endif

namespace display {

struct EncodedFrame {
    std::vector<uint8_t> annexB;
    bool keyframe = false;
};

class Encoder {
public:
    Encoder() = default;
    ~Encoder();

    Encoder(const Encoder&) = delete;
    Encoder& operator=(const Encoder&) = delete;

    bool initialize(uint32_t width, uint32_t height, uint32_t fps, uint32_t quality, std::string& error);
    bool encode(const uint8_t* nv12, size_t bytes, uint64_t timestamp100ns, bool forceKeyframe, EncodedFrame& out, std::string& error);
    void requestKeyframe();
    void shutdown();
    uint32_t bitrateKbps() const { return bitrateKbps_; }

private:
#ifdef _WIN32
    bool createTransform(std::string& error);
    bool configureTypes(std::string& error);
    bool configureCodecApi();
    bool processEvents(std::string& error);
    bool processOutput(EncodedFrame& out, std::string& error);
    void appendAnnexB(const uint8_t* data, size_t size, std::vector<uint8_t>& out, bool isKeyframe);
    void extractParameterSets(const uint8_t* data, size_t size);
#endif

#ifdef _WIN32
    IMFTransform* transform_ = nullptr;
    IMFMediaType* inputType_ = nullptr;
    IMFMediaType* outputType_ = nullptr;
    ICodecAPI* codecApi_ = nullptr;
    IMFMediaEventGenerator* events_ = nullptr;
    DWORD inputStreamId_ = 0;
    DWORD outputStreamId_ = 0;
    bool needInput_ = true;
    MFT_OUTPUT_STREAM_INFO outputInfo_{};
    std::vector<uint8_t> sps_;
    std::vector<uint8_t> pps_;
#endif
    uint32_t width_ = 0;
    uint32_t height_ = 0;
    uint32_t fps_ = 60;
    uint32_t bitrateKbps_ = 8000;
    uint64_t frameIndex_ = 0;
    bool keyframeRequested_ = false;
};

}  // namespace display
