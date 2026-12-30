#pragma once

#import <Foundation/Foundation.h>

inline NSString* HarnessDirectory(NSString* variable, NSString* subdirectory = nil)
{
  NSString* path = NSProcessInfo.processInfo.environment[variable].stringByExpandingTildeInPath;
  if (path.isAbsolutePath)
    return path;

  NSString* folder = [NSHomeDirectory() stringByAppendingPathComponent:@PLUGIN_HARNESS_STATE_SUBDIR];
  return subdirectory ? [folder stringByAppendingPathComponent:subdirectory] : folder;
}
