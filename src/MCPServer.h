#pragma once

#import <Foundation/Foundation.h>

typedef void (^MCPReply)(NSDictionary* result, NSString* error);
typedef void (^MCPToolHandler)(NSString* name, NSDictionary* arguments, MCPReply reply);

// Images travel as MCP image content alongside JSON metadata.
NSDictionary* MCPImageResult(NSDictionary* metadata, NSData* png);
void MCPOnUIRunLoop(dispatch_block_t block);

@interface MCPServer : NSObject
@property(nonatomic, readonly) NSString* endpoint;
@property(nonatomic, readonly) NSString* tokenPath;
- (instancetype)initWithTools:(NSArray<NSDictionary*>*)tools handler:(MCPToolHandler)handler
                        error:(NSError**)error;
- (instancetype)initWithTools:(NSArray<NSDictionary*>*)tools handler:(MCPToolHandler)handler
                         port:(NSInteger)port tokenFilename:(NSString*)tokenFilename
                   serverName:(NSString*)serverName error:(NSError**)error;
- (void)stop;
@end
