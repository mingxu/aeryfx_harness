#pragma once

#import "MCPServer.h"
#import <AppKit/AppKit.h>

NSArray<NSDictionary*>* EditorAutomationTools();

@interface EditorAutomation : NSObject
@property(nonatomic, getter=isEnabled) BOOL enabled;
@property(nonatomic, readonly) NSDictionary* status;
- (void)requestPermissions;
- (void)invalidate;
- (void)captureEditor:(NSView*)editor reply:(MCPReply)reply;
- (void)actOnEditor:(NSView*)editor arguments:(NSDictionary*)arguments reply:(MCPReply)reply;
@end
