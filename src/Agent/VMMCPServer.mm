#import "VMMCPServer.h"

#import "VMAgentSettings.h"
#import "VMDesktopLog.h"
#import "VMJSONRPC.h"
#import "VMLANAddress.h"
#import "VMMCPProtocol.h"
#import "VMToolRegistry.h"

#include <arpa/inet.h>
#include <errno.h>
#include <float.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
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

static const NSUInteger kVMProtocolSessionLimit = 64;
static const NSTimeInterval kVMProtocolSessionTTL = 30 * 60;
static NSString *const kVMMCPProtocolHeaderKey = @"mcp-protocol-version";
static NSString *const kVMMCPSessionHeaderKey = @"mcp-session-id";
/// NSError.userInfo 中携带 JSON-RPC error.data 的键（用于 initialize 版本不支持的 supported 列表）。
static NSString *const VMMCPErrorDataKey = @"VMMCPErrorData";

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

static NSData *VMHTTPResponseDataWithHeaders(int status,
                                             NSData *body,
                                             NSString *contentType,
                                             NSDictionary<NSString *, NSString *> *extraHeaders) {
  NSMutableString *head = [NSMutableString stringWithFormat:@"HTTP/1.1 %d %@\r\n", status, VMHTTPStatusText(status)];
  [head appendFormat:@"Content-Type: %@\r\n", contentType.length ? contentType : @"application/json"];
  [head appendFormat:@"Content-Length: %lu\r\n", (unsigned long)(body ? body.length : 0)];
  [head appendString:@"Connection: close\r\n"];
  [head appendString:@"Cache-Control: no-store\r\n"];
  for (NSString *key in extraHeaders.allKeys) {
    id value = extraHeaders[key];
    if (![key isKindOfClass:[NSString class]] || ![value isKindOfClass:[NSString class]]) continue;
    [head appendFormat:@"%@: %@\r\n", key, value];
  }
  [head appendString:@"\r\n"];
  NSMutableData *data = [[head dataUsingEncoding:NSUTF8StringEncoding] mutableCopy];
  if (body.length) [data appendData:body];
  return data;
}

static NSData *VMHTTPResponseData(int status, NSData *body) {
  return VMHTTPResponseDataWithHeaders(status, body, @"application/json", nil);
}

static NSData *VMHTTPJSONResponseData(int status,
                                      NSData *body,
                                      NSDictionary<NSString *, NSString *> *extraHeaders) {
  return VMHTTPResponseDataWithHeaders(status, body, @"application/json", extraHeaders);
}

static NSData *VMHTTPSSEResponseData(int status,
                                     NSData *jsonBody,
                                     NSDictionary<NSString *, NSString *> *extraHeaders) {
  NSString *text = nil;
  if (jsonBody.length) {
    text = [[NSString alloc] initWithData:jsonBody encoding:NSUTF8StringEncoding];
  }
  if (text.length == 0) text = @"{}";
  NSString *sse = [NSString stringWithFormat:@"event: message\ndata: %@\n\n", text];
  NSData *sseData = [sse dataUsingEncoding:NSUTF8StringEncoding];
  return VMHTTPResponseDataWithHeaders(status, sseData, @"text/event-stream", extraHeaders);
}

static NSData *VMHTTPErrorData(int status, NSString *message) {
  NSDictionary *payload = @{@"error" : message ?: @""};
  NSData *body = [NSJSONSerialization dataWithJSONObject:payload options:0 error:NULL];
  return VMHTTPResponseData(status, body);
}

/// 解析 Accept 中的 media range 与 q 值：显式包含 text/event-stream 且 q>0 时优先返回 SSE
/// （即使同时列出 application/json）；仅 application/json、*/*、缺失 Accept 或 text/event-stream;q=0 时返回单 JSON。
static BOOL VMAcceptIncludesEventStream(NSString *accept) {
  if (![accept isKindOfClass:[NSString class]] || accept.length == 0) return NO;
  for (NSString *rawItem in [accept componentsSeparatedByString:@","]) {
    NSString *item = [rawItem stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (item.length == 0) continue;
    NSArray<NSString *> *segments = [item componentsSeparatedByString:@";"];
    NSString *mediaType = [[segments.firstObject stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]] lowercaseString];
    if (![mediaType isEqualToString:@"text/event-stream"]) continue;
    BOOL acceptable = YES;
    for (NSUInteger index = 1; index < segments.count; index++) {
      NSString *param = [[segments[index] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]] lowercaseString];
      if (![param hasPrefix:@"q="]) continue;
      double q = [[param substringFromIndex:2] doubleValue];
      if (q <= 0.0) acceptable = NO;
      break;
    }
    if (acceptable) return YES;
  }
  return NO;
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

#pragma mark - 协议版本会话模型

@interface VMMCPSession : NSObject
@property (nonatomic, copy) NSString *identifier;
@property (nonatomic, copy) NSString *protocolVersion;
@property (nonatomic, assign) NSTimeInterval lastUsed;
@end

@implementation VMMCPSession
@end

#pragma mark - VMMCPServer

@implementation VMMCPServer {
  int _listenFD;
  BOOL _runningFlag;
  int _boundPort;
  NSString *_lastError;
  uint64_t _requestCount;
  NSLock *_stateLock;
  dispatch_queue_t _acceptQueue;
  dispatch_queue_t _connectionQueue;
  dispatch_queue_t _rpcQueue;
  dispatch_semaphore_t _connectionGate;
  dispatch_semaphore_t _acceptDone;
  NSMutableSet<NSNumber *> *_clientFDs;
  NSLock *_sessionLock;
  NSMutableDictionary<NSString *, VMMCPSession *> *_sessions;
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
    _requestCount = 0;
    _stateLock = [[NSLock alloc] init];
    _acceptQueue = dispatch_queue_create("com.vanson.mod.agent.mcp.accept", DISPATCH_QUEUE_SERIAL);
    _connectionQueue = dispatch_queue_create("com.vanson.mod.agent.mcp.conn", DISPATCH_QUEUE_CONCURRENT);
    _rpcQueue = dispatch_queue_create("com.vanson.mod.agent.mcp.rpc", DISPATCH_QUEUE_SERIAL);
    _connectionGate = dispatch_semaphore_create(kVMHTTPMaxConnections);
    _clientFDs = [NSMutableSet set];
    _sessionLock = [[NSLock alloc] init];
    _sessions = [NSMutableDictionary dictionary];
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

- (uint64_t)requestCount {
  [_stateLock lock];
  uint64_t count = _requestCount;
  [_stateLock unlock];
  return count;
}

- (void)vm_recordError:(NSString *)message {
  [_stateLock lock];
  _lastError = [message copy];
  [_stateLock unlock];
  [[VMDesktopLog shared] logChannel:@"MCP" format:@"错误：%@", message ?: @""];
}

- (uint64_t)vm_incrementRequestCount {
  [_stateLock lock];
  _requestCount++;
  uint64_t value = _requestCount;
  [_stateLock unlock];
  return value;
}

#pragma mark - 生命周期

- (void)startWithPort:(int)port token:(NSString *)token {
  if (port <= 0 || port > 65535) {
    [self vm_recordError:[NSString stringWithFormat:@"invalid port %d", port]];
    return;
  }
  if (self.isRunning) return;
  (void)token;
  VMAgentSettings *settings = [VMAgentSettings sharedSettings];
  if (!settings.mcpEnabled) {
    [self vm_recordError:@"MCP server is disabled in settings"];
    return;
  }
  // Bearer 开启时要求可用 Token；关闭时跳过 Keychain 读取/生成，允许无 Token 启动（绝不写入空 Token）。
  if (settings.mcpBearerAuthEnabled) {
    NSString *effectiveToken = [self vm_effectiveToken];
    if (effectiveToken.length == 0) return;
  }

  BOOL loopbackOnly = settings.mcpLoopbackOnly;
  int boundPort = port;
  int fd = [self vm_listenSocketOnPort:port loopbackOnly:loopbackOnly boundPort:&boundPort];
  if (fd < 0) return;

  [VMToolRegistry setup];
  [_stateLock lock];
  _listenFD = fd;
  _boundPort = boundPort;
  _lastError = nil;
  _runningFlag = YES;
  _requestCount = 0;
  _acceptDone = dispatch_semaphore_create(0);
  [_clientFDs removeAllObjects];
  [_stateLock unlock];
  [self vm_clearSessions];

  NSString *defaultVersion = settings.mcpProtocolVersion;
  NSString *bindHost = loopbackOnly ? @"127.0.0.1" : @"0.0.0.0";
  [[VMDesktopLog shared] logChannel:@"MCP"
                             format:@"协作服务已启动 http://%@:%d/mcp · 支持 MCP %@（默认 %@）· %@",
                                    bindHost, boundPort, [VMMCPProtocol supportedVersionsDescription], defaultVersion,
                                    loopbackOnly ? @"仅限本机回环" : @"LAN 已开启（Origin 仅允许本机 LAN IP）"];
  int listenFD = fd;
  dispatch_async(_acceptQueue, ^{
    [self vm_acceptLoop:listenFD];
  });
}

/// 返回可用 token；Bearer 开启但 Keychain 不可用时记录原因并返回 nil（关闭鉴权路径不会调用）。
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

/// loopbackOnly=YES 绑定 127.0.0.1；NO 绑定 0.0.0.0（LAN）；失败返回 -1 并记录 lastError。
- (int)vm_listenSocketOnPort:(int)port loopbackOnly:(BOOL)loopbackOnly boundPort:(int *)boundPort {
  NSString *bindHost = loopbackOnly ? @"127.0.0.1" : @"0.0.0.0";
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
  address.sin_addr.s_addr = htonl(loopbackOnly ? INADDR_LOOPBACK : INADDR_ANY);

  if (bind(fd, (struct sockaddr *)&address, sizeof(address)) != 0 || listen(fd, 16) != 0) {
    int savedErrno = errno;
    close(fd);
    [self vm_recordError:[NSString stringWithFormat:@"bind/listen failed on %@:%d (errno %d)",
                                                    bindHost, port, savedErrno]];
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
  if (!_runningFlag) {
    [_stateLock unlock];
    return;
  }
  _runningFlag = NO;
  int fd = _listenFD;
  NSArray<NSNumber *> *clients = _clientFDs.allObjects;
  dispatch_semaphore_t done = _acceptDone;
  [_stateLock unlock];
  [self vm_clearSessions];

  if (fd >= 0) shutdown(fd, SHUT_RDWR);
  for (NSNumber *client in clients) {
    shutdown(client.intValue, SHUT_RDWR);
  }
  // 等待 accept 循环真正 close 监听 fd 后再返回，避免改端口立即重启时 bind 竞态。
  if (done) {
    dispatch_time_t deadline = dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC));
    dispatch_semaphore_wait(done, deadline);
  }
  [[VMDesktopLog shared] logChannel:@"MCP" format:@"协作服务已停止"];
}

#pragma mark - 协议版本会话（线程安全，有界 LRU + TTL）

- (void)vm_purgeExpiredSessionsLocked:(NSTimeInterval)now {
  NSMutableArray<NSString *> *expired = [NSMutableArray array];
  for (NSString *key in _sessions) {
    VMMCPSession *session = _sessions[key];
    if (now - session.lastUsed > kVMProtocolSessionTTL) [expired addObject:key];
  }
  if (expired.count > 0) [_sessions removeObjectsForKeys:expired];
}

- (void)vm_clearSessions {
  [_sessionLock lock];
  [_sessions removeAllObjects];
  [_sessionLock unlock];
}

- (NSString *)vm_createSessionWithProtocolVersion:(NSString *)version {
  NSString *identifier = [NSUUID UUID].UUIDString;
  NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
  [_sessionLock lock];
  [self vm_purgeExpiredSessionsLocked:now];
  if (_sessions.count >= kVMProtocolSessionLimit) {
    NSString *oldestKey = nil;
    NSTimeInterval oldestTime = DBL_MAX;
    for (NSString *key in _sessions) {
      VMMCPSession *session = _sessions[key];
      if (oldestKey == nil || session.lastUsed < oldestTime) {
        oldestKey = key;
        oldestTime = session.lastUsed;
      }
    }
    if (oldestKey) [_sessions removeObjectForKey:oldestKey];
  }
  VMMCPSession *session = [[VMMCPSession alloc] init];
  session.identifier = identifier;
  session.protocolVersion = [VMMCPProtocol normalizedVersion:version];
  session.lastUsed = now;
  _sessions[identifier] = session;
  [_sessionLock unlock];
  return identifier;
}

/// 未知/过期/缺失会话返回 nil（不拒绝请求，调用方回退到请求头或设置默认值）。
- (NSString *)vm_protocolVersionForSessionID:(NSString *)sessionID {
  if (![sessionID isKindOfClass:[NSString class]] || sessionID.length == 0) return nil;
  NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
  [_sessionLock lock];
  [self vm_purgeExpiredSessionsLocked:now];
  VMMCPSession *session = _sessions[sessionID];
  NSString *version = nil;
  if (session) {
    session.lastUsed = now;
    version = session.protocolVersion;
  }
  [_sessionLock unlock];
  return version;
}

/// HTTP 400 协议头错误（JSON，永不套 SSE）。
- (NSData *)vm_protocolHeaderErrorResponseWithMessage:(NSString *)message
                                                header:(NSString *)header
                                      sessionVersion:(NSString *)sessionVersion {
  NSMutableDictionary *payload = [@{
    @"error" : message ?: @"protocol version error",
    @"supported" : [VMMCPProtocol supportedVersions],
  } mutableCopy];
  if (header.length > 0) payload[@"requested"] = header;
  if (sessionVersion.length > 0) payload[@"negotiated"] = sessionVersion;
  NSData *body = [NSJSONSerialization dataWithJSONObject:payload options:0 error:NULL];
  return VMHTTPJSONResponseData(400, body, nil);
}

/// 解析非 initialize 请求的有效协议版本；头校验失败返回 nil 并给出 HTTP 400 响应体。
/// 规则：
/// - 已知会话且协商版本为 2024-11-05：忽略 MCP-Protocol-Version 头；
/// - 已知会话且协商版本为 2025-06-18/2025-11-25：头缺失宽容回退会话版本（兼容策略）；头未知返回 400；头与会话不一致返回 400；
/// - 无/未知会话：头存在则必须受支持（未知 400），否则回退设置默认版本。
- (NSString *)vm_activeProtocolVersionForHeaders:(NSDictionary<NSString *, NSString *> *)headers
                                errorResponseData:(NSData **)outErrorResponse {
  NSString *sessionID = headers[kVMMCPSessionHeaderKey];
  NSString *sessionVersion = [self vm_protocolVersionForSessionID:sessionID];
  NSString *rawHeader = headers[kVMMCPProtocolHeaderKey];
  NSString *header = [rawHeader isKindOfClass:[NSString class]]
                         ? [rawHeader stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]]
                         : @"";

  if (sessionVersion.length > 0) {
    if ([sessionVersion isEqualToString:VMMCPProtocolVersion20241105]) {
      return sessionVersion;
    }
    if (header.length == 0) {
      return sessionVersion;
    }
    if (![VMMCPProtocol isSupportedVersion:header]) {
      if (outErrorResponse) {
        *outErrorResponse = [self vm_protocolHeaderErrorResponseWithMessage:
            [NSString stringWithFormat:@"Unsupported MCP-Protocol-Version header: %@ (supported: %@)",
                                       header, [VMMCPProtocol supportedVersionsDescription]]
                                                                       header:header
                                                             sessionVersion:sessionVersion];
      }
      return nil;
    }
    if (![header isEqualToString:sessionVersion]) {
      if (outErrorResponse) {
        *outErrorResponse = [self vm_protocolHeaderErrorResponseWithMessage:
            [NSString stringWithFormat:@"MCP-Protocol-Version header '%@' does not match negotiated session version '%@' (supported: %@)",
                                       header, sessionVersion, [VMMCPProtocol supportedVersionsDescription]]
                                                                       header:header
                                                             sessionVersion:sessionVersion];
      }
      return nil;
    }
    return sessionVersion;
  }

  if (header.length > 0) {
    if (![VMMCPProtocol isSupportedVersion:header]) {
      if (outErrorResponse) {
        *outErrorResponse = [self vm_protocolHeaderErrorResponseWithMessage:
            [NSString stringWithFormat:@"Unsupported MCP-Protocol-Version header: %@ (supported: %@)",
                                       header, [VMMCPProtocol supportedVersionsDescription]]
                                                                       header:header
                                                             sessionVersion:nil];
      }
      return nil;
    }
    return header;
  }
  return [VMMCPProtocol normalizedVersion:[VMAgentSettings sharedSettings].mcpProtocolVersion];
}

#pragma mark - Accept

- (void)vm_acceptLoop:(int)listenFD {
  while (self.isRunning) {
    struct pollfd descriptor;
    descriptor.fd = listenFD;
    descriptor.events = POLLIN;
    descriptor.revents = 0;
    int ready = poll(&descriptor, 1, 200);
    if (ready < 0) {
      if (errno == EINTR) continue;
      break;
    }
    if (ready == 0) continue;
    if (!(descriptor.revents & POLLIN)) {
      if (descriptor.revents & (POLLHUP | POLLERR | POLLNVAL)) break;
      continue;
    }
    int client = accept(listenFD, NULL, NULL);
    if (client < 0) {
      if (errno == EINTR) continue;
      if (!self.isRunning) break;
      continue;
    }
    if (!self.isRunning) {
      close(client);
      break;
    }
    if (dispatch_semaphore_wait(_connectionGate, DISPATCH_TIME_NOW) != 0) {
      close(client);
      continue;
    }
    int one = 1;
    setsockopt(client, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));
    setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
    [_stateLock lock];
    [_clientFDs addObject:@(client)];
    [_stateLock unlock];
    dispatch_async(_connectionQueue, ^{
      [self vm_handleClient:client];
      [_stateLock lock];
      [self->_clientFDs removeObject:@(client)];
      [_stateLock unlock];
      dispatch_semaphore_signal(self->_connectionGate);
    });
  }
  close(listenFD);
  [_stateLock lock];
  if (_listenFD == listenFD) _listenFD = -1;
  [_stateLock unlock];
  if (_acceptDone) {
    dispatch_semaphore_signal(_acceptDone);
  }
}

- (void)vm_handleClient:(int)fd {
  [[VMDesktopLog shared] logChannel:@"MCP" format:@"连接已建立 fd=%d", fd];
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
  [[VMDesktopLog shared] logChannel:@"MCP" format:@"连接关闭 fd=%d", fd];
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
  if (![request.path isEqualToString:@"/mcp"]) {
    [[VMDesktopLog shared] logChannel:@"MCP" format:@"拒绝请求 %@ %@ -> 404", request.method, request.path];
    return VMHTTPErrorData(404, @"not found");
  }
  if (![request.method isEqualToString:@"POST"]) {
    return VMHTTPErrorData(405, @"only POST /mcp is supported");
  }
  [self vm_incrementRequestCount];
  if (![self vm_isOriginAllowed:request.headers[@"origin"]]) {
    [[VMDesktopLog shared] logChannel:@"MCP" format:@"Origin 拒绝 403"];
    return VMHTTPErrorData(403, @"origin rejected");
  }
  if (![self vm_isAuthorized:request.headers[@"authorization"]]) {
    [[VMDesktopLog shared] logChannel:@"MCP" format:@"鉴权失败 401 (%@ %@)", request.method, request.path];
    return VMHTTPErrorData(401, @"unauthorized");
  }
  NSString *contentType = [request.headers[@"content-type"] lowercaseString];
  if (contentType.length && ![contentType hasPrefix:@"application/json"]) {
    return VMHTTPErrorData(415, @"unsupported media type");
  }
  if (request.body.length == 0) return VMHTTPErrorData(400, @"empty body");
  NSString *accept = request.headers[@"accept"] ?: @"";
  return [self vm_handleRPCBody:request.body accept:accept headers:request.headers];
}

- (BOOL)vm_isAuthorized:(NSString *)header {
  VMAgentSettings *settings = [VMAgentSettings sharedSettings];
  // Bearer 关闭：跳过 Authorization 校验且不读 Keychain；Origin 校验仍在其之前执行。
  if (!settings.mcpBearerAuthEnabled) return YES;
  if (![header isKindOfClass:[NSString class]]) return NO;
  NSString *prefix = @"Bearer ";
  if (![header hasPrefix:prefix]) return NO;
  NSString *presented = [header substringFromIndex:prefix.length];
  // 实时读 Keychain：Token 重新生成后旧 Token 立即失效，不做启动时 Token 回退。
  NSString *expected = settings.mcpBearerToken;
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
  if (host.length == 0) return NO;
  if ([host isEqualToString:@"127.0.0.1"] || [host isEqualToString:@"localhost"]) return YES;
  // LAN 开启：仅允许本机当前 LAN IP 作为 Origin；同网段其他 IP、公网 IP、域名一律 403。
  if (![VMAgentSettings sharedSettings].mcpLoopbackOnly) {
    return [VMLANAddress isLocalLANIPv4:host];
  }
  return NO;
}

#pragma mark - JSON-RPC 处理

- (NSData *)vm_handleRPCBody:(NSData *)body
                      accept:(NSString *)accept
                     headers:(NSDictionary<NSString *, NSString *> *)headers {
  __block NSData *response = nil;
  dispatch_sync(_rpcQueue, ^{
    response = [self vm_processRPCData:body accept:accept headers:headers];
  });
  return response;
}

- (NSData *)vm_httpResponseWithPayload:(NSData *)payload
                                status:(int)status
                                accept:(NSString *)accept
                           extraHeaders:(NSDictionary<NSString *, NSString *> *)extraHeaders {
  if (status == 200 && VMAcceptIncludesEventStream(accept)) {
    return VMHTTPSSEResponseData(status, payload, extraHeaders);
  }
  return VMHTTPJSONResponseData(status, payload, extraHeaders);
}

- (NSData *)vm_processRPCData:(NSData *)body
                       accept:(NSString *)accept
                      headers:(NSDictionary<NSString *, NSString *> *)headers {
  NSError *parseError = nil;
  VMJSONRPCRequest *request = [VMJSONRPC requestFromData:body error:&parseError];
  if (!request) {
    NSInteger code = parseError.code != 0 ? parseError.code : VMJSONRPCErrorInvalidRequest;
    NSData *payload = [VMJSONRPC responseWithId:nil
                                          code:code
                                       message:parseError.localizedDescription ?: @"invalid request"
                                          data:nil];
    return [self vm_httpResponseWithPayload:payload status:200 accept:accept extraHeaders:nil];
  }
  // JSON-RPC 通知与 notifications/* 一律 202 空响应（不进入协议头校验与业务分发）。
  if (request.isNotification || [request.method hasPrefix:@"notifications/"]) {
    return VMHTTPJSONResponseData(202, nil, nil);
  }

  if ([request.method isEqualToString:@"initialize"]) {
    NSString *negotiated = nil;
    NSError *initError = nil;
    NSDictionary *result = [self vm_initializeResultForParams:request.params
                                             negotiatedVersion:&negotiated
                                                         error:&initError];
    if (!result) {
      NSInteger code = initError.code != 0 ? initError.code : VMJSONRPCErrorInternal;
      id errorData = initError.userInfo[VMMCPErrorDataKey];
      NSData *payload = [VMJSONRPC responseWithId:request.identifier
                                            code:code
                                         message:initError.localizedDescription ?: @"initialize failed"
                                            data:errorData];
      [[VMDesktopLog shared] logChannel:@"MCP"
                                 format:@"initialize 被拒绝：%@",
                                        initError.localizedDescription ?: @"unknown error"];
      return [self vm_httpResponseWithPayload:payload status:200 accept:accept extraHeaders:nil];
    }
    NSString *sessionID = [self vm_createSessionWithProtocolVersion:negotiated];
    NSData *payload = [VMJSONRPC responseWithId:request.identifier result:result];
    id requestedRaw = request.params[@"protocolVersion"];
    NSString *requestedText = [requestedRaw isKindOfClass:[NSString class]] ? requestedRaw : @"(none)";
    [[VMDesktopLog shared] logChannel:@"MCP"
                               format:@"initialize requested=%@ negotiated=%@ default=%@ session=%@",
                                      requestedText, negotiated ?: @"?",
                                      [VMAgentSettings sharedSettings].mcpProtocolVersion, sessionID];
    return [self vm_httpResponseWithPayload:payload
                                     status:200
                                     accept:accept
                               extraHeaders:@{@"Mcp-Session-Id" : sessionID}];
  }

  NSData *protocolErrorResponse = nil;
  NSString *activeVersion = [self vm_activeProtocolVersionForHeaders:headers
                                                   errorResponseData:&protocolErrorResponse];
  if (activeVersion.length == 0) {
    [[VMDesktopLog shared] logChannel:@"MCP" format:@"协议版本头校验失败 400 (%@)", request.method];
    return protocolErrorResponse ?: VMHTTPErrorData(400, @"protocol version error");
  }

  NSError *methodError = nil;
  NSDictionary *result = [self vm_resultForMethod:request.method
                                           params:request.params
                                  protocolVersion:activeVersion
                                            error:&methodError];
  if (!result) {
    NSInteger code = methodError.code != 0 ? methodError.code : VMJSONRPCErrorInternal;
    NSData *payload = [VMJSONRPC responseWithId:request.identifier
                                          code:code
                                       message:methodError.localizedDescription ?: @"method failed"
                                          data:nil];
    return [self vm_httpResponseWithPayload:payload status:200 accept:accept extraHeaders:nil];
  }

  NSData *payload = [VMJSONRPC responseWithId:request.identifier result:result];
  return [self vm_httpResponseWithPayload:payload status:200 accept:accept extraHeaders:nil];
}

- (NSDictionary *)vm_resultForMethod:(NSString *)method
                              params:(NSDictionary *)params
                     protocolVersion:(NSString *)protocolVersion
                               error:(NSError **)err {
  if ([method isEqualToString:@"ping"]) return @{};
  if ([method isEqualToString:@"tools/list"]) return @{@"tools" : [self vm_toolDescriptors]};
  if ([method isEqualToString:@"tools/call"]) {
    NSError *callError = nil;
    NSDictionary *callResult = [self vm_callToolResult:params
                                       protocolVersion:protocolVersion
                                                 error:&callError];
    if (!callResult && err) *err = callError;
    return callResult;
  }

  if (err) {
    *err = [NSError errorWithDomain:VMJSONRPCErrorDomain
                               code:VMJSONRPCErrorMethodNotFound
                           userInfo:@{NSLocalizedDescriptionKey :
                                        [NSString stringWithFormat:@"unknown method: %@", method]}];
  }
  return nil;
}

/// initialize 协商：客户端未传 protocolVersion 时使用设置默认值；显式传入则必须命中支持列表，
/// 否则返回 -32602 + 支持版本列表（data.supported），绝不静默降级。
- (NSDictionary *)vm_initializeResultForParams:(NSDictionary *)params
                             negotiatedVersion:(NSString **)outNegotiated
                                         error:(NSError **)err {
  NSString *defaultVersion = [VMMCPProtocol normalizedVersion:[VMAgentSettings sharedSettings].mcpProtocolVersion];
  id rawRequested = params[@"protocolVersion"];
  NSString *requested = nil;
  BOOL hasRequested = (rawRequested != nil && rawRequested != [NSNull null]);
  if (hasRequested) {
    if (![rawRequested isKindOfClass:[NSString class]]) {
      if (err) {
        *err = [NSError errorWithDomain:VMJSONRPCErrorDomain
                                   code:VMJSONRPCErrorInvalidParams
                               userInfo:@{
                                 NSLocalizedDescriptionKey : [NSString stringWithFormat:
                                     @"protocolVersion must be a string (supported: %@)",
                                     [VMMCPProtocol supportedVersionsDescription]],
                                 VMMCPErrorDataKey : @{@"supported" : [VMMCPProtocol supportedVersions],
                                                       @"default" : defaultVersion},
                               }];
      }
      return nil;
    }
    requested = [(NSString *)rawRequested stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
  }

  NSString *negotiated = defaultVersion;
  if (hasRequested) {
    if ([VMMCPProtocol isSupportedVersion:requested]) {
      negotiated = requested;
    } else {
      if (err) {
        *err = [NSError errorWithDomain:VMJSONRPCErrorDomain
                                   code:VMJSONRPCErrorInvalidParams
                               userInfo:@{
                                 NSLocalizedDescriptionKey : [NSString stringWithFormat:
                                     @"Unsupported protocol version: %@ (supported: %@)",
                                     requested ?: @"", [VMMCPProtocol supportedVersionsDescription]],
                                 VMMCPErrorDataKey : @{@"requested" : requested ?: @"",
                                                       @"supported" : [VMMCPProtocol supportedVersions],
                                                       @"default" : defaultVersion},
                               }];
      }
      return nil;
    }
  }

  if (outNegotiated) *outNegotiated = negotiated;
  NSString *version = [[NSBundle mainBundle] objectForInfoDictionaryKey:@"CFBundleShortVersionString"];
  // 三版本统一 capabilities.tools.listChanged=false：无 server-initiated 推送通道；写闸门切换后重新 tools/list 即生效。
  return @{@"protocolVersion" : negotiated,
           @"capabilities" : @{@"tools" : @{@"listChanged" : @NO}},
           @"serverInfo" : @{@"name" : @"VansonMod", @"version" : version ?: @"unknown"}};
}

- (NSArray<NSDictionary *> *)vm_toolDescriptors {
  NSArray<NSDictionary *> *tools = [[VMToolRegistry shared] listMCPTools];
  NSMutableArray<NSDictionary *> *out = [NSMutableArray arrayWithCapacity:tools.count];
  for (NSDictionary *tool in tools) {
    [out addObject:@{@"name" : tool[@"name"] ?: @"",
                     @"description" : tool[@"description"] ?: @"",
                     @"inputSchema" : tool[@"input_schema"] ?: @{},
                     @"annotations" : tool[@"annotations"] ?: @{}}];
  }
  return out;
}

- (NSDictionary *)vm_callToolResult:(NSDictionary *)params
                    protocolVersion:(NSString *)protocolVersion
                              error:(NSError **)outError {
  NSString *name = params[@"name"];
  id arguments = params[@"arguments"];
  if (![name isKindOfClass:[NSString class]] || name.length == 0) {
    return [self vm_toolErrorResult:@"tools/call requires a tool name"];
  }
  if (arguments && ![arguments isKindOfClass:[NSDictionary class]]) {
    return [self vm_toolErrorResult:@"arguments must be an object"];
  }

  NSDictionary *callArgs = arguments ?: @{};
  NSTimeInterval start = [NSDate timeIntervalSinceReferenceDate];
  NSError *error = nil;
  id value = [[VMToolRegistry shared] callMCPTool:name args:callArgs error:&error];
  double durationMs = ([NSDate timeIntervalSinceReferenceDate] - start) * 1000.0;

  if (error) {
    if (error.code == VMToolRegistryErrorWriteDisabled) {
      [[VMDesktopLog shared] logChannel:@"MCP"
                                 format:@"写操作被拦截 tool=%@ (%.1fms)", name, durationMs];
    } else if (error.code == VMToolRegistryErrorUnknownTool &&
               [error.domain isEqualToString:VMToolRegistryErrorDomain]) {
      // 非 44 Pro 集合（含 6 个无 Pro 对应旧名）按 JSON-RPC -32601/Method not found 返回。
      [[VMDesktopLog shared] logChannel:@"MCP"
                                 format:@"工具不可用 tool=%@ (-32601)", name];
      if (outError) {
        *outError = [NSError errorWithDomain:VMJSONRPCErrorDomain
                                        code:VMJSONRPCErrorMethodNotFound
                                    userInfo:@{NSLocalizedDescriptionKey :
                                                 error.localizedDescription ?: @"Method not found"}];
      }
      return nil;
    } else {
      [[VMDesktopLog shared] logChannel:@"MCP"
                                 format:@"工具调用失败 tool=%@ (%.1fms): %@",
                                        name, durationMs, error.localizedDescription ?: @"error"];
    }
    return [self vm_toolErrorResult:error.localizedDescription ?: @"tool call failed"];
  }

  [[VMDesktopLog shared] logChannel:@"MCP"
                             format:@"工具调用 tool=%@ 成功 (%.1fms)", name, durationMs];
  id normalized = value ?: @{};
  if (![NSJSONSerialization isValidJSONObject:normalized]) {
    normalized = @{@"result" : [normalized description] ?: @""};
  }
  NSData *json = [NSJSONSerialization dataWithJSONObject:normalized options:0 error:NULL];
  NSString *text = json ? [[NSString alloc] initWithData:json encoding:NSUTF8StringEncoding] : @"{}";
  NSMutableDictionary *toolResult = [@{
    @"content" : @[ @{@"type" : @"text", @"text" : text ?: @"{}"} ],
    @"isError" : @NO,
  } mutableCopy];
  // 2025-06-18 起（含 2025-11-25）仅对 JSON 对象结果附加 structuredContent；数组/标量/错误结果不附加。
  if ([VMMCPProtocol versionSupportsStructuredContent:protocolVersion] &&
      [normalized isKindOfClass:[NSDictionary class]]) {
    toolResult[@"structuredContent"] = normalized;
  }
  return [toolResult copy];
}

- (NSDictionary *)vm_toolErrorResult:(NSString *)message {
  return @{@"content" : @[ @{@"type" : @"text", @"text" : message ?: @"error"} ],
           @"isError" : @YES};
}

@end
