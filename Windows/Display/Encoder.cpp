#include "Encoder.hpp"

#include "H264.hpp"

#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>
#include <mfapi.h>
#include <mfidl.h>
#include <mftransform.h>
#include <mferror.h>
#include <strmif.h>
#include <codecapi.h>
#include <wrl/client.h>

#include <algorithm>
#include <cstdio>
#include <cstring>

#ifdef _MSC_VER
#pragma comment(lib, "mfplat.lib")
#pragma comment(lib, "mfuuid.lib")
#pragma comment(lib, "ole32.lib")
#endif

using Microsoft::WRL::ComPtr;

namespace display {

namespace {

uint32_t bitrateForQuality(uint32_t q) {  // bit/s; keep in step with DisplayQuality in DisplayProtocol.swift
    switch (q) {
        case 0: return 4'000'000;
        case 2: return 16'000'000;
        default: return 8'000'000;
    }
}

std::string failed(const char* what, HRESULT hr) {
    char b[96];
    snprintf(b, sizeof b, "%s failed (0x%08lX)", what, (unsigned long)hr);
    return b;
}

}  // namespace

class Encoder::Impl {
public:
    ~Impl() { shutdown(); }

    bool initialize(uint32_t width, uint32_t height, uint32_t fps, uint32_t quality, bool allowHardware, std::string& error) {
        shutdown();
        width_ = width;
        height_ = height;
        fps_ = fps ? fps : 60;
        bitrate_ = bitrateForQuality(quality);
        HRESULT hr = MFStartup(MF_VERSION, MFSTARTUP_LITE);
        if (FAILED(hr)) {
            error = failed("MFStartup", hr);
            return false;
        }
        started_ = true;
        error = "No H.264 encoder found";
        if (allowHardware && tryEncoders(MFT_ENUM_FLAG_HARDWARE | MFT_ENUM_FLAG_SORTANDFILTER, error)) {
            hardware_ = true;
            return true;
        }
        if (tryEncoders(MFT_ENUM_FLAG_SYNCMFT | MFT_ENUM_FLAG_SORTANDFILTER, error)) return true;
        shutdown();
        return false;
    }

    bool encode(const std::vector<uint8_t>& nv12, uint64_t timestamp, std::vector<EncodedFrame>& out, std::string& error) {
        if (!transform_) {
            error = "encoder not initialized";
            return false;
        }
        if (events_ && !waitForInputSlot(out, error)) return error.empty();  // busy: skip this picture

        ComPtr<IMFSample> sample;
        if (!makeSample(nv12, timestamp, sample, error)) return false;
        if (keyframeWanted_ && codec_) setUInt(CODECAPI_AVEncVideoForceKeyFrame, 1);

        HRESULT hr = transform_->ProcessInput(inputId_, sample.Get(), 0);
        if (hr == MF_E_NOTACCEPTING && !events_) {
            if (!drain(out, error)) return false;
            hr = transform_->ProcessInput(inputId_, sample.Get(), 0);
        }
        if (FAILED(hr)) {
            error = failed("ProcessInput", hr);
            return false;
        }
        keyframeWanted_ = false;
        if (!events_) return drain(out, error);

        --inputSlots_;
        const size_t before = out.size();
        const ULONGLONG deadline = GetTickCount64() + 12;  // a frame that takes longer is picked up by the next call
        while (true) {
            if (!pumpEvents(out, error)) return false;
            if (out.size() > before || GetTickCount64() >= deadline) return true;
            Sleep(1);
        }
    }

    void requestKeyframe() { keyframeWanted_ = true; }
    bool hardware() const { return hardware_; }

    void shutdown() {
        release();
        if (started_) MFShutdown();
        started_ = false;
    }

private:
    void release() {
        if (transform_) {
            transform_->ProcessMessage(MFT_MESSAGE_COMMAND_FLUSH, 0);
            transform_->ProcessMessage(MFT_MESSAGE_NOTIFY_END_STREAMING, 0);
        }
        codec_.Reset();
        events_.Reset();
        transform_.Reset();
        if (activate_) activate_->ShutdownObject();
        activate_.Reset();
        writer_.reset();
        inputSlots_ = 0;
        stalled_ = 0;
        hardware_ = false;
        keyframeWanted_ = true;
    }

    bool tryEncoders(UINT32 flags, std::string& error) {
        MFT_REGISTER_TYPE_INFO in{MFMediaType_Video, MFVideoFormat_NV12};
        MFT_REGISTER_TYPE_INFO outType{MFMediaType_Video, MFVideoFormat_H264};
        IMFActivate** list = nullptr;
        UINT32 count = 0;
        if (FAILED(MFTEnumEx(MFT_CATEGORY_VIDEO_ENCODER, flags, &in, &outType, &list, &count)) || !list) return false;
        bool ok = false;
        for (UINT32 i = 0; i < count; ++i) {
            if (!ok) {
                activate_ = list[i];
                ok = setUp(error);
                if (!ok) release();
            }
            list[i]->Release();
        }
        CoTaskMemFree(list);
        return ok;
    }

    bool setUp(std::string& error) {
        HRESULT hr = activate_->ActivateObject(IID_PPV_ARGS(transform_.ReleaseAndGetAddressOf()));
        if (FAILED(hr)) {
            error = failed("Starting the encoder", hr);
            return false;
        }
        ComPtr<IMFAttributes> attrs;
        if (SUCCEEDED(transform_->GetAttributes(&attrs)) && attrs) {
            // Hardware encoders are asynchronous: they refuse to work until unlocked, and are driven by events.
            if (MFGetAttributeUINT32(attrs.Get(), MF_TRANSFORM_ASYNC, FALSE)) {
                attrs->SetUINT32(MF_TRANSFORM_ASYNC_UNLOCK, TRUE);
                hr = transform_.As(&events_);
                if (FAILED(hr)) {
                    error = failed("Encoder events", hr);
                    return false;
                }
            }
        }
        inputId_ = outputId_ = 0;
        if (FAILED(transform_->GetStreamIDs(1, &inputId_, 1, &outputId_))) inputId_ = outputId_ = 0;  // E_NOTIMPL = 0, 0

        if (SUCCEEDED(transform_.As(&codec_)) && codec_) {  // all best effort: not every encoder knows every setting
            setUInt(CODECAPI_AVEncCommonRateControlMode, eAVEncCommonRateControlMode_CBR);
            setUInt(CODECAPI_AVEncCommonMeanBitRate, bitrate_);
            setUInt(CODECAPI_AVEncMPVGOPSize, fps_ * 5);  // the Mac asks for a keyframe when it needs one earlier
            setUInt(CODECAPI_AVEncMPVDefaultBPictureCount, 0);
            VARIANT v;
            VariantInit(&v);
            v.vt = VT_BOOL;
            v.boolVal = VARIANT_TRUE;
            codec_->SetValue(&CODECAPI_AVLowLatencyMode, &v);
        }

        ComPtr<IMFMediaType> out, in;
        if (!makeType(MFVideoFormat_H264, out, error) || !makeType(MFVideoFormat_NV12, in, error)) return false;
        out->SetUINT32(MF_MT_AVG_BITRATE, bitrate_);
        out->SetUINT32(MF_MT_MPEG2_PROFILE, eAVEncH264VProfile_Main);
        hr = transform_->SetOutputType(outputId_, out.Get(), 0);
        if (FAILED(hr)) {
            out->SetUINT32(MF_MT_MPEG2_PROFILE, eAVEncH264VProfile_Base);
            hr = transform_->SetOutputType(outputId_, out.Get(), 0);
        }
        if (FAILED(hr)) {
            error = failed("The encoder does not accept this resolution: SetOutputType", hr);
            return false;
        }
        hr = transform_->SetInputType(inputId_, in.Get(), 0);
        if (FAILED(hr)) {
            error = failed("SetInputType", hr);
            return false;
        }
        hr = transform_->GetOutputStreamInfo(outputId_, &outputInfo_);
        if (FAILED(hr)) {
            error = failed("GetOutputStreamInfo", hr);
            return false;
        }
        transform_->ProcessMessage(MFT_MESSAGE_NOTIFY_BEGIN_STREAMING, 0);
        hr = transform_->ProcessMessage(MFT_MESSAGE_NOTIFY_START_OF_STREAM, 0);
        if (FAILED(hr)) {
            error = failed("Starting the stream", hr);
            return false;
        }
        return true;
    }

    bool makeType(const GUID& format, ComPtr<IMFMediaType>& type, std::string& error) {
        HRESULT hr = MFCreateMediaType(&type);
        if (FAILED(hr)) {
            error = failed("MFCreateMediaType", hr);
            return false;
        }
        type->SetGUID(MF_MT_MAJOR_TYPE, MFMediaType_Video);
        type->SetGUID(MF_MT_SUBTYPE, format);
        MFSetAttributeSize(type.Get(), MF_MT_FRAME_SIZE, width_, height_);
        MFSetAttributeRatio(type.Get(), MF_MT_FRAME_RATE, fps_, 1);
        MFSetAttributeRatio(type.Get(), MF_MT_PIXEL_ASPECT_RATIO, 1, 1);
        type->SetUINT32(MF_MT_INTERLACE_MODE, MFVideoInterlace_Progressive);
        // Must match bgraToNv12().
        type->SetUINT32(MF_MT_YUV_MATRIX, MFVideoTransferMatrix_BT709);
        type->SetUINT32(MF_MT_VIDEO_PRIMARIES, MFVideoPrimaries_BT709);
        type->SetUINT32(MF_MT_TRANSFER_FUNCTION, MFVideoTransFunc_709);
        type->SetUINT32(MF_MT_VIDEO_NOMINAL_RANGE, MFNominalRange_16_235);
        return true;
    }

    void setUInt(const GUID& key, ULONG value) {
        VARIANT v;
        VariantInit(&v);
        v.vt = VT_UI4;
        v.ulVal = value;
        codec_->SetValue(&key, &v);
    }

    bool makeSample(const std::vector<uint8_t>& nv12, uint64_t timestamp, ComPtr<IMFSample>& sample, std::string& error) {
        ComPtr<IMFMediaBuffer> buffer;
        BYTE* dst = nullptr;
        HRESULT hr = MFCreateMemoryBuffer((DWORD)nv12.size(), &buffer);
        if (SUCCEEDED(hr)) hr = buffer->Lock(&dst, nullptr, nullptr);
        if (SUCCEEDED(hr)) {
            std::memcpy(dst, nv12.data(), nv12.size());
            buffer->Unlock();
            hr = buffer->SetCurrentLength((DWORD)nv12.size());
        }
        if (SUCCEEDED(hr)) hr = MFCreateSample(&sample);
        if (SUCCEEDED(hr)) hr = sample->AddBuffer(buffer.Get());
        if (FAILED(hr)) {
            error = failed("Preparing the picture", hr);
            return false;
        }
        sample->SetSampleTime((LONGLONG)timestamp);
        sample->SetSampleDuration(10'000'000LL / fps_);
        return true;
    }

    // Asynchronous encoders. false with an empty error = still busy with earlier pictures.
    bool waitForInputSlot(std::vector<EncodedFrame>& out, std::string& error) {
        error.clear();
        const ULONGLONG deadline = GetTickCount64() + 100;
        while (true) {
            if (!pumpEvents(out, error)) return false;
            if (inputSlots_ > 0) {
                stalled_ = 0;
                return true;
            }
            if (GetTickCount64() >= deadline) break;
            Sleep(1);
        }
        if (++stalled_ >= 20) error = "The hardware encoder stopped responding";
        return false;
    }

    bool pumpEvents(std::vector<EncodedFrame>& out, std::string& error) {
        while (true) {
            ComPtr<IMFMediaEvent> ev;
            HRESULT hr = events_->GetEvent(MF_EVENT_FLAG_NO_WAIT, &ev);
            if (hr == MF_E_NO_EVENTS_AVAILABLE) return true;
            if (FAILED(hr)) {
                error = failed("Encoder events", hr);
                return false;
            }
            MediaEventType type = MEUnknown;
            ev->GetType(&type);
            if (type == METransformNeedInput) {
                ++inputSlots_;
            } else if (type == METransformHaveOutput) {
                bool again = false;  // one output per event
                if (!pullOutput(out, again, error)) return false;
            } else if (type == MEError) {
                error = "The hardware encoder reported an error";
                return false;
            }
        }
    }

    // Synchronous encoders: take everything that is ready.
    bool drain(std::vector<EncodedFrame>& out, std::string& error) {
        bool again = true;
        while (again)
            if (!pullOutput(out, again, error)) return false;
        return true;
    }

    bool pullOutput(std::vector<EncodedFrame>& out, bool& again, std::string& error) {
        again = false;
        MFT_OUTPUT_DATA_BUFFER data{};
        data.dwStreamID = outputId_;
        ComPtr<IMFSample> sample;
        if (!(outputInfo_.dwFlags & (MFT_OUTPUT_STREAM_PROVIDES_SAMPLES | MFT_OUTPUT_STREAM_CAN_PROVIDE_SAMPLES))) {
            ComPtr<IMFMediaBuffer> buffer;
            HRESULT hr = MFCreateMemoryBuffer(std::max<DWORD>(outputInfo_.cbSize, width_ * height_), &buffer);
            if (SUCCEEDED(hr)) hr = MFCreateSample(&sample);
            if (SUCCEEDED(hr)) hr = sample->AddBuffer(buffer.Get());
            if (FAILED(hr)) {
                error = failed("Allocating the encoder output", hr);
                return false;
            }
            data.pSample = sample.Get();
        }
        DWORD status = 0;
        HRESULT hr = transform_->ProcessOutput(0, 1, &data, &status);
        if (data.pEvents) data.pEvents->Release();
        if (data.pSample && data.pSample != sample.Get()) sample.Attach(data.pSample);  // the encoder's own sample
        if (hr == MF_E_TRANSFORM_NEED_MORE_INPUT) return true;
        if (hr == MF_E_TRANSFORM_STREAM_CHANGE) {
            ComPtr<IMFMediaType> type;
            hr = transform_->GetOutputAvailableType(outputId_, 0, &type);
            if (SUCCEEDED(hr)) hr = transform_->SetOutputType(outputId_, type.Get(), 0);
            if (SUCCEEDED(hr)) hr = transform_->GetOutputStreamInfo(outputId_, &outputInfo_);
            if (FAILED(hr)) error = failed("Changing the encoder output", hr);
            again = true;
            return SUCCEEDED(hr);
        }
        if (FAILED(hr)) {
            error = failed("ProcessOutput", hr);
            return false;
        }
        again = true;
        if (!sample) return true;

        ComPtr<IMFMediaBuffer> buffer;
        BYTE* bytes = nullptr;
        DWORD length = 0;
        hr = sample->ConvertToContiguousBuffer(&buffer);
        if (SUCCEEDED(hr)) hr = buffer->Lock(&bytes, nullptr, &length);
        if (FAILED(hr)) {
            error = failed("Reading the encoder output", hr);
            return false;
        }
        if (!writer_.hasParameterSets()) loadSequenceHeader();
        EncodedFrame frame;
        frame.keyframe = writer_.append(bytes, length, frame.annexB);
        buffer->Unlock();
        if (!frame.annexB.empty()) out.push_back(std::move(frame));
        return true;
    }

    // Some encoders publish SPS / PPS only in the media type.
    void loadSequenceHeader() {
        ComPtr<IMFMediaType> type;
        UINT8* blob = nullptr;
        UINT32 size = 0;
        if (FAILED(transform_->GetOutputCurrentType(outputId_, &type)) || !type) return;
        if (FAILED(type->GetAllocatedBlob(MF_MT_MPEG_SEQUENCE_HEADER, &blob, &size)) || !blob) return;
        writer_.setParameterSets(blob, size);
        CoTaskMemFree(blob);
    }

    ComPtr<IMFActivate> activate_;
    ComPtr<IMFTransform> transform_;
    ComPtr<IMFMediaEventGenerator> events_;  // set = asynchronous encoder
    ComPtr<ICodecAPI> codec_;
    MFT_OUTPUT_STREAM_INFO outputInfo_{};
    AnnexBWriter writer_;
    DWORD inputId_ = 0, outputId_ = 0;
    uint32_t width_ = 0, height_ = 0, fps_ = 60, bitrate_ = 0;
    int inputSlots_ = 0;
    int stalled_ = 0;
    bool keyframeWanted_ = true;
    bool hardware_ = false;
    bool started_ = false;
};

Encoder::Encoder() : impl_(std::make_unique<Impl>()) {}
Encoder::~Encoder() = default;
bool Encoder::initialize(uint32_t width, uint32_t height, uint32_t fps, uint32_t quality, bool allowHardware, std::string& error) {
    return impl_->initialize(width, height, fps, quality, allowHardware, error);
}
bool Encoder::encode(const std::vector<uint8_t>& nv12, uint64_t timestamp100ns, std::vector<EncodedFrame>& out, std::string& error) {
    return impl_->encode(nv12, timestamp100ns, out, error);
}
void Encoder::requestKeyframe() { impl_->requestKeyframe(); }
void Encoder::shutdown() { impl_->shutdown(); }
bool Encoder::hardware() const { return impl_->hardware(); }

}  // namespace display
