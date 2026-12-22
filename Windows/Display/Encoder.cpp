#include "Encoder.hpp"

#include <algorithm>
#include <cstring>

#ifdef _WIN32
#include <mfreadwrite.h>
#include <wmcodecdsp.h>
#include <oleauto.h>
#include <propvarutil.h>
#include <vector>

#pragma comment(lib, "mfplat.lib")
#pragma comment(lib, "mfuuid.lib")
#pragma comment(lib, "ole32.lib")

namespace display {

namespace {

uint32_t bitrateForQuality(uint32_t q) {
    switch (q) {
        case 0: return 4000;
        case 2: return 16000;
        default: return 8000;
    }
}

void appendU32BE(std::vector<uint8_t>& out, uint32_t v) {
    out.push_back((uint8_t)((v >> 24) & 0xFF));
    out.push_back((uint8_t)((v >> 16) & 0xFF));
    out.push_back((uint8_t)((v >> 8) & 0xFF));
    out.push_back((uint8_t)(v & 0xFF));
}

void appendStartCode(std::vector<uint8_t>& out) {
    out.push_back(0);
    out.push_back(0);
    out.push_back(0);
    out.push_back(1);
}

}  // namespace

Encoder::~Encoder() { shutdown(); }

bool Encoder::initialize(uint32_t width, uint32_t height, uint32_t fps, uint32_t quality, std::string& error) {
    shutdown();
    width_ = (width + 1u) & ~1u;
    height_ = (height + 1u) & ~1u;
    fps_ = fps ? fps : 60;
    bitrateKbps_ = bitrateForQuality(quality);
    frameIndex_ = 0;
    keyframeRequested_ = true;

    HRESULT hr = MFStartup(MF_VERSION, MFSTARTUP_NOSOCKET);
    if (FAILED(hr) && hr != MF_E_ALREADY_INITIALIZED) {
        error = "MFStartup failed";
        return false;
    }
    if (!createTransform(error)) {
        shutdown();
        return false;
    }
    transform_->QueryInterface(IID_PPV_ARGS(&events_));
    if (!configureTypes(error)) {
        shutdown();
        return false;
    }
    configureCodecApi();

    hr = transform_->GetInputStreamInfo(0, nullptr);
    hr = transform_->GetOutputStreamInfo(0, &outputInfo_);
    if (FAILED(hr)) {
        error = "GetOutputStreamInfo failed";
        shutdown();
        return false;
    }
    hr = transform_->ProcessMessage(MFT_MESSAGE_NOTIFY_BEGIN_STREAMING, 0);
    hr = transform_->ProcessMessage(MFT_MESSAGE_NOTIFY_START_OF_STREAM, 0);
    (void)hr;
    return true;
}

bool Encoder::createTransform(std::string& error) {
    auto tryEnum = [&](UINT32 flags) -> IMFTransform* {
        MFT_REGISTER_TYPE_INFO inType{};
        inType.guidMajorType = MFMediaType_Video;
        inType.guidSubtype = MFVideoFormat_NV12;
        MFT_REGISTER_TYPE_INFO outType{};
        outType.guidMajorType = MFMediaType_Video;
        outType.guidSubtype = MFVideoFormat_H264;
        IMFActivate** activates = nullptr;
        UINT32 count = 0;
        HRESULT hr = MFTEnumEx(MFT_CATEGORY_VIDEO_ENCODER, flags, &inType, &outType, &activates, &count);
        if (FAILED(hr) || count == 0) return nullptr;
        IMFTransform* t = nullptr;
        for (UINT32 i = 0; i < count && !t; ++i) {
            activates[i]->ActivateObject(IID_PPV_ARGS(&t));
            activates[i]->Release();
        }
        CoTaskMemFree(activates);
        return t;
    };

    transform_ = tryEnum(MFT_ENUM_FLAG_HARDWARE | MFT_ENUM_FLAG_SORTANDFILTER);
    if (!transform_) transform_ = tryEnum(MFT_ENUM_FLAG_SYNCMFT | MFT_ENUM_FLAG_SORTANDFILTER);
    if (!transform_) transform_ = tryEnum(MFT_ENUM_FLAG_ASYNCIFPOSSIBLE | MFT_ENUM_FLAG_SORTANDFILTER);
    if (!transform_) transform_ = tryEnum(MFT_ENUM_FLAG_SORTANDFILTER);
    if (!transform_) {
        error = "No H264 encoder MFT found";
        return false;
    }
    transform_->GetStreamIDs(1, &inputStreamId_, 1, &outputStreamId_);
    return true;
}

bool Encoder::configureTypes(std::string& error) {
    HRESULT hr = MFCreateMediaType(&outputType_);
    if (FAILED(hr)) { error = "MFCreateMediaType output failed"; return false; }
    outputType_->SetGUID(MF_MT_MAJOR_TYPE, MFMediaType_Video);
    outputType_->SetGUID(MF_MT_SUBTYPE, MFVideoFormat_H264);
    outputType_->SetUINT32(MF_MT_AVG_BITRATE, bitrateKbps_ * 1000);
    MFSetAttributeSize(outputType_, MF_MT_FRAME_SIZE, width_, height_);
    MFSetAttributeRatio(outputType_, MF_MT_FRAME_RATE, fps_, 1);
    MFSetAttributeRatio(outputType_, MF_MT_PIXEL_ASPECT_RATIO, 1, 1);
    outputType_->SetUINT32(MF_MT_INTERLACE_MODE, MFVideoInterlace_Progressive);
    outputType_->SetUINT32(MF_MT_MPEG2_PROFILE, eAVEncH264VProfile_Main);
    hr = transform_->SetOutputType(outputStreamId_, outputType_, 0);
    if (FAILED(hr)) {
        outputType_->SetUINT32(MF_MT_MPEG2_PROFILE, eAVEncH264VProfile_Base);
        hr = transform_->SetOutputType(outputStreamId_, outputType_, 0);
    }
    if (FAILED(hr)) { error = "SetOutputType failed"; return false; }

    hr = MFCreateMediaType(&inputType_);
    if (FAILED(hr)) { error = "MFCreateMediaType input failed"; return false; }
    inputType_->SetGUID(MF_MT_MAJOR_TYPE, MFMediaType_Video);
    inputType_->SetGUID(MF_MT_SUBTYPE, MFVideoFormat_NV12);
    MFSetAttributeSize(inputType_, MF_MT_FRAME_SIZE, width_, height_);
    MFSetAttributeRatio(inputType_, MF_MT_FRAME_RATE, fps_, 1);
    MFSetAttributeRatio(inputType_, MF_MT_PIXEL_ASPECT_RATIO, 1, 1);
    inputType_->SetUINT32(MF_MT_INTERLACE_MODE, MFVideoInterlace_Progressive);
    hr = transform_->SetInputType(inputStreamId_, inputType_, 0);
    if (FAILED(hr)) { error = "SetInputType failed"; return false; }
    return true;
}

bool Encoder::configureCodecApi() {
    if (FAILED(transform_->QueryInterface(IID_PPV_ARGS(&codecApi_))) || !codecApi_) return false;
    VARIANT v;
    VariantInit(&v);
    v.vt = VT_UI4;
    v.ulVal = eAVEncCommonRateControlMode_CBR;
    codecApi_->SetValue(&CODECAPI_AVEncCommonRateControlMode, &v);
    VariantInit(&v);
    v.vt = VT_UI4;
    v.ulVal = bitrateKbps_ * 1000;
    codecApi_->SetValue(&CODECAPI_AVEncCommonMeanBitRate, &v);
    VariantInit(&v);
    v.vt = VT_BOOL;
    v.boolVal = VARIANT_TRUE;
    codecApi_->SetValue(&CODECAPI_AVLowLatencyMode, &v);
    VariantClear(&v);
    return true;
}

void Encoder::requestKeyframe() { keyframeRequested_ = true; }

bool Encoder::processEvents(std::string& error) {
    if (!events_) return true;
    for (;;) {
        IMFMediaEvent* ev = nullptr;
        HRESULT hr = events_->GetEvent(0, &ev);
        if (hr == MF_E_NO_EVENTS_AVAILABLE) return true;
        if (FAILED(hr)) {
            error = "MFT event failed";
            return false;
        }
        MediaEventType type = MEUnknown;
        ev->GetType(&type);
        ev->Release();
        if (type == METransformHaveOutput || type == METransformNeedInput || type == METransformDrainComplete) {
            return true;
        }
    }
}

bool Encoder::encode(const uint8_t* nv12, size_t bytes, uint64_t timestamp100ns, bool forceKeyframe, EncodedFrame& out, std::string& error) {
    out = {};
    if (!transform_ || !nv12) { error = "encoder not initialized"; return false; }
    if (forceKeyframe || keyframeRequested_) {
        if (codecApi_) {
            VARIANT v{};
            v.vt = VT_UI4;
            v.ulVal = 1;
            codecApi_->SetValue(&CODECAPI_AVEncVideoForceKeyFrame, &v);
            VariantClear(&v);
        }
        keyframeRequested_ = false;
        forceKeyframe = true;
    }

    IMFMediaBuffer* buffer = nullptr;
    HRESULT hr = MFCreateMemoryBuffer(static_cast<DWORD>(bytes), &buffer);
    if (FAILED(hr)) { error = "MFCreateMemoryBuffer failed"; return false; }
    BYTE* dst = nullptr;
    DWORD maxLen = 0, curLen = 0;
    hr = buffer->Lock(&dst, &maxLen, &curLen);
    if (FAILED(hr)) { buffer->Release(); error = "buffer lock failed"; return false; }
    std::memcpy(dst, nv12, std::min<size_t>(bytes, maxLen));
    buffer->Unlock();
    buffer->SetCurrentLength(static_cast<DWORD>(std::min<size_t>(bytes, maxLen)));

    IMFSample* sample = nullptr;
    hr = MFCreateSample(&sample);
    if (FAILED(hr)) { buffer->Release(); error = "MFCreateSample failed"; return false; }
    sample->AddBuffer(buffer);
    buffer->Release();
    sample->SetSampleTime(static_cast<LONGLONG>(timestamp100ns));
    const UINT64 duration = fps_ ? (10000000ull / fps_) : 166667ull;
    sample->SetSampleDuration(static_cast<LONGLONG>(duration));

    hr = transform_->ProcessInput(inputStreamId_, sample, 0);
    sample->Release();
    if (FAILED(hr)) {
        if (hr == MF_E_NOTACCEPTING) {
            if (!processEvents(error) || !processOutput(out, error)) return false;
            return true;
        }
        error = "ProcessInput failed";
        return false;
    }
    frameIndex_++;
    if (!processEvents(error) || !processOutput(out, error)) return false;
    if (forceKeyframe && !out.annexB.empty()) out.keyframe = true;
    return true;
}

void Encoder::extractParameterSets(const uint8_t* data, size_t size) {
    size_t i = 0;
    auto pushNal = [&](const uint8_t* p, size_t n) {
        if (n == 0) return;
        uint8_t type = p[0] & 0x1F;
        std::vector<uint8_t> nal;
        appendStartCode(nal);
        nal.insert(nal.end(), p, p + n);
        if (type == 7) sps_ = nal;
        else if (type == 8) pps_ = nal;
    };
    while (i + 4 <= size) {
        uint32_t len = (uint32_t)data[i] << 24 | (uint32_t)data[i + 1] << 16 | (uint32_t)data[i + 2] << 8 | (uint32_t)data[i + 3];
        if (len > 0 && i + 4 + len <= size) {
            pushNal(data + i + 4, len);
            i += 4 + len;
            continue;
        }
        break;
    }
    if (i == 0) {
        for (size_t j = 0; j + 4 < size; ++j) {
            size_t start = 0;
            size_t sc = 0;
            if (data[j] == 0 && data[j + 1] == 0 && data[j + 2] == 1) { start = j + 3; sc = 3; }
            else if (j + 3 < size && data[j] == 0 && data[j + 1] == 0 && data[j + 2] == 0 && data[j + 3] == 1) { start = j + 4; sc = 4; }
            if (sc == 0) continue;
            size_t end = size;
            for (size_t k = start; k + 3 < size; ++k) {
                if ((data[k] == 0 && data[k + 1] == 0 && data[k + 2] == 1) ||
                    (k + 3 < size && data[k] == 0 && data[k + 1] == 0 && data[k + 2] == 0 && data[k + 3] == 1)) { end = k; break; }
            }
            if (end > start) pushNal(data + start, end - start);
            j = end > 0 ? end - 1 : j;
        }
    }
}

void Encoder::appendAnnexB(const uint8_t* data, size_t size, std::vector<uint8_t>& out, bool isKeyframe) {
    if (size == 0) return;
    extractParameterSets(data, size);

    auto appendNal = [&](const uint8_t* p, size_t n) {
        if (n == 0) return;
        uint8_t type = p[0] & 0x1F;
        if (type == 5) isKeyframe = true;
        if (type == 7 || type == 8) {
            std::vector<uint8_t> nal;
            appendStartCode(nal);
            nal.insert(nal.end(), p, p + n);
            if (type == 7) sps_ = nal; else pps_ = nal;
            return;
        }
        appendStartCode(out);
        out.insert(out.end(), p, p + n);
    };

    bool parsed = false;
    size_t i = 0;
    while (i + 4 <= size) {
        uint32_t len = (uint32_t)data[i] << 24 | (uint32_t)data[i + 1] << 16 | (uint32_t)data[i + 2] << 8 | (uint32_t)data[i + 3];
        if (len > 0 && i + 4 + len <= size) {
            uint8_t type = data[i + 4] & 0x1F;
            if (type == 5) isKeyframe = true;
            if (type == 7 || type == 8) {
                std::vector<uint8_t> nal;
                appendStartCode(nal);
                nal.insert(nal.end(), data + i + 4, data + i + 4 + len);
                if (type == 7) sps_ = nal; else pps_ = nal;
            } else {
                appendStartCode(out);
                out.insert(out.end(), data + i + 4, data + i + 4 + len);
            }
            i += 4 + len;
            parsed = true;
            continue;
        }
        break;
    }
    if (!parsed) {
        size_t start = SIZE_MAX;
        size_t j = 0;
        while (j + 3 < size) {
            size_t sc = 0;
            if (data[j] == 0 && data[j + 1] == 0 && data[j + 2] == 1) sc = 3;
            else if (j + 3 < size && data[j] == 0 && data[j + 1] == 0 && data[j + 2] == 0 && data[j + 3] == 1) sc = 4;
            if (sc) {
                if (start != SIZE_MAX) appendNal(data + start, j - start);
                start = j + sc;
                j += sc;
                parsed = true;
            } else {
                ++j;
            }
        }
        if (start != SIZE_MAX && start <= size) appendNal(data + start, size - start);
    }
    if (!parsed) {
        appendStartCode(out);
        out.insert(out.end(), data, data + size);
    }

    if (isKeyframe) {
        std::vector<uint8_t> withPs;
        if (!sps_.empty()) withPs.insert(withPs.end(), sps_.begin(), sps_.end());
        if (!pps_.empty()) withPs.insert(withPs.end(), pps_.begin(), pps_.end());
        withPs.insert(withPs.end(), out.begin(), out.end());
        out.swap(withPs);
    }
}

bool Encoder::processOutput(EncodedFrame& out, std::string& error) {
    for (;;) {
        MFT_OUTPUT_DATA_BUFFER odb{};
        odb.dwStreamID = outputStreamId_;
        IMFSample* sample = nullptr;
        IMFMediaBuffer* buffer = nullptr;
        if ((outputInfo_.dwFlags & MFT_OUTPUT_STREAM_PROVIDES_SAMPLES) == 0) {
            HRESULT hr = MFCreateSample(&sample);
            if (FAILED(hr)) { error = "MFCreateSample output failed"; return false; }
            hr = MFCreateMemoryBuffer(outputInfo_.cbSize ? outputInfo_.cbSize : (width_ * height_), &buffer);
            if (FAILED(hr)) { sample->Release(); error = "MFCreateMemoryBuffer output failed"; return false; }
            sample->AddBuffer(buffer);
            buffer->Release();
            odb.pSample = sample;
        }
        DWORD status = 0;
        HRESULT hr = transform_->ProcessOutput(0, 1, &odb, &status);
        if (hr == MF_E_TRANSFORM_NEED_MORE_INPUT) {
            if (odb.pSample) odb.pSample->Release();
            return true;
        }
        if (hr == MF_E_TRANSFORM_STREAM_CHANGE) {
            if (outputType_) { outputType_->Release(); outputType_ = nullptr; }
            MFCreateMediaType(&outputType_);
            transform_->GetOutputAvailableType(outputStreamId_, 0, &outputType_);
            transform_->SetOutputType(outputStreamId_, outputType_, 0);
            if (odb.pSample) odb.pSample->Release();
            continue;
        }
        if (FAILED(hr)) {
            if (odb.pSample) odb.pSample->Release();
            error = "ProcessOutput failed";
            return false;
        }
        IMFSample* outSample = odb.pSample;
        if (!outSample) return true;
        DWORD bufCount = 0;
        outSample->GetBufferCount(&bufCount);
        for (DWORD i = 0; i < bufCount; ++i) {
            IMFMediaBuffer* b = nullptr;
            if (FAILED(outSample->GetBufferByIndex(i, &b)) || !b) continue;
            BYTE* data = nullptr;
            DWORD maxLen = 0, curLen = 0;
            if (SUCCEEDED(b->Lock(&data, &maxLen, &curLen)) && data && curLen > 0) {
                const bool isKey = (MFGetAttributeUINT32(outSample, MFSampleExtension_CleanPoint, FALSE) == TRUE);
                appendAnnexB(data, curLen, out.annexB, isKey);
                if (isKey) out.keyframe = true;
                b->Unlock();
            }
            b->Release();
        }
        outSample->Release();
        return true;
    }
}

void Encoder::shutdown() {
    if (transform_) {
        transform_->ProcessMessage(MFT_MESSAGE_NOTIFY_END_OF_STREAM, 0);
        transform_->ProcessMessage(MFT_MESSAGE_COMMAND_FLUSH, 0);
    }
    if (codecApi_) { codecApi_->Release(); codecApi_ = nullptr; }
    if (events_) { events_->Release(); events_ = nullptr; }
    if (inputType_) { inputType_->Release(); inputType_ = nullptr; }
    if (outputType_) { outputType_->Release(); outputType_ = nullptr; }
    if (transform_) { transform_->Release(); transform_ = nullptr; }
    sps_.clear();
    pps_.clear();
    width_ = 0;
    height_ = 0;
    frameIndex_ = 0;
    keyframeRequested_ = false;
}

}  // namespace display
#else
namespace display {
Encoder::~Encoder() = default;
bool Encoder::initialize(uint32_t, uint32_t, uint32_t, uint32_t, std::string& error) { error = "Windows only"; return false; }
bool Encoder::encode(const uint8_t*, size_t, uint64_t, bool, EncodedFrame&, std::string& error) { error = "Windows only"; return false; }
void Encoder::requestKeyframe() {}
void Encoder::shutdown() {}
}  // namespace display
#endif
