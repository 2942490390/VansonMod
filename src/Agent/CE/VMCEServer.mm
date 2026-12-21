#import "VMCEServer.h"

#import "VMCESProtocol.h"
#import "VMCEServerAdapter.h"
#import "VMCESHandleTable.h"
#import "../VMAgentSettings.h"
#import "../VMDesktopLog.h"

#include <arpa/inet.h>
#include <errno.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <unistd.h>
#include <zlib.h>

static const NSTimeInterval kVMCESocketIOTimeout = 10.0;
static const NSInteger kVMCEMaxConnections = 8;
static const uint32_t kVMCEMaxReadSize = 64u * 1024u * 1024u;
static const uint32_t kVMCEMaxWriteSize = 16u * 1024u * 1024u;
static const uint32_t kVMCEMaxStringLength = 64u * 1024u;

#pragma mark - Socket helpers

static BOOL VMCEReadAll(int fd, void *buffer, size_t length) {
  if (length == 0) return YES;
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

static BOOL VMCESendAll(int fd, const void *buffer, size_t length) {
  if (length == 0) return YES;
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

static BOOL VMCESendInt32(int fd, int32_t value) {
  return VMCESendAll(fd, &value, sizeof(value));
}

static BOOL VMCESendUInt32(int fd, uint32_t value) {
  return VMCESendAll(fd, &value, sizeof(value));
}

static NSString *VMCEDescribeCommand(uint8_t command) {
  switch (command) {
    case CMD_GETVERSION: return @"GETVERSION";
    case CMD_CLOSECONNECTION: return @"CLOSECONNECTION";
    case CMD_TERMINATESERVER: return @"TERMINATESERVER";
    case CMD_OPENPROCESS: return @"OPENPROCESS";
    case CMD_CREATETOOLHELP32SNAPSHOT: return @"CREATETOOLHELP32SNAPSHOT";
    case CMD_PROCESS32FIRST: return @"PROCESS32FIRST";
    case CMD_PROCESS32NEXT: return @"PROCESS32NEXT";
    case CMD_CLOSEHANDLE: return @"CLOSEHANDLE";
    case CMD_VIRTUALQUERYEX: return @"VIRTUALQUERYEX";
    case CMD_READPROCESSMEMORY: return @"READPROCESSMEMORY";
    case CMD_WRITEPROCESSMEMORY: return @"WRITEPROCESSMEMORY";
    case CMD_STARTDEBUG: return @"STARTDEBUG";
    case CMD_STOPDEBUG: return @"STOPDEBUG";
    case CMD_WAITFORDEBUGEVENT: return @"WAITFORDEBUGEVENT";
    case CMD_CONTINUEFROMDEBUGEVENT: return @"CONTINUEFROMDEBUGEVENT";
    case CMD_SETBREAKPOINT: return @"SETBREAKPOINT";
    case CMD_REMOVEBREAKPOINT: return @"REMOVEBREAKPOINT";
    case CMD_SUSPENDTHREAD: return @"SUSPENDTHREAD";
    case CMD_RESUMETHREAD: return @"RESUMETHREAD";
    case CMD_GETTHREADCONTEXT: return @"GETTHREADCONTEXT";
    case CMD_SETTHREADCONTEXT: return @"SETTHREADCONTEXT";
    case CMD_GETARCHITECTURE: return @"GETARCHITECTURE";
    case CMD_MODULE32FIRST: return @"MODULE32FIRST";
    case CMD_MODULE32NEXT: return @"MODULE32NEXT";
    case CMD_GETSYMBOLLISTFROMFILE: return @"GETSYMBOLLISTFROMFILE";
    case CMD_LOADEXTENSION: return @"LOADEXTENSION";
    case CMD_VIRTUALQUERYEXFULL: return @"VIRTUALQUERYEXFULL";
    case CMD_GETREGIONINFO: return @"GETREGIONINFO";
    case CMD_GETABI: return @"GETABI";
    case CMD_SET_CONNECTION_NAME: return @"SET_CONNECTION_NAME";
    case CMD_CREATETOOLHELP32SNAPSHOTEX: return @"CREATETOOLHELP32SNAPSHOTEX";
    case CMD_CHANGEMEMORYPROTECTION: return @"CHANGEMEMORYPROTECTION";
    case CMD_GETOPTIONS: return @"GETOPTIONS";
    case CMD_GETCESERVERPATH: return @"GETCESERVERPATH";
    case CMD_ISANDROID: return @"ISANDROID";
    case CMD_AOBSCAN: return @"AOBSCAN";
    default: return [NSString stringWithFormat:@"CMD_%u", (unsigned)command];
  }
}

#pragma mark - Server

@interface VMCEServer ()
- (uint32_t)vm_createSnapshotWithFlags:(uint32_t)flags pid:(uint32_t)pid;
- (BOOL)vm_handleSnapshotEx:(CeCreateToolhelp32Snapshot)params fd:(int)fd;
- (BOOL)vm_sendModuleEntry:(VMCESModuleEntry *)entry fd:(int)fd;
- (BOOL)vm_sendCompressedMemory:(int)fd data:(NSData *)data compressFlag:(uint8_t)compressFlag;
@end

@implementation VMCEServer {
  int _listenFD;
  BOOL _runningFlag;
  int _boundPort;
  NSString *_lastError;
  uint64_t _requestCount;
  NSLock *_stateLock;
  dispatch_queue_t _acceptQueue;
  dispatch_queue_t _connectionQueue;
  dispatch_semaphore_t _connectionGate;
  dispatch_semaphore_t _acceptDone;
  dispatch_group_t _connectionGroup;
  NSMutableSet<NSNumber *> *_clientFDs;
}

+ (instancetype)shared {
  static VMCEServer *instance;
  static dispatch_once_t onceToken;
  dispatch_once(&onceToken, ^{
    instance = [[VMCEServer alloc] init];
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
    _acceptQueue = dispatch_queue_create("com.vanson.mod.agent.ce.accept", DISPATCH_QUEUE_SERIAL);
    _connectionQueue = dispatch_queue_create("com.vanson.mod.agent.ce.conn", DISPATCH_QUEUE_CONCURRENT);
    _connectionGate = dispatch_semaphore_create(kVMCEMaxConnections);
    _connectionGroup = dispatch_group_create();
    _clientFDs = [NSMutableSet set];
  }
  return self;
}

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
  [[VMDesktopLog shared] logChannel:@"CE" format:@"错误：%@", message ?: @""];
}

- (uint64_t)vm_nextRequestCount {
  [_stateLock lock];
  _requestCount++;
  uint64_t value = _requestCount;
  [_stateLock unlock];
  return value;
}

#pragma mark - Lifecycle

- (void)startWithPort:(int)port {
  if (port <= 0 || port > 65535) {
    [self vm_recordError:[NSString stringWithFormat:@"invalid port %d", port]];
    return;
  }
  [_stateLock lock];
  if (_runningFlag) {
    [_stateLock unlock];
    return;
  }

  BOOL loopbackOnly = [VMAgentSettings sharedSettings].ceLoopbackOnly;
  NSString *bindHost = loopbackOnly ? @"127.0.0.1" : @"0.0.0.0";
  int fd = socket(AF_INET, SOCK_STREAM, 0);
  if (fd < 0) {
    [_stateLock unlock];
    [self vm_recordError:@"socket() failed"];
    return;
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
    [_stateLock unlock];
    [self vm_recordError:[NSString stringWithFormat:@"bind/listen failed on %@:%d (errno %d)",
                                                    bindHost, port, savedErrno]];
    return;
  }
  socklen_t addressLength = sizeof(address);
  int actualPort = port;
  if (getsockname(fd, (struct sockaddr *)&address, &addressLength) == 0) {
    actualPort = ntohs(address.sin_port);
  }

  _listenFD = fd;
  _boundPort = actualPort;
  _lastError = nil;
  _runningFlag = YES;
  _requestCount = 0;
  _acceptDone = dispatch_semaphore_create(0);
  [_clientFDs removeAllObjects];
  [_stateLock unlock];

  [[VMDesktopLog shared] logChannel:@"CE"
                             format:@"调试服务已启动 监听 %@:%d · ceserver v6 · ARM64 · %@",
                                    bindHost, actualPort,
                                    loopbackOnly ? @"仅限 USB 本机" : @"LAN 已开启（无令牌校验，仅限可信网络）"];
  int listenFD = fd;
  dispatch_async(_acceptQueue, ^{
    [self vm_acceptLoop:listenFD];
  });
}

- (void)stop {
  [_stateLock lock];
  if (!_runningFlag) {
    [_stateLock unlock];
    return;
  }
  _runningFlag = NO;
  int listenFD = _listenFD;
  dispatch_semaphore_t done = _acceptDone;
  NSArray<NSNumber *> *clients = _clientFDs.allObjects;
  [_stateLock unlock];

  if (listenFD >= 0) shutdown(listenFD, SHUT_RDWR);
  for (NSNumber *client in clients) {
    shutdown(client.intValue, SHUT_RDWR);
  }
  if (done) {
    dispatch_time_t deadline = dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC));
    dispatch_semaphore_wait(done, deadline);
  }
  dispatch_time_t groupDeadline = dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC));
  dispatch_group_wait(_connectionGroup, groupDeadline);
  [[VMDesktopLog shared] logChannel:@"CE" format:@"调试服务已停止"];
}

#pragma mark - Accept / Connection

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
    struct timeval timeout;
    timeout.tv_sec = (time_t)kVMCESocketIOTimeout;
    timeout.tv_usec = 0;
    setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof(timeout));
    setsockopt(client, SOL_SOCKET, SO_SNDTIMEO, &timeout, sizeof(timeout));

    [_stateLock lock];
    [_clientFDs addObject:@(client)];
    [_stateLock unlock];

    dispatch_group_enter(_connectionGroup);
    dispatch_async(_connectionQueue, ^{
      @autoreleasepool {
        [self vm_handleConnection:client];
      }
      [_stateLock lock];
      [self->_clientFDs removeObject:@(client)];
      [_stateLock unlock];
      dispatch_group_leave(self->_connectionGroup);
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

- (void)vm_handleConnection:(int)fd {
  [[VMDesktopLog shared] logChannel:@"CE" format:@"客户端已连接 fd=%d", fd];
  uint64_t connectionCommands = 0;

  while (self.isRunning) {
    struct pollfd descriptor;
    descriptor.fd = fd;
    descriptor.events = POLLIN;
    descriptor.revents = 0;
    int ready = poll(&descriptor, 1, 200);
    if (ready < 0) {
      if (errno == EINTR) continue;
      break;
    }
    if (ready == 0) continue;
    if (descriptor.revents & (POLLHUP | POLLERR | POLLNVAL)) {
      if (!(descriptor.revents & POLLIN)) break;
    }
    if (!(descriptor.revents & POLLIN)) continue;

    uint8_t command = 0;
    ssize_t got = recv(fd, &command, 1, 0);
    if (got == 0) break;
    if (got < 0) {
      if (errno == EINTR) continue;
      if (errno == EAGAIN || errno == EWOULDBLOCK) continue;
      break;
    }
    [self vm_nextRequestCount];
    connectionCommands++;
    BOOL keepGoing = [self vm_dispatchCommand:command fd:fd];
    if (!keepGoing) break;
  }

  [_stateLock lock];
  [_clientFDs removeObject:@(fd)];
  [_stateLock unlock];
  shutdown(fd, SHUT_RDWR);
  close(fd);
  [[VMDesktopLog shared] logChannel:@"CE"
                             format:@"连接断开 fd=%d 本次命令=%llu 累计命令=%llu",
                                    fd, (unsigned long long)connectionCommands,
                                    (unsigned long long)self.requestCount];
}

#pragma mark - Dispatch

- (BOOL)vm_dispatchCommand:(uint8_t)command fd:(int)fd {
  VMCEServerAdapter *adapter = [VMCEServerAdapter shared];
  VMCESHandleTable *handles = adapter.handles;

  switch (command) {
    case CMD_GETVERSION: {
      const char *version = VMCE_CESERVER_VERSION_STRING;
      CeVersion packet;
      memset(&packet, 0, sizeof(packet));
      packet.version = VMCE_CESERVER_VERSION;
      packet.stringsize = (uint8_t)strlen(version);
      if (!VMCESendAll(fd, &packet, sizeof(packet))) return NO;
      return VMCESendAll(fd, version, packet.stringsize);
    }

    case CMD_SET_CONNECTION_NAME: {
      uint32_t length = 0;
      if (!VMCEReadAll(fd, &length, sizeof(length))) return NO;
      if (length > kVMCEMaxStringLength) return NO;
      NSMutableData *nameData = [NSMutableData dataWithLength:length];
      if (length > 0 && !VMCEReadAll(fd, nameData.mutableBytes, length)) return NO;
      NSString *name = [[NSString alloc] initWithData:nameData encoding:NSUTF8StringEncoding] ?: @"";
      [[VMDesktopLog shared] logChannel:@"CE" format:@"连接名称：%@", name];
      return YES;
    }

    case CMD_GETABI: {
      uint8_t abi = 1;
      return VMCESendAll(fd, &abi, sizeof(abi));
    }

    case CMD_GETARCHITECTURE: {
      uint32_t handle = 0;
      if (!VMCEReadAll(fd, &handle, sizeof(handle))) return NO;
      uint8_t arch = CES_ARCH_ARM64;
      return VMCESendAll(fd, &arch, sizeof(arch));
    }

    case CMD_GETOPTIONS: {
      int16_t value = 0;
      return VMCESendAll(fd, &value, sizeof(value));
    }

    case CMD_GETCESERVERPATH: {
      const char *path = ".";
      uint16_t length = (uint16_t)strlen(path);
      if (!VMCESendAll(fd, &length, sizeof(length))) return NO;
      return VMCESendAll(fd, path, length);
    }

    case CMD_ISANDROID: {
      uint8_t value = 0;
      return VMCESendAll(fd, &value, sizeof(value));
    }

    case CMD_CLOSECONNECTION: {
      [[VMDesktopLog shared] logChannel:@"CE" format:@"客户端请求关闭连接"];
      return NO;
    }

    case CMD_TERMINATESERVER: {
      [[VMDesktopLog shared] logChannel:@"CE" format:@"收到 TERMINATESERVER：仅停止 CE 调试服务（不退出 App）"];
      dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        [[VMCEServer shared] stop];
      });
      return NO;
    }

    case CMD_OPENPROCESS: {
      int32_t pid = 0;
      if (!VMCEReadAll(fd, &pid, sizeof(pid))) return NO;
      uint32_t handle = [adapter openProcessWithPID:pid];
      return VMCESendInt32(fd, (int32_t)handle);
    }

    case CMD_CREATETOOLHELP32SNAPSHOT: {
      CeCreateToolhelp32Snapshot params;
      if (!VMCEReadAll(fd, &params, sizeof(params))) return NO;
      uint32_t handle = [self vm_createSnapshotWithFlags:params.dwFlags pid:params.th32ProcessID];
      return VMCESendUInt32(fd, handle);
    }

    case CMD_CREATETOOLHELP32SNAPSHOTEX: {
      CeCreateToolhelp32Snapshot params;
      if (!VMCEReadAll(fd, &params, sizeof(params))) return NO;
      return [self vm_handleSnapshotEx:params fd:fd];
    }

    case CMD_PROCESS32FIRST:
    case CMD_PROCESS32NEXT: {
      uint32_t handle = 0;
      if (!VMCEReadAll(fd, &handle, sizeof(handle))) return NO;
      VMCESProcessSnapshot *snapshot =
          [handles payloadForHandle:handle expectedType:vmces_htTHSProcess];
      VMCESProcessEntry *entry = nil;
      if (snapshot) {
        if (command == CMD_PROCESS32FIRST) [snapshot resetIterator];
        entry = [snapshot nextEntry];
      }
      CeProcessEntry out;
      memset(&out, 0, sizeof(out));
      NSData *nameData = nil;
      if (entry) {
        nameData = [entry.name dataUsingEncoding:NSUTF8StringEncoding];
        if (!nameData) nameData = [NSData data];
        out.result = 1;
        out.pid = entry.pid;
        out.processnamesize = (int32_t)nameData.length;
      } else {
        out.result = 0;
      }
      if (!VMCESendAll(fd, &out, sizeof(out))) return NO;
      if (nameData.length > 0 && !VMCESendAll(fd, nameData.bytes, nameData.length)) return NO;
      return YES;
    }

    case CMD_MODULE32FIRST:
    case CMD_MODULE32NEXT: {
      uint32_t handle = 0;
      if (!VMCEReadAll(fd, &handle, sizeof(handle))) return NO;
      VMCESModuleSnapshot *snapshot =
          [handles payloadForHandle:handle expectedType:vmces_htTHSModule];
      VMCESModuleEntry *entry = nil;
      if (snapshot) {
        if (command == CMD_MODULE32FIRST) [snapshot resetIterator];
        entry = [snapshot nextEntry];
      }
      return [self vm_sendModuleEntry:entry fd:fd];
    }

    case CMD_CLOSEHANDLE: {
      uint32_t handle = 0;
      if (!VMCEReadAll(fd, &handle, sizeof(handle))) return NO;
      [handles closeHandle:handle];
      return VMCESendInt32(fd, 1);
    }

    case CMD_VIRTUALQUERYEX:
    case CMD_GETREGIONINFO: {
      CeVirtualQueryExInput input;
      if (!VMCEReadAll(fd, &input, sizeof(input))) return NO;
      VMCESRegionItem *region = [adapter queryRegionForHandle:(uint32_t)input.handle
                                                       address:input.baseaddress];
      CeVirtualQueryExOutput out;
      memset(&out, 0, sizeof(out));
      if (region) {
        out.result = 1;
        out.protection = region.protection;
        out.type = region.type;
        out.baseaddress = region.baseAddress;
        out.size = region.size;
      }
      if (!VMCESendAll(fd, &out, sizeof(out))) return NO;
      if (command == CMD_GETREGIONINFO) {
        NSString *mapsLine = @"";
        if (region && region.protection != CES_PAGE_NOACCESS) {
          mapsLine = [adapter modulePathForAddress:input.baseaddress] ?: @"";
        }
        NSData *utf8 = [mapsLine dataUsingEncoding:NSUTF8StringEncoding] ?: [NSData data];
        NSUInteger length = MIN(utf8.length, (NSUInteger)200);
        uint8_t size = (uint8_t)length;
        if (!VMCESendAll(fd, &size, sizeof(size))) return NO;
        if (length > 0 && !VMCESendAll(fd, utf8.bytes, length)) return NO;
      }
      return YES;
    }

    case CMD_VIRTUALQUERYEXFULL: {
      CeVirtualQueryExFullInput input;
      if (!VMCEReadAll(fd, &input, sizeof(input))) return NO;
      NSArray<VMCESRegionItem *> *regions =
          [adapter regionsForHandle:(uint32_t)input.handle flags:input.flags];
      uint32_t count = (uint32_t)regions.count;
      NSMutableData *response = [NSMutableData dataWithCapacity:sizeof(count) + regions.count * sizeof(RegionInfo)];
      [response appendBytes:&count length:sizeof(count)];
      for (VMCESRegionItem *item in regions) {
        RegionInfo info;
        memset(&info, 0, sizeof(info));
        info.baseaddress = item.baseAddress;
        info.size = item.size;
        info.protection = item.protection;
        info.type = item.type;
        [response appendBytes:&info length:sizeof(info)];
      }
      [[VMDesktopLog shared] logChannel:@"CE"
                                 format:@"区域枚举 handle=%u count=%lu",
                                        input.handle, (unsigned long)count];
      return VMCESendAll(fd, response.bytes, response.length);
    }

    case CMD_READPROCESSMEMORY: {
      CeReadProcessMemoryInput input;
      if (!VMCEReadAll(fd, &input, sizeof(input))) return NO;
      NSData *data = nil;
      if (input.size > 0 && input.size <= kVMCEMaxReadSize) {
        NSError *error = nil;
        data = [adapter readMemoryForHandle:input.handle
                                    address:input.address
                                       size:input.size
                                      error:&error];
      }
      NSData *payload = data ?: [NSData data];
      if (input.compress != 0) {
        return [self vm_sendCompressedMemory:fd data:payload compressFlag:input.compress];
      }
      CeReadProcessMemoryOutput out;
      out.read = (int32_t)payload.length;
      if (!VMCESendAll(fd, &out, sizeof(out))) return NO;
      if (payload.length > 0 && !VMCESendAll(fd, payload.bytes, payload.length)) return NO;
      return YES;
    }

    case CMD_WRITEPROCESSMEMORY: {
      CeWriteProcessMemoryInput input;
      if (!VMCEReadAll(fd, &input, sizeof(input))) return NO;
      int32_t size = input.size;
      if (size < 0) return NO;
      uint32_t requestSize = (uint32_t)size;
      if (requestSize > kVMCEMaxWriteSize) {
        [[VMDesktopLog shared] logChannel:@"CE"
                                   format:@"写入请求过大 size=%u（上限 16MB），关闭连接", requestSize];
        return NO;
      }
      NSMutableData *payload = [NSMutableData dataWithLength:requestSize];
      if (requestSize > 0 && !VMCEReadAll(fd, payload.mutableBytes, requestSize)) return NO;

      if (![VMAgentSettings sharedSettings].ceAllowRemoteWrite) {
        [[VMDesktopLog shared] logChannel:@"CE"
                                   format:@"写操作被拦截（允许远程写入=OFF） handle=%u addr=0x%llx size=%u",
                                          (uint32_t)input.handle,
                                          (unsigned long long)input.address,
                                          requestSize];
        return VMCESendInt32(fd, 0);
      }
      if (requestSize == 0) {
        return VMCESendInt32(fd, 0);
      }
      NSError *error = nil;
      int32_t written = [adapter writeMemoryForHandle:(uint32_t)input.handle
                                              address:(uint64_t)input.address
                                                 data:payload
                                                error:&error];
      if (written > 0) {
        [[VMDesktopLog shared] logChannel:@"CE"
                                   format:@"写入成功 %d 字节 @0x%llx handle=%u",
                                          written, (unsigned long long)input.address,
                                          (uint32_t)input.handle];
      } else {
        [[VMDesktopLog shared] logChannel:@"CE"
                                   format:@"写入失败 @0x%llx handle=%u (%@)",
                                          (unsigned long long)input.address,
                                          (uint32_t)input.handle,
                                          error.localizedDescription ?: @"engine failure"];
      }
      return VMCESendInt32(fd, written);
    }

    case CMD_CHANGEMEMORYPROTECTION: {
      CeChangeMemoryProtectionInput input;
      if (!VMCEReadAll(fd, &input, sizeof(input))) return NO;
      int32_t result = 0;
      uint32_t oldProtection = 0;
      if (![VMAgentSettings sharedSettings].ceAllowRemoteWrite) {
        [[VMDesktopLog shared] logChannel:@"CE"
                                   format:@"修改内存保护被拦截（允许远程写入=OFF） addr=0x%llx",
                                          (unsigned long long)input.address];
      } else {
        NSError *error = nil;
        BOOL ok = [adapter changeMemoryProtectionForHandle:input.hProcess
                                                   address:input.address
                                                      size:input.size
                                         windowsProtection:input.windowsprotection
                                             oldProtection:&oldProtection
                                                     error:&error];
        result = ok ? 1 : 0;
        if (ok) {
          [[VMDesktopLog shared] logChannel:@"CE"
                                     format:@"修改内存保护 addr=0x%llx size=%u prot=0x%x",
                                            (unsigned long long)input.address,
                                            input.size, input.windowsprotection];
        } else {
          [[VMDesktopLog shared] logChannel:@"CE"
                                     format:@"修改内存保护失败 addr=0x%llx (%@)",
                                            (unsigned long long)input.address,
                                            error.localizedDescription ?: @"unsupported"];
        }
      }
      if (!VMCESendAll(fd, &result, sizeof(result))) return NO;
      return VMCESendAll(fd, &oldProtection, sizeof(oldProtection));
    }

    case CMD_STARTDEBUG: {
      uint32_t handle = 0;
      if (!VMCEReadAll(fd, &handle, sizeof(handle))) return NO;
      [[VMDesktopLog shared] logChannel:@"CE"
                                 format:@"降级：STARTDEBUG handle=%u 非越狱/当前环境不支持调试器", handle];
      return VMCESendInt32(fd, 0);
    }

    case CMD_STOPDEBUG: {
      uint32_t handle = 0;
      if (!VMCEReadAll(fd, &handle, sizeof(handle))) return NO;
      return VMCESendInt32(fd, 0);
    }

    case CMD_WAITFORDEBUGEVENT: {
      CeWaitForDebugEventInput input;
      if (!VMCEReadAll(fd, &input, sizeof(input))) return NO;
      return VMCESendInt32(fd, 0);
    }

    case CMD_CONTINUEFROMDEBUGEVENT: {
      CeContinueFromDebugEventInput input;
      if (!VMCEReadAll(fd, &input, sizeof(input))) return NO;
      return VMCESendInt32(fd, 0);
    }

    case CMD_SETBREAKPOINT: {
      CeSetBreakpointInput input;
      if (!VMCEReadAll(fd, &input, sizeof(input))) return NO;
      [[VMDesktopLog shared] logChannel:@"CE"
                                 format:@"降级：SETBREAKPOINT 不支持（仅 WVR 观察点且非越狱不可用）addr=0x%llx",
                                        (unsigned long long)input.Address];
      return VMCESendInt32(fd, 0);
    }

    case CMD_REMOVEBREAKPOINT: {
      CeRemoveBreakpointInput input;
      if (!VMCEReadAll(fd, &input, sizeof(input))) return NO;
      return VMCESendInt32(fd, 0);
    }

    case CMD_SUSPENDTHREAD: {
      CeSuspendThreadInput input;
      if (!VMCEReadAll(fd, &input, sizeof(input))) return NO;
      [[VMDesktopLog shared] logChannel:@"CE" format:@"降级：SUSPENDTHREAD 不支持"];
      return VMCESendInt32(fd, -1);
    }

    case CMD_RESUMETHREAD: {
      CeResumeThreadInput input;
      if (!VMCEReadAll(fd, &input, sizeof(input))) return NO;
      return VMCESendInt32(fd, -1);
    }

    case CMD_GETTHREADCONTEXT: {
      CeGetThreadContextInput input;
      if (!VMCEReadAll(fd, &input, sizeof(input))) return NO;
      uint32_t result = 0;
      return VMCESendUInt32(fd, result);
    }

    case CMD_SETTHREADCONTEXT: {
      CeSetThreadContextInput input;
      if (!VMCEReadAll(fd, &input, sizeof(input))) return NO;
      if (input.structsize > kVMCEMaxStringLength) {
        [[VMDesktopLog shared] logChannel:@"CE"
                                   format:@"SETTHREADCONTEXT structsize=%u 过大，关闭连接", input.structsize];
        return NO;
      }
      if (input.structsize > 0) {
        NSMutableData *context = [NSMutableData dataWithLength:input.structsize];
        if (!VMCEReadAll(fd, context.mutableBytes, input.structsize)) return NO;
      }
      uint32_t result = 0;
      return VMCESendUInt32(fd, result);
    }

    case CMD_GETSYMBOLLISTFROMFILE: {
      CeGetSymbolListFromFileInput input;
      if (!VMCEReadAll(fd, &input, sizeof(input))) return NO;
      if (input.symbolpathsize > kVMCEMaxStringLength) return NO;
      if (input.symbolpathsize > 0) {
        NSMutableData *path = [NSMutableData dataWithLength:input.symbolpathsize];
        if (!VMCEReadAll(fd, path.mutableBytes, input.symbolpathsize)) return NO;
      }
      uint64_t fail = 0;
      return VMCESendAll(fd, &fail, sizeof(fail));
    }

    case CMD_AOBSCAN: {
      [[VMDesktopLog shared] logChannel:@"CE"
                                 format:@"不支持 CMD_AOBSCAN（普通扫描由 CE 客户端通过区域枚举+读内存完成），关闭连接"];
      return NO;
    }

    default: {
      [[VMDesktopLog shared] logChannel:@"CE"
                                 format:@"未知/未实现命令 %@ (%u)，关闭连接",
                                        VMCEDescribeCommand(command), (unsigned)command];
      return NO;
    }
  }
}

#pragma mark - Snapshot / module helpers

- (uint32_t)vm_createSnapshotWithFlags:(uint32_t)flags pid:(uint32_t)pid {
  VMCEServerAdapter *adapter = [VMCEServerAdapter shared];
  if (flags & TH32CS_SNAPPROCESS) return [adapter createProcessSnapshot];
  if (flags & (TH32CS_SNAPMODULE | TH32CS_SNAPFIRSTMODULE)) {
    BOOL firstOnly = (flags & TH32CS_SNAPFIRSTMODULE) != 0;
    return [adapter createModuleSnapshotForPID:pid firstOnly:firstOnly];
  }
  if (flags & TH32CS_SNAPTHREAD) return [adapter createThreadSnapshot];
  return 0;
}

- (BOOL)vm_handleSnapshotEx:(CeCreateToolhelp32Snapshot)params fd:(int)fd {
  VMCEServerAdapter *adapter = [VMCEServerAdapter shared];
  if ((params.dwFlags & TH32CS_SNAPTHREAD) == TH32CS_SNAPTHREAD) {
    // 无可用线程枚举接口：返回 0 个线程并关闭快照。
    [[VMDesktopLog shared] logChannel:@"CE"
                               format:@"降级：线程快照 pid=%u 返回空列表", params.th32ProcessID];
    uint32_t handle = [adapter createThreadSnapshot];
    if (handle != 0) [adapter.handles closeHandle:handle];
    int32_t threadCount = 0;
    return VMCESendInt32(fd, threadCount);
  }
  if ((params.dwFlags & TH32CS_SNAPMODULE) == TH32CS_SNAPMODULE) {
    uint32_t handle = [adapter createModuleSnapshotForPID:params.th32ProcessID firstOnly:NO];
    VMCESModuleSnapshot *snapshot =
        [adapter.handles payloadForHandle:handle expectedType:vmces_htTHSModule];
    if (handle == 0 || !snapshot) {
      return [self vm_sendModuleEntry:nil fd:fd];
    }
    VMCESModuleEntry *entry = nil;
    while ((entry = [snapshot nextEntry]) != nil) {
      if (![self vm_sendModuleEntry:entry fd:fd]) {
        [adapter.handles closeHandle:handle];
        return NO;
      }
    }
    if (![self vm_sendModuleEntry:nil fd:fd]) {
      [adapter.handles closeHandle:handle];
      return NO;
    }
    [adapter.handles closeHandle:handle];
    return YES;
  }
  uint32_t handle = [self vm_createSnapshotWithFlags:params.dwFlags pid:params.th32ProcessID];
  return VMCESendUInt32(fd, handle);
}

/// 发送一条 CeModuleEntry（entry==nil 发送 result=0 的结束帧）。
- (BOOL)vm_sendModuleEntry:(VMCESModuleEntry *)entry fd:(int)fd {
  CeModuleEntry out;
  memset(&out, 0, sizeof(out));
  NSData *nameData = nil;
  if (entry) {
    nameData = [entry.name dataUsingEncoding:NSUTF8StringEncoding];
    if (!nameData) nameData = [NSData data];
    out.result = 1;
    out.modulebase = (int64_t)entry.baseAddress;
    out.modulepart = entry.part;
    out.modulesize = (int32_t)entry.moduleSize;
    out.modulefileoffset = entry.fileOffset;
    out.modulenamesize = (int32_t)nameData.length;
  }
  if (!VMCESendAll(fd, &out, sizeof(out))) return NO;
  if (nameData.length > 0 && !VMCESendAll(fd, nameData.bytes, nameData.length)) return NO;
  return YES;
}

#pragma mark - Compressed memory response

- (BOOL)vm_sendCompressedMemory:(int)fd data:(NSData *)data compressFlag:(uint8_t)compressFlag {
  uint32_t uncompressedSize = (uint32_t)data.length;
  int level = (int)compressFlag;
  if (level < 1) level = 1;
  if (level > 9) level = 9;

  uLong sourceLength = (uLong)uncompressedSize;
  uLongf destCapacity = compressBound(sourceLength);
  if (destCapacity < 32) destCapacity = 32;
  NSMutableData *compressed = [NSMutableData dataWithLength:(NSUInteger)destCapacity];
  uint8_t dummy = 0;
  const Bytef *source = data.length > 0 ? (const Bytef *)data.bytes : &dummy;
  uLongf destLength = destCapacity;
  int result = compress2((Bytef *)compressed.mutableBytes, &destLength, source, sourceLength, level);
  uint32_t compressedSize = 0;
  if (result == Z_OK) {
    compressedSize = (uint32_t)destLength;
  } else {
    [[VMDesktopLog shared] logChannel:@"CE" format:@"zlib 压缩失败 code=%d", result];
  }

  if (!VMCESendAll(fd, &uncompressedSize, sizeof(uncompressedSize))) return NO;
  if (!VMCESendAll(fd, &compressedSize, sizeof(compressedSize))) return NO;
  if (compressedSize > 0) {
    if (!VMCESendAll(fd, compressed.bytes, compressedSize)) return NO;
  }
  return YES;
}

@end
