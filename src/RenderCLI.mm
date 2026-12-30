#include "LocalComponent.h"
#import "OfflineRender.h"

#include <charconv>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <string_view>
#include <vector>

namespace
{
bool FourCC(std::string_view code, OSType& value)
{
  if (code.size() != 4)
    return false;
  value = 0;
  for (unsigned char character : code)
    value = (value << 8) | character;
  return true;
}

struct Unit
{
  AudioUnit value = nullptr;
  ~Unit() { if (value) AudioComponentInstanceDispose(value); }
};

int PrintParameters(AudioUnit unit)
{
  UInt32 size = 0;
  auto status = AudioUnitGetPropertyInfo(unit, kAudioUnitProperty_ParameterList,
                                         kAudioUnitScope_Global, 0, &size, nullptr);
  if (status || size % sizeof(AudioUnitParameterID))
  {
    std::fprintf(stderr, "Could not get global parameter list (%d).\n", status);
    return 1;
  }
  if (size == 0)
    return 0;
  std::vector<AudioUnitParameterID> ids(size / sizeof(AudioUnitParameterID));
  status = AudioUnitGetProperty(unit, kAudioUnitProperty_ParameterList,
                                kAudioUnitScope_Global, 0, ids.data(), &size);
  if (status)
  {
    std::fprintf(stderr, "Could not read global parameter list (%d).\n", status);
    return 1;
  }
  for (std::size_t i = 0; i < size / sizeof(AudioUnitParameterID); ++i)
  {
    const auto id = ids[i];
    AudioUnitParameterInfo info{};
    UInt32 infoSize = sizeof(info);
    if (AudioUnitGetProperty(unit, kAudioUnitProperty_ParameterInfo,
                             kAudioUnitScope_Global, id, &info, &infoSize))
      continue;
    NSString* name = info.cfNameString
      ? (__bridge NSString*)info.cfNameString
      : [NSString stringWithUTF8String:info.name];
    std::printf("%u\t%s\tmin=%g\tmax=%g\tdefault=%g%s\n",
                id, name.UTF8String ?: "", info.minValue, info.maxValue, info.defaultValue,
                info.flags & kAudioUnitParameterFlag_IsWritable ? "" : "\tread-only");
    if (info.cfNameString && (info.flags & kAudioUnitParameterFlag_CFNameRelease))
      CFRelease(info.cfNameString);
  }
  return 0;
}

bool ParameterValue(std::string_view setting, AudioUnitParameterID& id, float& value)
{
  const auto split = setting.find('=');
  if (split == std::string_view::npos)
    return false;
  const auto parsed = std::from_chars(setting.data(), setting.data() + split, id);
  if (parsed.ec != std::errc{} || parsed.ptr != setting.data() + split)
    return false;
  const char* start = setting.data() + split + 1;
  char* end = nullptr;
  value = std::strtof(start, &end);
  return end != start && end == setting.data() + setting.size() && std::isfinite(value);
}

bool SetParameter(AudioUnit unit, const char* argument)
{
  AudioUnitParameterID id = 0;
  float value = 0;
  if (!ParameterValue(argument, id, value))
    return false;
  const auto status = AudioUnitSetParameter(unit, id, kAudioUnitScope_Global, 0, value, 0);
  if (status)
    std::fprintf(stderr, "AudioUnitSetParameter(%u) failed (%d).\n", id, status);
  return status == noErr;
}

template<typename T>
bool TakeNumber(std::string_view& text, T& number, bool last = false)
{
  const auto split = text.find(':');
  if (last != (split == std::string_view::npos))
    return false;
  const auto part = text.substr(0, split);
  const auto parsed = std::from_chars(part.data(), part.data() + part.size(), number);
  if (parsed.ec != std::errc{} || parsed.ptr != part.data() + part.size())
    return false;
  text.remove_prefix(split == std::string_view::npos ? text.size() : split + 1);
  return !last || text.empty();
}
}

int main(int argc, const char* argv[])
{
  @autoreleasepool
  {
    AudioComponentDescription description{};
    if (argc < 5 || !FourCC(argv[1], description.componentType) ||
        !FourCC(argv[2], description.componentSubType) ||
        !FourCC(argv[3], description.componentManufacturer))
    {
      std::fputs("Usage: au-render TYPE SUBTYPE MANUFACTURER (--params | WAV BLOCK_FRAMES TAIL_SECONDS [--output-dir DIRECTORY] [--key WAV] [--param-at FRAME:ID=VALUE] [--midi-at FRAME:STATUS:DATA1:DATA2] [ID=VALUE ...])\n",
                 stderr);
      return 2;
    }
    const bool listParameters = std::string_view(argv[4]) == "--params";
    UInt32 blockFrames = 0;
    double tailSeconds = 0;
    NSURL* outputDirectory = nil;
    NSURL* keyURL = nil;
    std::vector<OfflineEvent> events;
    std::vector<const char*> overrides;
    int firstSetting = 7;
    if (listParameters ? argc != 5 : argc < 7)
    {
      std::fputs("Specify --params alone or a WAV, block size, and tail duration.\n", stderr);
      return 2;
    }
    if (!listParameters)
    {
      const std::string_view argument(argv[5]);
      const auto parsed = std::from_chars(argument.data(), argument.data() + argument.size(), blockFrames);
      if (parsed.ec != std::errc{} || parsed.ptr != argument.data() + argument.size() || !blockFrames)
      {
        std::fputs("Block size must be a positive integer.\n", stderr);
        return 2;
      }
      char* end = nullptr;
      tailSeconds = std::strtod(argv[6], &end);
      if (end == argv[6] || *end || !std::isfinite(tailSeconds) || tailSeconds < 0 || tailSeconds > 120)
      {
        std::fputs("Tail duration must be between 0 and 120 seconds.\n", stderr);
        return 2;
      }
      for (int i = firstSetting; i < argc; ++i)
      {
        const std::string_view flag(argv[i]);
        if (flag.rfind("--", 0) != 0)
        {
          overrides.push_back(argv[i]);
          continue;
        }
        if (++i == argc || !argv[i][0])
        {
          std::fprintf(stderr, "Missing value for %.*s.\n", static_cast<int>(flag.size()), flag.data());
          return 2;
        }
        if (flag == "--output-dir")
          outputDirectory = [NSURL fileURLWithPath:[NSString stringWithUTF8String:argv[i]] isDirectory:YES];
        else if (flag == "--key")
          keyURL = [NSURL fileURLWithPath:[NSString stringWithUTF8String:argv[i]]];
        else
        {
          std::string_view data(argv[i]);
          OfflineEvent event{};
          if (!TakeNumber(data, event.frame) || event.frame < 0)
          {
            std::fputs("A scheduled event needs a nonnegative frame number.\n", stderr);
            return 2;
          }
          if (flag == "--param-at" && ParameterValue(data, event.id, event.value))
            events.push_back(event);
          else if (flag == "--midi-at" && TakeNumber(data, event.id) && TakeNumber(data, event.data1) &&
                   TakeNumber(data, event.data2, true) && event.id >= 128 && event.id <= 255 &&
                   event.data1 < 128 && event.data2 < 128)
          {
            event.kind = OfflineEvent::Kind::MIDI;
            events.push_back(event);
          }
          else
          {
            std::fprintf(stderr, "Invalid scheduled event: %s\n", argv[i]);
            return 2;
          }
        }
      }
    }
    if(!RegisterLocalComponentFromEnvironment())return 2;
    const auto component = AudioComponentFindNext(nullptr, &description);
    if (!component)
    {
      std::fprintf(stderr, "Audio Unit %s %s %s is absent from this process's registry.\n",
                   argv[1], argv[2], argv[3]);
      return 3;
    }
    Unit unit;
    const auto status = AudioComponentInstanceNew(component, &unit.value);
    if (status)
    {
      std::fprintf(stderr, "AudioComponentInstanceNew failed (%d).\n", status);
      return 4;
    }
    if (listParameters)
      return PrintParameters(unit.value);
    for (const auto* setting : overrides)
      if (!SetParameter(unit.value, setting))
      {
        std::fprintf(stderr, "Could not apply parameter: %s\n", setting);
        return 5;
      }

    CFStringRef componentName = nullptr;
    AudioComponentCopyName(component, &componentName);
    NSString* name = componentName ? CFBridgingRelease(componentName) : @"Audio Unit";
    NSURL* input = [NSURL fileURLWithPath:[NSString stringWithUTF8String:argv[4]]];
    SInt64 nextSampleTime = 0;
    OfflineRenderStats stats;
    NSError* error = nil;
    NSURL* output = RenderWave(unit.value, nextSampleTime, input, name, &error, blockFrames, &stats,
                                tailSeconds, outputDirectory, keyURL, std::move(events));
    if (!output)
    {
      std::fprintf(stderr, "%s\n", error.localizedDescription.UTF8String ?: "Unable to render WAV.");
      return 6;
    }
    std::printf("output_wav\t%s\n", output.fileSystemRepresentation);
    std::printf("stats\t%.9g\t%u\t%u\t%lld\t%lld\t%zu\t%.6f\t%.6f\t%.6f\t%.6f\t%.9g\t%.9g\t%llu\n",
                stats.sampleRate, stats.channels, stats.blockFrames, stats.inputFrames, stats.tailFrames,
                stats.blocks, stats.renderMilliseconds, stats.medianBlockMicroseconds,
                stats.p99BlockMicroseconds, stats.maxBlockMicroseconds, stats.outputPeak,
                stats.outputRms, stats.nonfiniteSamples);
    std::printf("deadlines\t%llu\t%llu\t%.9g\n", stats.measuredBlocks, stats.deadlineMisses,
                stats.measuredBlocks ? static_cast<double>(stats.deadlineMisses) / stats.measuredBlocks : 0);
    return stats.nonfiniteSamples ? 7 : 0;
  }
}
