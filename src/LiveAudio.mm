#import "LiveAudio.h"

#include <algorithm>
#include <atomic>
#include <chrono>
#include <cmath>
#include <limits>

namespace
{
struct RenderMonitor
{
  using Clock = std::chrono::steady_clock;
  // Timing and cursor state are only accessed by the render thread once installed.
  Clock::time_point started;
  double sampleRate = 0;
  double expectedSampleTime = 0;
  bool hasTimestamp = false;
  bool hasStart = false;
  std::atomic<bool> enabled{false};
  std::atomic<UInt64> blocks{0}, frames{0}, timedBlocks{0}, deadlineMisses{0};
  std::atomic<UInt64> failedBlocks{0}, failedFrames{0}, gapFrames{0};

  void Reset(double rate)
  {
    sampleRate = rate;
    hasTimestamp = hasStart = false;
    blocks = frames = timedBlocks = deadlineMisses = 0;
    failedBlocks = failedFrames = gapFrames = 0;
  }

  static OSStatus Notify(void* context, AudioUnitRenderActionFlags* flags, const AudioTimeStamp* time,
                         UInt32 bus, UInt32 frameCount, AudioBufferList*)
  {
    auto& monitor = *static_cast<RenderMonitor*>(context);
    if (bus != 0 || !monitor.enabled.load(std::memory_order_acquire))
      return noErr;
    if (*flags & kAudioUnitRenderAction_PreRender)
    {
      monitor.started = Clock::now();
      monitor.hasStart = true;
    }
    if (*flags & kAudioUnitRenderAction_PostRender)
    {
      if (monitor.hasStart)
      {
        const auto elapsed = std::chrono::duration<double>(Clock::now() - monitor.started).count();
        if (elapsed > frameCount / monitor.sampleRate)
          monitor.deadlineMisses.fetch_add(1, std::memory_order_relaxed);
        monitor.timedBlocks.fetch_add(1, std::memory_order_relaxed);
        monitor.hasStart = false;
      }
      if (*flags & kAudioUnitRenderAction_PostRenderError)
      {
        monitor.failedBlocks.fetch_add(1, std::memory_order_relaxed);
        monitor.failedFrames.fetch_add(frameCount, std::memory_order_relaxed);
      }
      if (time && (time->mFlags & kAudioTimeStampSampleTimeValid) && std::isfinite(time->mSampleTime))
      {
        const double gap = time->mSampleTime - monitor.expectedSampleTime;
        if (monitor.hasTimestamp && gap >= 1 && gap < std::numeric_limits<SInt64>::max())
          monitor.gapFrames.fetch_add(static_cast<UInt64>(gap), std::memory_order_relaxed);
        monitor.expectedSampleTime = time->mSampleTime + frameCount;
        monitor.hasTimestamp = true;
      }
      else
        monitor.hasTimestamp = false;
      monitor.frames.fetch_add(frameCount, std::memory_order_relaxed);
      monitor.blocks.fetch_add(1, std::memory_order_release);
    }
    return noErr;
  }
};

BOOL Fail(NSError** error, NSString* message)
{
  if (error)
    *error = [NSError errorWithDomain:@"AudioUnitHarness" code:1
                             userInfo:@{NSLocalizedDescriptionKey: message}];
  return NO;
}
}

@implementation LiveAudio
{
  AVAudioEngine* _engine;
  AVAudioUnit* _effect;
  AVAudioPlayerNode* _player;
  AVAudioFile* _file;
  AVAudioPCMBuffer* _loopBuffer;
  NSUInteger _generation;
  RenderMonitor _monitor;
  AudioUnit _observedUnit;
  BOOL _hasRenderStats;
}

- (void)dealloc { [self stop]; }

- (BOOL)isRunning { return _engine != nil; }

- (NSDictionary*)renderStats
{
  if (!_hasRenderStats)
    return nil;
  const auto blocks = _monitor.blocks.load(std::memory_order_acquire);
  const auto frames = _monitor.frames.load(std::memory_order_relaxed);
  const auto timed = _monitor.timedBlocks.load(std::memory_order_relaxed);
  const auto missed = _monitor.deadlineMisses.load(std::memory_order_relaxed);
  const auto failed = _monitor.failedFrames.load(std::memory_order_relaxed);
  const auto gap = _monitor.gapFrames.load(std::memory_order_relaxed);
  return @{@"sample_rate": @(_monitor.sampleRate), @"blocks": @(blocks), @"frames": @(frames),
           @"timed_blocks": @(timed), @"deadline_misses": @(missed),
           @"deadline_miss_rate": @(timed ? static_cast<double>(missed) / timed : 0),
           @"failed_blocks": @(_monitor.failedBlocks.load(std::memory_order_relaxed)),
           @"failed_frames": @(failed), @"timestamp_gap_frames": @(gap),
           @"observed_lost_frame_rate": @(frames + gap ? double(failed + gap) / (frames + gap) : 0)};
}

- (void)stop
{
  ++_generation;
  _monitor.enabled.store(false, std::memory_order_release);
  [_engine stop];
  if (_observedUnit)
  {
    AudioUnitRemoveRenderNotify(_observedUnit, RenderMonitor::Notify, &_monitor);
    _observedUnit = nullptr;
  }
  [_player stop];
  if (_effect)
    [_engine detachNode:_effect];
  _player = nil;
  _effect = nil;
  _engine = nil;
  _loopBuffer = nil;
  _file = nil;
}

- (BOOL)connectSource:(AVAudioNode*)source format:(AVAudioFormat*)format
               effect:(AVAudioUnit*)effect monitorFile:(BOOL)monitorFile error:(NSError**)error
{
  if (!format || format.sampleRate <= 0 || format.channelCount < 1 || format.channelCount > 2)
    return Fail(error, @"Choose a mono or stereo source, or select a compatible audio device.");
  @try
  {
    AVAudioMixerNode* output = _engine.mainMixerNode;
    if (effect)
    {
      [_engine attachNode:effect];
      _effect = effect;
      [_engine connect:source to:effect format:format];
      [_engine connect:effect to:output format:format];
      if (monitorFile && effect.audioUnit)
      {
        _monitor.Reset(format.sampleRate);
        if (AudioUnitAddRenderNotify(effect.audioUnit, RenderMonitor::Notify, &_monitor) == noErr)
          _observedUnit = effect.audioUnit;
      }
    }
    else
      [_engine connect:source to:output format:format];
    if ([_engine startAndReturnError:error])
      return YES;
  }
  @catch (NSException* failure)
  {
    Fail(error, [NSString stringWithFormat:@"Could not connect the audio graph. %@", failure.reason ?: @""]);
  }
  return NO;
}

- (BOOL)startInputWithEffect:(AVAudioUnit*)effect error:(NSError**)error
{
  [self stop];
  _hasRenderStats = NO;
  @try
  {
    _engine = [[AVAudioEngine alloc] init];
    AVAudioInputNode* input = _engine.inputNode;
    if ([self connectSource:input format:[input outputFormatForBus:0] effect:effect monitorFile:NO error:error])
      return YES;
  }
  @catch (NSException* failure)
  {
    Fail(error, [NSString stringWithFormat:@"Could not open the input device. %@", failure.reason ?: @""]);
  }
  [self stop];
  return NO;
}

- (BOOL)playURL:(NSURL*)url effect:(AVAudioUnit*)effect
          start:(double)start end:(NSNumber*)end loop:(BOOL)loop
       finished:(void (^)(void))finished error:(NSError**)error
{
  [self stop];
  _hasRenderStats = NO;
  AVAudioFile* file = [[AVAudioFile alloc] initForReading:url error:error];
  if (!file)
    return NO;
  AVAudioFormat* format = file.processingFormat;
  if (format.channelCount < 1 || format.channelCount > 2 || format.sampleRate <= 0)
    return Fail(error, @"Choose a mono or stereo audio file.");
  double duration = file.length / format.sampleRate;
  double stop = end ? end.doubleValue : duration;
  if (!std::isfinite(start) || !std::isfinite(stop) || start < 0 || stop <= start || stop > duration + 1e-9)
    return Fail(error, [NSString stringWithFormat:@"Choose a range within the %.6g-second audio file.", duration]);
  auto firstFrame = static_cast<AVAudioFramePosition>(std::llround(start * format.sampleRate));
  auto finalFrame = std::min(file.length, static_cast<AVAudioFramePosition>(std::llround(stop * format.sampleRate)));
  auto count = finalFrame - firstFrame;
  if (count <= 0 || count > std::numeric_limits<AVAudioFrameCount>::max())
    return Fail(error, @"Choose a playback range with a supported frame count.");

  @try
  {
    if (loop)
    {
      // AVAudioPlayerNode repeats this buffer without a main-thread timer or an AU reset.
      constexpr UInt64 maxLoopBytes = 128 * 1024 * 1024;
      if (static_cast<UInt64>(count) * format.channelCount * sizeof(float) > maxLoopBytes)
        return Fail(error, @"Choose a shorter loop (the decoded loop buffer can hold up to 128 MiB).");
      _loopBuffer = [[AVAudioPCMBuffer alloc] initWithPCMFormat:format frameCapacity:static_cast<AVAudioFrameCount>(count)];
      if (!_loopBuffer)
        return Fail(error, @"Could not allocate the loop buffer.");
      file.framePosition = firstFrame;
      if (![file readIntoBuffer:_loopBuffer frameCount:static_cast<AVAudioFrameCount>(count) error:error] ||
          _loopBuffer.frameLength != count)
      {
        _loopBuffer = nil;
        return (error && *error) ? NO : Fail(error, @"Could not read the complete audio loop.");
      }
    }
    _file = file;
    _engine = [[AVAudioEngine alloc] init];
    _player = [[AVAudioPlayerNode alloc] init];
    [_engine attachNode:_player];
    if (![self connectSource:_player format:format effect:effect monitorFile:YES error:error])
    {
      [self stop];
      return NO;
    }
    if (loop)
      [_player scheduleBuffer:_loopBuffer atTime:nil options:AVAudioPlayerNodeBufferLoops completionHandler:nil];
    else
    {
      const NSUInteger generation = _generation;
      // Keep the graph alive for the plug-in's reported tail, up to 30 seconds.
      NSTimeInterval tail = effect ? effect.AUAudioUnit.tailTime : 0;
      if (effect && (!std::isfinite(tail) || tail <= 0))
        tail = 2;
      tail = std::min<NSTimeInterval>(tail, 30);
      __weak LiveAudio* weakSelf = self;
      [_player scheduleSegment:file startingFrame:firstFrame frameCount:static_cast<AVAudioFrameCount>(count)
                        atTime:nil completionCallbackType:AVAudioPlayerNodeCompletionDataPlayedBack
             completionHandler:^(AVAudioPlayerNodeCompletionCallbackType) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, static_cast<int64_t>(tail * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
          LiveAudio* audio = weakSelf;
          if (audio && audio->_generation == generation)
          {
            [audio stop];
            if (finished)
              finished();
          }
        });
      }];
    }
    _hasRenderStats = _observedUnit != nullptr;
    _monitor.enabled.store(_hasRenderStats, std::memory_order_release);
    [_player play];
    return YES;
  }
  @catch (NSException* failure)
  {
    [self stop];
    return Fail(error, [NSString stringWithFormat:@"Could not play the file. %@", failure.reason ?: @""]);
  }
}
@end
