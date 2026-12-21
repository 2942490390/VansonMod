#import "VMJSScriptRunner.h"

#import "../../../include/VMMemoryEngine.h"
#import "../../utils/managers/VMScriptManager.h"

#import <JavaScriptCore/JavaScriptCore.h>

#include <dispatch/dispatch.h>
#include <stdint.h>
#include <string.h>
#include <unistd.h>

NSString *const VMJSScriptRunnerErrorDomain = @"com.vanson.mod.agent.jsscriptrunner";

static const NSTimeInterval kVMJSDefaultMaxDuration = 30.0;
static const NSTimeInterval kVMJSMaxDurationCap = 60.0;
static const NSTimeInterval kVMJSPollInterval = 0.02;
static const NSTimeInterval kVMJSStopGrace = 0.5;
static const NSTimeInterval kVMJSTimeoutGrace = 0.25;
static const NSUInteger kVMJSMaxLogChars = 16384;
static const NSUInteger kVMJSMaxPollAllowance = 100;

static NSError *VMJSError(VMJSScriptRunnerErrorCode code, NSString *message) {
  return [NSError errorWithDomain:VMJSScriptRunnerErrorDomain
                             code:code
                         userInfo:@{NSLocalizedDescriptionKey : message ?: @"script runner error"}];
}

#pragma mark - Job

@interface VMJSRunJob : NSObject {
@public
  int64_t token;
  dispatch_semaphore_t sema;
}
@property (nonatomic, strong) NSLock *lock;
@property (nonatomic, strong) NSMutableString *log;
@property (nonatomic, assign) BOOL cancelled;
@property (nonatomic, assign) BOOL finished;
@property (nonatomic, assign) BOOL exceptionSeen;
@property (nonatomic, assign) BOOL logTruncated;
@property (nonatomic, assign) NSTimeInterval startedAt;
@property (nonatomic, copy) NSString *status;
- (instancetype)initWithToken:(int64_t)jobToken;
- (void)appendLog:(NSString *)text;
- (BOOL)isCancelled;
- (BOOL)isFinished;
- (BOOL)hasException;
- (void)markException;
- (void)requestCancel;
- (void)markFinishedWithStatus:(NSString *)status;
- (NSDictionary *)snapshotWithStatus:(NSString *)status durationMs:(double)durationMs;
@end

@implementation VMJSRunJob

- (instancetype)initWithToken:(int64_t)jobToken {
  self = [super init];
  if (self) {
    token = jobToken;
    sema = dispatch_semaphore_create(0);
    _lock = [[NSLock alloc] init];
    _log = [NSMutableString string];
    _startedAt = [NSDate timeIntervalSinceReferenceDate];
    _status = @"";
  }
  return self;
}

- (void)appendLog:(NSString *)text {
  if (text.length == 0) return;
  NSDateFormatter *formatter = [[NSDateFormatter alloc] init];
  formatter.dateFormat = @"yyyy-MM-dd HH:mm:ss";
  NSString *line = [NSString stringWithFormat:@"[%@] %@\n",
                                              [formatter stringFromDate:[NSDate date]],
                                              text];
  [self.lock lock];
  if (!self.logTruncated) {
    if (self.log.length + line.length > kVMJSMaxLogChars) {
      NSUInteger room = self.log.length < kVMJSMaxLogChars ? kVMJSMaxLogChars - self.log.length : 0;
      if (room > 0) [self.log appendString:[line substringToIndex:room]];
      [self.log appendString:@"\n...[log truncated]\n"];
      self.logTruncated = YES;
    } else {
      [self.log appendString:line];
    }
  }
  [self.lock unlock];
}

- (BOOL)isCancelled {
  [self.lock lock];
  BOOL value = self.cancelled;
  [self.lock unlock];
  return value;
}

- (BOOL)isFinished {
  [self.lock lock];
  BOOL value = self.finished;
  [self.lock unlock];
  return value;
}

- (BOOL)hasException {
  [self.lock lock];
  BOOL value = self.exceptionSeen;
  [self.lock unlock];
  return value;
}

- (void)markException {
  [self.lock lock];
  self.exceptionSeen = YES;
  [self.lock unlock];
}

- (void)requestCancel {
  [self.lock lock];
  self.cancelled = YES;
  [self.lock unlock];
}

- (void)markFinishedWithStatus:(NSString *)status {
  [self.lock lock];
  BOOL first = !self.finished;
  self.finished = YES;
  self.status = status ?: @"ok";
  [self.lock unlock];
  if (first) dispatch_semaphore_signal(self->sema);
}

- (NSDictionary *)snapshotWithStatus:(NSString *)status durationMs:(double)durationMs {
  [self.lock lock];
  NSString *logCopy = [self.log copy];
  BOOL truncated = self.logTruncated;
  BOOL exception = self.exceptionSeen;
  [self.lock unlock];
  return @{
    @"status" : status ?: @"ok",
    @"log" : logCopy ?: @"",
    @"length" : @((unsigned long long)logCopy.length),
    @"truncated" : @(truncated),
    @"exception" : @(exception),
    @"duration_ms" : @(durationMs),
    @"token" : @((long long)self->token),
  };
}

@end

#pragma mark - Forwarder

/// 将 VMScriptExports 转发到现有 VMScriptManager，并在每次调用前检查协作式取消标志。
@interface VMJSScriptForwarder : NSObject <VMScriptExports>
@property (nonatomic, strong) VMJSRunJob *job;
- (instancetype)initWithJob:(VMJSRunJob *)job;
@end

@implementation VMJSScriptForwarder

- (instancetype)initWithJob:(VMJSRunJob *)job {
  self = [super init];
  if (self) _job = job;
  return self;
}

/// 取消已置位时在当前 JSContext 上设置异常并返回 YES，使脚本在本次原生调用后终止。
- (BOOL)vm_checkAborted {
  if (![self.job isCancelled]) return NO;
  JSContext *context = [JSContext currentContext];
  if (context) {
    context.exception = [JSValue valueWithNewErrorFromString:@"script execution cancelled" inContext:context];
  }
  return YES;
}

- (void)log:(NSString *)msg {
  if ([self vm_checkAborted]) return;
  [self.job appendLog:msg ?: @""];
}

- (void)toast:(NSString *)msg {
  if ([self vm_checkAborted]) return;
  NSString *text = msg ?: @"";
  [self.job appendLog:[NSString stringWithFormat:@"[toast] %@", text]];
  [[VMScriptManager shared] toast:text];
}

- (void)sleep:(double)seconds {
  if ([self vm_checkAborted]) return;
  if (seconds <= 0) return;
  NSTimeInterval remaining = seconds;
  while (remaining > 0) {
    if ([self vm_checkAborted]) return;
    NSTimeInterval slice = MIN(remaining, 0.05);
    usleep((useconds_t)(slice * 1000000.0));
    remaining -= slice;
  }
  if ([self vm_checkAborted]) return;
  [self.job appendLog:[NSString stringWithFormat:@"sleep %.2f s", seconds]];
}

- (void)setFloatTolerance:(double)tolerance {
  if ([self vm_checkAborted]) return;
  [[VMScriptManager shared] setFloatTolerance:tolerance];
}

- (void)setBaseAddress:(NSString *)addr {
  if ([self vm_checkAborted]) return;
  [[VMScriptManager shared] setBaseAddress:addr];
}

- (NSUInteger)search:(NSString *)val type:(NSString *)type from:(NSString *)start to:(NSString *)end {
  if ([self vm_checkAborted]) return 0;
  return [[VMScriptManager shared] search:val type:type from:start to:end];
}

- (NSUInteger)searchGroup:(NSString *)val type:(NSString *)type from:(NSString *)start to:(NSString *)end {
  if ([self vm_checkAborted]) return 0;
  return [[VMScriptManager shared] searchGroup:val type:type from:start to:end];
}

- (NSUInteger)searchFuzzy:(NSString *)type {
  if ([self vm_checkAborted]) return 0;
  return [[VMScriptManager shared] searchFuzzy:type];
}

- (NSUInteger)searchSign:(NSString *)signature from:(NSString *)start to:(NSString *)end {
  if ([self vm_checkAborted]) return 0;
  return [[VMScriptManager shared] searchSign:signature from:start to:end];
}

- (NSUInteger)searchBetween:(NSString *)minVal max:(NSString *)maxVal type:(NSString *)type {
  if ([self vm_checkAborted]) return 0;
  return [[VMScriptManager shared] searchBetween:minVal max:maxVal type:type];
}

- (NSUInteger)nearby:(NSString *)val type:(NSString *)type range:(double)range {
  if ([self vm_checkAborted]) return 0;
  return [[VMScriptManager shared] nearby:val type:type range:range];
}

- (void)refine:(NSString *)val type:(NSString *)type mode:(NSString *)mode {
  if ([self vm_checkAborted]) return;
  [[VMScriptManager shared] refine:val type:type mode:mode];
}

- (long)getResultsCount {
  if ([self vm_checkAborted]) return 0;
  return [[VMScriptManager shared] getResultsCount];
}

- (NSArray *)getResults:(int)count skip:(int)skip {
  if ([self vm_checkAborted]) return @[];
  return [[VMScriptManager shared] getResults:count skip:skip];
}

- (NSArray *)getRangesList:(NSString *)name {
  if ([self vm_checkAborted]) return @[];
  return [[VMScriptManager shared] getRangesList:name];
}

- (void)clear {
  if ([self vm_checkAborted]) return;
  [[VMScriptManager shared] clear];
}

- (void)editAll:(NSString *)val type:(NSString *)type filter:(NSString *)filter {
  if ([self vm_checkAborted]) return;
  [[VMScriptManager shared] editAll:val type:type filter:filter];
}

- (NSString *)getValue:(NSString *)addrStr type:(NSString *)type {
  if ([self vm_checkAborted]) return @"";
  return [[VMScriptManager shared] getValue:addrStr type:type];
}

- (BOOL)setValue:(NSString *)addrStr val:(NSString *)val type:(NSString *)type {
  if ([self vm_checkAborted]) return NO;
  return [[VMScriptManager shared] setValue:addrStr val:val type:type];
}

- (void)writeAll:(NSString *)val type:(NSString *)type {
  if ([self vm_checkAborted]) return;
  [[VMScriptManager shared] writeAll:val type:type];
}

- (void)write:(NSString *)val type:(NSString *)type offset:(int)index {
  if ([self vm_checkAborted]) return;
  [[VMScriptManager shared] write:val type:type offset:index];
}

- (NSString *)readAddress:(NSString *)addrStr type:(NSString *)type {
  if ([self vm_checkAborted]) return @"";
  return [[VMScriptManager shared] readAddress:addrStr type:type];
}

- (void)writeAddress:(NSString *)addrStr val:(NSString *)val type:(NSString *)type {
  if ([self vm_checkAborted]) return;
  [[VMScriptManager shared] writeAddress:addrStr val:val type:type];
}

- (long)getResultCount {
  if ([self vm_checkAborted]) return 0;
  return [[VMScriptManager shared] getResultCount];
}

- (long)count {
  if ([self vm_checkAborted]) return 0;
  return [[VMScriptManager shared] count];
}

- (void)lock:(NSString *)val type:(NSString *)type index:(int)index {
  if ([self vm_checkAborted]) return;
  [[VMScriptManager shared] lock:val type:type index:index];
}

- (void)unlock:(int)index {
  if ([self vm_checkAborted]) return;
  [[VMScriptManager shared] unlock:index];
}

- (void)lockAll:(NSString *)val type:(NSString *)type filter:(NSString *)filter {
  if ([self vm_checkAborted]) return;
  [[VMScriptManager shared] lockAll:val type:type filter:filter];
}

- (void)unlockAll {
  if ([self vm_checkAborted]) return;
  [[VMScriptManager shared] unlockAll];
}

- (NSDictionary *)resolvePointer:(NSString *)moduleName
                      baseOffset:(NSString *)baseOffsetStr
                         offsets:(NSArray *)offsets
                            type:(NSString *)type {
  if ([self vm_checkAborted]) return @{};
  return [[VMScriptManager shared] resolvePointer:moduleName baseOffset:baseOffsetStr offsets:offsets type:type];
}

- (BOOL)writePointer:(NSString *)moduleName
          baseOffset:(NSString *)baseOffsetStr
             offsets:(NSArray *)offsets
                 val:(NSString *)val
                type:(NSString *)type {
  if ([self vm_checkAborted]) return NO;
  return [[VMScriptManager shared] writePointer:moduleName baseOffset:baseOffsetStr offsets:offsets val:val type:type];
}

- (void)lockPointer:(NSString *)moduleName
         baseOffset:(NSString *)baseOffsetStr
            offsets:(NSArray *)offsets
                val:(NSString *)val
               type:(NSString *)type
               note:(NSString *)note {
  if ([self vm_checkAborted]) return;
  [[VMScriptManager shared] lockPointer:moduleName baseOffset:baseOffsetStr offsets:offsets val:val type:type note:note];
}

- (BOOL)patchRVA:(NSString *)moduleName offset:(NSString *)offsetStr patchHex:(NSString *)patchHex {
  if ([self vm_checkAborted]) return NO;
  return [[VMScriptManager shared] patchRVA:moduleName offset:offsetStr patchHex:patchHex];
}

- (BOOL)restoreRVA:(NSString *)moduleName offset:(NSString *)offsetStr originalHex:(NSString *)originalHex {
  if ([self vm_checkAborted]) return NO;
  return [[VMScriptManager shared] restoreRVA:moduleName offset:offsetStr originalHex:originalHex];
}

- (NSString *)readRVA:(NSString *)moduleName offset:(NSString *)offsetStr length:(int)length {
  if ([self vm_checkAborted]) return @"";
  return [[VMScriptManager shared] readRVA:moduleName offset:offsetStr length:length];
}

@end

#pragma mark - Runner

@interface VMJSScriptRunner ()
@property (nonatomic, strong) NSLock *stateLock;
@property (nonatomic, strong) VMJSRunJob *currentJob;
@property (nonatomic, strong) VMJSRunJob *stuckJob;
@property (nonatomic, assign) int64_t nextToken;
- (void)vm_executeJob:(VMJSRunJob *)job script:(NSString *)script;
- (void)vm_detachJobIfCurrent:(VMJSRunJob *)job;
- (BOOL)vm_detachJobAsStuckIfRunning:(VMJSRunJob *)job;
@end

@implementation VMJSScriptRunner

+ (instancetype)shared {
  static VMJSScriptRunner *instance;
  static dispatch_once_t onceToken;
  dispatch_once(&onceToken, ^{
    instance = [[VMJSScriptRunner alloc] init];
  });
  return instance;
}

- (instancetype)init {
  self = [super init];
  if (self) {
    _stateLock = [[NSLock alloc] init];
    _nextToken = 1;
  }
  return self;
}

- (void)vm_detachJobIfCurrent:(VMJSRunJob *)job {
  [self.stateLock lock];
  if (self.currentJob == job) self.currentJob = nil;
  if (self.stuckJob == job && [job isFinished]) self.stuckJob = nil;
  [self.stateLock unlock];
}

/// 在 stateLock 内原子脱离当前 job；若旧线程仍未结束则登记为唯一 stuckJob（orphan）。
/// 返回 YES 表示旧 JS 线程仍在运行，runner 已进入 stuck 状态。
- (BOOL)vm_detachJobAsStuckIfRunning:(VMJSRunJob *)job {
  [self.stateLock lock];
  BOOL stillRunning = ![job isFinished];
  if (self.currentJob == job) self.currentJob = nil;
  if (stillRunning) self.stuckJob = job;
  [self.stateLock unlock];
  return stillRunning;
}

- (void)vm_executeJob:(VMJSRunJob *)job script:(NSString *)script {
  @autoreleasepool {
    [[VMMemoryEngine shared] switchContext:@"script"];
    JSContext *context = [[JSContext alloc] init];
    VMJSScriptForwarder *forwarder = [[VMJSScriptForwarder alloc] initWithJob:job];
    VMJSScriptForwarder *strongForwarder = forwarder;
    VMJSRunJob *strongJob = job;
    context[@"vm"] = forwarder;
    context[@"print"] = ^(NSString *msg) {
      [strongJob appendLog:[NSString stringWithFormat:@"%@", msg ?: @""]];
    };
    context[@"fuckbase"] = ^(NSString *addr, int size) {
      (void)size;
      if ([strongJob isCancelled]) return;
      [[VMScriptManager shared] setBaseAddress:addr ?: @""];
    };
    context.exceptionHandler = ^(JSContext *ctx, JSValue *exception) {
      (void)ctx;
      NSString *errorText = [exception toString] ?: @"unknown JS exception";
      NSString *stack = [exception[@"stack"] toString];
      if (stack.length > 0) {
        errorText = [NSString stringWithFormat:@"[Error] %@\n[Stack] %@", errorText, stack];
      } else {
        errorText = [NSString stringWithFormat:@"[Error] %@", errorText];
      }
      [strongJob markException];
      [strongJob appendLog:errorText];
    };
    @try {
      [context evaluateScript:@"var h5gg = vm; var H5GG = vm;"];
      context[@"vm"][@"searchNumber"] = ^(NSString *val, NSString *type, NSString *start, NSString *end) {
        return [strongForwarder search:val ?: @"" type:type ?: @"" from:start ?: @"" to:end ?: @""];
      };
      context[@"vm"][@"clearResults"] = ^{
        [strongForwarder clear];
      };
      context[@"vm"][@"searchNearby"] = ^(NSString *val, NSString *type, double range) {
        return [strongForwarder nearby:val ?: @"" type:type ?: @"" range:range];
      };
      context[@"vm"][@"loadPlugin"] = ^(NSString *code, NSString *path) {
        (void)code;
        (void)path;
        [strongJob appendLog:@"Plugin not supported"];
      };
    } @catch (NSException *exception) {
      [job markException];
      [job appendLog:[NSString stringWithFormat:@"[Error] %@", exception.reason ?: exception.name ?: @"script setup exception"]];
    }
    [job appendLog:@"--- Script Start ---"];
    if (![job isCancelled]) {
      @try {
        [context evaluateScript:script];
      } @catch (NSException *exception) {
        [job markException];
        [job appendLog:[NSString stringWithFormat:@"[Error] %@", exception.reason ?: exception.name ?: @"script exception"]];
      }
    }
    [job appendLog:@"--- Script End ---"];
    NSString *status = @"ok";
    if ([job isCancelled]) status = @"stopped";
    else if ([job hasException]) status = @"error";
    [job markFinishedWithStatus:status];
    [self vm_detachJobIfCurrent:job];
  }
}

+ (nullable NSDictionary *)runScript:(NSString *)script
                         maxDuration:(NSTimeInterval)maxDuration
                               error:(NSError **)err {
  if (![script isKindOfClass:[NSString class]] || script.length == 0) {
    if (err) *err = VMJSError(VMJSScriptRunnerErrorInvalidArgument, @"script is empty");
    return nil;
  }
  if (![[VMMemoryEngine shared] isDeviceJailbroken]) {
    if (err) {
      *err = VMJSError(VMJSScriptRunnerErrorUnsupported,
                       @"script execution is unavailable in current environment (requires jailbreak)");
    }
    return nil;
  }
  NSTimeInterval duration = maxDuration;
  if (duration <= 0) duration = kVMJSDefaultMaxDuration;
  if (duration > kVMJSMaxDurationCap) duration = kVMJSMaxDurationCap;

  VMJSScriptRunner *runner = [self shared];
  [runner.stateLock lock];
  VMJSRunJob *stuck = runner.stuckJob;
  if (stuck && [stuck isFinished]) {
    runner.stuckJob = nil;
    stuck = nil;
  }
  if (stuck) {
    int64_t stuckToken = stuck->token;
    [runner.stateLock unlock];
    if (err) {
      *err = VMJSError(VMJSScriptRunnerErrorStuck,
                       [NSString stringWithFormat:@"script thread is stuck: previous script (token %lld) did not exit after cancellation (still running); wait for it to finish or restart VansonMod before running scripts again",
                                                  (long long)stuckToken]);
    }
    return nil;
  }
  VMJSRunJob *existing = runner.currentJob;
  if (existing && ![existing isFinished]) {
    int64_t existingToken = existing->token;
    [runner.stateLock unlock];
    if (err) {
      *err = VMJSError(VMJSScriptRunnerErrorAlreadyRunning,
                       [NSString stringWithFormat:@"a script is already running (token %lld); call stop_running_script first",
                                                  (long long)existingToken]);
    }
    return nil;
  }
  int64_t newToken = runner.nextToken++;
  VMJSRunJob *job = [[VMJSRunJob alloc] initWithToken:newToken];
  runner.currentJob = job;
  [runner.stateLock unlock];

  dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
    [runner vm_executeJob:job script:script];
  });

  // 轮询等待：明确的最大时长与最大轮询次数上限。
  NSUInteger maxPolls = (NSUInteger)(duration / kVMJSPollInterval) + kVMJSMaxPollAllowance;
  NSError *failure = nil;
  NSDictionary *result = nil;
  BOOL externalCancelHandled = NO;
  NSTimeInterval graceDeadline = 0;

  for (NSUInteger poll = 0;; poll++) {
    if ([job isFinished]) break;
    NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
    NSTimeInterval elapsed = now - job.startedAt;
    if (elapsed >= duration || poll >= maxPolls) {
      [job requestCancel];
      // 超时后给协作取消一个短暂宽限；仍未退出则登记为唯一 orphan 并进入 stuck 状态。
      NSTimeInterval timeoutGraceDeadline = [NSDate timeIntervalSinceReferenceDate] + kVMJSTimeoutGrace;
      while (![job isFinished] && [NSDate timeIntervalSinceReferenceDate] < timeoutGraceDeadline) {
        if ([NSThread isMainThread]) {
          [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode
                                   beforeDate:[NSDate dateWithTimeIntervalSinceNow:kVMJSPollInterval]];
          (void)dispatch_semaphore_wait(job->sema, DISPATCH_TIME_NOW);
        } else {
          dispatch_time_t graceUntil = dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kVMJSPollInterval * NSEC_PER_SEC));
          (void)dispatch_semaphore_wait(job->sema, graceUntil);
        }
      }
      [runner vm_detachJobAsStuckIfRunning:job];
      failure = VMJSError(VMJSScriptRunnerErrorTimeout,
                          [NSString stringWithFormat:@"script execution timed out after %.1f s (cancel requested)", duration]);
      break;
    }
    if ([job isCancelled]) {
      if (!externalCancelHandled) {
        externalCancelHandled = YES;
        graceDeadline = now + kVMJSStopGrace;
      }
      if (graceDeadline > 0 && now >= graceDeadline) {
        [runner vm_detachJobAsStuckIfRunning:job];
        result = [job snapshotWithStatus:@"stopped" durationMs:(elapsed * 1000.0)];
        break;
      }
    }
    if ([NSThread isMainThread]) {
      [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode
                               beforeDate:[NSDate dateWithTimeIntervalSinceNow:kVMJSPollInterval]];
      (void)dispatch_semaphore_wait(job->sema, DISPATCH_TIME_NOW);
    } else {
      dispatch_time_t waitUntil = dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kVMJSPollInterval * NSEC_PER_SEC));
      (void)dispatch_semaphore_wait(job->sema, waitUntil);
    }
  }

  if (failure) {
    if (err) *err = failure;
    return nil;
  }
  if (!result) {
    NSTimeInterval elapsed = [NSDate timeIntervalSinceReferenceDate] - job.startedAt;
    NSString *status = job.status.length > 0 ? job.status : @"ok";
    result = [job snapshotWithStatus:status durationMs:(elapsed * 1000.0)];
  }
  [runner vm_detachJobIfCurrent:job];
  return result;
}

+ (nullable NSDictionary *)stopRunningScriptWithError:(NSError **)err {
  if (![[VMMemoryEngine shared] isDeviceJailbroken]) {
    if (err) {
      *err = VMJSError(VMJSScriptRunnerErrorUnsupported,
                       @"stop_running_script is unavailable in current environment (requires jailbreak)");
    }
    return nil;
  }
  VMJSScriptRunner *runner = [self shared];
  [runner.stateLock lock];
  VMJSRunJob *stuck = runner.stuckJob;
  if (stuck && [stuck isFinished]) {
    runner.stuckJob = nil;
    stuck = nil;
  }
  if (stuck) {
    int64_t stuckToken = stuck->token;
    [stuck requestCancel];
    [runner.stateLock unlock];
    return @{
      @"stopped" : @NO,
      @"was_running" : @YES,
      @"cancel_requested" : @YES,
      @"stuck" : @YES,
      @"token" : @((long long)stuckToken),
      @"note" : @"script thread is stuck: previous script did not exit after cancellation; cannot force-stop without SPI; wait for it to finish or restart VansonMod to recover",
    };
  }
  VMJSRunJob *job = runner.currentJob;
  BOOL running = job != nil && ![job isFinished];
  int64_t jobToken = job ? job->token : 0;
  if (job) [job requestCancel];
  [runner.stateLock unlock];
  if (!running) {
    return @{@"stopped" : @NO, @"was_running" : @NO, @"cancel_requested" : @NO, @"stuck" : @NO};
  }
  return @{
    @"stopped" : @YES,
    @"was_running" : @YES,
    @"cancel_requested" : @YES,
    @"stuck" : @NO,
    @"token" : @((long long)jobToken),
    @"note" : @"cooperative cancellation requested; script stops at next vm.* or sleep check",
  };
}

@end
