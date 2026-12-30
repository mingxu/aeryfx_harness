#import "MCPServer.h"
#import "HarnessPaths.h"

#include <arpa/inet.h>
#include <cstring>
#include <fcntl.h>
#include <sys/socket.h>
#include <unistd.h>

namespace
{
constexpr NSUInteger kMaxHeader = 16384;
constexpr NSUInteger kMaxBody = 262144;
NSArray<NSString*>* Versions() { return @[@"2025-11-25", @"2025-06-18", @"2025-03-26"]; }

void Send(int socket, int status, NSString* phrase, NSDictionary* message = nil)
{
  NSData* body = message ? [NSJSONSerialization dataWithJSONObject:message options:0 error:nil] : nil;
  NSString* header = [NSString stringWithFormat:
    @"HTTP/1.1 %d %@\r\nConnection: close\r\nContent-Type: application/json\r\nContent-Length: %lu\r\n%@\r\n",
    status, phrase, (unsigned long)body.length, status == 405 ? @"Allow: POST\r\n" : @""];
  for (NSData* data in @[[header dataUsingEncoding:NSUTF8StringEncoding], body ?: NSData.data])
  {
    const char* bytes = static_cast<const char*>(data.bytes);
    NSUInteger remaining = data.length;
    while (remaining)
    {
      const auto n = send(socket, bytes, remaining, 0);
      if (n < 0 && errno == EINTR)
        continue;
      if (n <= 0)
        return;
      remaining -= n;
      bytes += n;
    }
  }
}

NSDictionary* Result(id requestID, NSDictionary* result)
{
  return @{@"jsonrpc": @"2.0", @"id": requestID, @"result": result};
}

NSDictionary* RPCError(id requestID, int code, NSString* message)
{
  return @{@"jsonrpc": @"2.0", @"id": requestID ?: NSNull.null,
           @"error": @{@"code": @(code), @"message": message}};
}

BOOL ReadTo(int socket, NSMutableData* buffer, NSUInteger limit)
{
  if (buffer.length >= limit)
    return NO;
  char chunk[4096];
  const auto count = recv(socket, chunk, MIN(sizeof(chunk), limit - buffer.length), 0);
  if (count < 0 && errno == EINTR)
    return YES;
  if (count <= 0)
    return NO;
  [buffer appendBytes:chunk length:count];
  return YES;
}

NSDictionary* ToolResult(NSDictionary* result, NSString* error)
{
  NSData* image = result[@"_mcp_png"];
  if (image)
    result = result[@"metadata"];
  NSString* description = error;
  if (!error)
  {
    NSData* data = [NSJSONSerialization dataWithJSONObject:result options:0 error:nil];
    description = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
  }
  NSDictionary* text = @{@"type": @"text", @"text": description ?: @"No result."};
  if (error)
    return @{@"content": @[text], @"isError": @YES};
  NSArray* content = image ? @[text, @{@"type": @"image", @"mimeType": @"image/png",
                                        @"data": [image base64EncodedStringWithOptions:0]}] : @[text];
  return @{@"content": content, @"structuredContent": result ?: @{}};
}

BOOL WriteToken(NSString* path, NSString* token)
{
  NSMutableData* name = [[path stringByAppendingString:@".XXXXXX"] dataUsingEncoding:NSUTF8StringEncoding].mutableCopy;
  [name increaseLengthBy:1];
  auto* scratch = static_cast<char*>(name.mutableBytes);
  const int file = mkstemp(scratch);
  if (file < 0)
    return NO;
  const auto* bytes = token.UTF8String;
  const auto length = strlen(bytes);
  const BOOL written = write(file, bytes, length) == static_cast<ssize_t>(length);
  close(file);
  const BOOL published = written && rename(scratch, path.fileSystemRepresentation) == 0;
  if (!published)
    unlink(scratch);
  return published;
}

BOOL Authorized(NSString* actual, NSString* expected)
{
  const char* input = actual.UTF8String;
  const char* secret = expected.UTF8String;
  if (!input || strlen(input) != strlen(secret))
    return NO;
  unsigned char difference = 0;
  for (NSUInteger i = 0; secret[i]; ++i)
    difference |= input[i] ^ secret[i];
  return difference == 0;
}
}

NSDictionary* MCPImageResult(NSDictionary* metadata, NSData* png)
{
  return @{@"metadata": metadata, @"_mcp_png": png};
}

void MCPOnUIRunLoop(dispatch_block_t block)
{
  // Native popup menus run a nested tracking loop instead of the default mode.
  CFRunLoopRef loop = CFRunLoopGetMain();
  CFRunLoopPerformBlock(loop, (__bridge CFArrayRef)@[NSDefaultRunLoopMode, @"NSEventTrackingRunLoopMode"], block);
  CFRunLoopWakeUp(loop);
}

@implementation MCPServer
{
  dispatch_source_t _listener;
  dispatch_group_t _listenerClosed;
  dispatch_semaphore_t _connections;
  NSArray<NSDictionary*>* _tools;
  MCPToolHandler _handler;
  NSString* _authorization;
  NSArray<NSString*>* _hosts;
  NSString* _serverName;
}

- (instancetype)initWithTools:(NSArray<NSDictionary*>*)tools handler:(MCPToolHandler)handler
                        error:(NSError**)error
{
  NSDictionary* environment = NSProcessInfo.processInfo.environment;
  NSString* portString = environment[@"AU_HARNESS_MCP_PORT"] ?: @"8765";
  NSInteger port = portString.integerValue;
  if (port < 1 || port > 65535 || ![portString isEqualToString:[@(port) stringValue]])
  {
    if (error)
      *error = [NSError errorWithDomain:NSPOSIXErrorDomain code:EINVAL userInfo:nil];
    return nil;
  }
  NSString* tokenFilename = port == 8765 ? @"harness-mcp.token" :
    [NSString stringWithFormat:@"harness-mcp-%ld.token", (long)port];
  return [self initWithTools:tools handler:handler port:port tokenFilename:tokenFilename
                  serverName:@"audio-unit-harness" error:error];
}

- (instancetype)initWithTools:(NSArray<NSDictionary*>*)tools handler:(MCPToolHandler)handler
                         port:(NSInteger)port tokenFilename:(NSString*)tokenFilename
                   serverName:(NSString*)serverName error:(NSError**)error
{
  if (!(self = [super init]))
    return nil;
  if (port < 1 || port > 65535 || !tokenFilename.length ||
      ![tokenFilename isEqualToString:tokenFilename.lastPathComponent] ||
      [tokenFilename isEqualToString:@"."] || [tokenFilename isEqualToString:@".."])
  {
    if (error)
      *error = [NSError errorWithDomain:NSPOSIXErrorDomain code:EINVAL userInfo:nil];
    return nil;
  }
  const int listener = socket(AF_INET, SOCK_STREAM, 0);
  if (listener < 0)
  {
    if (error)
      *error = [NSError errorWithDomain:NSPOSIXErrorDomain code:errno userInfo:nil];
    return nil;
  }
  int reuse = 1;
  setsockopt(listener, SOL_SOCKET, SO_REUSEADDR, &reuse, sizeof(reuse));
  sockaddr_in address{};
  address.sin_family = AF_INET;
  address.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
  address.sin_port = htons(static_cast<uint16_t>(port));
  if (bind(listener, reinterpret_cast<sockaddr*>(&address), sizeof(address)) ||
      listen(listener, 16) || fcntl(listener, F_SETFL, O_NONBLOCK) < 0)
  {
    if (error)
      *error = [NSError errorWithDomain:NSPOSIXErrorDomain code:errno userInfo:nil];
    close(listener);
    return nil;
  }
  _endpoint = [NSString stringWithFormat:@"http://127.0.0.1:%ld/mcp", (long)port];
  _hosts = @[[NSString stringWithFormat:@"127.0.0.1:%ld", (long)port],
             [NSString stringWithFormat:@"localhost:%ld", (long)port]];
  _tools = [tools copy];
  _serverName = [serverName copy];
  _handler = [handler copy];
  _connections = dispatch_semaphore_create(12);
  NSString* folder = HarnessDirectory(@"PLUGIN_HARNESS_TOKEN_DIR");
  if (![[NSFileManager defaultManager] createDirectoryAtPath:folder withIntermediateDirectories:YES
                                                  attributes:nil error:error])
  {
    close(listener);
    return nil;
  }
  _tokenPath = [folder stringByAppendingPathComponent:tokenFilename];
  NSString* token = [NSUUID.UUID.UUIDString stringByAppendingString:NSUUID.UUID.UUIDString];
  if (!WriteToken(_tokenPath, token))
  {
    if (error)
      *error = [NSError errorWithDomain:NSPOSIXErrorDomain code:EIO userInfo:nil];
    close(listener);
    return nil;
  }
  _authorization = [@"Bearer " stringByAppendingString:token];
  _listener = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, listener, 0,
                                      dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0));
  dispatch_group_t closed = dispatch_group_create();
  _listenerClosed = closed;
  dispatch_group_enter(closed);
  __weak MCPServer* weakSelf = self;
  dispatch_source_set_event_handler(_listener, ^{
    [weakSelf acceptConnections:listener];
  });
  dispatch_source_set_cancel_handler(_listener, ^{
    close(listener);
    dispatch_group_leave(closed);
  });
  dispatch_resume(_listener);
  return self;
}

- (void)dealloc
{
  if (_listener)
    dispatch_source_cancel(_listener);
}

- (void)stop
{
  dispatch_source_cancel(_listener);
  // Wait for the socket to close so an immediate re-enable can bind the same port.
  dispatch_group_wait(_listenerClosed, DISPATCH_TIME_FOREVER);
}

- (void)acceptConnections:(int)listener
{
  while (!dispatch_source_testcancel(_listener))
  {
    const int connection = accept(listener, nullptr, nullptr);
    if (connection < 0)
      return;
    int yes = 1;
    timeval timeout{5, 0};
    setsockopt(connection, SOL_SOCKET, SO_NOSIGPIPE, &yes, sizeof(yes));
    setsockopt(connection, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof(timeout));
    setsockopt(connection, SOL_SOCKET, SO_SNDTIMEO, &timeout, sizeof(timeout));
    fcntl(connection, F_SETFL, 0);
    if (dispatch_semaphore_wait(_connections, DISPATCH_TIME_NOW))
    {
      close(connection);
      continue;
    }
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
      @autoreleasepool
      {
        [self handleConnection:connection];
        close(connection);
        dispatch_semaphore_signal(self->_connections);
      }
    });
  }
}

- (void)handleConnection:(int)socket
{
  if (dispatch_source_testcancel(_listener))
    return;
  NSMutableData* bytes = [NSMutableData data];
  NSData* delimiter = [@"\r\n\r\n" dataUsingEncoding:NSUTF8StringEncoding];
  NSRange separator{NSNotFound, 0};
  while (ReadTo(socket, bytes, kMaxHeader))
  {
    separator = [bytes rangeOfData:delimiter options:0 range:NSMakeRange(0, bytes.length)];
    if (separator.location != NSNotFound)
      break;
  }
  if (separator.location == NSNotFound)
    return Send(socket, 400, @"Bad Request");
  NSString* header = [[NSString alloc] initWithBytes:bytes.bytes length:separator.location encoding:NSASCIIStringEncoding];
  NSArray<NSString*>* lines = [header componentsSeparatedByString:@"\r\n"];
  NSArray<NSString*>* request = [lines.firstObject componentsSeparatedByString:@" "];
  if (request.count != 3 || ![request[2] isEqualToString:@"HTTP/1.1"])
    return Send(socket, 400, @"Bad Request");
  NSMutableDictionary<NSString*, NSString*>* headers = [NSMutableDictionary dictionary];
  for (NSUInteger i = 1; i < lines.count; ++i)
  {
    NSUInteger colon = [lines[i] rangeOfString:@":"].location;
    if (colon == NSNotFound)
      return Send(socket, 400, @"Bad Request");
    NSString* key = [lines[i] substringToIndex:colon].lowercaseString;
    if (headers[key])
      return Send(socket, 400, @"Bad Request");
    headers[key] = [[lines[i] substringFromIndex:colon + 1]
      stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
  }
  NSString* host = headers[@"host"].lowercaseString;
  NSString* origin = headers[@"origin"];
  if (![_hosts containsObject:host ?: @""] ||
      (origin && ![origin isEqualToString:[@"http://" stringByAppendingString:host]]))
    return Send(socket, 403, @"Forbidden");
  if (![request[1] isEqualToString:@"/mcp"])
    return Send(socket, 404, @"Not Found");
  if (!Authorized(headers[@"authorization"], _authorization))
    return Send(socket, 401, @"Unauthorized");
  if (![request[0] isEqualToString:@"POST"])
    return Send(socket, 405, @"Method Not Allowed");
  if (![[[headers[@"content-type"] componentsSeparatedByString:@";"].firstObject lowercaseString]
        isEqualToString:@"application/json"])
    return Send(socket, 415, @"Unsupported Media Type");
  NSString* version = headers[@"mcp-protocol-version"];
  if (version && ![Versions() containsObject:version])
    return Send(socket, 400, @"Bad Request");
  NSString* lengthString = headers[@"content-length"];
  long long length = lengthString.longLongValue;
  if (headers[@"transfer-encoding"] || length <= 0 ||
      ![lengthString isEqualToString:[@(length) stringValue]])
    return Send(socket, 400, @"Bad Request");
  if (length > kMaxBody)
    return Send(socket, 413, @"Content Too Large");
  NSUInteger start = NSMaxRange(separator);
  while (bytes.length < start + length)
    if (!ReadTo(socket, bytes, start + length))
      return Send(socket, 400, @"Bad Request");
  NSData* body = [bytes subdataWithRange:NSMakeRange(start, length)];
  NSError* parseError = nil;
  id rpc = [NSJSONSerialization JSONObjectWithData:body options:NSJSONReadingFragmentsAllowed error:&parseError];
  if (parseError)
    return Send(socket, 400, @"Bad Request", RPCError(nil, -32700, @"Invalid JSON"));
  if (![rpc isKindOfClass:NSDictionary.class] || ![rpc[@"jsonrpc"] isEqual:@"2.0"])
    return Send(socket, 400, @"Bad Request", RPCError(nil, -32600, @"Invalid JSON-RPC message"));
  NSString* method = rpc[@"method"];
  id requestID = rpc[@"id"];
  if (!method && (rpc[@"result"] || rpc[@"error"]))
    return Send(socket, 202, @"Accepted");
  if (![method isKindOfClass:NSString.class] ||
      (requestID && ![requestID isKindOfClass:NSNumber.class] && ![requestID isKindOfClass:NSString.class]))
    return Send(socket, 400, @"Bad Request", RPCError(nil, -32600, @"Invalid JSON-RPC request"));
  if (!requestID)
    return Send(socket, 202, @"Accepted");
  NSDictionary* params = rpc[@"params"] ?: @{};
  if (![params isKindOfClass:NSDictionary.class])
    return Send(socket, 200, @"OK", RPCError(requestID, -32602, @"Expected an object for params"));
  if ([method isEqualToString:@"initialize"])
  {
    NSString* preferred = params[@"protocolVersion"];
    NSString* selected = preferred && [Versions() containsObject:preferred] ? preferred : Versions().firstObject;
    return Send(socket, 200, @"OK", Result(requestID, @{@"protocolVersion": selected,
      @"serverInfo": @{@"name": _serverName, @"version": @"1.0.0"},
      @"capabilities": @{@"tools": @{}}}));
  }
  if ([method isEqualToString:@"ping"])
    return Send(socket, 200, @"OK", Result(requestID, @{}));
  if ([method isEqualToString:@"tools/list"])
    return Send(socket, 200, @"OK", Result(requestID, @{@"tools": _tools}));
  if (![method isEqualToString:@"tools/call"])
    return Send(socket, 200, @"OK", RPCError(requestID, -32601, @"Unknown method"));
  NSString* name = params[@"name"];
  NSDictionary* arguments = params[@"arguments"] ?: @{};
  NSDictionary* tool = nil;
  if ([name isKindOfClass:NSString.class])
    for (NSDictionary* candidate in _tools)
      if ([candidate[@"name"] isEqualToString:name])
      {
        tool = candidate;
        break;
      }
  if (!tool || ![arguments isKindOfClass:NSDictionary.class])
    return Send(socket, 200, @"OK", RPCError(requestID, -32602, @"Unknown tool or invalid arguments"));
  NSDictionary* schema = tool[@"inputSchema"];
  for (NSString* key in schema[@"required"])
    if (!arguments[key])
      return Send(socket, 200, @"OK", RPCError(requestID, -32602, [@"Missing argument: " stringByAppendingString:key]));
  if ([schema[@"additionalProperties"] isEqual:@NO])
    for (NSString* key in arguments)
      if (!schema[@"properties"][key])
        return Send(socket, 200, @"OK", RPCError(requestID, -32602, [@"Unknown argument: " stringByAppendingString:key]));
  dispatch_semaphore_t done = dispatch_semaphore_create(0);
  __block NSDictionary* result;
  dispatch_block_t invoke = ^{
    if (dispatch_source_testcancel(self->_listener))
    {
      result = ToolResult(nil, @"The MCP server is disabled.");
      dispatch_semaphore_signal(done);
      return;
    }
    self->_handler(name, arguments, ^(NSDictionary* data, NSString* error) {
      result = ToolResult(data, error);
      dispatch_semaphore_signal(done);
    });
  };
  if ([name hasPrefix:@"ui_"])
    MCPOnUIRunLoop(invoke);
  else
    dispatch_async(dispatch_get_main_queue(), invoke);
  dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);
  Send(socket, 200, @"OK", Result(requestID, result));
}
@end
