// Mic Enhancer HAL plug-in.
//
// Publishes two devices that share one LoopbackRing:
//  - "Mic Enhancer Sink"   (dev.micenhancer.sink): hidden, output only; the app plays
//                          processed audio into it.
//  - "Enhanced Microphone" (dev.micenhancer.mic):  visible, input only; returns
//                          whatever was played into the sink.

#include "LoopbackRing.hpp"

#include <aspl/Driver.hpp>

#include <CoreAudio/AudioServerPlugIn.h>

#include <cmath>

namespace {

constexpr UInt32 kSampleRate = 48000;
constexpr UInt32 kChannelCount = LoopbackRing::kChannels;
constexpr UInt32 kClockDomain = 0x4D454E48; // 'MENH': both devices share the host clock
constexpr const char* kManufacturer = "Mic Enhancer";

AudioStreamBasicDescription StreamFormat()
{
    AudioStreamBasicDescription f = {};
    f.mSampleRate = kSampleRate;
    f.mFormatID = kAudioFormatLinearPCM;
    f.mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagsNativeEndian |
                     kAudioFormatFlagIsPacked;
    f.mBitsPerChannel = 32;
    f.mChannelsPerFrame = kChannelCount;
    f.mBytesPerFrame = kChannelCount * sizeof(Float32);
    f.mFramesPerPacket = 1;
    f.mBytesPerPacket = f.mBytesPerFrame;
    return f;
}

aspl::DeviceParameters BaseParams()
{
    aspl::DeviceParameters p;
    p.Manufacturer = kManufacturer;
    p.SampleRate = kSampleRate;
    p.ChannelCount = kChannelCount;
    p.ClockDomain = kClockDomain;
    p.CanBeDefaultForSystemSounds = false;
    return p;
}

// Sink IO: store the mixed output of all sink clients into the ring.
class SinkHandler : public aspl::IORequestHandler
{
public:
    explicit SinkHandler(std::shared_ptr<LoopbackRing> ring)
        : ring_(std::move(ring))
    {
    }

    void OnWriteMixedOutput(const std::shared_ptr<aspl::Stream>&,
        Float64,
        Float64,
        const void* bytes,
        UInt32 bytesCount) override
    {
        ring_->Write(static_cast<const float*>(bytes),
            bytesCount / (kChannelCount * sizeof(Float32)));
    }

private:
    std::shared_ptr<LoopbackRing> ring_;
};

// Mic control + IO: read from the ring at the device input sample time.
class MicHandler : public aspl::ControlRequestHandler, public aspl::IORequestHandler
{
public:
    explicit MicHandler(std::shared_ptr<LoopbackRing> ring)
        : ring_(std::move(ring))
    {
    }

    OSStatus OnStartIO() override
    {
        ring_->ResetReader();
        return kAudioHardwareNoError;
    }

    void OnReadClientInput(const std::shared_ptr<aspl::Client>&,
        const std::shared_ptr<aspl::Stream>&,
        Float64,
        Float64 timestamp,
        void* bytes,
        UInt32 bytesCount) override
    {
        ring_->Read(std::llround(timestamp),
            static_cast<float*>(bytes),
            bytesCount / (kChannelCount * sizeof(Float32)));
    }

private:
    std::shared_ptr<LoopbackRing> ring_;
};

std::shared_ptr<aspl::Driver> CreateDriver()
{
#ifdef MICENHANCER_TRACE
    auto tracer = std::make_shared<aspl::Tracer>(aspl::Tracer::Mode::Syslog);
#else
    auto tracer = std::make_shared<aspl::Tracer>(aspl::Tracer::Mode::Noop);
#endif
    auto context = std::make_shared<aspl::Context>(tracer);
    auto ring = std::make_shared<LoopbackRing>();

    aspl::StreamParameters outStream;
    outStream.Direction = aspl::Direction::Output;
    outStream.Format = StreamFormat();

    aspl::StreamParameters inStream;
    inStream.Direction = aspl::Direction::Input;
    inStream.Format = StreamFormat();

    // Hidden sink.
    auto sinkParams = BaseParams();
    sinkParams.Name = "Mic Enhancer Sink";
    sinkParams.DeviceUID = "dev.micenhancer.sink";
    sinkParams.ModelUID = "dev.micenhancer.sink.model";
    sinkParams.CanBeDefault = false;
    sinkParams.EnableMixing = true;

    auto sink = std::make_shared<aspl::Device>(context, sinkParams);
    sink->SetIsHidden(true);
    sink->AddStreamAsync(outStream);
    sink->SetIOHandler(std::make_shared<SinkHandler>(ring));

    // Visible microphone.
    auto micParams = BaseParams();
    micParams.Name = "Enhanced Microphone";
    micParams.DeviceUID = "dev.micenhancer.mic";
    micParams.ModelUID = "dev.micenhancer.mic.model";
    micParams.CanBeDefault = true;

    auto mic = std::make_shared<aspl::Device>(context, micParams);
    mic->AddStreamAsync(inStream);
    auto micHandler = std::make_shared<MicHandler>(ring);
    mic->SetControlHandler(micHandler);
    mic->SetIOHandler(micHandler);

    aspl::PluginParameters pluginParams;
    pluginParams.Manufacturer = kManufacturer;
    auto plugin = std::make_shared<aspl::Plugin>(context, pluginParams);
    plugin->AddDevice(mic);
    plugin->AddDevice(sink);

    return std::make_shared<aspl::Driver>(context, plugin);
}

} // namespace

extern "C" void* MicEnhancerEntryPoint(CFAllocatorRef, CFUUIDRef typeUUID)
{
    if (!CFEqual(typeUUID, kAudioServerPlugInTypeUUID)) {
        return nullptr;
    }

    static std::shared_ptr<aspl::Driver> driver = CreateDriver();
    return driver->GetReference();
}
