#pragma once

#import <AVFoundation/AVFoundation.h>

@interface LiveAudio : NSObject
@property(nonatomic, readonly, getter=isRunning) BOOL running;
@property(nonatomic, readonly) NSDictionary* renderStats;
- (BOOL)startInputWithEffect:(AVAudioUnit*)effect error:(NSError**)error;
- (BOOL)playURL:(NSURL*)url effect:(AVAudioUnit*)effect
          start:(double)start end:(NSNumber*)end loop:(BOOL)loop
       finished:(void (^)(void))finished error:(NSError**)error;
- (void)stop;
@end
