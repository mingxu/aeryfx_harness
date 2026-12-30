#import "OfflineRender.h"
#if HARNESS_VST3
#import "VST3Host.h"
#endif

#import <AVFoundation/AVFoundation.h>

#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstring>
#include <limits>
#include <vector>

namespace
{
class AudioFile
{
public:
  ~AudioFile() { Close(); }

  OSStatus Close()
  {
    const auto file = ref;
    ref = nullptr;
    return file ? ExtAudioFileDispose(file) : noErr;
  }

  ExtAudioFileRef ref = nullptr;
};

struct InitializedUnit
{
  AudioUnit unit;
  ~InitializedUnit() { if (unit) AudioUnitUninitialize(unit); }
};

#if HARNESS_VST3
void OnMainThread(dispatch_block_t block)
{
  if (NSThread.isMainThread)
    block();
  else
    dispatch_sync(dispatch_get_main_queue(), block);
}

struct InitializedVST3
{
  VST3Host* host = nullptr;
  ~InitializedVST3()
  {
    if (auto* effect = host)
      OnMainThread(^{ effect->endRender(); });
  }
};
#endif

NSURL* Fail(NSError** error, NSString* operation, OSStatus status = noErr)
{
  if (error)
  {
    NSString* message = status ? [NSString stringWithFormat:@"%@ (Core Audio error %d).", operation, status]
                                : operation;
    *error = [NSError errorWithDomain:@"AudioUnitHarness" code:status
                           userInfo:@{NSLocalizedDescriptionKey: message}];
  }
  return nil;
}

struct Input
{
  ExtAudioFileRef file;
  AudioBufferList* buffers;
  SInt64 length;
  UInt32 capacity;
  SInt64 startTime;
  SInt64 position = 0;
  double sourceFramesPerOutputFrame = 1;
  UInt64 framesRead = 0;

  static OSStatus Pull(void* context, AudioUnitRenderActionFlags*, const AudioTimeStamp* time,
                       UInt32, UInt32 frames, AudioBufferList* destination)
  {
    auto& input = *static_cast<Input*>(context);
    if (!destination || destination->mNumberBuffers != input.buffers->mNumberBuffers ||
        frames > input.capacity || !(time->mFlags & kAudioTimeStampSampleTimeValid) ||
        !std::isfinite(time->mSampleTime) || time->mSampleTime < input.startTime ||
        time->mSampleTime >= static_cast<double>(std::numeric_limits<SInt64>::max()))
      return kAudioUnitErr_InvalidOfflineRender;

    const auto start = static_cast<SInt64>(time->mSampleTime) - input.startTime;
    const UInt32 bytes = frames * sizeof(float);
    for (UInt32 i = 0; i < input.buffers->mNumberBuffers; ++i)
      input.buffers->mBuffers[i].mDataByteSize = bytes;

    UInt32 read = static_cast<UInt32>(std::min<SInt64>(frames, std::max<SInt64>(0, input.length - start)));
    if (read)
    {
      if (start != input.position)
        if (const auto status = ExtAudioFileSeek(input.file, std::llround(start * input.sourceFramesPerOutputFrame)))
          return status;
      if (const auto status = ExtAudioFileRead(input.file, &read, input.buffers))
        return status;
      input.position = start + read;
      input.framesRead += read;
    }

    for (UInt32 i = 0; i < destination->mNumberBuffers; ++i)
    {
      auto& buffer = destination->mBuffers[i];
      auto* samples = static_cast<float*>(input.buffers->mBuffers[i].mData);
      std::fill(samples + read, samples + frames, 0.0f);
      if (buffer.mData && buffer.mData != samples)
      {
        if (buffer.mDataByteSize < bytes)
          return kAudioUnitErr_InvalidOfflineRender;
        std::memcpy(buffer.mData, samples, bytes);
      }
      else
        buffer.mData = samples;
      buffer.mNumberChannels = 1;
      buffer.mDataByteSize = bytes;
    }
    return noErr;
  }
};

struct InputCallback
{
  AudioUnit unit;
  UInt32 bus = 0;
  ~InputCallback()
  {
    if (!unit)
      return;
    AURenderCallbackStruct empty{};
    AudioUnitSetProperty(unit, kAudioUnitProperty_SetRenderCallback,
                         kAudioUnitScope_Input, bus, &empty, sizeof(empty));
  }
};

NSURL* Publish(NSURL* scratch, NSURL* directory, NSString* stem, NSError** error)
{
  NSFileManager* files = [NSFileManager defaultManager];
  for (NSUInteger index = 1; ; ++index)
  {
    NSString* name = index == 1 ? stem : [NSString stringWithFormat:@"%@ (%lu)", stem, (unsigned long)index];
    NSURL* destination = [directory URLByAppendingPathComponent:[name stringByAppendingPathExtension:@"wav"]];
    NSError* moveError = nil;
    if ([files moveItemAtURL:scratch toURL:destination error:&moveError])
      return destination;
    if (![files fileExistsAtPath:destination.path])
    {
      if (error)
        *error = moveError;
      return nil;
    }
  }
}

struct ScratchFile
{
  NSURL* url;
  ~ScratchFile() { [[NSFileManager defaultManager] removeItemAtURL:url error:nil]; }
};
}

NSURL* RenderWave(AudioUnit unit, SInt64& nextSampleTime, NSURL* inputURL,
                  NSString* effectName, NSError** error,
                  UInt32 requestedBlockFrames, OfflineRenderStats* stats,
                  std::optional<double> tailSeconds, NSURL* outputDirectory,
                  NSURL* keyURL, std::vector<OfflineEvent> events, VST3Host* vst3)
{
  if (vst3 && !events.empty())
    return Fail(error, @"VST3 rendering currently supports fixed parameter settings.");
  AudioFile inputFile;
  if (const auto status = ExtAudioFileOpenURL((__bridge CFURLRef)inputURL, &inputFile.ref))
    return Fail(error, @"Could not open the input WAV", status);

  AudioFileID audioFile = nullptr;
  UInt32 size = sizeof(audioFile);
  AudioFileTypeID type = 0;
  UInt32 typeSize = sizeof(type);
  if (ExtAudioFileGetProperty(inputFile.ref, kExtAudioFileProperty_AudioFile, &size, &audioFile) ||
      AudioFileGetProperty(audioFile, kAudioFilePropertyFileFormat, &typeSize, &type) ||
      (type != kAudioFileWAVEType && type != kAudioFileRF64Type && type != kAudioFileBW64Type))
    return Fail(error, @"Choose a mono or stereo WAV file.");

  AudioStreamBasicDescription inputFormat{};
  size = sizeof(inputFormat);
  if (const auto status = ExtAudioFileGetProperty(inputFile.ref, kExtAudioFileProperty_FileDataFormat,
                                                  &size, &inputFormat))
    return Fail(error, @"Could not read the WAV format", status);
  if (inputFormat.mChannelsPerFrame < 1 || inputFormat.mChannelsPerFrame > 2 ||
      !std::isfinite(inputFormat.mSampleRate) || inputFormat.mSampleRate <= 0)
    return Fail(error, @"Choose a mono or stereo WAV file with a valid sample rate.");

  SInt64 inputFrames = 0;
  size = sizeof(inputFrames);
  if (const auto status = ExtAudioFileGetProperty(inputFile.ref, kExtAudioFileProperty_FileLengthFrames,
                                                  &size, &inputFrames))
    return Fail(error, @"Could not read the WAV length", status);
  if (inputFrames <= 0)
    return Fail(error, @"Choose a WAV file that contains audio.");

  __attribute__((objc_precise_lifetime)) AVAudioFormat* format =
    [[AVAudioFormat alloc] initStandardFormatWithSampleRate:inputFormat.mSampleRate
                                                                         channels:inputFormat.mChannelsPerFrame];
  if (!format)
    return Fail(error, @"The WAV sample rate or channel layout is unsupported.");
  const auto* stream = format.streamDescription;
  if (const auto status = ExtAudioFileSetProperty(inputFile.ref, kExtAudioFileProperty_ClientDataFormat,
                                                  sizeof(*stream), stream))
    return Fail(error, @"Could not decode this WAV as floating-point audio", status);

  UInt32 maxFrames = 4096;
  if (unit)
  {
    if (const auto status = AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat,
                                                 kAudioUnitScope_Input, 0, stream, sizeof(*stream)))
      return Fail(error, @"The effect rejected the WAV input format", status);
    if (const auto status = AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat,
                                                 kAudioUnitScope_Output, 0, stream, sizeof(*stream)))
      return Fail(error, @"The effect cannot produce output at the WAV’s sample rate and channel count", status);

    size = sizeof(maxFrames);
    if (AudioUnitGetProperty(unit, kAudioUnitProperty_MaximumFramesPerSlice,
                             kAudioUnitScope_Global, 0, &maxFrames, &size) || maxFrames == 0)
      maxFrames = 512;
  }
  maxFrames = std::min<UInt32>(maxFrames, 4096);
  if (requestedBlockFrames > maxFrames)
    return Fail(error, [NSString stringWithFormat:@"The requested block size exceeds the effect’s limit of %u frames.",
                                                  maxFrames]);
  if (requestedBlockFrames)
    maxFrames = requestedBlockFrames;
  else if (vst3)
    maxFrames = 512;
  __attribute__((objc_precise_lifetime)) AVAudioPCMBuffer* inputBuffer =
    [[AVAudioPCMBuffer alloc] initWithPCMFormat:format frameCapacity:maxFrames];
  AVAudioPCMBuffer* outputBuffer = [[AVAudioPCMBuffer alloc] initWithPCMFormat:format frameCapacity:maxFrames];
  if (!inputBuffer || !outputBuffer)
    return Fail(error, @"Could not allocate the render buffers.");
  inputBuffer.frameLength = maxFrames;

  Input input{inputFile.ref, inputBuffer.mutableAudioBufferList, inputFrames, maxFrames, nextSampleTime};
  InputCallback inputConnection{nullptr};
  if (unit)
  {
    AURenderCallbackStruct callback{Input::Pull, &input};
    if (const auto status = AudioUnitSetProperty(unit, kAudioUnitProperty_SetRenderCallback,
                                                 kAudioUnitScope_Input, 0, &callback, sizeof(callback)))
      return Fail(error, @"Could not connect the WAV to the effect", status);
    inputConnection.unit = unit;
  }

  AudioFile keyFile;
  __attribute__((objc_precise_lifetime)) AVAudioPCMBuffer* keyBuffer = nil;
  Input key{};
  InputCallback keyConnection{nullptr, 1};
  if (keyURL)
  {
    if (const auto status = ExtAudioFileOpenURL((__bridge CFURLRef)keyURL, &keyFile.ref))
      return Fail(error, @"Could not open the key audio", status);
    AudioStreamBasicDescription keySource{};
    UInt32 keySize = sizeof(keySource);
    if (const auto status = ExtAudioFileGetProperty(keyFile.ref, kExtAudioFileProperty_FileDataFormat,
                                                    &keySize, &keySource))
      return Fail(error, @"Could not read the key format", status);
    if (keySource.mChannelsPerFrame < 1 || keySource.mChannelsPerFrame > 2 ||
        !std::isfinite(keySource.mSampleRate) || keySource.mSampleRate <= 0)
      return Fail(error, @"Choose mono or stereo key audio with a valid sample rate.");
    SInt64 keyFrames = 0;
    keySize = sizeof(keyFrames);
    if (const auto status = ExtAudioFileGetProperty(keyFile.ref, kExtAudioFileProperty_FileLengthFrames,
                                                    &keySize, &keyFrames))
      return Fail(error, @"Could not read the key length", status);
    const double ratio = keySource.mSampleRate / stream->mSampleRate;
    const double convertedFrames = std::ceil(static_cast<double>(keyFrames) / ratio);
    if (!(convertedFrames >= 1) || convertedFrames >= static_cast<double>(std::numeric_limits<SInt64>::max()))
      return Fail(error, @"The key audio length is unsupported.");
    AVAudioFormat* keyFormat = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:stream->mSampleRate
                                                                             channels:keySource.mChannelsPerFrame];
    keyBuffer = [[AVAudioPCMBuffer alloc] initWithPCMFormat:keyFormat frameCapacity:maxFrames];
    if (!keyBuffer)
      return Fail(error, @"Could not allocate the key buffers.");
    keyBuffer.frameLength = maxFrames;
    const auto* keyStream = keyFormat.streamDescription;
    if (const auto status = ExtAudioFileSetProperty(keyFile.ref, kExtAudioFileProperty_ClientDataFormat,
                                                    sizeof(*keyStream), keyStream))
      return Fail(error, @"Could not decode the key audio", status);
    key = {keyFile.ref, keyBuffer.mutableAudioBufferList, static_cast<SInt64>(convertedFrames),
           maxFrames, nextSampleTime, 0, ratio};
    if (unit)
    {
      if (const auto status = AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat,
                                                   kAudioUnitScope_Input, 1, keyStream, sizeof(*keyStream)))
        return Fail(error, @"The effect rejected the sidechain format", status);
      AURenderCallbackStruct keyCallback{Input::Pull, &key};
      if (const auto status = AudioUnitSetProperty(unit, kAudioUnitProperty_SetRenderCallback,
                                                   kAudioUnitScope_Input, 1, &keyCallback, sizeof(keyCallback)))
        return Fail(error, @"Could not connect the key audio to input bus 1", status);
      keyConnection.unit = unit;
    }
  }

  InitializedUnit initialized{nullptr};
  __block Float64 tail = tailSeconds.value_or(0);
  if (unit)
  {
    UInt32 offline = 1;
    AudioUnitSetProperty(unit, kAudioUnitProperty_OfflineRender, kAudioUnitScope_Global, 0,
                         &offline, sizeof(offline));
    if (const auto status = AudioUnitInitialize(unit))
      return Fail(error, @"Could not initialize the effect for offline rendering", status);
    initialized.unit = unit;
    if (const auto status = AudioUnitReset(unit, kAudioUnitScope_Global, 0))
      return Fail(error, @"Could not reset the effect before rendering", status);
    if (!tailSeconds)
    {
      size = sizeof(tail);
      if (AudioUnitGetProperty(unit, kAudioUnitProperty_TailTime, kAudioUnitScope_Global, 0, &tail, &size))
        tail = 0;
    }
  }
#if HARNESS_VST3
  InitializedVST3 initializedVST3;
  if (vst3)
  {
    __block bool ready = false;
    const auto sampleRate = stream->mSampleRate;
    const auto channels = stream->mChannelsPerFrame;
    OnMainThread(^{
      ready = vst3->beginRender(sampleRate, channels, maxFrames, keyBuffer ? keyBuffer.format.channelCount : 0);
      if (ready && !tailSeconds)
        tail = vst3->tailSeconds(sampleRate);
    });
    if (!ready)
      return Fail(error, keyBuffer ? @"The VST3 effect rejected the auxiliary input or offline setup." :
                                     @"The VST3 effect rejected the WAV format or offline setup.");
    initializedVST3.host = vst3;
  }
#endif
  const double tailFrames = std::ceil(std::max(0.0, tail) * stream->mSampleRate);
  if (!std::isfinite(tail) ||
      tailFrames >= static_cast<double>(std::numeric_limits<SInt64>::max() - nextSampleTime - inputFrames))
    return Fail(error, @"The effect reported an invalid tail length.");
  const auto totalFrames = inputFrames + static_cast<SInt64>(tailFrames);

  NSURL* directory = outputDirectory ?: [NSURL fileURLWithPath:
    [NSHomeDirectory() stringByAppendingPathComponent:@"sounds"] isDirectory:YES];
  if (![[NSFileManager defaultManager] createDirectoryAtURL:directory withIntermediateDirectories:YES
                                                 attributes:nil error:error])
    return nil;
  NSString* temporaryName = [NSString stringWithFormat:@".au-render-%@.wav", NSUUID.UUID.UUIDString];
  ScratchFile scratch{[directory URLByAppendingPathComponent:temporaryName]};
  AudioFile outputFile;
  AVAudioFormat* waveFormat = [[AVAudioFormat alloc] initWithCommonFormat:AVAudioPCMFormatFloat32
                                                              sampleRate:stream->mSampleRate
                                                                channels:stream->mChannelsPerFrame interleaved:YES];
  if (const auto status = ExtAudioFileCreateWithURL((__bridge CFURLRef)scratch.url, kAudioFileWAVEType,
                                                    waveFormat.streamDescription, nullptr, 0, &outputFile.ref))
    return Fail(error, @"Could not create the output WAV", status);
  if (const auto status = ExtAudioFileSetProperty(outputFile.ref, kExtAudioFileProperty_ClientDataFormat,
                                                  sizeof(*stream), stream))
    return Fail(error, @"Could not configure the output WAV", status);

  using Clock = std::chrono::steady_clock;
  std::vector<double> blockTimes;
  double renderMicroseconds = 0;
  double peak = 0;
  double sumSquares = 0;
  UInt64 nonfiniteSamples = 0;
  UInt64 measuredBlocks = 0;
  UInt64 deadlineMisses = 0;
  std::stable_sort(events.begin(), events.end(), [](const auto& a, const auto& b) { return a.frame < b.frame; });
  for (const auto& event : events)
    if (event.frame < 0 || event.frame >= totalFrames)
      return Fail(error, @"A scheduled event is outside the render duration.");
  std::size_t nextEvent = 0;
  for (SInt64 position = 0; position < totalFrames;)
  {
    UInt32 frames = static_cast<UInt32>(std::min<SInt64>(maxFrames, totalFrames - position));
    // Split at parameter writes so AUs that apply immediate events to a whole block stay sample accurate.
    for (auto i = nextEvent; i < events.size() && events[i].frame < position + frames; ++i)
      if (events[i].kind == OfflineEvent::Kind::Parameter && events[i].frame > position)
        frames = static_cast<UInt32>(events[i].frame - position);
    while (nextEvent < events.size() && events[nextEvent].frame < position + frames)
    {
      const auto& event = events[nextEvent++];
      const auto status = event.kind == OfflineEvent::Kind::Parameter ?
        AudioUnitSetParameter(unit, event.id, kAudioUnitScope_Global, 0, event.value, 0) :
        MusicDeviceMIDIEvent(unit, event.id, event.data1, event.data2, static_cast<UInt32>(event.frame - position));
      if (status != noErr)
        return Fail(error, @"The Audio Unit rejected a scheduled event", status);
    }
    outputBuffer.frameLength = frames;
    AudioTimeStamp time{};
    time.mSampleTime = static_cast<Float64>(nextSampleTime);
    time.mFlags = kAudioTimeStampSampleTimeValid;
    // Keep timestamps moving across renders, including when the previous file fit in one block.
    nextSampleTime += frames;
    AudioUnitRenderActionFlags flags = 0;
    auto* outputBuffers = outputBuffer.mutableAudioBufferList;
#if HARNESS_VST3
    float* keyChannels[2]{};
    if (vst3)
    {
      if (const auto status = Input::Pull(&input, nullptr, &time, 0, frames, input.buffers))
        return Fail(error, @"Could not read the input WAV", status);
      if (keyBuffer)
      {
        if (const auto status = Input::Pull(&key, nullptr, &time, 1, frames, key.buffers))
          return Fail(error, @"Could not read the VST3 key WAV", status);
        keyChannels[0] = keyBuffer.floatChannelData[0];
        keyChannels[1] = keyBuffer.floatChannelData[keyBuffer.format.channelCount - 1];
      }
    }
#endif
    const auto start = stats ? Clock::now() : Clock::time_point{};
    if (unit)
    {
      if (const auto status = AudioUnitRender(unit, &flags, &time, 0, frames, outputBuffers))
        return Fail(error, @"The Audio Unit failed while rendering", status);
    }
#if HARNESS_VST3
    else if (!vst3->process(inputBuffer.floatChannelData, outputBuffer.floatChannelData, frames, position, keyBuffer ? keyChannels : nullptr))
      return Fail(error, @"The VST3 effect failed while rendering.");
#endif
    if (stats)
    {
      const double microseconds = std::chrono::duration<double, std::micro>(Clock::now() - start).count();
      // The final short block contributes to the total but not to the full-block percentiles.
      if (frames == maxFrames)
        blockTimes.push_back(microseconds);
      renderMicroseconds += microseconds;
      ++measuredBlocks;
      if (microseconds > frames * 1e6 / stream->mSampleRate)
        ++deadlineMisses;
      for (UInt32 channel = 0; channel < stream->mChannelsPerFrame; ++channel)
      {
        const auto* samples = static_cast<const float*>(outputBuffers->mBuffers[channel].mData);
        for (UInt32 frame = 0; frame < frames; ++frame)
        {
          const double sample = samples[frame];
          if (!std::isfinite(sample))
          {
            ++nonfiniteSamples;
            continue;
          }
          peak = std::max(peak, std::abs(sample));
          sumSquares += sample * sample;
        }
      }
    }
    if (const auto status = ExtAudioFileWrite(outputFile.ref, frames, outputBuffer.audioBufferList))
      return Fail(error, @"Could not write the rendered WAV", status);
    position += frames;
  }
  if (const auto status = outputFile.Close())
    return Fail(error, @"Could not finish the rendered WAV", status);
  if (stats)
  {
    std::sort(blockTimes.begin(), blockTimes.end());
    const auto count = blockTimes.size();
    const double finiteSamples = static_cast<double>(totalFrames) * stream->mChannelsPerFrame - nonfiniteSamples;
    *stats = {stream->mSampleRate, stream->mChannelsPerFrame, maxFrames, inputFrames,
              static_cast<SInt64>(tailFrames), count, renderMicroseconds / 1000.0,
              count ? (blockTimes[(count - 1) / 2] + blockTimes[count / 2]) / 2 : 0,
              count ? blockTimes[count - count / 100 - 1] : 0,
              count ? blockTimes.back() : 0, peak,
              finiteSamples > 0 ? std::sqrt(sumSquares / finiteSamples) : 0, nonfiniteSamples,
              measuredBlocks, deadlineMisses, key.framesRead};
  }

  effectName = [[effectName componentsSeparatedByCharactersInSet:
    [NSCharacterSet characterSetWithCharactersInString:@"/:"]] componentsJoinedByString:@"-"];
  NSString* stem = [NSString stringWithFormat:@"%@ - %@", inputURL.lastPathComponent.stringByDeletingPathExtension, effectName];
  return Publish(scratch.url, directory, stem, error);
}
