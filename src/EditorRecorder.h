#pragma once

#import <AppKit/AppKit.h>
#import "MCPServer.h"

NSArray<NSDictionary*>* EditorRecordingTools();

@interface EditorRecorder : NSObject
@property(nonatomic, readonly, getter=isActive) BOOL active;
@property(nonatomic, readonly) NSDictionary* status;
@property(nonatomic, copy) void (^onChange)(void);
- (void)startEditor:(NSView*)editor arguments:(NSDictionary*)arguments reply:(MCPReply)reply;
- (void)stopWithReply:(MCPReply)reply;
- (void)editorGeometryChanged;
@end
