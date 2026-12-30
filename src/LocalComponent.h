#pragma once
#import <Foundation/Foundation.h>
#import <AudioToolbox/AudioToolbox.h>
#include <cstdio>

// Engineering-only registration of an explicitly supplied AUv2 bundle in this
// process. It neither installs nor changes the system Audio Unit registry.
inline bool RegisterLocalComponentFromEnvironment()
{
  NSString *path = NSProcessInfo.processInfo.environment[@"AU_HARNESS_LOCAL_COMPONENT"];
  if (!path.length)
    return true;
  NSURL *url = [NSURL fileURLWithPath:path isDirectory:YES];
  CFBundleRef bundle = CFBundleCreate(nullptr, (__bridge CFURLRef)url);
  if (!bundle || !CFBundleLoadExecutable(bundle))
  {
    if (bundle)
      CFRelease(bundle);
    std::fprintf(stderr, "Cannot load the specified local Audio Unit bundle.\n");
    return false;
  }
  NSArray *registrations =
      (__bridge NSArray *)CFBundleGetValueForInfoDictionaryKey(bundle, CFSTR("AudioComponents"));
  const auto fourCC = [](NSString *text)
  {
    OSType result = 0;
    const char *bytes = text.UTF8String;
    if (!bytes || text.length != 4)
      return result;
    for (int i = 0; i < 4; ++i)
      result = (result << 8) | static_cast<unsigned char>(bytes[i]);
    return result;
  };
  bool registered = false;
  for (NSDictionary *entry in registrations)
  {
    AudioComponentDescription d{fourCC(entry[@"type"]), fourCC(entry[@"subtype"]),
                                fourCC(entry[@"manufacturer"]), 0, 0};
    const auto factory = reinterpret_cast<AudioComponentFactoryFunction>(
        CFBundleGetFunctionPointerForName(bundle, (__bridge CFStringRef)entry[@"factoryFunction"]));
    if (!d.componentType || !d.componentSubType || !d.componentManufacturer || !factory)
    {
      std::fprintf(stderr, "Invalid local Audio Unit registration or missing factory.\n");
      continue;
    }
    if (AudioComponentRegister(&d, (__bridge CFStringRef)entry[@"name"], [entry[@"version"] unsignedIntValue],
                               factory))
      registered = true;
    else
      std::fprintf(stderr, "AudioComponentRegister rejected the local AU factory.\n");
  }
  if (!registered)
  {
    CFRelease(bundle);
    std::fprintf(stderr, "No usable AUv2 factory in the specified bundle.\n");
  }
  // The component factory lives in the loaded bundle for the process lifetime.
  return registered;
}
