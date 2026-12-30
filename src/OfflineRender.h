#pragma once

#import <AudioToolbox/AudioToolbox.h>
#import <Foundation/Foundation.h>

#include <cstddef>
#include <optional>
#include <vector>

struct OfflineRenderStats
{
  double sampleRate = 0;
  UInt32 channels = 0;
  UInt32 blockFrames = 0;
  SInt64 inputFrames = 0;
  SInt64 tailFrames = 0;
  std::size_t blocks = 0;
  double renderMilliseconds = 0;
  double medianBlockMicroseconds = 0;
  double p99BlockMicroseconds = 0;
  double maxBlockMicroseconds = 0;
  double outputPeak = 0;
  double outputRms = 0;
  UInt64 nonfiniteSamples = 0;
  UInt64 measuredBlocks = 0;
  UInt64 deadlineMisses = 0;
  UInt64 keyFramesRead = 0;
};

struct OfflineEvent
{
  enum class Kind { Parameter, MIDI };
  Kind kind;
  SInt64 frame;
  UInt32 id;
  float value = 0;
  UInt32 data1 = 0;
  UInt32 data2 = 0;
};

class VST3Host;

// Renders one mono/stereo WAV through the supplied, idle effect instance.
NSURL* RenderWave(AudioUnit unit, SInt64& nextSampleTime, NSURL* inputURL,
                  NSString* effectName, NSError** error,
                  UInt32 requestedBlockFrames = 0, OfflineRenderStats* stats = nullptr,
                  std::optional<double> tailSeconds = {}, NSURL* outputDirectory = nil,
                  NSURL* keyURL = nil, std::vector<OfflineEvent> events = {},
                  VST3Host* vst3 = nullptr);
