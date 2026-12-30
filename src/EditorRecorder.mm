#import "EditorRecorder.h"
#import "HarnessPaths.h"
#import <AVFoundation/AVFoundation.h>
#import <ScreenCaptureKit/ScreenCaptureKit.h>

#include <atomic>
#include <cmath>

namespace
{
NSDictionary* Tool(NSString* name, NSString* description, NSDictionary* properties)
{
  return @{ @"name": name, @"description": description, @"inputSchema": @{
    @"type": @"object", @"properties": properties, @"required": @[], @"additionalProperties": @NO }};
}

CGRect EditorRect(NSView* editor)
{
  if (!editor.window || !NSScreen.screens.firstObject)
    return CGRectNull;
  NSRect rect = [editor.window convertRectToScreen:[editor convertRect:editor.visibleRect toView:nil]];
  return CGRectMake(NSMinX(rect), NSMaxY(NSScreen.screens.firstObject.frame) - NSMaxY(rect),
                    NSWidth(rect), NSHeight(rect));
}

BOOL EditorVisible(NSView* editor)
{
  return editor.window.isVisible && !editor.window.isMiniaturized && !editor.window.attachedSheet &&
         !NSIsEmptyRect(editor.visibleRect);
}

NSURL* RecordingURL(NSString* path, NSString** error)
{
  if (path && (![path isKindOfClass:NSString.class] || !path.isAbsolutePath ||
               ![path.pathExtension.lowercaseString isEqual:@"mp4"]))
  {
    *error = @"Provide an absolute .mp4 output path.";
    return nil;
  }
  if (!path)
  {
    NSString* folder = HarnessDirectory(@"PLUGIN_HARNESS_RECORDING_DIR", @"harness-recordings");
    path = [folder stringByAppendingPathComponent:[NSString stringWithFormat:@"Editor-%@.mp4", NSUUID.UUID.UUIDString]];
  }
  NSFileManager* files = NSFileManager.defaultManager;
  if ([files fileExistsAtPath:path])
  {
    *error = @"The recording path already exists. Choose a new filename.";
    return nil;
  }
  NSError* failure = nil;
  if (![files createDirectoryAtPath:path.stringByDeletingLastPathComponent
        withIntermediateDirectories:YES attributes:nil error:&failure])
  {
    *error = failure.localizedDescription;
    return nil;
  }
  return [NSURL fileURLWithPath:path];
}
}

NSArray<NSDictionary*>* EditorRecordingTools()
{
  return @[
    Tool(@"start_recording", @"Record the visible plug-in editor and Harness playback audio to an MP4. Playback and UI gestures can run during recording.",
         @{@"path": @{@"type": @"string", @"description": @"Absolute .mp4 output path; defaults to the configured recording directory."},
           @"fps": @{@"type": @"integer", @"minimum": @15, @"maximum": @60},
           @"audio": @{@"type": @"boolean", @"description": @"Capture Harness playback audio (default true)."}}),
    Tool(@"stop_recording", @"Finish the current MP4 and return its path and frame counts.", @{}),
    Tool(@"recording_status", @"Read the recording state, path, and frame counts.", @{})];
}

@interface EditorRecorder () <SCStreamOutput, SCStreamDelegate>
@end

@implementation EditorRecorder
{
  NSString* _state;
  NSString* _error;
  NSURL* _url;
  __weak NSView* _editor;
  CGRect _editorRect;
  SCStream* _stream;
  AVAssetWriter* _writer;
  AVAssetWriterInput* _video;
  AVAssetWriterInput* _audio;
  dispatch_queue_t _samples;
  CMTime _startTime;
  BOOL _acceptSamples;
  std::atomic<uint64_t> _videoFrames, _audioBuffers, _droppedFrames;
  unsigned _fps;
  size_t _width, _height;
  CFTimeInterval _startedAt, _duration;
  NSTimer* _geometryTimer;
}

- (instancetype)init
{
  if ((self = [super init]))
  {
    _state = @"idle";
    _samples = dispatch_queue_create("org.pluginharness.recording", DISPATCH_QUEUE_SERIAL);
    _videoFrames = _audioBuffers = _droppedFrames = 0;
  }
  return self;
}

- (BOOL)isActive { return ![@[@"idle", @"finished", @"failed"] containsObject:_state]; }

- (NSDictionary*)status
{
  const double duration = [_state isEqual:@"recording"] ? NSProcessInfo.processInfo.systemUptime - _startedAt : _duration;
  return @{@"state": _state, @"path": _url.path ?: NSNull.null, @"fps": @(_fps),
           @"width": @(_width), @"height": @(_height), @"duration_seconds": @(duration),
           @"video_frames": @(_videoFrames.load()), @"audio_buffers": @(_audioBuffers.load()),
           @"dropped_video_frames": @(_droppedFrames.load()), @"error": _error ?: NSNull.null};
}

- (void)change:(NSString*)state error:(NSString*)error
{
  _state = state;
  _error = error;
  if (self.onChange) self.onChange();
}

- (void)startEditor:(NSView*)editor arguments:(NSDictionary*)arguments reply:(MCPReply)reply
{
  if (self.active || !EditorVisible(editor) || !CGPreflightScreenCaptureAccess())
  {
    reply(nil, self.active ? @"Stop the existing recording first." :
          !EditorVisible(editor) ? @"Open a visible plug-in editor first." : @"Grant Screen Recording access to Audio Unit Harness.");
    return;
  }
  if (@available(macOS 14.0, *))
  {
    NSNumber* fps = arguments[@"fps"] ?: @30;
    NSNumber* audio = arguments[@"audio"] ?: @YES;
    if (![fps isKindOfClass:NSNumber.class] || fps.doubleValue != fps.integerValue || fps.integerValue < 15 || fps.integerValue > 60 ||
        ![audio isKindOfClass:NSNumber.class] || CFGetTypeID((__bridge CFTypeRef)audio) != CFBooleanGetTypeID())
    {
      reply(nil, @"Use an integer frame rate from 15 to 60 and a Boolean audio option.");
      return;
    }
    NSString* failure = nil;
    NSURL* destination = RecordingURL(arguments[@"path"], &failure);
    if (!destination)
    {
      reply(nil, failure);
      return;
    }
    _url = destination;
    _editor = editor;
    _editorRect = EditorRect(editor);
    _fps = fps.unsignedIntValue;
    _width = _height = 0;
    _videoFrames = _audioBuffers = _droppedFrames = 0;
    _duration = 0;
    const NSInteger windowID = editor.window.windowNumber;
    [self change:@"starting" error:nil];
    [SCShareableContent getShareableContentExcludingDesktopWindows:YES onScreenWindowsOnly:YES
      completionHandler:^(SCShareableContent* content, NSError* error) {
        MCPOnUIRunLoop(^{
          SCDisplay* display = nil;
          SCWindow* window = nil;
          for (SCDisplay* candidate in content.displays)
            if (CGRectContainsRect(candidate.frame, self->_editorRect)) { display = candidate; break; }
          for (SCWindow* candidate in content.windows)
            if (candidate.windowID == windowID && candidate.owningApplication.processID == NSProcessInfo.processInfo.processIdentifier)
            { window = candidate; break; }
          if (!window || !display || !EditorVisible(editor) || !CGRectEqualToRect(self->_editorRect, EditorRect(editor)))
          {
            NSString* message = error.localizedDescription ?: @"Keep the editor visible on one display and retry.";
            [self change:@"failed" error:message];
            reply(nil, message);
            return;
          }
          SCContentFilter* filter = [[SCContentFilter alloc] initWithDisplay:display includingWindows:@[window]];
          SCStreamConfiguration* config = [[SCStreamConfiguration alloc] init];
          config.sourceRect = CGRectOffset(self->_editorRect, -display.frame.origin.x, -display.frame.origin.y);
          const double scale = MIN(MAX(1.0, filter.pointPixelScale), 2560.0 / MAX(self->_editorRect.size.width, self->_editorRect.size.height));
          // H.264 requires even dimensions. Cap native retina captures to a practical size.
          self->_width = config.width = MAX(2, 2 * static_cast<size_t>(std::ceil(self->_editorRect.size.width * scale / 2)));
          self->_height = config.height = MAX(2, 2 * static_cast<size_t>(std::ceil(self->_editorRect.size.height * scale / 2)));
          config.minimumFrameInterval = CMTimeMake(1, self->_fps);
          config.queueDepth = 3;
          config.pixelFormat = kCVPixelFormatType_32BGRA;
          config.showsCursor = YES;
          config.capturesAudio = audio.boolValue;
          config.excludesCurrentProcessAudio = NO;
          config.sampleRate = 48000;
          config.channelCount = 2;
          if (@available(macOS 14.2, *)) config.includeChildWindows = NO;
          [self beginStream:filter configuration:config reply:reply];
        });
      }];
    return;
  }
  reply(nil, @"Editor recording requires macOS 14 or later.");
}

- (void)beginStream:(SCContentFilter*)filter configuration:(SCStreamConfiguration*)config reply:(MCPReply)reply API_AVAILABLE(macos(14.0))
{
  NSError* failure = nil;
  _writer = [[AVAssetWriter alloc] initWithURL:_url fileType:AVFileTypeMPEG4 error:&failure];
  _video = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeVideo outputSettings:@{
    AVVideoCodecKey: AVVideoCodecTypeH264, AVVideoWidthKey: @(_width), AVVideoHeightKey: @(_height),
    AVVideoCompressionPropertiesKey: @{AVVideoAverageBitRateKey: @(MAX(3000000, _width * _height * _fps / 8)),
                                      AVVideoExpectedSourceFrameRateKey: @(_fps)}}];
  _video.expectsMediaDataInRealTime = YES;
  if (config.capturesAudio)
  {
    _audio = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeAudio outputSettings:@{
      AVFormatIDKey: @(kAudioFormatMPEG4AAC), AVSampleRateKey: @48000, AVNumberOfChannelsKey: @2, AVEncoderBitRateKey: @192000}];
    _audio.expectsMediaDataInRealTime = YES;
  }
  if (!_writer || ![_writer canAddInput:_video] || (_audio && ![_writer canAddInput:_audio]))
  {
    [self failStart:failure.localizedDescription ?: @"Could not configure the MP4 writer." reply:reply];
    return;
  }
  [_writer addInput:_video];
  if (_audio) [_writer addInput:_audio];
  if (![_writer startWriting])
  {
    [self failStart:_writer.error.localizedDescription ?: @"Could not start the MP4 writer." reply:reply];
    return;
  }
  _startTime = kCMTimeInvalid;
  _acceptSamples = YES;
  _stream = [[SCStream alloc] initWithFilter:filter configuration:config delegate:self];
  if (![_stream addStreamOutput:self type:SCStreamOutputTypeScreen sampleHandlerQueue:_samples error:&failure] ||
      (_audio && ![_stream addStreamOutput:self type:SCStreamOutputTypeAudio sampleHandlerQueue:_samples error:&failure]))
  {
    [self failStart:failure.localizedDescription ?: @"Could not attach recording outputs." reply:reply];
    return;
  }
  [_stream startCaptureWithCompletionHandler:^(NSError* error) {
    MCPOnUIRunLoop(^{
      if (error)
      {
        [self failStart:error.localizedDescription reply:reply];
        return;
      }
      self->_startedAt = NSProcessInfo.processInfo.systemUptime;
      __weak EditorRecorder* weak = self;
      self->_geometryTimer = [NSTimer timerWithTimeInterval:.25 repeats:YES block:^(NSTimer* timer) {
        [weak editorGeometryChanged];
      }];
      [NSRunLoop.mainRunLoop addTimer:self->_geometryTimer forMode:NSRunLoopCommonModes];
      [self change:@"recording" error:nil];
      reply(self.status, nil);
    });
  }];
}

- (void)failStart:(NSString*)error reply:(MCPReply)reply
{
  dispatch_sync(_samples, ^{
    self->_acceptSamples = NO;
    if (self->_writer.status == AVAssetWriterStatusWriting) [self->_writer cancelWriting];
  });
  _stream = nil; _video = nil; _audio = nil; _writer = nil;
  [self change:@"failed" error:error];
  reply(nil, error);
}

- (void)stream:(SCStream*)stream didOutputSampleBuffer:(CMSampleBufferRef)buffer ofType:(SCStreamOutputType)type
{
  if (stream != _stream || !_acceptSamples || !CMSampleBufferDataIsReady(buffer)) return;
  const CMTime timestamp = CMSampleBufferGetPresentationTimeStamp(buffer);
  if (type == SCStreamOutputTypeScreen)
  {
    NSArray* attachments = (__bridge NSArray*)CMSampleBufferGetSampleAttachmentsArray(buffer, false);
    NSNumber* status = [attachments.firstObject objectForKey:SCStreamFrameInfoStatus];
    if (status && status.integerValue != SCFrameStatusComplete) return;
    if (!CMSampleBufferGetImageBuffer(buffer)) return;
    if (!CMTIME_IS_VALID(_startTime))
    {
      _startTime = timestamp;
      [_writer startSessionAtSourceTime:timestamp];
    }
    if (_video.readyForMoreMediaData && [_video appendSampleBuffer:buffer]) ++_videoFrames;
    else ++_droppedFrames;
  }
  else if (type == SCStreamOutputTypeAudio && CMTIME_IS_VALID(_startTime) && CMTimeCompare(timestamp, _startTime) >= 0)
  {
    if (_audio.readyForMoreMediaData && [_audio appendSampleBuffer:buffer]) ++_audioBuffers;
  }
}

- (void)stopWithReply:(MCPReply)reply
{
  if (![_state isEqual:@"recording"])
  {
    if (reply) reply(nil, @"Wait for recording to start, or start a new recording first.");
    return;
  }
  _duration = NSProcessInfo.processInfo.systemUptime - _startedAt;
  [self change:@"stopping" error:nil];
  [_stream stopCaptureWithCompletionHandler:^(NSError* error) {
    MCPOnUIRunLoop(^{ [self finish:error.localizedDescription reply:reply]; });
  }];
}

- (void)finish:(NSString*)streamError reply:(MCPReply)reply
{
  [_geometryTimer invalidate];
  _geometryTimer = nil;
  dispatch_async(_samples, ^{
    self->_acceptSamples = NO;
    if (self->_writer.status != AVAssetWriterStatusWriting)
    {
      NSString* error = self->_writer.error.localizedDescription ?: streamError ?: @"The video writer stopped before recording finished.";
      MCPOnUIRunLoop(^{ [self completed:error reply:reply]; });
      return;
    }
    if (!self->_videoFrames.load())
    {
      [self->_writer cancelWriting];
      MCPOnUIRunLoop(^{ [self completed:streamError ?: @"No video frames were captured." reply:reply]; });
      return;
    }
    [self->_video markAsFinished];
    [self->_audio markAsFinished];
    [self->_writer finishWritingWithCompletionHandler:^{
      NSString* error = self->_writer.status == AVAssetWriterStatusCompleted ? streamError :
        self->_writer.error.localizedDescription ?: @"Could not finish the MP4.";
      MCPOnUIRunLoop(^{ [self completed:error reply:reply]; });
    }];
  });
}

- (void)completed:(NSString*)error reply:(MCPReply)reply
{
  _stream = nil; _video = nil; _audio = nil; _writer = nil;
  [self change:error ? @"failed" : @"finished" error:error];
  if (reply) reply(self.status, nil);
}

- (void)stream:(SCStream*)stream didStopWithError:(NSError*)error
{
  MCPOnUIRunLoop(^{
    if (stream == self->_stream && [self->_state isEqual:@"recording"])
    {
      self->_duration = NSProcessInfo.processInfo.systemUptime - self->_startedAt;
      [self change:@"stopping" error:error.localizedDescription];
      [self finish:error.localizedDescription reply:nil];
    }
  });
}

- (void)editorGeometryChanged
{
  if ([_state isEqual:@"recording"] && (!EditorVisible(_editor) || !CGRectEqualToRect(_editorRect, EditorRect(_editor))))
    [self stopWithReply:nil];
}
@end
