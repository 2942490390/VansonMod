#import "VMMCPServer.h"

#import "VMJSONRPC.h"
#import "VMAgentSettings.h"
#import "VMToolRegistry.h"

#include <arpa/inet.h>
#include <errno.h>
#include <netinet/in.h>
#include <poll.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <unistd.h>

static NSString *const VMMCPErrorDomain = @"com.vanson.mod.agent.mcp";

static const size_t kVMHTTPHeadCap = 16 * 1024;
static const size_t kVMHTTPBodyCap = 1024 * 1024;
static const NSTimeInterval kVMHTTPIOTimeout = 5.0;
static const NSInteger kVMHTTPMaxConnections = 8;
static NSString *const kVMMCPProtocolVersion = @"2025-11-25";

#pragma mark - Socket helpers

static BOOL VMReadAll(int fd, void *buffer, size_t length) {
  uint8_t *cursor = (uint8_t *)buffer;
  size_t remaining = length;
  while (remaining > 0) {
    ssize_t got = recv(fd, cursor, remaining, 0);
    if (got == 0) return NO;
    if (got < 0) {
      if (errno == EINTR) continue;
      return NO;
    }
    cursor += got;
    remaining -= (size_t)got;
  }
  return YES;
}

static BOOL VMWriteAll(int fd, const void *buffer, size_t length) {
  const uint8_t *cursor = (const uint8_t *)buffer;
  size_t remaining = length;
  while (remaining > 0) {
    ssize_t sent = send(fd, cursor, remaining, 0);
    if (sent <= 0) {
      if (sent < 0 && errno == EINTR) continue;
      return NO;
    }
    cursor += sent;
    remaining -= (size_t)sent;
  }
  return YES;
}

#pragma mark - HTTP helpers

static NSString *VMHTTPStatusText(int status) {
  switch (status) {
    case 200: return @"OK";
    case 202: return @"Accepted";
    case 204: return @"No Content";
    case 400: return @"Bad Request";
    case 401: return @"Unauthorized";
    case 403: return @"Forbidden";
    case 404: return @"Not Found";
    case 405: return @"Method Not Allowed";
    case 413: return @"Payload Too Large";
    case 415: return @"Unsupported Media Type";
    default: return @"Error";
  }
}

static NSData *VMHTTPResponseData(int status, NSData *body) {
  NSMutableString *head = [NSMutableString stringWithFormat:@"HTTP/1.1 %d %@\r\n", status, VMHTTPStatusText(status)];
  [head appendString:@"Content-Type: application/json\r\n"];
  [head appendFormat:@"Content-Length: %lu\r\n", (unsigned long)(body ? body.length : 0)];
  [head appendString:@"Connection: close\r\n"];
  [head appendString:@"Cache-Control: no-store\r\n"];
  [head appendString:@"\r\n"];
  NSMutableData *data = [[head dataUsingEncoding:NSUTF8StringEncoding] mutableCopy];
  if (body.length) [data appendData:body];
  return data;
}

static NSData *VMHTTPErrorData(int status, NSString *message) {
  NSDictionary *payload = @{@"error" : message ?: @""};
  NSData *body = [NSJSONSerialization dataWithJSONObject:payload options:0 error:NULL];
  return VMHTTPResponseData(status, body);
}

static BOOL VMConstantTimeEqual(NSString *lhs, NSString *rhs) {
  NSData *a = [lhs dataUsingEncoding:NSUTF8StringEncoding];
  NSData *b = [rhs dataUsingEncoding:NSUTF8StringEncoding];
  if (a.length != b.length) return NO;
  const uint8_t *pa = (const uint8_t *)a.bytes;
  const uint8_t *pb = (const uint8_t *)b.bytes;
  uint8_t diff = 0;
  for (NSUInteger i = 0; i < a.length; i++) diff |= (uint8_t)(pa[i] ^ pb[i]);
  return diff == 0;
}

#pragma mark - HTTP request model

@interface VMMCPHTTPRequest : NSObject
@property (nonatomic, copy) NSString *method;
@property (nonatomic, copy) NSString *path;
@property (nonatomic, copy) NSDictionary<NSString *, NSString *> *headers;
@property (nonatomic, strong) NSData *body;
@end

@implementation VMMCPHTTPRequest
@end

#pragma mark - VMMCPServer

@implementation VMMCPServer {
  int _listenFD;
  BOOL _runningFlag;
  int _boundPort;
  NSString *_token;
  NSString *_lastError;
  NSLock *_stateLock;
  dispatch_queue_t _acceptQueue;
  dispatch_queue_t _connectionQueue;
  dispatch_queue_t _rpcQueue;
  dispatch_semaphore_t _connectionGate;
}

+ (instancetype)shared {
  static VMMCPServer *instance;
  static dispatch_once_t onceToken;
  dispatch_once(&onceToken, ^{
    instance = [[VMMCPServer alloc] init];
  });
  return instance;
}

- (instancetype)init {
  self = [super init];
  if (self) {
    _listenFD = -1;
    _runningFlag = NO;
    _boundPort = 0;
    _stateLock = [[NSLock alloc] init];
    _acceptQueue = dispatch_queue_create("com.vanson.mod.agent.mcp.accept", DISPATCH_QUEUE_SERIAL);
    _connectionQueue = dispatch_queue_create("com.vanson.mod.agent.mcp.conn", DISPATCH_QUEUE_CONCURRENT);
    _rpcQueue = dispatch_queue_create("com.vanson.mod.agent.mcp.rpc", DISPATCH_QUEUE_SERIAL);
    _connectionGate = dispatch_semaphore_create(kVMHTTPMaxConnections);
  }
  return self;
}

#pragma mark - 状态

- (BOOL)isRunning {
  [_stateLock lock];
  BOOL running = _runningFlag;
  [_stateLock unlock];
  return running;
}

- (int)port {
  [_stateLock lock];
  int port = _boundPort;
  [_stateLock unlock];
  return port;
}

- (NSString *)lastError {
  [_stateLock lock];
  NSString *message = _lastError;
  [_stateLock unlock];
  return message;
}

- (void)vm_recordError:(NSString *)message {
  [_stateLock lock];
  _lastError = [message copy];
  [_stateLock unlock];
  NSLog(@"[VMMCPServer] %@", message ?: @"");
}

#pragma mark - 生命周期

- (void)startWithPort:(int)port token:(NSString *)token {
  if (self.isRunning) return;
  (void)token;  // Phase 8：token 统一由 Keychain 提供，参数保留仅为兼容既有调用
  NSString *effectiveToken = [self vm_effectiveToken];
  if (effectiveToken.length == 0) return;

  int boundPort = port;
  int fd = [self vm_listenSocketOnPort:port boundPort:&boundPort];
  if (fd < 0) return;

  [VMToolRegistry setup];
  [_stateLock lock];
  _listenFD = fd;
  _token = [effectiveToken copy];
  _boundPort = boundPort;
  _lastError = nil;
  _runningFlag = YES;
  [_stateLock unlock];
  dispatch_async(_acceptQueue, ^{
    [self vm_acceptLoop:fd];
  });
}

/// 返回可用 token；未开启或 Keychain 不可用时记录原因并返回 nil。
- (NSString *)vm_effectiveToken {
  VMAgentSettings *settings = [VMAgentSettings sharedSettings];
  if (!settings.mcpEnabled) {
    [self vm_recordError:@"MCP server is disabled in settings"];
    return nil;
  }
  NSString *token = settings.mcpBearerToken;
  if (token.length == 0) {
    [settings regenerateMCPToken];
    token = settings.mcpBearerToken;
  }
  if (token.length == 0) {
    [self vm_recordError:@"MCP bearer token is unavailable"];
    return nil;
  }
  return token;
}

/// 仅绑定 127.0.0.1；失败返回 -1 并记录 lastError。
- (int)vm_listenSocketOnPort:(int)port boundPort:(int *)boundPort {
  int fd = socket(AF_INET, SOCK_STREAM, 0);
  if (fd < 0) {
    [self vm_recordError:@"socket() failed"];
    return -1;
  }
  int reuse = 1;
  setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, sizeof(reuse));

  struct sockaddr_in address;
  memset(&address, 0, sizeof(address));
  address.sin_family = AF_INET;
  address.sin_port = htons((uint16_t)port);
  address.sin_addr.s_addr = htonl(INADDR_LOOPBACK);

  if (bind(fd, (struct sockaddr *)&address, sizeof(address)) != 0 || listen(fd, 16) != 0) {
    close(fd);
    [self vm_recordError:[NSString stringWithFormat:@"bind/listen failed on port %d (errno %d)", port, errno]];
    return -1;
  }
  socklen_t addressLength = sizeof(address);
  int actual = port;
  if (getsockname(fd, (struct sockaddr *)&address, &addressLength) == 0) {
    actual = ntohs(address.sin_port);
  }
  if (boundPort) *boundPort = actual;
  return fd;
}

- (void)stop {
  [_stateLock lock];
  BOOL running = _runningFlag;
  _runningFlag = NO;
  int fd = _listenFD;
  [_stateLock unlock];
  if (!running) return;
  if (fd >= 0) shutdown(fd, SHUT_RDWR);
}

#pragma mark - Accept

- (void)vm_acceptLoop:(int)listenFD {
  while (self.isRunning) {
    struct pollfd descriptor;
    descriptor.fd = listenFD;
    descriptor.events = POLLIN;
    descriptor.revents = 0;
    int ready = poll(&descriptor, 1, 200);
    if (ready <= 0) continue;
    if (!(descriptor.revents & POLLIN)) continue;
    int client = accept(listenFD, NULL, NULL);
    if (client < 0) continue;
    if (dispatch_semaphore_wait(_connectionGate, DISPATCH_TIME_NOW) != 0) {
      close(client);
      continue;
    }
    dispatch_async(_connectionQueue, ^{
      [self vm_handleClient:client];
      dispatch_semaphore_signal(self->_connectionGate);
    });
  }
  close(listenFD);
  [_stateLock lock];
  if (_listenFD == listenFD) _listenFD = -1;
  [_stateLock unlock];
}

- (void)vm_handleClient:(int)fd {
  struct timeval timeout;
  timeout.tv_sec = (time_t)kVMHTTPIOTimeout;
  timeout.tv_usec = 0;
  setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof(timeout));
  setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, sizeof(timeout));

  NSData *response = nil;
  @autoreleasepool {
    NSError *error = nil;
    VMMCPHTTPRequest *request = [self vm_readRequestFrom:fd error:&error];
    if (request) {
      response = [self vm_responseForRequest:request];
    } else if (error.code == 413) {
      response = VMHTTPErrorData(413, @"payload too large");
    } else {
      response = VMHTTPErrorData(400, @"bad request");
    }
  }
  if (response.length) VMWriteAll(fd, response.bytes, response.length);
  close(fd);
}

#pragma mark - 请求读取

- (VMMCPHTTPRequest *)vm_readRequestFrom:(int)fd error:(NSError **)err {
  NSData *leftover = nil;
  NSData *head = [self vm_readHeadFrom:fd leftover:&leftover error:err];
  if (!head) return nil;
  VMMCPHTTPRequest *request = [self vm_parseHead:head error:err];
  if (!request) return nil;

  NSInteger contentLength = [request.headers[@"content-length"] integerValue];
  if (contentLength < 0) {
    if (err) *err = [NSError errorWithDomain:VMMCPErrorDomain code:400 userInfo:nil];
    return nil;
  }
  if ((NSUInteger)contentLength > kVMHTTPBodyCap) {
    if (err) *err = [NSError errorWithDomain:VMMCPErrorDomain code:413 userInfo:nil];
    return nil;
  }
  if (contentLength == 0) return request;

  NSUInteger expected = (NSUInteger)contentLength;
  NSMutableData *body = [NSMutableData dataWithCapacity:expected];
  if (leftover.length) {
    NSUInteger take = MIN(leftover.length, expected);
    [body appendData:[leftover subdataWithRange:NSMakeRange(0, take)]];
  }
  NSUInteger remaining = expected - body.length;
  if (remaining > 0) {
    NSMutableData *tail = [NSMutableData dataWithLength:remaining];
    if (!VMReadAll(fd, tail.mutableBytes, (size_t)remaining)) {
      if (err) *err = [NSError errorWithDomain:VMMCPErrorDomain code:400 userInfo:nil];
      return nil;
    }
    [body appendData:tail];
  }
  request.body = body;
  return request;
}

- (NSData *)vm_readHeadFrom:(int)fd leftover:(NSData **)leftover error:(NSError **)err {
  static const uint8_t terminatorBytes[4] = {0x0D, 0x0A, 0x0D, 0x0A};
  NSData *marker = [NSData dataWithBytes:terminatorBytes length:4];
  NSMutableData *buffer = [NSMutableData data];
  uint8_t chunk[2048];

  while (buffer.length <= kVMHTTPHeadCap) {
    NSRange found = [buffer rangeOfData:marker options:0 range:NSMakeRange(0, buffer.length)];
    if (found.location != NSNotFound) {
      NSUInteger headEnd = found.location + found.length;
      if (leftover) {
        NSRange rest = NSMakeRange(headEnd, buffer.length - headEnd);
        *leftover = rest.length ? [buffer subdataWithRange:rest] : [NSData data];
      }
      return [buffer subdataWithRange:NSMakeRange(0, headEnd)];
    }
    ssize_t got = recv(fd, chunk, sizeof(chunk), 0);
    if (got <= 0) break;
    [buffer appendBytes:chunk length:(NSUInteger)got];
  }
  if (err) {
    NSInteger code = buffer.length > kVMHTTPHeadCap ? 413 : 400;
    *err = [NSError errorWithDomain:VMMCPErrorDomain code:code userInfo:nil];
  }
  return nil;
}

- (VMMCPHTTPRequest *)vm_parseHead:(NSData *)head error:(NSError **)err {
  NSString *text = [[NSString alloc] initWithData:head encoding:NSUTF8StringEncoding];
  if (text.length == 0) {
    if (err) *err = [NSError errorWithDomain:VMMCPErrorDomain code:400 userInfo:nil];
    return nil;
  }
  NSArray<NSString *> *lines = [text componentsSeparatedByString:@"\r\n"];
  NSArray<NSString *> *requestLine = [lines.firstObject componentsSeparatedByString:@" "];
  if (requestLine.count < 2) {
    if (err) *err = [NSError errorWithDomain:VMMCPErrorDomain code:400 userInfo:nil];
    return nil;
  }

  VMMCPHTTPRequest *request = [[VMMCPHTTPRequest alloc] init];
  request.method = [requestLine[0] uppercaseString];
  request.path = [requestLine[1] componentsSeparatedByString:@"?"].firstObject;
  NSMutableDictionary<NSString *, NSString *> *headers = [NSMutableDictionary dictionary];
  for (NSUInteger index = 1; index < lines.count; index++) {
    NSString *line = lines[index];
    if (line.length == 0) break;
    NSRange colon = [line rangeOfString:@":"];
    if (colon.location == NSNotFound) continue;
    NSString *key = [[line substringToIndex:colon.location] lowercaseString];
    NSString *value = [[line substringFromIndex:colon.location + 1]
        stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
    if (key.length) headers[key] = value;
  }
  request.headers = headers;
  return request;
}

#pragma mark - 路由与鉴权

- (NSData *)vm_responseForRequest:(VMMCPHTTPRequest *)request {
  if (![request.method isEqualToString:@"POST"]) return VMHTTPErrorData(405, @"only POST /mcp is supported");
  if (![request.path isEqualToString:@"/mcp"]) return VMHTTPErrorData(404, @"not found");
  if (![self vm_isOriginAllowed:request.headers[@"origin"]]) return VMHTTPErrorData(403, @"origin rejected");
  if (![self vm_isAuthorized:request.headers[@"authorization"]]) return VMHTTPErrorData(401, @"unauthorized");
  NSString *contentType = [request.headers[@"content-type"] lowercaseString];
  if (contentType.length && ![contentType hasPrefix:@"application/json"]) {
    return VMHTTPErrorData(415, @"unsupported media type");
  }
  if (request.body.length == 0) return VMHTTPErrorData(400, @"empty body");
  return [self vm_handleRPCBody:request.body];
}

- (BOOL)vm_isAuthorized:(NSString *)header {
  if (![header isKindOfClass:[NSString class]]) return NO;
  NSString *prefix = @"Bearer ";
  if (![header hasPrefix:prefix]) return NO;
  NSString *presented = [header substringFromIndex:prefix.length];
  NSString *expected = [VMAgentSettings sharedSettings].mcpBearerToken;
  if (expected.length == 0) {
    [_stateLock lock];
    expected = _token;
    [_stateLock unlock];
  }
  if (expected.length == 0) return NO;
  return VMConstantTimeEqual(presented, expected);
}

- (BOOL)vm_isOriginAllowed:(NSString *)origin {
  if (origin.length == 0) return YES;  // 非浏览器客户端不带 Origin
  NSURL *url = [NSURL URLWithString:origin];
  if (!url) return NO;
  NSString *scheme = url.scheme.lowercaseString;
  if (![scheme isEqualToString:@"http"] && ![scheme isEqualToString:@"https"]) return NO;
  NSString *host = url.host.lowercaseString;
  return [host isEqualToString:@"127.0.0.1"] || [host isEqualToString:@"localhost"];
}

#pragma mark - JSON-RPC 处理

- (NSData *)vm_handleRPCBody:(NSData *)body {
  __block NSData *response = nil;
  dispatch_sync(_rpcQueue, ^{
    response = [self vm_processRPCData:body];
  });
  return response;
}

- (NSData *)vm_processRPCData:(NSData *)body {
  NSError *parseError = nil;
  VMJSONRPCRequest *request = [VMJSONRPC requestFromData:body error:&parseError];
  if (!request) {
    NSInteger code = parseError.code != 0 ? parseError.code : VMJSONRPCErrorInvalidRequest;
    NSData *payload = [VMJSONRPC responseWithId:nil
                                          code:code
                                       message:parseError.localizedDescription ?: @"invalid request"
                                          data:nil];
    return VMHTTPResponseData(200, payload);
  }
  if (request.isNotification) return VMHTTPResponseData(202, nil);

  NSError *methodError = nil;
  NSDictionary *result = [self vm_resultForMethod:request.method params:request.params error:&methodError];
  if (!result) {
    NSInteger code = methodError.code != 0 ? methodError.code : VMJSONRPCErrorInternal;
    NSData *payload = [VMJSONRPC responseWithId:request.identifier
                                          code:code
                                       message:methodError.localizedDescription ?: @"method failed"
                                          data:nil];
    return VMHTTPResponseData(200, payload);
  }
  NSData *payload = [VMJSONRPC responseWithId:request.identifier result:result];
  return VMHTTPResponseData(200, payload);
}

- (NSDictionary *)vm_resultForMethod:(NSString *)method
                              params:(NSDictionary *)params
                               error:(NSError **)err {
  if ([method isEqualToString:@"initialize"]) return [self vm_initializeResult];
  if ([method isEqualToString:@"ping"]) return @{};
  if ([method isEqualToString:@"tools/list"]) return @{@"tools" : [self vm_toolDescriptors]};
  if ([method isEqualToString:@"tools/call"]) return [self vm_callToolResult:params];

  if (err) {
    *err = [NSError errorWithDomain:VMJSONRPCErrorDomain
                               code:VMJSONRPCErrorMethodNotFound
                           userInfo:@{NSLocalizedDescriptionKey :
                                        [NSString stringWithFormat:@"unknown method: %@", method]}];
  }
  return nil;
}

- (NSDictionary *)vm_initializeResult {
  NSString *version = [[NSBundle mainBundle] objectForInfoDictionaryKey:@"CFBundleShortVersionString"];
  return @{@"protocolVersion" : kVMMCPProtocolVersion,
           @"capabilities" : @{@"tools" : @{@"listChanged" : @NO}},
           @"serverInfo" : @{@"name" : @"VansonMod", @"version" : version ?: @"unknown"}};
}

- (NSArray<NSDictionary *> *)vm_toolDescriptors {
  NSArray<NSDictionary *> *tools = [[VMToolRegistry shared] listTools];
  NSMutableArray<NSDictionary *> *out = [NSMutableArray arrayWithCapacity:tools.count];
  for (NSDictionary *tool in tools) {
    [out addObject:@{@"name" : tool[@"name"] ?: @"",
                     @"description" : tool[@"description"] ?: @"",
                     @"inputSchema" : tool[@"input_schema"] ?: @{},
                     @"annotations" : tool[@"annotations"] ?: @{}}];
  }
  return out;
}

- (NSDictionary *)vm_callToolResult:(NSDictionary *)params {
  NSString *name = params[@"name"];
  id arguments = params[@"arguments"];
  if (![name isKindOfClass:[NSString class]] || name.length == 0) {
    return [self vm_toolErrorResult:@"tools/call requires a tool name"];
  }
  if (arguments && ![arguments isKindOfClass:[NSDictionary class]]) {
    return [self vm_toolErrorResult:@"arguments must be an object"];
  }

  NSError *error = nil;
  id value = [[VMToolRegistry shared] callTool:name args:arguments error:&error];
  if (error) return [self vm_toolErrorResult:error.localizedDescription ?: @"tool call failed"];

  NSData *json = [NSJSONSerialization dataWithJSONObject:(value ?: @{}) options:0 error:NULL];
  NSString *text = json ? [[NSString alloc] initWithData:json encoding:NSUTF8StringEncoding] : @"{}";
  return @{@"content" : @[ @{@"type" : @"text", @"text" : text ?: @"{}"} ],
           @"isError" : @NO};
}

- (NSDictionary *)vm_toolErrorResult:(NSString *)message {
  return @{@"content" : @[ @{@"type" : @"text", @"text" : message ?: @"error"} ],
           @"isError" : @YES};
}

@end
