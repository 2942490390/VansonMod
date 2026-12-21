#import "VMCoreAdapter.h"

#import "../../include/VMMemoryEngine.h"
#import "../../include/VMPointerChain.h"
#import "../../include/VMLockEngine.h"
#import "../../include/VMRVAPatch.h"
#import "../core/VMDebugEngine.h"
#import "../utils/managers/VMScriptManager.h"
#import "Analysis/VMARM64Assembler.h"
#import "Analysis/VMARM64CodeAnalyzer.h"
#import "Analysis/VMMachOImage.h"
#import "Analysis/VMRegisterSnapshot.h"
#import "Analysis/VMIntegrityAudit.h"
#import "Analysis/VMFrameworkDetector.h"
#import "Toolbox/VMToolboxManager.h"
#import "Toolbox/VMToolboxStore.h"
#import "Reflection/VMBundleScriptScanner.h"
#import "Reflection/VMObjCRuntime.h"
#import "Reflection/VMSwiftMetadata.h"
#import "Reflection/VMIL2CPPRuntime.h"
#import "Reflection/VMUERuntime.h"
#import "Script/VMJSScriptRunner.h"
#include "../core/SystemCore.hpp"

#include <dispatch/dispatch.h>

extern "C" {
int proc_pidpath(int pid, void *buffer, uint32_t buffersize);
}

NSString *const VMCoreAdapterErrorDomain = @"com.vanson.mod.agent.coreadapter";

static char kVMCoreAdapterQueueKey;

static const NSTimeInterval kVMSearchTimeout = 30.0;
static const NSTimeInterval kVMChainTimeout = 120.0;
static const NSTimeInterval kVMScriptTimeout = 30.0;
static const NSUInteger kVMReadStringMaxBytes = 512;
static const NSUInteger kVMSearchPageDefault = 50;
static const NSUInteger kVMSearchPageCap = 500;
static const NSUInteger kVMDisasmCap = 64;
static const NSUInteger kVMHitLogCap = 4096;
static const NSUInteger kVMHitReturnCap = 200;
static const uint64_t kVMChainHeapStart = 0x100000000ULL;
static const uint64_t kVMChainHeapEnd = 0x800000000ULL;
static const uint32_t kVMChainMaxOffset = 0x1000;
static const NSInteger kVMChainMaxPerLevel = 20000;

static BOOL VMParseU64Value(id raw, uint64_t *out) {
  if ([raw isKindOfClass:[NSNumber class]]) {
    if (out) *out = [(NSNumber *)raw unsignedLongLongValue];
    return YES;
  }
  if (![raw isKindOfClass:[NSString class]]) return NO;
  NSString *text = [(NSString *)raw stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
  if (text.length == 0) return NO;
  const char *cstr = text.UTF8String;
  char *end = NULL;
  NSString *lower = text.lowercaseString;
  int base = 10;
  if ([lower hasPrefix:@"0x"]) {
    base = 0;
  } else if ([lower rangeOfCharacterFromSet:[NSCharacterSet characterSetWithCharactersInString:@"abcdef"]].location != NSNotFound) {
    base = 16;
  }
  unsigned long long value = strtoull(cstr, &end, base);
  if (end == cstr || (end && *end != '\0')) return NO;
  if (out) *out = (uint64_t)value;
  return YES;
}

#pragma mark - Helpers

static NSError *VMAdapterError(VMCoreAdapterErrorCode code, NSString *desc) {
  NSString *text = desc.length ? desc : @"unknown adapter error";
  return [NSError errorWithDomain:VMCoreAdapterErrorDomain
                             code:code
                         userInfo:@{NSLocalizedDescriptionKey : text}];
}

/// 将 Toolbox 模块错误映射到适配器统一错误域/错误码，保留原始描述。
static NSError *VMAdapterErrorFromToolbox(NSError *error) {
  if (!error) return VMAdapterError(VMCoreAdapterErrorEngineFailure, @"toolbox operation failed");
  if (![error.domain isEqualToString:VMToolboxErrorDomain]) return error;
  VMCoreAdapterErrorCode code = VMCoreAdapterErrorEngineFailure;
  switch ((VMToolboxErrorCode)error.code) {
    case VMToolboxErrorInvalidArgument: code = VMCoreAdapterErrorInvalidArgument; break;
    case VMToolboxErrorNotAttached: code = VMCoreAdapterErrorNotAttached; break;
    case VMToolboxErrorNotFound: code = VMCoreAdapterErrorNotFound; break;
    case VMToolboxErrorUnsupported: code = VMCoreAdapterErrorUnsupported; break;
    case VMToolboxErrorAmbiguous:
    case VMToolboxErrorEngineFailure:
    default:
      code = VMCoreAdapterErrorEngineFailure;
      break;
  }
  return VMAdapterError(code, error.localizedDescription ?: @"toolbox error");
}

/// 将 bundle 脚本扫描错误映射到适配器统一错误域。
static NSError *VMAdapterErrorFromBundleScanner(NSError *error) {
  if (!error) return VMAdapterError(VMCoreAdapterErrorEngineFailure, @"bundle script scan failed");
  if (![error.domain isEqualToString:VMBundleScriptScannerErrorDomain]) return error;
  VMCoreAdapterErrorCode code = VMCoreAdapterErrorEngineFailure;
  switch ((VMBundleScriptScannerErrorCode)error.code) {
    case VMBundleScriptScannerErrorNotAttached: code = VMCoreAdapterErrorNotAttached; break;
    case VMBundleScriptScannerErrorInvalidArgument: code = VMCoreAdapterErrorInvalidArgument; break;
    case VMBundleScriptScannerErrorNotFound: code = VMCoreAdapterErrorNotFound; break;
    case VMBundleScriptScannerErrorAccessDenied:
    case VMBundleScriptScannerErrorEngineFailure:
    default:
      code = VMCoreAdapterErrorEngineFailure;
      break;
  }
  return VMAdapterError(code, error.localizedDescription ?: @"bundle script scan error");
}

/// 将 ObjC 运行时解析错误映射到适配器统一错误域。
static NSError *VMAdapterErrorFromObjCRuntime(NSError *error) {
  if (!error) return VMAdapterError(VMCoreAdapterErrorEngineFailure, @"objc runtime operation failed");
  if (![error.domain isEqualToString:VMObjCRuntimeErrorDomain]) return error;
  VMCoreAdapterErrorCode code = VMCoreAdapterErrorEngineFailure;
  switch ((VMObjCRuntimeErrorCode)error.code) {
    case VMObjCRuntimeErrorNotAttached: code = VMCoreAdapterErrorNotAttached; break;
    case VMObjCRuntimeErrorInvalidArgument: code = VMCoreAdapterErrorInvalidArgument; break;
    case VMObjCRuntimeErrorNotFound: code = VMCoreAdapterErrorNotFound; break;
    case VMObjCRuntimeErrorUnsupported: code = VMCoreAdapterErrorUnsupported; break;
    case VMObjCRuntimeErrorEngineFailure:
    default:
      code = VMCoreAdapterErrorEngineFailure;
      break;
  }
  return VMAdapterError(code, error.localizedDescription ?: @"objc runtime error");
}

/// 将 Swift 类型元数据解析错误映射到适配器统一错误域。
static NSError *VMAdapterErrorFromSwiftMetadata(NSError *error) {
  if (!error) return VMAdapterError(VMCoreAdapterErrorEngineFailure, @"swift metadata operation failed");
  if (![error.domain isEqualToString:VMSwiftMetadataErrorDomain]) return error;
  VMCoreAdapterErrorCode code = VMCoreAdapterErrorEngineFailure;
  switch ((VMSwiftMetadataErrorCode)error.code) {
    case VMSwiftMetadataErrorNotAttached: code = VMCoreAdapterErrorNotAttached; break;
    case VMSwiftMetadataErrorInvalidArgument: code = VMCoreAdapterErrorInvalidArgument; break;
    case VMSwiftMetadataErrorNotFound: code = VMCoreAdapterErrorNotFound; break;
    case VMSwiftMetadataErrorUnsupported: code = VMCoreAdapterErrorUnsupported; break;
    case VMSwiftMetadataErrorEngineFailure:
    default:
      code = VMCoreAdapterErrorEngineFailure;
      break;
  }
  return VMAdapterError(code, error.localizedDescription ?: @"swift metadata error");
}

/// 将 IL2CPP metadata 解析错误映射到适配器统一错误域。
static NSError *VMAdapterErrorFromIL2CPP(NSError *error) {
  if (!error) return VMAdapterError(VMCoreAdapterErrorEngineFailure, @"il2cpp metadata operation failed");
  if (![error.domain isEqualToString:VMIL2CPPRuntimeErrorDomain]) return error;
  VMCoreAdapterErrorCode code = VMCoreAdapterErrorEngineFailure;
  switch ((VMIL2CPPRuntimeErrorCode)error.code) {
    case VMIL2CPPRuntimeErrorNotAttached: code = VMCoreAdapterErrorNotAttached; break;
    case VMIL2CPPRuntimeErrorInvalidArgument: code = VMCoreAdapterErrorInvalidArgument; break;
    case VMIL2CPPRuntimeErrorNotFound: code = VMCoreAdapterErrorNotFound; break;
    case VMIL2CPPRuntimeErrorUnsupported: code = VMCoreAdapterErrorUnsupported; break;
    case VMIL2CPPRuntimeErrorEngineFailure:
    default:
      code = VMCoreAdapterErrorEngineFailure;
      break;
  }
  return VMAdapterError(code, error.localizedDescription ?: @"il2cpp metadata error");
}

/// 将 UE GObjects 解析错误映射到适配器统一错误域。
static NSError *VMAdapterErrorFromUERuntime(NSError *error) {
  if (!error) return VMAdapterError(VMCoreAdapterErrorEngineFailure, @"ue runtime operation failed");
  if (![error.domain isEqualToString:VMUERuntimeErrorDomain]) return error;
  VMCoreAdapterErrorCode code = VMCoreAdapterErrorEngineFailure;
  switch ((VMUERuntimeErrorCode)error.code) {
    case VMUERuntimeErrorNotAttached: code = VMCoreAdapterErrorNotAttached; break;
    case VMUERuntimeErrorInvalidArgument: code = VMCoreAdapterErrorInvalidArgument; break;
    case VMUERuntimeErrorNotFound: code = VMCoreAdapterErrorNotFound; break;
    case VMUERuntimeErrorUnsupported: code = VMCoreAdapterErrorUnsupported; break;
    case VMUERuntimeErrorEngineFailure:
    default:
      code = VMCoreAdapterErrorEngineFailure;
      break;
  }
  return VMAdapterError(code, error.localizedDescription ?: @"ue runtime error");
}

/// 将受控 JS 执行器错误映射到适配器统一错误域。
static NSError *VMAdapterErrorFromScriptRunner(NSError *error) {
  if (!error) return VMAdapterError(VMCoreAdapterErrorEngineFailure, @"script execution failed");
  if (![error.domain isEqualToString:VMJSScriptRunnerErrorDomain]) return error;
  VMCoreAdapterErrorCode code = VMCoreAdapterErrorEngineFailure;
  switch ((VMJSScriptRunnerErrorCode)error.code) {
    case VMJSScriptRunnerErrorInvalidArgument: code = VMCoreAdapterErrorInvalidArgument; break;
    case VMJSScriptRunnerErrorUnsupported: code = VMCoreAdapterErrorUnsupported; break;
    case VMJSScriptRunnerErrorTimeout: code = VMCoreAdapterErrorTimeout; break;
    case VMJSScriptRunnerErrorNotFound: code = VMCoreAdapterErrorNotFound; break;
    case VMJSScriptRunnerErrorAmbiguous: code = VMCoreAdapterErrorInvalidArgument; break;
    case VMJSScriptRunnerErrorStuck: code = VMCoreAdapterErrorStuck; break;
    case VMJSScriptRunnerErrorAlreadyRunning:
    case VMJSScriptRunnerErrorEngineFailure:
    default:
      code = VMCoreAdapterErrorEngineFailure;
      break;
  }
  return VMAdapterError(code, error.localizedDescription ?: @"script runner error");
}

static NSString *VMHexString(uint64_t value) {
  return [NSString stringWithFormat:@"0x%llx", (unsigned long long)value];
}

/// 在调用线程等待信号量；主线程用 RunLoop 泵避免与“引擎回到主队列的 completion”互锁。
static BOOL VMWaitOnSemaphore(dispatch_semaphore_t sema, NSTimeInterval timeout) {
  if (![NSThread isMainThread]) {
    dispatch_time_t deadline = dispatch_time(DISPATCH_TIME_NOW, (int64_t)(timeout * NSEC_PER_SEC));
    return dispatch_semaphore_wait(sema, deadline) == 0;
  }
  NSDate *limit = [NSDate dateWithTimeIntervalSinceNow:timeout];
  while (dispatch_semaphore_wait(sema, DISPATCH_TIME_NOW) != 0) {
    if (limit.timeIntervalSinceNow <= 0) return NO;
    @autoreleasepool {
      [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode
                               beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.02]];
    }
  }
  return YES;
}

static NSUInteger VMSizeForType(VMDataType type) {
  switch (type) {
    case VMDataTypeInt8:
    case VMDataTypeUInt8:
      return 1;
    case VMDataTypeInt16:
    case VMDataTypeUInt16:
      return 2;
    case VMDataTypeInt32:
    case VMDataTypeUInt32:
    case VMDataTypeFloat:
      return 4;
    case VMDataTypeInt64:
    case VMDataTypeUInt64:
    case VMDataTypeDouble:
      return 8;
    default:
      return 0;
  }
}

static NSString *VMTypeName(VMDataType type) {
  switch (type) {
    case VMDataTypeInt8: return @"i8";
    case VMDataTypeInt16: return @"i16";
    case VMDataTypeInt32: return @"i32";
    case VMDataTypeInt64: return @"i64";
    case VMDataTypeUInt8: return @"u8";
    case VMDataTypeUInt16: return @"u16";
    case VMDataTypeUInt32: return @"u32";
    case VMDataTypeUInt64: return @"u64";
    case VMDataTypeFloat: return @"f32";
    case VMDataTypeDouble: return @"f64";
    case VMDataTypeString: return @"str";
  }
  return @"u32";
}

/// 返回 NO 表示类型无法映射。outHexLen >= 0 表示这是 hex 读取/写入（此时 outType 未设置）。
static BOOL VMParseValueType(NSString *raw, VMDataType *outType, NSInteger *outHexLen) {
  if (outHexLen) *outHexLen = -1;
  NSString *trimmed = [(raw ?: @"") stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
  NSString *text = trimmed.lowercaseString;
  if (text.length == 0) return NO;

  if ([text hasPrefix:@"hex"]) {
    NSInteger len = 16;
    NSRange colon = [text rangeOfString:@":"];
    if (colon.location != NSNotFound) {
      NSInteger parsed = [[text substringFromIndex:colon.location + 1] integerValue];
      if (parsed <= 0) return NO;
      len = parsed;
    }
    if (len < 1 || len > 256) return NO;
    if (outHexLen) *outHexLen = len;
    return YES;
  }

  static NSDictionary<NSString *, NSNumber *> *map;
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    map = @{
      @"i8" : @(VMDataTypeInt8),
      @"int8" : @(VMDataTypeInt8),
      @"i16" : @(VMDataTypeInt16),
      @"int16" : @(VMDataTypeInt16),
      @"i32" : @(VMDataTypeInt32),
      @"int32" : @(VMDataTypeInt32),
      @"i64" : @(VMDataTypeInt64),
      @"int64" : @(VMDataTypeInt64),
      @"u8" : @(VMDataTypeUInt8),
      @"uint8" : @(VMDataTypeUInt8),
      @"u16" : @(VMDataTypeUInt16),
      @"uint16" : @(VMDataTypeUInt16),
      @"u32" : @(VMDataTypeUInt32),
      @"uint32" : @(VMDataTypeUInt32),
      @"u64" : @(VMDataTypeUInt64),
      @"uint64" : @(VMDataTypeUInt64),
      @"f32" : @(VMDataTypeFloat),
      @"float" : @(VMDataTypeFloat),
      @"f64" : @(VMDataTypeDouble),
      @"double" : @(VMDataTypeDouble),
      @"str" : @(VMDataTypeString),
      @"string" : @(VMDataTypeString),
    };
  });
  NSNumber *value = map[text];
  if (!value) return NO;
  if (outType) *outType = (VMDataType)value.integerValue;
  return YES;
}

static NSString *VMEngineValueString(id value, VMDataType type) {
  if ([value isKindOfClass:[NSString class]]) return (NSString *)value;
  if (![value isKindOfClass:[NSNumber class]]) return nil;
  NSNumber *number = (NSNumber *)value;
  switch (type) {
    case VMDataTypeUInt8:
    case VMDataTypeUInt16:
    case VMDataTypeUInt32:
    case VMDataTypeUInt64:
      return [NSString stringWithFormat:@"%llu", number.unsignedLongLongValue];
    case VMDataTypeInt8:
    case VMDataTypeInt16:
    case VMDataTypeInt32:
    case VMDataTypeInt64:
      return [NSString stringWithFormat:@"%lld", number.longLongValue];
    default:
      return number.stringValue;
  }
}

static NSString *VMNormalizeCondition(NSString *raw) {
  NSString *text = [(raw ?: @"") stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
  NSString *s = text.lowercaseString;
  if (s.length == 0) return @"eq";
  if ([s isEqualToString:@"="] || [s isEqualToString:@"=="] || [s isEqualToString:@"equal"]) return @"eq";
  if ([s isEqualToString:@"~"] || [s isEqualToString:@"between"]) return @"range";
  if ([s isEqualToString:@">"]) return @"gt";
  if ([s isEqualToString:@"<"]) return @"lt";
  if ([s isEqualToString:@"!="] || [s isEqualToString:@"not"]) return @"ne";
  if ([s isEqualToString:@"+"] || [s isEqualToString:@"increased"]) return @"inc";
  if ([s isEqualToString:@"-"] || [s isEqualToString:@"decreased"]) return @"dec";
  if ([s isEqualToString:@"!"] || [s isEqualToString:@"changed"]) return @"chg";
  if ([s isEqualToString:@"unchanged"]) return @"unchanged";
  return s;
}

static BOOL VMParseWatchMode(NSString *raw, VMWatchType *outType, VMWatchSize *outSize) {
  NSString *trimmed = [(raw ?: @"") stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
  NSString *text = trimmed.lowercaseString;
  if (text.length == 0) return NO;

  NSString *sizeText = nil;
  NSRange colon = [text rangeOfString:@":"];
  if (colon.location != NSNotFound) {
    sizeText = [text substringFromIndex:colon.location + 1];
    text = [text substringToIndex:colon.location];
  }

  VMWatchType type;
  if ([text isEqualToString:@"w"] || [text isEqualToString:@"write"]) {
    type = VMWatchTypeWrite;
  } else if ([text isEqualToString:@"r"] || [text isEqualToString:@"read"]) {
    type = VMWatchTypeRead;
  } else if ([text isEqualToString:@"rw"] || [text isEqualToString:@"wr"] || [text isEqualToString:@"readwrite"]) {
    type = VMWatchTypeReadWrite;
  } else {
    return NO;
  }

  NSInteger width = sizeText.length ? sizeText.integerValue : 4;
  VMWatchSize size;
  switch (width) {
    case 1: size = VMWatchSizeByte1; break;
    case 2: size = VMWatchSizeByte2; break;
    case 4: size = VMWatchSizeByte4; break;
    case 8: size = VMWatchSizeByte8; break;
    default: return NO;
  }
  if (outType) *outType = type;
  if (outSize) *outSize = size;
  return YES;
}

#pragma mark - Private interface

@interface VMCoreAdapter ()

- (NSDictionary *)vm_readEngineAt:(uint64_t)addr
                             type:(VMDataType)type
                           hexLen:(NSInteger)hexLen
                            error:(NSError **)err;

- (NSDictionary *)vm_readHexAt:(uint64_t)addr length:(NSUInteger)len error:(NSError **)err;

- (NSDictionary *)vm_readStringAt:(uint64_t)addr error:(NSError **)err;

- (NSDictionary *)vm_readScalarAt:(uint64_t)addr type:(VMDataType)type error:(NSError **)err;

- (NSDictionary *)vm_writeEngineAt:(uint64_t)addr
                              type:(VMDataType)type
                            hexLen:(NSInteger)hexLen
                             value:(id)value
                             error:(NSError **)err;

- (BOOL)vm_resolveCondition:(NSString *)condition
                       mode:(VMSearchMode *)mode
                      fuzzy:(VMFuzzyType *)fuzzy
              needsExisting:(BOOL *)needsExisting
                      error:(NSError **)err;

- (NSDictionary *)vm_searchWithMode:(VMSearchMode)mode
                              fuzzy:(VMFuzzyType)fuzzy
                              value:(NSString *)valueText
                               type:(VMDataType)type
                             isNext:(BOOL)isNext
                          condition:(NSString *)condition
                              error:(NSError **)err;

- (VMModuleInfo *)vm_moduleInfoForAddress:(uint64_t)addr;

- (NSArray<NSDictionary *> *)vm_mapChains:(NSArray<VMPointerChain *> *)chains;

- (void)vm_beginChainSearchAt:(uint64_t)addr
                       levels:(NSInteger)levels
                    maxOffset:(uint32_t)maxOffset
                  maxPerLevel:(NSInteger)maxPerLevel
                     moduleName:(nullable NSString *)moduleName
                   completion:(void (^)(NSDictionary *result, NSError *error))completion;

- (void)vm_collectHits;

- (NSDictionary *)vm_hitsPageFrom:(NSUInteger)startSeq;

- (NSDictionary *)vm_pageOfResults:(NSUInteger)pageSize;

- (NSDictionary *)vm_pageOfResultsFromOffset:(NSUInteger)offset
                                    pageSize:(NSUInteger)pageSize
                                    dataType:(VMDataType)dataType;

- (NSDictionary *)vm_disassembleAt:(uint64_t)pc total:(NSUInteger)total error:(NSError **)err;

- (NSDictionary *)vm_addWatchpointAt:(uint64_t)addr
                                type:(VMWatchType)watchType
                                size:(VMWatchSize)watchSize
                               error:(NSError **)err;

- (NSDictionary *)vm_removeWatchpointAt:(uint64_t)addr error:(NSError **)err;

- (NSDictionary *)vm_environmentSnapshot;

- (NSDictionary *)vm_moduleSnapshot:(NSError **)err;

@end

#pragma mark - VMCoreAdapter

@implementation VMCoreAdapter {
  dispatch_queue_t _engineQueue;
  dispatch_queue_t _workQueue;
  dispatch_semaphore_t _opGate;
  NSLock *_hitLock;
  NSMutableArray<NSNumber *> *_hitSeen;
  NSMutableArray<NSDictionary *> *_hitLog;
  NSUInteger _nextHitSeq;
}

+ (instancetype)shared {
  static VMCoreAdapter *instance;
  static dispatch_once_t onceToken;
  dispatch_once(&onceToken, ^{
    instance = [[VMCoreAdapter alloc] init];
  });
  return instance;
}

- (instancetype)init {
  self = [super init];
  if (self) {
    _engineQueue = dispatch_queue_create("com.vanson.mod.agent.core-adapter", DISPATCH_QUEUE_SERIAL);
    dispatch_queue_set_specific(_engineQueue, &kVMCoreAdapterQueueKey, (__bridge void *)self, NULL);
    _workQueue = dispatch_queue_create("com.vanson.mod.agent.core-adapter.work", DISPATCH_QUEUE_CONCURRENT);
    _opGate = dispatch_semaphore_create(1);
    _hitLock = [[NSLock alloc] init];
    _hitSeen = [@[ @0, @0, @0, @0 ] mutableCopy];
    _hitLog = [NSMutableArray array];
    _nextHitSeq = 1;
  }
  return self;
}

/// 所有同步引擎调用串行化到单一队列（可重入）。
- (void)vm_sync:(dispatch_block_t)block {
  if (dispatch_get_specific(&kVMCoreAdapterQueueKey) == (__bridge void *)self) {
    block();
    return;
  }
  dispatch_sync(_engineQueue, block);
}

- (BOOL)vm_acquireOp:(NSTimeInterval)timeout {
  return VMWaitOnSemaphore(_opGate, timeout);
}

- (void)vm_releaseOp {
  dispatch_semaphore_signal(_opGate);
}

- (void)vm_resetHitState {
  [_hitLock lock];
  _hitSeen = [@[ @0, @0, @0, @0 ] mutableCopy];
  [_hitLog removeAllObjects];
  _nextHitSeq = 1;
  [_hitLock unlock];
}

#pragma mark - 内存读写

- (NSDictionary *)readMemWithAddress:(uint64_t)addr type:(NSString *)type error:(NSError **)err {
  VMDataType dataType = VMDataTypeUInt32;
  NSInteger hexLen = -1;
  if (!VMParseValueType(type, &dataType, &hexLen)) {
    if (err) *err = VMAdapterError(VMCoreAdapterErrorInvalidArgument,
                                   [NSString stringWithFormat:@"unsupported type: %@", type ?: @"(null)"]);
    return nil;
  }
  __block NSDictionary *result = nil;
  __block NSError *failure = nil;
  [self vm_sync:^{
    result = [self vm_readEngineAt:addr type:dataType hexLen:hexLen error:&failure];
  }];
  if (failure) {
    if (err) *err = failure;
    return nil;
  }
  return result;
}

- (NSDictionary *)vm_readEngineAt:(uint64_t)addr
                             type:(VMDataType)type
                           hexLen:(NSInteger)hexLen
                            error:(NSError **)err {
  VMMemoryEngine *engine = [VMMemoryEngine shared];
  if (engine.targetTask == MACH_PORT_NULL) {
    if (err) *err = VMAdapterError(VMCoreAdapterErrorNotAttached, @"no process attached");
    return nil;
  }
  if (hexLen > 0) return [self vm_readHexAt:addr length:(NSUInteger)hexLen error:err];
  if (type == VMDataTypeString) return [self vm_readStringAt:addr error:err];
  return [self vm_readScalarAt:addr type:type error:err];
}

- (NSDictionary *)vm_readHexAt:(uint64_t)addr length:(NSUInteger)len error:(NSError **)err {
  VMMemoryEngine *engine = [VMMemoryEngine shared];
  NSData *data = [engine readRawMemory:addr length:(size_t)len];
  if (data.length != len) {
    if (err) *err = VMAdapterError(VMCoreAdapterErrorEngineFailure,
                                   [NSString stringWithFormat:@"read failed at %@", VMHexString(addr)]);
    return nil;
  }
  return @{@"address" : VMHexString(addr),
           @"type" : @"hex",
           @"hex" : [engine hexStringFromData:data] ?: @"",
           @"length" : @(data.length)};
}

- (NSDictionary *)vm_readStringAt:(uint64_t)addr error:(NSError **)err {
  NSString *text = [[VMMemoryEngine shared] readStringAtAddress:addr
                                                      encoding:VMStringEncodingUTF8
                                                      maxBytes:kVMReadStringMaxBytes];
  if (!text) {
    if (err) *err = VMAdapterError(VMCoreAdapterErrorEngineFailure,
                                   [NSString stringWithFormat:@"read failed at %@", VMHexString(addr)]);
    return nil;
  }
  return @{@"address" : VMHexString(addr), @"type" : @"str", @"value" : text, @"length" : @(text.length)};
}

- (NSDictionary *)vm_readScalarAt:(uint64_t)addr type:(VMDataType)type error:(NSError **)err {
  VMMemoryEngine *engine = [VMMemoryEngine shared];
  NSString *value = [engine readAddress:addr type:type];
  if (!value || [value isEqualToString:@"(Null)"] || [value isEqualToString:@"? ?"]) {
    if (err) *err = VMAdapterError(VMCoreAdapterErrorEngineFailure,
                                   [NSString stringWithFormat:@"read failed at %@", VMHexString(addr)]);
    return nil;
  }
  NSData *raw = [engine readRawMemory:addr length:VMSizeForType(type)];
  return @{@"address" : VMHexString(addr),
           @"type" : VMTypeName(type),
           @"value" : value,
           @"hex" : raw ? ([engine hexStringFromData:raw] ?: @"") : @""};
}

- (NSDictionary *)writeMemWithAddress:(uint64_t)addr
                                 type:(NSString *)type
                                value:(id)value
                                error:(NSError **)err {
  VMDataType dataType = VMDataTypeUInt32;
  NSInteger hexLen = -1;
  if (!VMParseValueType(type, &dataType, &hexLen)) {
    if (err) *err = VMAdapterError(VMCoreAdapterErrorInvalidArgument,
                                   [NSString stringWithFormat:@"unsupported type: %@", type ?: @"(null)"]);
    return nil;
  }
  __block NSDictionary *result = nil;
  __block NSError *failure = nil;
  [self vm_sync:^{
    result = [self vm_writeEngineAt:addr type:dataType hexLen:hexLen value:value error:&failure];
  }];
  if (failure) {
    if (err) *err = failure;
    return nil;
  }
  return result;
}

- (NSDictionary *)vm_writeEngineAt:(uint64_t)addr
                              type:(VMDataType)type
                            hexLen:(NSInteger)hexLen
                             value:(id)value
                             error:(NSError **)err {
  VMMemoryEngine *engine = [VMMemoryEngine shared];
  if (engine.targetTask == MACH_PORT_NULL) {
    if (err) *err = VMAdapterError(VMCoreAdapterErrorNotAttached, @"no process attached");
    return nil;
  }
  if (hexLen > 0) {
    NSString *hex = [value isKindOfClass:[NSString class]] ? (NSString *)value : nil;
    if (hex.length == 0) {
      if (err) *err = VMAdapterError(VMCoreAdapterErrorInvalidArgument, @"hex write requires a hex string");
      return nil;
    }
    NSData *data = [engine dataFromHexString:hex];
    if (data.length == 0 || ![engine writeRawData:data toAddress:addr]) {
      if (err) *err = VMAdapterError(VMCoreAdapterErrorEngineFailure,
                                     [NSString stringWithFormat:@"write failed at %@", VMHexString(addr)]);
      return nil;
    }
    return @{@"address" : VMHexString(addr),
             @"type" : @"hex",
             @"hex" : [engine hexStringFromData:data] ?: @"",
             @"written" : @(data.length),
             @"ok" : @YES};
  }
  NSString *text = VMEngineValueString(value, type);
  if (!text) {
    if (err) *err = VMAdapterError(VMCoreAdapterErrorInvalidArgument, @"value must be NSString or NSNumber");
    return nil;
  }
  NSString *oldValue = (type == VMDataTypeString)
                           ? [engine readStringAtAddress:addr encoding:VMStringEncodingUTF8 maxBytes:kVMReadStringMaxBytes]
                           : [engine readAddress:addr type:type];
  if ([oldValue isEqualToString:@"(Null)"] || [oldValue isEqualToString:@"? ?"]) oldValue = nil;
  if (![engine writeAddress:addr value:text type:type]) {
    if (err) *err = VMAdapterError(VMCoreAdapterErrorEngineFailure,
                                   [NSString stringWithFormat:@"write failed at %@", VMHexString(addr)]);
    return nil;
  }
  return @{@"address" : VMHexString(addr),
           @"type" : VMTypeName(type),
           @"value" : text,
           @"old_value" : oldValue ?: (id)[NSNull null],
           @"ok" : @YES};
}

#pragma mark - 原始字节读写（CE 适配器）

- (NSData *)readRawMemoryAt:(uint64_t)addr length:(NSUInteger)length error:(NSError **)err {
  if (length == 0) {
    if (err) *err = VMAdapterError(VMCoreAdapterErrorInvalidArgument, @"read length must be positive");
    return nil;
  }
  if (length > 64u * 1024u * 1024u) {
    if (err) *err = VMAdapterError(VMCoreAdapterErrorInvalidArgument, @"read length exceeds 64MB cap");
    return nil;
  }
  __block NSData *data = nil;
  __block NSError *failure = nil;
  [self vm_sync:^{
    VMMemoryEngine *engine = [VMMemoryEngine shared];
    if (engine.targetTask == MACH_PORT_NULL) {
      failure = VMAdapterError(VMCoreAdapterErrorNotAttached, @"no process attached");
      return;
    }
    NSData *raw = [engine readRawMemory:addr length:(size_t)length];
    if (raw.length != length) {
      failure = VMAdapterError(VMCoreAdapterErrorEngineFailure,
                               [NSString stringWithFormat:@"raw read failed at %@ (%lu bytes)",
                                                          VMHexString(addr),
                                                          (unsigned long)length]);
      return;
    }
    data = raw;
  }];
  if (failure) {
    if (err) *err = failure;
    return nil;
  }
  return data;
}

- (NSDictionary *)writeRawMemory:(NSData *)data toAddress:(uint64_t)addr error:(NSError **)err {
  if (!data || data.length == 0) {
    if (err) *err = VMAdapterError(VMCoreAdapterErrorInvalidArgument, @"write data is empty");
    return nil;
  }
  if (data.length > 16u * 1024u * 1024u) {
    if (err) *err = VMAdapterError(VMCoreAdapterErrorInvalidArgument, @"write length exceeds 16MB cap");
    return nil;
  }
  __block NSDictionary *result = nil;
  __block NSError *failure = nil;
  [self vm_sync:^{
    VMMemoryEngine *engine = [VMMemoryEngine shared];
    if (engine.targetTask == MACH_PORT_NULL) {
      failure = VMAdapterError(VMCoreAdapterErrorNotAttached, @"no process attached");
      return;
    }
    if (![engine writeRawData:data toAddress:addr]) {
      failure = VMAdapterError(VMCoreAdapterErrorEngineFailure,
                               [NSString stringWithFormat:@"raw write failed at %@ (%lu bytes)",
                                                          VMHexString(addr),
                                                          (unsigned long)data.length]);
      return;
    }
    result = @{@"address" : VMHexString(addr),
               @"written" : @(data.length),
               @"ok" : @YES};
  }];
  if (failure) {
    if (err) *err = failure;
    return nil;
  }
  return result;
}

#pragma mark - 搜索

- (NSDictionary *)searchWithValue:(id)value
                             type:(NSString *)type
                        condition:(NSString *)cond
                            error:(NSError **)err {
  VMDataType dataType = VMDataTypeUInt32;
  NSInteger hexLen = -1;
  if (!VMParseValueType(type, &dataType, &hexLen)) {
    if (err) *err = VMAdapterError(VMCoreAdapterErrorInvalidArgument,
                                   [NSString stringWithFormat:@"unsupported type: %@", type ?: @"(null)"]);
    return nil;
  }
  if (hexLen > 0) {
    if (err) *err = VMAdapterError(VMCoreAdapterErrorUnsupported, @"hex search is not supported by the engine");
    return nil;
  }
  NSString *valueText = VMEngineValueString(value, dataType);
  if (!valueText) {
    if (err) *err = VMAdapterError(VMCoreAdapterErrorInvalidArgument, @"value must be NSString or NSNumber");
    return nil;
  }

  NSString *condition = VMNormalizeCondition(cond);
  VMSearchMode mode = VMSearchModeExact;
  VMFuzzyType fuzzy = VMFuzzyUnchanged;
  BOOL needsExisting = NO;
  if (![self vm_resolveCondition:condition mode:&mode fuzzy:&fuzzy needsExisting:&needsExisting error:err]) {
    return nil;
  }

  __block NSUInteger existing = 0;
  [self vm_sync:^{
    existing = [VMMemoryEngine shared].resultCount;
  }];
  if (needsExisting && existing == 0) {
    if (err) *err = VMAdapterError(VMCoreAdapterErrorUnsupported,
                                   [NSString stringWithFormat:@"condition '%@' requires an existing result set; run eq/range first",
                                                              condition]);
    return nil;
  }
  return [self vm_searchWithMode:mode
                           fuzzy:fuzzy
                           value:valueText
                            type:dataType
                          isNext:(existing > 0)
                       condition:condition
                           error:err];
}

- (BOOL)vm_resolveCondition:(NSString *)condition
                       mode:(VMSearchMode *)mode
                      fuzzy:(VMFuzzyType *)fuzzy
              needsExisting:(BOOL *)needsExisting
                      error:(NSError **)err {
  BOOL needs = NO;
  VMSearchMode resolved = VMSearchModeExact;
  VMFuzzyType fuzzyType = VMFuzzyUnchanged;
  if ([condition isEqualToString:@"eq"]) {
    resolved = VMSearchModeExact;
  } else if ([condition isEqualToString:@"range"]) {
    resolved = VMSearchModeBetween;
  } else if ([condition isEqualToString:@"gt"]) {
    resolved = VMSearchModeFuzzy; fuzzyType = VMFuzzyGreater; needs = YES;
  } else if ([condition isEqualToString:@"lt"]) {
    resolved = VMSearchModeFuzzy; fuzzyType = VMFuzzyLess; needs = YES;
  } else if ([condition isEqualToString:@"inc"]) {
    resolved = VMSearchModeFuzzy; fuzzyType = VMFuzzyIncreasedBy; needs = YES;
  } else if ([condition isEqualToString:@"dec"]) {
    resolved = VMSearchModeFuzzy; fuzzyType = VMFuzzyDecreasedBy; needs = YES;
  } else if ([condition isEqualToString:@"chg"]) {
    resolved = VMSearchModeFuzzy; fuzzyType = VMFuzzyChanged; needs = YES;
  } else if ([condition isEqualToString:@"unchanged"]) {
    resolved = VMSearchModeFuzzy; fuzzyType = VMFuzzyUnchanged; needs = YES;
  } else {
    if (err) *err = VMAdapterError(VMCoreAdapterErrorUnsupported,
                                   [NSString stringWithFormat:@"unsupported condition: %@", condition]);
    return NO;
  }
  if (mode) *mode = resolved;
  if (fuzzy) *fuzzy = fuzzyType;
  if (needsExisting) *needsExisting = needs;
  return YES;
}

- (NSDictionary *)vm_searchWithMode:(VMSearchMode)mode
                              fuzzy:(VMFuzzyType)fuzzy
                              value:(NSString *)valueText
                               type:(VMDataType)type
                             isNext:(BOOL)isNext
                          condition:(NSString *)condition
                              error:(NSError **)err {
  if (![self vm_acquireOp:kVMSearchTimeout]) {
    if (err) *err = VMAdapterError(VMCoreAdapterErrorTimeout, @"another long-running engine operation is in progress");
    return nil;
  }
  __block NSUInteger count = 0;
  __block NSString *message = nil;
  dispatch_semaphore_t sema = dispatch_semaphore_create(0);
  [[VMMemoryEngine shared] scanMemoryWithMode:mode
                                       valStr:valueText
                                     dataType:type
                                    fuzzyType:fuzzy
                                 isNextSearch:isNext
                                   completion:^(NSUInteger resultCount, NSString *msg) {
                                     count = resultCount;
                                     message = [msg copy];
                                     dispatch_semaphore_signal(sema);
                                   }];
  BOOL finished = VMWaitOnSemaphore(sema, kVMSearchTimeout);
  [self vm_releaseOp];
  if (!finished) {
    if (err) *err = VMAdapterError(VMCoreAdapterErrorTimeout, @"search timed out");
    return nil;
  }
  return @{@"type" : VMTypeName(type),
           @"condition" : condition,
           @"value" : valueText,
           @"count" : @(count),
           @"total" : @([VMMemoryEngine shared].resultCount),
           @"next_scan" : @(isNext),
           @"message" : message ?: @""};
}

- (NSDictionary *)searchExactWithValue:(NSString *)value
                                   type:(NSString *)type
                                 refine:(BOOL)refine
                                  error:(NSError **)err {
  VMDataType dataType = VMDataTypeUInt32;
  NSInteger hexLen = -1;
  if (!VMParseValueType(type, &dataType, &hexLen)) {
    if (err) *err = VMAdapterError(VMCoreAdapterErrorInvalidArgument,
                                   [NSString stringWithFormat:@"unsupported type: %@", type ?: @"(null)"]);
    return nil;
  }
  if (hexLen > 0) {
    if (err) *err = VMAdapterError(VMCoreAdapterErrorUnsupported, @"hex search is not supported by the engine");
    return nil;
  }
  if (![value isKindOfClass:[NSString class]] || value.length == 0) {
    if (err) *err = VMAdapterError(VMCoreAdapterErrorInvalidArgument, @"value is required");
    return nil;
  }
  return [self vm_searchWithMode:VMSearchModeExact
                           fuzzy:VMFuzzyUnchanged
                           value:value
                            type:dataType
                          isNext:refine
                       condition:@"eq"
                           error:err];
}

- (NSDictionary *)getSearchResultsWithOffset:(NSUInteger)offset
                                       limit:(NSUInteger)limit
                                    dataType:(nullable NSString *)typeName
                                       error:(NSError **)err {
  __block VMDataType overrideType = VMDataTypeUInt32;
  BOOL hasOverride = NO;
  if (typeName.length > 0) {
    NSInteger hexLen = -1;
    if (!VMParseValueType(typeName, &overrideType, &hexLen) || hexLen > 0) {
      if (err) *err = VMAdapterError(VMCoreAdapterErrorInvalidArgument,
                                     [NSString stringWithFormat:@"unsupported type: %@", typeName]);
      return nil;
    }
    hasOverride = YES;
  }
  NSUInteger pageSize = limit == 0 ? kVMSearchPageDefault : limit;
  if (pageSize > kVMSearchPageCap) pageSize = kVMSearchPageCap;
  if (![self vm_acquireOp:5.0]) {
    if (err) *err = VMAdapterError(VMCoreAdapterErrorTimeout, @"engine is busy with a long-running operation");
    return nil;
  }
  __block NSDictionary *result = nil;
  [self vm_sync:^{
    VMMemoryEngine *engine = [VMMemoryEngine shared];
    VMDataType useType = hasOverride ? overrideType : engine.currentDataType;
    result = [self vm_pageOfResultsFromOffset:offset pageSize:pageSize dataType:useType];
  }];
  [self vm_releaseOp];
  return result;
}

- (NSDictionary *)clearSearchWithError:(NSError **)err {
  __block NSDictionary *result = nil;
  [self vm_sync:^{
    VMMemoryEngine *engine = [VMMemoryEngine shared];
    [engine clearSession];
    if ([engine hasFastFuzzySnapshot]) {
      [engine clearFastFuzzySnapshot];
    }
    result = @{@"cleared" : @YES, @"total" : @(engine.resultCount)};
  }];
  (void)err;
  return result;
}

- (NSDictionary *)searchNearbyWithValue:(NSString *)value
                                   type:(NSString *)type
                                  range:(uint64_t)range
                                  error:(NSError **)err {
  VMDataType dataType = VMDataTypeUInt32;
  NSInteger hexLen = -1;
  if (!VMParseValueType(type, &dataType, &hexLen) || hexLen > 0) {
    if (err) *err = VMAdapterError(VMCoreAdapterErrorInvalidArgument,
                                   [NSString stringWithFormat:@"unsupported type: %@", type ?: @"(null)"]);
    return nil;
  }
  if (![value isKindOfClass:[NSString class]] || value.length == 0) {
    if (err) *err = VMAdapterError(VMCoreAdapterErrorInvalidArgument, @"value is required");
    return nil;
  }
  if (![self vm_acquireOp:kVMSearchTimeout]) {
    if (err) *err = VMAdapterError(VMCoreAdapterErrorTimeout, @"another long-running engine operation is in progress");
    return nil;
  }
  __block NSUInteger count = 0;
  __block NSString *message = nil;
  dispatch_semaphore_t sema = dispatch_semaphore_create(0);
  [[VMMemoryEngine shared] scanNearbyWithTarget:value
                                       dataType:dataType
                                          range:range
                                     completion:^(NSUInteger resultCount, NSString *msg) {
                                       count = resultCount;
                                       message = [msg copy];
                                       dispatch_semaphore_signal(sema);
                                     }];
  BOOL finished = VMWaitOnSemaphore(sema, kVMSearchTimeout);
  [self vm_releaseOp];
  if (!finished) {
    if (err) *err = VMAdapterError(VMCoreAdapterErrorTimeout, @"nearby search timed out");
    return nil;
  }
  return @{@"type" : VMTypeName(dataType),
           @"value" : value,
           @"range" : @(range),
           @"count" : @(count),
           @"total" : @([VMMemoryEngine shared].resultCount),
           @"message" : message ?: @""};
}

- (NSDictionary *)fuzzySearchWithAction:(NSString *)action
                                   type:(NSString *)type
                                  error:(NSError **)err {
  VMDataType dataType = VMDataTypeUInt32;
  NSInteger hexLen = -1;
  if (!VMParseValueType(type, &dataType, &hexLen) || hexLen > 0) {
    if (err) *err = VMAdapterError(VMCoreAdapterErrorInvalidArgument,
                                   [NSString stringWithFormat:@"unsupported type: %@", type ?: @"(null)"]);
    return nil;
  }
  NSString *normalized = [(action ?: @"") lowercaseString];
  BOOL isInit = [normalized isEqualToString:@"init"];
  VMFilterMode filterMode = VMFilterModeChanged;
  if ([normalized isEqualToString:@"changed"]) {
    filterMode = VMFilterModeChanged;
  } else if ([normalized isEqualToString:@"unchanged"]) {
    filterMode = VMFilterModeUnchanged;
  } else if ([normalized isEqualToString:@"increased"]) {
    filterMode = VMFilterModeIncreased;
  } else if ([normalized isEqualToString:@"decreased"]) {
    filterMode = VMFilterModeDecreased;
  } else if (!isInit) {
    if (err) *err = VMAdapterError(VMCoreAdapterErrorInvalidArgument,
                                   @"action must be one of init|changed|unchanged|increased|decreased");
    return nil;
  }

  if (![self vm_acquireOp:kVMSearchTimeout]) {
    if (err) *err = VMAdapterError(VMCoreAdapterErrorTimeout, @"another long-running engine operation is in progress");
    return nil;
  }
  __block NSUInteger count = 0;
  __block NSString *message = nil;
  __block BOOL success = YES;
  dispatch_semaphore_t sema = dispatch_semaphore_create(0);
  VMMemoryEngine *engine = [VMMemoryEngine shared];
  if (isInit) {
    [engine fastFuzzyInitWithCompletion:^(BOOL initSuccess, NSString *msg, NSUInteger addressCount) {
      success = initSuccess;
      count = addressCount;
      message = [msg copy];
      dispatch_semaphore_signal(sema);
    }];
  } else {
    [engine fastFuzzyFilterWithMode:filterMode
                           dataType:dataType
                         completion:^(NSUInteger resultCount, NSString *msg) {
                           count = resultCount;
                           message = [msg copy];
                           dispatch_semaphore_signal(sema);
                         }];
  }
  BOOL finished = VMWaitOnSemaphore(sema, kVMSearchTimeout);
  [self vm_releaseOp];
  if (!finished) {
    if (err) *err = VMAdapterError(VMCoreAdapterErrorTimeout, @"fuzzy search timed out");
    return nil;
  }
  return @{@"action" : normalized,
           @"type" : VMTypeName(dataType),
           @"success" : @(success),
           @"count" : @(count),
           @"total" : @(engine.resultCount),
           @"message" : message ?: @""};
}

- (NSDictionary *)searchSignatureWithPattern:(NSString *)pattern
                                       module:(nullable NSString *)moduleName
                                       offset:(NSUInteger)offset
                                     dataType:(nullable NSString *)typeName
                                        error:(NSError **)err {
  if (![pattern isKindOfClass:[NSString class]] || pattern.length == 0) {
    if (err) *err = VMAdapterError(VMCoreAdapterErrorInvalidArgument, @"pattern is required");
    return nil;
  }
  __block VMDataType valueType = VMDataTypeUInt32;
  BOOL hasValueType = NO;
  if (typeName.length > 0) {
    NSInteger hexLen = -1;
    if (!VMParseValueType(typeName, &valueType, &hexLen) || hexLen > 0) {
      if (err) *err = VMAdapterError(VMCoreAdapterErrorInvalidArgument,
                                     [NSString stringWithFormat:@"unsupported type: %@", typeName]);
      return nil;
    }
    hasValueType = YES;
  }
  __block BOOL attached = NO;
  [self vm_sync:^{ attached = [VMMemoryEngine shared].targetTask != MACH_PORT_NULL; }];
  if (!attached) {
    if (err) *err = VMAdapterError(VMCoreAdapterErrorNotAttached, @"no process attached");
    return nil;
  }
  if (![self vm_acquireOp:kVMSearchTimeout]) {
    if (err) *err = VMAdapterError(VMCoreAdapterErrorTimeout, @"another long-running engine operation is in progress");
    return nil;
  }
  __block NSArray<VMScanResultItem *> *matches = nil;
  dispatch_semaphore_t sema = dispatch_semaphore_create(0);
  VMMemoryEngine *engine = [VMMemoryEngine shared];
  if (moduleName.length > 0) {
    [engine fastScanSignature:pattern inModule:moduleName completion:^(NSArray<VMScanResultItem *> *results) {
      matches = results ?: @[];
      dispatch_semaphore_signal(sema);
    }];
  } else {
    [engine scanSignature:pattern rangeStart:0 rangeEnd:0 completion:^(NSArray<VMScanResultItem *> *results) {
      matches = results ?: @[];
      dispatch_semaphore_signal(sema);
    }];
  }
  BOOL finished = VMWaitOnSemaphore(sema, kVMSearchTimeout);
  [self vm_releaseOp];
  if (!finished) {
    if (err) *err = VMAdapterError(VMCoreAdapterErrorTimeout, @"signature scan timed out");
    return nil;
  }
  NSArray<VMScanResultItem *> *results = matches ?: @[];
  __block NSDictionary *out = nil;
  [self vm_sync:^{
    VMMemoryEngine *engine2 = [VMMemoryEngine shared];
    NSMutableArray<NSDictionary *> *items = [NSMutableArray array];
    NSUInteger cap = 200;
    for (VMScanResultItem *item in results) {
      if (items.count >= cap) break;
      uint64_t address = item.address + (uint64_t)offset;
      NSMutableDictionary *entry = [NSMutableDictionary dictionary];
      entry[@"address"] = VMHexString(address);
      if (offset > 0) entry[@"match_address"] = VMHexString(item.address);
      NSString *symbol = [engine2 symbolicateAddress:address];
      if (symbol.length > 0) entry[@"symbol"] = symbol;
      if (hasValueType) {
        NSString *value = [engine2 readAddress:address type:valueType];
        entry[@"type"] = VMTypeName(valueType);
        entry[@"value"] = (value && ![value isEqualToString:@"? ?"] && ![value isEqualToString:@"(Null)"]) ? value : @"";
      }
      [items addObject:entry];
    }
    out = @{@"pattern" : pattern,
            @"module" : moduleName ?: @"",
            @"offset" : @(offset),
            @"count" : @(results.count),
            @"returned" : @(items.count),
            @"truncated" : @(results.count > items.count),
            @"items" : items};
  }];
  return out;
}

- (NSDictionary *)getSearchResultsWithLimit:(int)limit error:(NSError **)err {
  NSUInteger pageSize = limit <= 0 ? kVMSearchPageDefault : (NSUInteger)limit;
  if (pageSize > kVMSearchPageCap) pageSize = kVMSearchPageCap;
  if (![self vm_acquireOp:5.0]) {
    if (err) *err = VMAdapterError(VMCoreAdapterErrorTimeout, @"engine is busy with a long-running operation");
    return nil;
  }
  __block NSDictionary *result = nil;
  [self vm_sync:^{
    result = [self vm_pageOfResults:pageSize];
  }];
  [self vm_releaseOp];
  (void)err;
  return result;
}

- (NSDictionary *)vm_pageOfResults:(NSUInteger)pageSize {
  VMMemoryEngine *engine = [VMMemoryEngine shared];
  return [self vm_pageOfResultsFromOffset:0 pageSize:pageSize dataType:engine.currentDataType];
}

- (NSDictionary *)vm_pageOfResultsFromOffset:(NSUInteger)offset
                                    pageSize:(NSUInteger)pageSize
                                    dataType:(VMDataType)dataType {
  VMMemoryEngine *engine = [VMMemoryEngine shared];
  NSUInteger total = engine.resultCount;
  if (total == 0) {
    return @{@"total" : @0,
             @"returned" : @0,
             @"offset" : @(offset),
             @"items" : @[],
             @"next_offset" : @(offset),
             @"type" : VMTypeName(dataType)};
  }
  if (offset >= total) {
    return @{@"total" : @(total),
             @"returned" : @0,
             @"offset" : @(offset),
             @"items" : @[],
             @"next_offset" : @(offset),
             @"type" : VMTypeName(dataType)};
  }
  NSUInteger count = MIN(pageSize, total - offset);
  NSMutableArray<NSDictionary *> *items = [NSMutableArray arrayWithCapacity:count];
  for (NSUInteger i = 0; i < count; i++) {
    NSUInteger index = offset + i;
    VMScanResultItem *item = [engine getResultItemAtIndex:index dataType:dataType];
    if (!item) break;
    NSString *value = item.valueStr;
    if (value.length == 0 && item.type == VMDataTypeString) {
      value = [engine readStringAtAddress:item.address encoding:item.stringEncoding maxBytes:kVMReadStringMaxBytes];
    }
    [items addObject:@{@"index" : @(index),
                       @"address" : VMHexString(item.address),
                       @"type" : VMTypeName(item.type),
                       @"value" : value ?: @""}];
  }
  return @{@"total" : @(total),
           @"returned" : @(items.count),
           @"offset" : @(offset),
           @"type" : VMTypeName(dataType),
           @"items" : items,
           @"next_offset" : @(offset + items.count)};
}

#pragma mark - 指针链

- (NSDictionary *)pointerChainFrom:(uint64_t)addr depth:(int)depth error:(NSError **)err {
  NSInteger levels = depth <= 0 ? 3 : MIN((NSInteger)depth, 8);
  return [self searchPointerChainsWithTargetAddress:addr
                                           maxDepth:(int)levels
                                          maxOffset:kVMChainMaxOffset
                                         maxResults:0
                                         moduleName:nil
                                              error:err];
}

- (NSDictionary *)searchPointerChainsWithTargetAddress:(uint64_t)target
                                               maxDepth:(int)maxDepth
                                              maxOffset:(uint32_t)maxOffset
                                             maxResults:(NSUInteger)maxResults
                                             moduleName:(nullable NSString *)moduleName
                                                  error:(NSError **)err {
  if (target < 0x10000) {
    if (err) *err = VMAdapterError(VMCoreAdapterErrorInvalidArgument, @"target address is invalid");
    return nil;
  }
  NSInteger levels = maxDepth <= 0 ? 3 : MIN((NSInteger)maxDepth, 8);
  uint32_t effectiveOffset = maxOffset > 0 ? maxOffset : kVMChainMaxOffset;
  if (![self vm_acquireOp:kVMChainTimeout]) {
    if (err) *err = VMAdapterError(VMCoreAdapterErrorTimeout, @"another long-running engine operation is in progress");
    return nil;
  }
  __block NSDictionary *result = nil;
  __block NSError *failure = nil;
  dispatch_semaphore_t sema = dispatch_semaphore_create(0);
  dispatch_async(_workQueue, ^{
    [self vm_beginChainSearchAt:target
                         levels:levels
                      maxOffset:effectiveOffset
                    maxPerLevel:kVMChainMaxPerLevel
                     moduleName:moduleName
                     completion:^(NSDictionary *chainResult, NSError *chainError) {
                       result = chainResult;
                       failure = chainError;
                       dispatch_semaphore_signal(sema);
                     }];
  });
  BOOL finished = VMWaitOnSemaphore(sema, kVMChainTimeout);
  if (!finished) {
    dispatch_async(_workQueue, ^{
      [[VMMemoryEngine shared] clearSnapshot];
    });
  }
  [self vm_releaseOp];
  if (!finished) {
    if (err) *err = VMAdapterError(VMCoreAdapterErrorTimeout, @"pointer chain search timed out");
    return nil;
  }
  if (failure) {
    if (err) *err = failure;
    return nil;
  }
  if (!result) return nil;
  NSMutableDictionary *finalResult = [result mutableCopy];
  finalResult[@"max_offset"] = VMHexString(effectiveOffset);
  finalResult[@"max_results"] = @(maxResults);
  NSArray *chains = finalResult[@"chains"];
  if (maxResults > 0 && chains.count > maxResults) {
    finalResult[@"chains"] = [chains subarrayWithRange:NSMakeRange(0, maxResults)];
    finalResult[@"truncated"] = @YES;
  } else {
    finalResult[@"truncated"] = @NO;
  }
  finalResult[@"chain_count"] = @([finalResult[@"chains"] count]);
  return finalResult;
}

- (NSDictionary *)resolvePointerChainWithModule:(nullable NSString *)moduleName
                                    baseAddress:(nullable NSString *)baseAddress
                                        offsets:(NSArray *)offsets
                                       dataType:(nullable NSString *)typeName
                                          error:(NSError **)err {
  VMDataType dataType = VMDataTypeInt32;
  NSInteger hexLen = -1;
  if (typeName.length > 0) {
    if (!VMParseValueType(typeName, &dataType, &hexLen)) {
      if (err) *err = VMAdapterError(VMCoreAdapterErrorInvalidArgument,
                                     [NSString stringWithFormat:@"unsupported type: %@", typeName]);
      return nil;
    }
    if (hexLen > 0) dataType = VMDataTypeUInt64;
  }

  if (![offsets isKindOfClass:[NSArray class]] || offsets.count == 0) {
    if (err) *err = VMAdapterError(VMCoreAdapterErrorInvalidArgument, @"offsets must be a non-empty array");
    return nil;
  }
  NSMutableArray<NSNumber *> *chainOffsets = [NSMutableArray arrayWithCapacity:offsets.count];
  for (id raw in offsets) {
    uint64_t value = 0;
    if (!VMParseU64Value(raw, &value)) {
      if (err) *err = VMAdapterError(VMCoreAdapterErrorInvalidArgument, @"offsets must contain hex/decimal integers");
      return nil;
    }
    [chainOffsets addObject:@(value)];
  }

  __block NSDictionary *result = nil;
  __block NSError *failure = nil;
  [self vm_sync:^{
    VMMemoryEngine *engine = [VMMemoryEngine shared];
    if (engine.targetTask == MACH_PORT_NULL) {
      failure = VMAdapterError(VMCoreAdapterErrorNotAttached, @"no process attached");
      return;
    }
    uint64_t base = 0;
    NSString *trimmedModule = [moduleName stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (baseAddress.length > 0) {
      if (!VMParseU64Value(baseAddress, &base) || base == 0) {
        failure = VMAdapterError(VMCoreAdapterErrorInvalidArgument, @"baseAddress is invalid");
        return;
      }
    } else if (trimmedModule.length > 0) {
      base = [engine findModuleBaseAddress:trimmedModule];
      if (base == 0) {
        [engine loadRemoteModules];
        base = [engine findModuleBaseAddress:trimmedModule];
      }
      if (base == 0) {
        failure = VMAdapterError(VMCoreAdapterErrorNotFound,
                                 [NSString stringWithFormat:@"module not found: %@", trimmedModule]);
        return;
      }
    } else {
      failure = VMAdapterError(VMCoreAdapterErrorInvalidArgument, @"moduleName or baseAddress is required");
      return;
    }

    uint64_t resolved = [engine resolvePointerChain:base offsets:chainOffsets];
    if (resolved == 0) {
      failure = VMAdapterError(VMCoreAdapterErrorNotFound,
                               [NSString stringWithFormat:@"pointer chain resolved to null (base=0x%llx)",
                                                          (unsigned long long)base]);
      return;
    }
    NSString *value = nil;
    if (dataType == VMDataTypeString) {
      value = [engine readStringAtAddress:resolved encoding:VMStringEncodingUTF8 maxBytes:kVMReadStringMaxBytes];
    } else {
      value = [engine readAddress:resolved type:dataType];
      if ([value isEqualToString:@"(Null)"] || [value isEqualToString:@"? ?"]) value = nil;
    }
    if (!value) {
      failure = VMAdapterError(VMCoreAdapterErrorEngineFailure,
                               [NSString stringWithFormat:@"read failed at resolved address %@", VMHexString(resolved)]);
      return;
    }
    NSData *raw = [engine readRawMemory:resolved length:VMSizeForType(dataType)];
    NSMutableDictionary *out = [NSMutableDictionary dictionary];
    out[@"module"] = trimmedModule ?: @"";
    out[@"base"] = VMHexString(base);
    out[@"offsets"] = chainOffsets;
    out[@"address"] = VMHexString(resolved);
    out[@"type"] = VMTypeName(dataType);
    out[@"value"] = value;
    out[@"hex"] = raw ? ([engine hexStringFromData:raw] ?: @"") : @"";
    result = out;
  }];
  if (failure) {
    if (err) *err = failure;
    return nil;
  }
  return result;
}

- (void)vm_beginChainSearchAt:(uint64_t)addr
                       levels:(NSInteger)levels
                    maxOffset:(uint32_t)maxOffset
                  maxPerLevel:(NSInteger)maxPerLevel
                     moduleName:(nullable NSString *)moduleName
                   completion:(void (^)(NSDictionary *result, NSError *error))completion {
  VMMemoryEngine *engine = [VMMemoryEngine shared];
  if (engine.targetTask == MACH_PORT_NULL) {
    completion(nil, VMAdapterError(VMCoreAdapterErrorNotAttached, @"no process attached"));
    return;
  }
  VMModuleInfo *selected = nil;
  if (moduleName.length > 0) {
    NSString *targetName = [moduleName lastPathComponent];
    for (VMModuleInfo *module in [engine loadRemoteModules]) {
      NSString *moduleShort = [module.name lastPathComponent];
      if ([moduleShort isEqualToString:targetName] ||
          [module.name isEqualToString:moduleName] ||
          [module.path isEqualToString:moduleName]) {
        selected = module;
        break;
      }
    }
    if (!selected) {
      completion(nil, VMAdapterError(VMCoreAdapterErrorNotFound,
                                     [NSString stringWithFormat:@"anchor module not found: %@", moduleName]));
      return;
    }
  } else {
    selected = [self vm_moduleInfoForAddress:addr];
  }
  uint64_t baseStart = selected ? selected.loadAddress : kVMChainHeapStart;
  uint64_t baseEnd = selected ? (baseStart + selected.size) : kVMChainHeapEnd;

  [engine takeGlobalSnapshotObjC];
  if (engine.targetTask == MACH_PORT_NULL) {
    [engine clearSnapshot];
    completion(nil, VMAdapterError(VMCoreAdapterErrorNotAttached, @"process detached during snapshot"));
    return;
  }
  [engine autoSearchPointerChainObjCEx:addr
                             heapStart:kVMChainHeapStart
                               heapEnd:kVMChainHeapEnd
                            baseStart:baseStart
                              baseEnd:baseEnd
                            maxLevels:levels
                          maxPerLevel:maxPerLevel
                            maxOffset:maxOffset
                        selectedModule:selected
                         progressBlock:^(NSInteger level, NSUInteger found) {
                         }
                            completion:^(NSArray<VMPointerChain *> *chains) {
                              NSArray<NSDictionary *> *mapped = [self vm_mapChains:chains];
                              [engine clearSnapshot];
                              completion(@{@"target" : VMHexString(addr),
                                           @"depth" : @(levels),
                                           @"chain_count" : @(mapped.count),
                                           @"chains" : mapped},
                                         nil);
                            }];
}

- (VMModuleInfo *)vm_moduleInfoForAddress:(uint64_t)addr {
  VMMemoryEngine *engine = [VMMemoryEngine shared];
  VMModuleMatch *match = [engine findModuleForAddress:addr];
  if (!match) return nil;
  for (VMModuleInfo *module in [engine loadRemoteModules]) {
    if ([module.name isEqualToString:match.moduleName]) return module;
  }
  return nil;
}

- (NSArray<NSDictionary *> *)vm_mapChains:(NSArray<VMPointerChain *> *)chains {
  NSMutableArray<NSDictionary *> *out = [NSMutableArray arrayWithCapacity:chains.count];
  for (VMPointerChain *chain in chains) {
    NSString *kind = @"unknown";
    if (chain.chainType == VMPointerChainTypeStatic) kind = @"static";
    if (chain.chainType == VMPointerChainTypeDynamic) kind = @"dynamic";
    [out addObject:@{@"module" : chain.moduleName ?: @"",
                     @"base_offset" : VMHexString(chain.baseOffset),
                     @"offsets" : chain.offsets ?: @[],
                     @"type" : kind,
                     @"display" : chain.displayString ?: @""}];
  }
  return out;
}

#pragma mark - 反汇编

- (NSDictionary *)disasmAt:(uint64_t)pc count:(int)count error:(NSError **)err {
  NSUInteger total = count <= 0 ? 8 : MIN((NSUInteger)count, kVMDisasmCap);
  __block NSDictionary *result = nil;
  __block NSError *failure = nil;
  [self vm_sync:^{
    result = [self vm_disassembleAt:pc total:total error:&failure];
  }];
  if (failure) {
    if (err) *err = failure;
    return nil;
  }
  return result;
}

- (NSDictionary *)vm_disassembleAt:(uint64_t)pc total:(NSUInteger)total error:(NSError **)err {
  VMMemoryEngine *engine = [VMMemoryEngine shared];
  if (engine.targetTask == MACH_PORT_NULL) {
    if (err) *err = VMAdapterError(VMCoreAdapterErrorNotAttached, @"no process attached");
    return nil;
  }
  VMModuleMatch *match = [engine findModuleForAddress:pc];
  NSArray<NSDictionary *> *lines = [[VMDebugEngine shared] disassembleAt:pc
                                                             countBefore:0
                                                              countAfter:(uint32_t)(total - 1)
                                                              moduleName:match.moduleName];
  NSMutableArray<NSDictionary *> *mapped = [NSMutableArray arrayWithCapacity:lines.count];
  for (NSDictionary *line in lines) {
    [mapped addObject:@{
      @"address" : VMHexString([line[@"address"] unsignedLongLongValue]),
      @"offset" : VMHexString([line[@"offset"] unsignedLongLongValue]),
      @"hex" : line[@"hex"] ?: @"",
      @"mnemonic" : line[@"mnemonic"] ?: @"",
      @"is_pc" : line[@"isPC"] ?: @NO,
    }];
  }
  return @{@"address" : VMHexString(pc),
           @"module" : match.moduleName ?: @"",
           @"module_offset" : match ? VMHexString(match.offset) : @"",
           @"count" : @(mapped.count),
           @"lines" : mapped};
}

#pragma mark - RVA 辅助 / 脚本

- (NSDictionary *)disasmRVAWithModule:(NSString *)module
                               offset:(uint64_t)offset
                                count:(int)count
                                error:(NSError **)err {
  NSString *moduleName = [module stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
  if (moduleName.length == 0) {
    if (err) *err = VMAdapterError(VMCoreAdapterErrorInvalidArgument, @"module name is required");
    return nil;
  }
  NSUInteger total = count <= 0 ? 8 : MIN((NSUInteger)count, kVMDisasmCap);
  __block NSDictionary *result = nil;
  __block NSError *failure = nil;
  [self vm_sync:^{
    VMMemoryEngine *engine = [VMMemoryEngine shared];
    if (engine.targetTask == MACH_PORT_NULL) {
      failure = VMAdapterError(VMCoreAdapterErrorNotAttached, @"no process attached");
      return;
    }
    uint64_t base = [engine findModuleBaseAddress:moduleName];
    if (base == 0) {
      [engine loadRemoteModules];
      base = [engine findModuleBaseAddress:moduleName];
    }
    if (base == 0) {
      failure = VMAdapterError(VMCoreAdapterErrorNotFound,
                               [NSString stringWithFormat:@"module not found: %@", moduleName]);
      return;
    }
    uint64_t pc = base + offset;
    NSDictionary *disasm = [self vm_disassembleAt:pc total:total error:&failure];
    if (!disasm) return;
    NSMutableDictionary *out = [disasm mutableCopy];
    out[@"rva_module"] = moduleName;
    out[@"rva_offset"] = VMHexString(offset);
    out[@"rva_address"] = VMHexString(pc);
    result = out;
  }];
  if (failure) {
    if (err) *err = failure;
    return nil;
  }
  return result;
}

- (NSDictionary *)readRVAWithModule:(NSString *)module
                             offset:(uint64_t)offset
                             length:(int)length
                              error:(NSError **)err {
  NSString *moduleName = [module stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
  if (moduleName.length == 0) {
    if (err) *err = VMAdapterError(VMCoreAdapterErrorInvalidArgument, @"module name is required");
    return nil;
  }
  if (length <= 0 || length > 4096) {
    if (err) *err = VMAdapterError(VMCoreAdapterErrorInvalidArgument, @"length must be 1..4096");
    return nil;
  }
  __block NSDictionary *result = nil;
  __block NSError *failure = nil;
  [self vm_sync:^{
    VMMemoryEngine *engine = [VMMemoryEngine shared];
    if (engine.targetTask == MACH_PORT_NULL) {
      failure = VMAdapterError(VMCoreAdapterErrorNotAttached, @"no process attached");
      return;
    }
    NSString *offsetHex = [NSString stringWithFormat:@"%llx", (unsigned long long)offset];
    NSString *hex = [[VMScriptManager shared] readRVA:moduleName offset:offsetHex length:length];
    if (hex.length == 0) {
      failure = VMAdapterError(VMCoreAdapterErrorEngineFailure,
                               [NSString stringWithFormat:@"RVA read failed: %@+0x%@", moduleName, offsetHex]);
      return;
    }
    result = @{@"module" : moduleName,
               @"offset" : VMHexString(offset),
               @"length" : @(length),
               @"hex" : hex ?: @""};
  }];
  if (failure) {
    if (err) *err = failure;
    return nil;
  }
  return result;
}

- (NSDictionary *)patchRVAWithModule:(NSString *)module
                              offset:(uint64_t)offset
                            patchHex:(NSString *)patchHex
                              error:(NSError **)err {
  NSString *moduleName = [module stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
  if (moduleName.length == 0) {
    if (err) *err = VMAdapterError(VMCoreAdapterErrorInvalidArgument, @"module name is required");
    return nil;
  }
  NSString *cleanHex = [(patchHex ?: @"") stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
  if (cleanHex.length == 0) {
    if (err) *err = VMAdapterError(VMCoreAdapterErrorInvalidArgument, @"patchHex is required");
    return nil;
  }
  if (![[VMMemoryEngine shared] isDeviceJailbroken]) {
    if (err) *err = VMAdapterError(VMCoreAdapterErrorUnsupported,
                                   @"RVA patch is unavailable in current environment (requires jailbreak)");
    return nil;
  }
  __block NSDictionary *result = nil;
  __block NSError *failure = nil;
  [self vm_sync:^{
    VMMemoryEngine *engine = [VMMemoryEngine shared];
    if (engine.targetTask == MACH_PORT_NULL) {
      failure = VMAdapterError(VMCoreAdapterErrorNotAttached, @"no process attached");
      return;
    }
    NSString *offsetHex = [NSString stringWithFormat:@"%llx", (unsigned long long)offset];
    BOOL ok = [[VMScriptManager shared] patchRVA:moduleName offset:offsetHex patchHex:cleanHex];
    if (!ok) {
      failure = VMAdapterError(VMCoreAdapterErrorEngineFailure,
                               [NSString stringWithFormat:@"RVA patch failed: %@+0x%@", moduleName, offsetHex]);
      return;
    }
    result = @{@"module" : moduleName,
               @"offset" : VMHexString(offset),
               @"patch_hex" : cleanHex,
               @"ok" : @YES};
  }];
  if (failure) {
    if (err) *err = failure;
    return nil;
  }
  return result;
}

- (NSDictionary *)saveRVAPatchWithModule:(NSString *)moduleName
                                   offset:(uint64_t)offset
                                 patchHex:(NSString *)patchHex
                              originalHex:(nullable NSString *)originalHex
                                     note:(NSString *)note
                                 applyNow:(BOOL)applyNow
                                    error:(NSError **)err {
  NSError *toolboxError = nil;
  NSDictionary *result = [VMToolboxManager saveRVAPatchWithModule:moduleName
                                                           offset:offset
                                                         patchHex:patchHex
                                                      originalHex:originalHex
                                                             note:note
                                                         applyNow:applyNow
                                                            error:&toolboxError];
  if (!result) {
    if (err) *err = VMAdapterErrorFromToolbox(toolboxError);
    return nil;
  }
  return result;
}

- (NSDictionary *)symbolicateAddress:(uint64_t)addr error:(NSError **)err {
  __block NSDictionary *result = nil;
  __block NSError *failure = nil;
  [self vm_sync:^{
    VMMemoryEngine *engine = [VMMemoryEngine shared];
    if (engine.targetTask == MACH_PORT_NULL) {
      failure = VMAdapterError(VMCoreAdapterErrorNotAttached, @"no process attached");
      return;
    }
    NSString *symbol = [engine symbolicateAddress:addr];
    if (symbol.length == 0) {
      failure = VMAdapterError(VMCoreAdapterErrorNotFound,
                               [NSString stringWithFormat:@"no module for %@", VMHexString(addr)]);
      return;
    }
    result = @{@"address" : VMHexString(addr), @"symbol" : symbol ?: @""};
  }];
  if (failure) {
    if (err) *err = failure;
    return nil;
  }
  return result;
}

- (NSDictionary *)moduleForAddress:(uint64_t)addr error:(NSError **)err {
  __block NSDictionary *result = nil;
  __block NSError *failure = nil;
  [self vm_sync:^{
    VMMemoryEngine *engine = [VMMemoryEngine shared];
    if (engine.targetTask == MACH_PORT_NULL) {
      failure = VMAdapterError(VMCoreAdapterErrorNotAttached, @"no process attached");
      return;
    }
    VMModuleMatch *match = [engine findModuleForAddress:addr];
    if (!match) {
      failure = VMAdapterError(VMCoreAdapterErrorNotFound,
                               [NSString stringWithFormat:@"no module for %@", VMHexString(addr)]);
      return;
    }
    result = @{@"address" : VMHexString(addr),
               @"module" : match.moduleName ?: @"",
               @"base" : VMHexString(match.baseAddr),
               @"offset" : VMHexString(match.offset)};
  }];
  if (failure) {
    if (err) *err = failure;
    return nil;
  }
  return result;
}

#pragma mark - 硬件断点

- (NSDictionary *)setWatchpointAt:(uint64_t)addr mode:(NSString *)mode error:(NSError **)err {
  VMWatchType watchType = VMWatchTypeWrite;
  VMWatchSize watchSize = VMWatchSizeByte4;
  if (!VMParseWatchMode(mode, &watchType, &watchSize)) {
    if (err) *err = VMAdapterError(VMCoreAdapterErrorInvalidArgument,
                                   [NSString stringWithFormat:@"unsupported mode: %@ (use w/r/rw, optional :1|:2|:4|:8)",
                                                              mode ?: @"(null)"]);
    return nil;
  }
  __block NSDictionary *result = nil;
  __block NSError *failure = nil;
  [self vm_sync:^{
    result = [self vm_addWatchpointAt:addr type:watchType size:watchSize error:&failure];
  }];
  if (failure) {
    if (err) *err = failure;
    return nil;
  }
  return result;
}

- (NSDictionary *)vm_addWatchpointAt:(uint64_t)addr
                                type:(VMWatchType)watchType
                                size:(VMWatchSize)watchSize
                               error:(NSError **)err {
  VMMemoryEngine *engine = [VMMemoryEngine shared];
  if (engine.targetTask == MACH_PORT_NULL) {
    if (err) *err = VMAdapterError(VMCoreAdapterErrorNotAttached, @"no process attached");
    return nil;
  }
  VMDebugEngine *debug = [VMDebugEngine shared];
  if (!debug.isAttached && ![debug attach]) {
    if (err) *err = VMAdapterError(VMCoreAdapterErrorEngineFailure,
                                   @"failed to attach exception port (jailbreak required)");
    return nil;
  }
  int slot = [debug addWatchpoint:addr type:watchType size:watchSize];
  if (slot < 0) {
    if (err) *err = VMAdapterError(VMCoreAdapterErrorEngineFailure,
                                   @"no free watchpoint slot or hardware rejected the request");
    return nil;
  }
  NSString *modeName = watchType == VMWatchTypeWrite ? @"w" : (watchType == VMWatchTypeRead ? @"r" : @"rw");
  NSUInteger width = watchSize == VMWatchSizeByte1 ? 1 : (watchSize == VMWatchSizeByte2 ? 2 : (watchSize == VMWatchSizeByte4 ? 4 : 8));
  return @{@"slot" : @(slot),
           @"address" : VMHexString(addr),
           @"mode" : modeName,
           @"size" : @(width),
           @"active_slots" : @(debug.activeCount),
           @"max_slots" : @(debug.maxSlots)};
}

- (NSDictionary *)clearWatchpointAt:(uint64_t)addr error:(NSError **)err {
  __block NSDictionary *result = nil;
  __block NSError *failure = nil;
  [self vm_sync:^{
    result = [self vm_removeWatchpointAt:addr error:&failure];
  }];
  if (failure) {
    if (err) *err = failure;
    return nil;
  }
  return result;
}

- (NSDictionary *)clearWatchpointAtSlot:(NSInteger)slot error:(NSError **)err {
  __block NSDictionary *result = nil;
  __block NSError *failure = nil;
  [self vm_sync:^{
    VMMemoryEngine *engine = [VMMemoryEngine shared];
    if (engine.targetTask == MACH_PORT_NULL) {
      failure = VMAdapterError(VMCoreAdapterErrorNotAttached, @"no process attached");
      return;
    }
    VMDebugEngine *debug = [VMDebugEngine shared];
    if (slot < 0 || (uint32_t)slot >= debug.maxSlots) {
      failure = VMAdapterError(VMCoreAdapterErrorInvalidArgument,
                               [NSString stringWithFormat:@"slot index %ld out of range 0..%u",
                                                          (long)slot, debug.maxSlots - 1]);
      return;
    }
    uint32_t index = (uint32_t)slot;
    if (![debug isSlotActive:index]) {
      failure = VMAdapterError(VMCoreAdapterErrorNotFound,
                               [NSString stringWithFormat:@"watchpoint slot %ld is not active", (long)slot]);
      return;
    }
    uint64_t address = [debug slotAddress:index];
    if (![debug removeWatchpoint:index]) {
      failure = VMAdapterError(VMCoreAdapterErrorEngineFailure,
                               [NSString stringWithFormat:@"failed to remove watchpoint slot %ld", (long)slot]);
      return;
    }
    result = @{@"slot" : @(index),
               @"address" : VMHexString(address),
               @"cleared" : @1,
               @"active_slots" : @(debug.activeCount),
               @"max_slots" : @(debug.maxSlots)};
  }];
  if (failure) {
    if (err) *err = failure;
    return nil;
  }
  return result;
}

- (NSDictionary *)vm_removeWatchpointAt:(uint64_t)addr error:(NSError **)err {
  VMMemoryEngine *engine = [VMMemoryEngine shared];
  if (engine.targetTask == MACH_PORT_NULL) {
    if (err) *err = VMAdapterError(VMCoreAdapterErrorNotAttached, @"no process attached");
    return nil;
  }
  VMDebugEngine *debug = [VMDebugEngine shared];
  NSUInteger cleared = 0;
  for (uint32_t slot = 0; slot < debug.maxSlots; slot++) {
    if (![debug isSlotActive:slot]) continue;
    if ([debug slotAddress:slot] != addr) continue;
    if ([debug removeWatchpoint:slot]) cleared++;
  }
  if (cleared == 0) {
    if (err) *err = VMAdapterError(VMCoreAdapterErrorNotFound,
                                   [NSString stringWithFormat:@"no watchpoint at %@", VMHexString(addr)]);
    return nil;
  }
  return @{@"address" : VMHexString(addr),
           @"cleared" : @(cleared),
           @"active_slots" : @(debug.activeCount),
           @"max_slots" : @(debug.maxSlots)};
}

- (NSDictionary *)getWatchpointHitsWithCursor:(int)cursor error:(NSError **)err {
  __block NSDictionary *result = nil;
  __block NSError *failure = nil;
  __block NSUInteger startSeq = cursor > 0 ? (NSUInteger)cursor : 0;
  [self vm_sync:^{
    VMMemoryEngine *engine = [VMMemoryEngine shared];
    if (engine.targetTask == MACH_PORT_NULL) {
      failure = VMAdapterError(VMCoreAdapterErrorNotAttached, @"no process attached");
      return;
    }
    [self vm_collectHits];
    result = [self vm_hitsPageFrom:startSeq];
  }];
  if (failure) {
    if (err) *err = failure;
    return nil;
  }
  return result;
}

- (NSDictionary *)clearAllWatchpointsWithError:(NSError **)err {
  __block NSDictionary *result = nil;
  __block NSError *failure = nil;
  [self vm_sync:^{
    VMMemoryEngine *engine = [VMMemoryEngine shared];
    if (engine.targetTask == MACH_PORT_NULL) {
      failure = VMAdapterError(VMCoreAdapterErrorNotAttached, @"no process attached");
      return;
    }
    VMDebugEngine *debug = [VMDebugEngine shared];
    NSUInteger previous = debug.activeCount;
    [debug removeAllWatchpoints];
    [self vm_resetHitState];
    result = @{@"cleared" : @(previous),
               @"active_slots" : @(debug.activeCount),
               @"max_slots" : @(debug.maxSlots)};
  }];
  if (failure) {
    if (err) *err = failure;
    return nil;
  }
  return result;
}

/// 只在 vm_sync 内调用：把引擎新增命中追加到本地游标日志。
- (void)vm_collectHits {
  VMDebugEngine *debug = [VMDebugEngine shared];
  NSUInteger slotCount = debug.maxSlots;
  [_hitLock lock];
  for (NSUInteger slot = 0; slot < slotCount; slot++) {
    NSUInteger seen = _hitSeen[slot].unsignedIntegerValue;
    if (![debug isSlotActive:(uint32_t)slot]) {
      _hitSeen[slot] = @(0);
      continue;
    }
    NSArray<VMWatchHit *> *hits = [debug hitsForSlot:(uint32_t)slot];
    if (hits.count < seen) seen = 0;
    for (NSUInteger index = seen; index < hits.count; index++) {
      VMWatchHit *hit = hits[index];
      NSUInteger seq = _nextHitSeq++;
      [_hitLog addObject:@{
        @"seq" : @(seq),
        @"slot" : @(slot),
        @"address" : VMHexString(hit.address),
        @"pc" : VMHexString(hit.pc),
        @"module" : hit.imageName ?: @"",
        @"offset" : VMHexString(hit.offset),
        @"new_value" : VMHexString(hit.newValue),
        @"timestamp" : @(hit.timestamp),
      }];
    }
    _hitSeen[slot] = @(hits.count);
  }
  if (_hitLog.count > kVMHitLogCap) {
    [_hitLog removeObjectsInRange:NSMakeRange(0, _hitLog.count - kVMHitLogCap / 2)];
  }
  [_hitLock unlock];
}

- (NSDictionary *)vm_hitsPageFrom:(NSUInteger)startSeq {
  VMDebugEngine *debug = [VMDebugEngine shared];
  [_hitLock lock];
  NSDictionary *oldest = _hitLog.firstObject;
  NSUInteger oldestSeq = oldest ? [oldest[@"seq"] unsignedIntegerValue] : _nextHitSeq;
  NSMutableArray<NSDictionary *> *fresh = [NSMutableArray array];
  BOOL truncated = NO;
  for (NSDictionary *entry in _hitLog) {
    if ([entry[@"seq"] unsignedIntegerValue] <= startSeq) continue;
    if (fresh.count >= kVMHitReturnCap) {
      truncated = YES;
      break;
    }
    [fresh addObject:entry];
  }
  NSDictionary *last = fresh.lastObject;
  NSUInteger nextCursor = last ? [last[@"seq"] unsignedIntegerValue] : startSeq;
  BOOL lost = startSeq > 0 && startSeq + 1 < oldestSeq;
  [_hitLock unlock];
  return @{@"cursor" : @(nextCursor),
           @"hits" : fresh,
           @"count" : @(fresh.count),
           @"truncated" : @(truncated),
           @"lost" : @(lost),
           @"active_slots" : @(debug.activeCount),
           @"max_slots" : @(debug.maxSlots)};
}

#pragma mark - 环境与进程

- (NSDictionary *)probeEnvWithError:(NSError **)err {
  __block NSDictionary *result = nil;
  [self vm_sync:^{
    result = [self vm_environmentSnapshot];
  }];
  (void)err;
  return result;
}

- (NSDictionary *)vm_environmentSnapshot {
  VMMemoryEngine *engine = [VMMemoryEngine shared];
  VMDebugEngine *debug = [VMDebugEngine shared];
  BOOL jailbroken = [engine isDeviceJailbroken];
  NSString *channel = debug.isAttached ? @"ready" : (jailbroken ? @"unverified" : @"unavailable");
  return @{
    @"attached" : @(engine.targetTask != MACH_PORT_NULL),
    @"pid" : @(engine.targetPid),
    @"process" : engine.currentProcessName ?: @"",
    @"bundle_id" : engine.currentBundleID ?: @"",
    @"jailbroken" : @(jailbroken),
    @"watchpoint_available" : @([VMDebugEngine isAvailable]),
    @"exception_channel" : channel,
    @"wvr_slots" : @(debug.maxSlots),
    @"wvr_used" : @(debug.activeCount),
    @"bvr_slots" : @0,
    @"rva_allowed" : @(jailbroken),
    @"mode" : jailbroken ? @"full" : @"degraded",
    @"os_version" : [NSProcessInfo processInfo].operatingSystemVersionString ?: @"",
    @"search_range_start" : VMHexString(engine.searchRangeStart),
    @"search_range_end" : VMHexString(engine.searchRangeEnd),
    @"result_count" : @(engine.resultCount),
  };
}

- (NSDictionary *)processContextWithError:(NSError **)err {
  __block NSDictionary *result = nil;
  [self vm_sync:^{
    NSMutableDictionary *context = [[self vm_environmentSnapshot] mutableCopy];
    VMMemoryEngine *engine = [VMMemoryEngine shared];
    context[@"main_module_base"] = VMHexString(engine.mainModuleAddress);
    context[@"result_count"] = @(engine.resultCount);
    result = [context copy];
  }];
  VMLockEngine *lockEngine = [VMLockEngine shared];
  NSMutableDictionary *context = [result mutableCopy];
  context[@"lock_count"] = @(lockEngine.activeLockCount);
  context[@"lock_running"] = @(lockEngine.isRunning);
  (void)err;
  return [context copy];
}

- (NSNumber *)moduleBaseAddressForModule:(NSString *)moduleName error:(NSError **)err {
  NSString *trimmed = [moduleName stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
  if (trimmed.length == 0) {
    if (err) *err = VMAdapterError(VMCoreAdapterErrorInvalidArgument, @"module name is required");
    return nil;
  }
  __block NSNumber *result = nil;
  __block NSError *failure = nil;
  [self vm_sync:^{
    VMMemoryEngine *engine = [VMMemoryEngine shared];
    if (engine.targetTask == MACH_PORT_NULL) {
      failure = VMAdapterError(VMCoreAdapterErrorNotAttached, @"no process attached");
      return;
    }
    uint64_t base = [engine findModuleBaseAddress:trimmed];
    if (base == 0) {
      NSArray<VMModuleInfo *> *modules = [engine loadRemoteModules];
      for (VMModuleInfo *module in modules) {
        if ([module.name hasSuffix:trimmed] ||
            [[module.name lastPathComponent] isEqualToString:[trimmed lastPathComponent]] ||
            [module.path isEqualToString:trimmed]) {
          base = module.loadAddress;
          break;
        }
      }
    }
    if (base == 0) {
      failure = VMAdapterError(VMCoreAdapterErrorNotFound,
                               [NSString stringWithFormat:@"module not found: %@", trimmed]);
      return;
    }
    result = @(base);
  }];
  if (failure) {
    if (err) *err = failure;
    return nil;
  }
  return result;
}

- (NSDictionary *)listModulesWithError:(NSError **)err {
  __block NSDictionary *result = nil;
  __block NSError *failure = nil;
  [self vm_sync:^{
    result = [self vm_moduleSnapshot:&failure];
  }];
  if (failure) {
    if (err) *err = failure;
    return nil;
  }
  return result;
}

- (NSDictionary *)vm_moduleSnapshot:(NSError **)err {
  VMMemoryEngine *engine = [VMMemoryEngine shared];
  if (engine.targetTask == MACH_PORT_NULL) {
    if (err) *err = VMAdapterError(VMCoreAdapterErrorNotAttached, @"no process attached");
    return nil;
  }
  NSArray<VMModuleInfo *> *modules = [engine loadRemoteModules];
  NSMutableArray<NSDictionary *> *items = [NSMutableArray arrayWithCapacity:modules.count];
  for (VMModuleInfo *module in modules) {
    uint64_t base = module.loadAddress;
    [items addObject:@{@"name" : module.name ?: @"",
                       @"base" : VMHexString(base),
                       @"end" : VMHexString(base + module.size),
                       @"size" : @(module.size),
                       @"path" : module.path ?: @""}];
  }
  return @{@"count" : @(items.count), @"modules" : items};
}

- (NSArray<NSDictionary *> *)listProcessesWithError:(NSError **)err {
  __block NSArray<NSDictionary *> *items = nil;
  [self vm_sync:^{
    std::vector<VMCore::ProcessInfo> processes = VMCore::SystemCore::getInstance().getProcessList();
    NSMutableArray<NSDictionary *> *out = [NSMutableArray arrayWithCapacity:processes.size()];
    for (const auto &info : processes) {
      NSString *name = [NSString stringWithUTF8String:info.name.c_str()] ?: @"";
      NSString *path = [NSString stringWithUTF8String:info.path.c_str()] ?: @"";
      NSString *bundleID = [NSString stringWithUTF8String:info.bundleID.c_str()] ?: @"";
      if (name.length == 0 && path.length > 0) {
        name = [path lastPathComponent];
      }
      [out addObject:@{@"pid" : @(info.pid),
                       @"name" : name,
                       @"path" : path,
                       @"bundle_id" : bundleID}];
    }
    items = out;
  }];
  (void)err;
  return items ?: @[];
}

- (NSDictionary *)attachProcessWithPID:(pid_t)pid error:(NSError **)err {
  if (pid <= 0) {
    if (err) *err = VMAdapterError(VMCoreAdapterErrorInvalidArgument, @"pid must be positive");
    return nil;
  }
  __block NSDictionary *result = nil;
  __block NSError *failure = nil;
  [self vm_sync:^{
    VMDebugEngine *debug = [VMDebugEngine shared];
    if (debug.isAttached) {
      [debug removeAllWatchpoints];
      [debug detach];
    }
    VMMemoryEngine *engine = [VMMemoryEngine shared];
    if (![engine attachToPid:pid]) {
      failure = VMAdapterError(VMCoreAdapterErrorEngineFailure,
                               [NSString stringWithFormat:@"attach failed for pid %d", (int)pid]);
      return;
    }
    [self vm_resetHitState];
    result = @{@"pid" : @(pid),
               @"process" : engine.currentProcessName ?: @"",
               @"bundle_id" : engine.currentBundleID ?: @"",
               @"task_port" : [NSString stringWithFormat:@"%u", (unsigned int)engine.targetTask],
               @"jailbroken" : @([engine isDeviceJailbroken])};
  }];
  if (failure) {
    if (err) *err = failure;
    return nil;
  }
  return result;
}

- (NSDictionary *)detachProcessWithError:(NSError **)err {
  __block NSDictionary *result = nil;
  [self vm_sync:^{
    VMDebugEngine *debug = [VMDebugEngine shared];
    if (debug.isAttached) {
      [debug removeAllWatchpoints];
      [debug detach];
    }
    VMMemoryEngine *engine = [VMMemoryEngine shared];
    pid_t previous = engine.targetPid;
    engine.targetTask = MACH_PORT_NULL;
    engine.targetPid = 0;
    [self vm_resetHitState];
    result = @{@"detached" : @YES, @"previous_pid" : @(previous)};
  }];
  (void)err;
  return result;
}

- (NSDictionary *)executeScript:(NSString *)script error:(NSError **)err {
  if (script.length == 0) {
    if (err) *err = VMAdapterError(VMCoreAdapterErrorInvalidArgument, @"script is empty");
    return nil;
  }
  if (![[VMMemoryEngine shared] isDeviceJailbroken]) {
    if (err) *err = VMAdapterError(VMCoreAdapterErrorUnsupported,
                                   @"script execution is unavailable in current environment (requires jailbreak)");
    return nil;
  }
  __block NSString *output = nil;
  dispatch_semaphore_t sema = dispatch_semaphore_create(0);
  [[VMScriptManager shared] runScript:script completion:^(NSString *log) {
    output = [log copy];
    dispatch_semaphore_signal(sema);
  }];
  if (!VMWaitOnSemaphore(sema, kVMScriptTimeout)) {
    if (err) *err = VMAdapterError(VMCoreAdapterErrorTimeout, @"script execution timed out");
    return nil;
  }
  NSString *text = output ?: @"";
  return @{@"log" : text, @"length" : @(text.length)};
}

#pragma mark - 锁定

- (NSDictionary *)lockMemoryValueAt:(uint64_t)address
                              value:(NSString *)value
                               type:(NSString *)type
                               note:(nullable NSString *)note
                              error:(NSError **)err {
  if (address == 0) {
    if (err) *err = VMAdapterError(VMCoreAdapterErrorInvalidArgument, @"address is invalid");
    return nil;
  }
  VMDataType dataType = VMDataTypeInt32;
  NSInteger hexLen = -1;
  if (!VMParseValueType(type, &dataType, &hexLen) || hexLen > 0) {
    if (err) *err = VMAdapterError(VMCoreAdapterErrorInvalidArgument,
                                   [NSString stringWithFormat:@"unsupported type: %@", type ?: @"(null)"]);
    return nil;
  }
  NSString *text = [value isKindOfClass:[NSString class]] ? value : nil;
  if (text.length == 0) {
    if (err) *err = VMAdapterError(VMCoreAdapterErrorInvalidArgument, @"value is required");
    return nil;
  }
  __block BOOL attached = NO;
  [self vm_sync:^{ attached = [VMMemoryEngine shared].targetTask != MACH_PORT_NULL; }];
  if (!attached) {
    if (err) *err = VMAdapterError(VMCoreAdapterErrorNotAttached, @"no process attached");
    return nil;
  }

  // VMLockEngine#startEngine 使用 UIApplication 后台任务，必须在主线程执行。
  __block NSDictionary *result = nil;
  dispatch_block_t work = ^{
    VMLockEngine *lockEngine = [VMLockEngine shared];
    [lockEngine addAddressLock:address value:text type:(int)dataType note:note ?: @""];
    [lockEngine startEngine];
    result = @{@"address" : VMHexString(address),
               @"value" : text,
               @"type" : VMTypeName(dataType),
               @"note" : note ?: @"",
               @"active_locks" : @(lockEngine.activeLockCount),
               @"lock_running" : @(lockEngine.isRunning),
               @"ok" : @YES};
  };
  if ([NSThread isMainThread]) {
    work();
  } else {
    dispatch_sync(dispatch_get_main_queue(), work);
  }
  return result;
}

#pragma mark - P11 第二批：代码分析 / 寄存器 / 完整性 / 框架检测

- (NSDictionary *)assembleARM64:(NSString *)asmSource error:(NSError **)err {
  return [VMARM64Assembler assemble:asmSource error:err];
}

- (NSDictionary *)analyzeARM64FunctionAtAddress:(uint64_t)address
                                maxInstructions:(NSUInteger)maxInstructions
                                          error:(NSError **)err {
  return [VMARM64CodeAnalyzer analyzeFunctionAtAddress:address
                                       maxInstructions:maxInstructions
                                                 error:err];
}

- (NSDictionary *)findStringXrefs:(NSString *)needle
                       moduleName:(nullable NSString *)moduleName
                            error:(NSError **)err {
  return [VMARM64CodeAnalyzer findStringXrefs:needle moduleName:moduleName error:err];
}

- (NSDictionary *)scanFunctionsInModule:(nullable NSString *)moduleName
                               maxCount:(NSUInteger)maxCount
                                  error:(NSError **)err {
  VMMachOImage *image = [VMMachOImage imageForModuleName:moduleName error:err];
  if (!image) return nil;
  return [image scanFunctionsWithMaxCount:maxCount error:err];
}

- (NSDictionary *)readRegisterSnapshotForThread:(NSInteger)threadIndex error:(NSError **)err {
  __block mach_port_t task = MACH_PORT_NULL;
  [self vm_sync:^{
    task = [VMMemoryEngine shared].targetTask;
  }];
  if (task == MACH_PORT_NULL) {
    if (err) *err = VMAdapterError(VMCoreAdapterErrorNotAttached, @"no process attached");
    return nil;
  }
  return [VMRegisterSnapshot snapshotWithTask:task threadIndex:threadIndex error:err];
}

- (NSDictionary *)auditProcessIntegrityWithTextDiff:(BOOL)checkTextDiff
                                         moduleName:(nullable NSString *)moduleName
                                              error:(NSError **)err {
  __block mach_port_t task = MACH_PORT_NULL;
  [self vm_sync:^{
    task = [VMMemoryEngine shared].targetTask;
  }];
  if (task == MACH_PORT_NULL) {
    if (err) *err = VMAdapterError(VMCoreAdapterErrorNotAttached, @"no process attached");
    return nil;
  }
  return [VMIntegrityAudit auditTask:task checkTextDiff:checkTextDiff moduleName:moduleName error:err];
}

- (NSDictionary *)detectFrameworksWithError:(NSError **)err {
  return [VMFrameworkDetector detectWithError:err];
}


#pragma mark - P11 Toolbox 6

- (NSDictionary *)listToolboxItemsWithCategory:(nullable NSString *)category
                                          query:(nullable NSString *)query
                                          error:(NSError **)err {
  NSError *toolboxError = nil;
  NSDictionary *result = [VMToolboxManager listToolboxItemsWithCategory:category
                                                                   query:query
                                                                   error:&toolboxError];
  if (!result) {
    if (err) *err = VMAdapterErrorFromToolbox(toolboxError);
    return nil;
  }
  return result;
}

- (NSDictionary *)savePointerChainWithModule:(NSString *)moduleName
                               baseOffsetHex:(NSString *)baseOffsetHex
                                    offsets:(NSArray *)offsets
                                   dataType:(nullable NSString *)dataType
                                       note:(NSString *)note
                                  lockValue:(nullable NSString *)lockValue
                                      error:(NSError **)err {
  NSError *toolboxError = nil;
  NSDictionary *result = [VMToolboxManager savePointerChainWithModule:moduleName
                                                        baseOffsetHex:baseOffsetHex
                                                             offsets:offsets
                                                            dataType:dataType
                                                                note:note
                                                           lockValue:lockValue
                                                               error:&toolboxError];
  if (!result) {
    if (err) *err = VMAdapterErrorFromToolbox(toolboxError);
    return nil;
  }
  return result;
}

- (NSDictionary *)saveSignaturePatchWithSignature:(NSString *)signature
                                             note:(NSString *)note
                                       moduleName:(nullable NSString *)moduleName
                                           offset:(NSInteger)offset
                                         dataType:(nullable NSString *)dataType
                                            error:(NSError **)err {
  NSError *toolboxError = nil;
  NSDictionary *result = [VMToolboxManager saveSignaturePatchWithSignature:signature
                                                                     note:note
                                                               moduleName:moduleName
                                                                   offset:offset
                                                                 dataType:dataType
                                                                    error:&toolboxError];
  if (!result) {
    if (err) *err = VMAdapterErrorFromToolbox(toolboxError);
    return nil;
  }
  return result;
}

- (NSDictionary *)saveScriptWithCode:(NSString *)code
                                note:(NSString *)note
                               error:(NSError **)err {
  NSError *toolboxError = nil;
  NSDictionary *result = [VMToolboxManager saveScriptWithCode:code note:note error:&toolboxError];
  if (!result) {
    if (err) *err = VMAdapterErrorFromToolbox(toolboxError);
    return nil;
  }
  return result;
}

- (NSDictionary *)manageToolboxItemWithAction:(NSString *)action
                                     category:(NSString *)category
                                    matchNote:(nullable NSString *)matchNote
                                      newNote:(nullable NSString *)newNote
                                        value:(nullable NSString *)value
                                      enabled:(nullable NSNumber *)enabled
                                        error:(NSError **)err {
  NSError *toolboxError = nil;
  NSDictionary *result = [VMToolboxManager manageToolboxItemWithAction:action
                                                             category:category
                                                            matchNote:matchNote
                                                              newNote:newNote
                                                                value:value
                                                              enabled:enabled
                                                                error:&toolboxError];
  if (!result) {
    if (err) *err = VMAdapterErrorFromToolbox(toolboxError);
    return nil;
  }
  return result;
}

#pragma mark - P11 批次 4：bundle 脚本 / ObjC 运行时 / 受控脚本执行

- (NSString *)targetExecutablePathWithError:(NSError **)err {
  __block NSString *path = nil;
  __block NSError *failure = nil;
  [self vm_sync:^{
    VMMemoryEngine *engine = [VMMemoryEngine shared];
    if (engine.targetTask == MACH_PORT_NULL || engine.targetPid <= 0) {
      failure = VMAdapterError(VMCoreAdapterErrorNotAttached, @"no process attached");
      return;
    }
    char buffer[4096];
    memset(buffer, 0, sizeof(buffer));
    int length = proc_pidpath(engine.targetPid, buffer, (uint32_t)sizeof(buffer));
    if (length <= 0) {
      failure = VMAdapterError(VMCoreAdapterErrorEngineFailure,
                               [NSString stringWithFormat:@"proc_pidpath failed for pid %d", (int)engine.targetPid]);
      return;
    }
    NSString *resolved = [NSString stringWithUTF8String:buffer];
    if (resolved.length == 0) {
      failure = VMAdapterError(VMCoreAdapterErrorEngineFailure, @"executable path is empty");
      return;
    }
    path = resolved;
  }];
  if (failure) {
    if (err) *err = failure;
    return nil;
  }
  return path;
}

- (mach_port_t)targetTaskPort {
  __block mach_port_t task = MACH_PORT_NULL;
  [self vm_sync:^{
    task = [VMMemoryEngine shared].targetTask;
  }];
  return task;
}

- (NSDictionary *)searchBundleScriptsWithKeyword:(NSString *)keyword
                                       extension:(nullable NSString *)extension
                                           limit:(NSUInteger)limit
                                           error:(NSError **)err {
  NSError *scanError = nil;
  NSDictionary *result = [VMBundleScriptScanner searchBundleScriptsWithKeyword:keyword
                                                                     extension:extension
                                                                         limit:limit
                                                                         error:&scanError];
  if (!result) {
    if (err) *err = VMAdapterErrorFromBundleScanner(scanError);
    return nil;
  }
  return result;
}

- (NSDictionary *)objcSearchClassesWithKeyword:(NSString *)keyword
                                    moduleName:(nullable NSString *)moduleName
                                         limit:(NSUInteger)limit
                                         error:(NSError **)err {
  NSError *objcError = nil;
  NSDictionary *result = [VMObjCRuntime searchClassesWithKeyword:keyword
                                                     moduleName:moduleName
                                                          limit:limit
                                                          error:&objcError];
  if (!result) {
    if (err) *err = VMAdapterErrorFromObjCRuntime(objcError);
    return nil;
  }
  return result;
}

- (NSDictionary *)objcInspectClassNamed:(NSString *)className
                             moduleName:(nullable NSString *)moduleName
                          findInstances:(BOOL)findInstances
                          maxInstances:(NSUInteger)maxInstances
                                  error:(NSError **)err {
  NSError *objcError = nil;
  NSDictionary *result = [VMObjCRuntime inspectClassNamed:className
                                              moduleName:moduleName
                                           findInstances:findInstances
                                           maxInstances:maxInstances
                                                   error:&objcError];
  if (!result) {
    if (err) *err = VMAdapterErrorFromObjCRuntime(objcError);
    return nil;
  }
  return result;
}

- (NSDictionary *)runScriptWithCode:(nullable NSString *)code
                          matchNote:(nullable NSString *)matchNote
                              error:(NSError **)err {
  NSString *rawCode = [code isKindOfClass:[NSString class]] ? code : @"";
  NSString *codeCheck = [rawCode stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
  NSString *trimmedNote = [matchNote isKindOfClass:[NSString class]]
                              ? [matchNote stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]]
                              : @"";
  if (codeCheck.length == 0 && trimmedNote.length == 0) {
    if (err) *err = VMAdapterError(VMCoreAdapterErrorInvalidArgument, @"either 'code' or 'match_note' is required");
    return nil;
  }

  NSString *source = codeCheck.length > 0 ? rawCode : @"";
  NSDictionary *resolved = nil;
  if (source.length == 0) {
    NSError *toolboxError = nil;
    resolved = [VMToolboxManager loadScriptMatchingNote:trimmedNote error:&toolboxError];
    if (!resolved) {
      if (err) {
        if (toolboxError && [toolboxError.domain isEqualToString:VMToolboxErrorDomain] &&
            toolboxError.code == VMToolboxErrorAmbiguous) {
          *err = VMAdapterError(VMCoreAdapterErrorInvalidArgument,
                                toolboxError.localizedDescription ?: @"ambiguous script match");
        } else {
          *err = VMAdapterErrorFromToolbox(toolboxError);
        }
      }
      return nil;
    }
    NSString *scriptCode = [resolved[@"code"] isKindOfClass:[NSString class]] ? resolved[@"code"] : @"";
    if (scriptCode.length == 0) {
      if (err) *err = VMAdapterError(VMCoreAdapterErrorInvalidArgument, @"matched toolbox script is empty");
      return nil;
    }
    source = scriptCode;
  }

  NSError *runError = nil;
  NSDictionary *result = [VMJSScriptRunner runScript:source maxDuration:kVMScriptTimeout error:&runError];
  if (!result) {
    if (err) *err = VMAdapterErrorFromScriptRunner(runError);
    return nil;
  }
  if (resolved) {
    NSMutableDictionary *out = [result mutableCopy];
    out[@"script_id"] = resolved[@"id"] ?: @"";
    out[@"script_note"] = resolved[@"note"] ?: @"";
    result = [out copy];
  }
  return result;
}

- (NSDictionary *)stopRunningScriptWithError:(NSError **)err {
  NSError *stopError = nil;
  NSDictionary *result = [VMJSScriptRunner stopRunningScriptWithError:&stopError];
  if (!result) {
    if (err) *err = VMAdapterErrorFromScriptRunner(stopError);
    return nil;
  }
  return result;
}

#pragma mark - P11 批次 5：Swift 类型元数据

- (NSDictionary *)swiftSearchTypesWithKeyword:(NSString *)keyword
                                   moduleName:(nullable NSString *)moduleName
                                        limit:(NSUInteger)limit
                                        error:(NSError **)err {
  NSError *swiftError = nil;
  NSDictionary *result = [VMSwiftMetadata searchTypesWithKeyword:keyword
                                                      moduleName:moduleName
                                                           limit:limit
                                                           error:&swiftError];
  if (!result) {
    if (err) *err = VMAdapterErrorFromSwiftMetadata(swiftError);
    return nil;
  }
  return result;
}

- (NSDictionary *)swiftInspectTypeNamed:(NSString *)typeName
                             moduleName:(nullable NSString *)moduleName
                                  error:(NSError **)err {
  NSError *swiftError = nil;
  NSDictionary *result = [VMSwiftMetadata inspectTypeNamed:typeName
                                               moduleName:moduleName
                                                    error:&swiftError];
  if (!result) {
    if (err) *err = VMAdapterErrorFromSwiftMetadata(swiftError);
    return nil;
  }
  return result;
}

#pragma mark - P11 批次 6：IL2CPP metadata

- (NSDictionary *)il2cppSearchSymbolsWithKeyword:(NSString *)keyword
                                            kind:(nullable NSString *)kind
                                           limit:(NSUInteger)limit
                                           error:(NSError **)err {
  NSError *il2cppError = nil;
  NSDictionary *result = [VMIL2CPPRuntime searchSymbolsWithKeyword:keyword
                                                              kind:kind
                                                             limit:limit
                                                             error:&il2cppError];
  if (!result) {
    if (err) *err = VMAdapterErrorFromIL2CPP(il2cppError);
    return nil;
  }
  return result;
}

- (NSDictionary *)il2cppInspectClassNamed:(NSString *)className
                            findInstances:(BOOL)findInstances
                            maxInstances:(NSUInteger)maxInstances
                                   error:(NSError **)err {
  NSError *il2cppError = nil;
  NSDictionary *result = [VMIL2CPPRuntime inspectClassNamed:className
                                             findInstances:findInstances
                                             maxInstances:maxInstances
                                                    error:&il2cppError];
  if (!result) {
    if (err) *err = VMAdapterErrorFromIL2CPP(il2cppError);
    return nil;
  }
  return result;
}

#pragma mark - P11 批次 7：UE GObjects

- (NSDictionary *)ueSearchObjectsWithKeyword:(NSString *)keyword
                                 classFilter:(nullable NSString *)classFilter
                                       limit:(NSUInteger)limit
                                       error:(NSError **)err {
  NSError *ueError = nil;
  NSDictionary *result = [VMUERuntime searchObjectsWithKeyword:keyword
                                                   classFilter:classFilter
                                                         limit:limit
                                                         error:&ueError];
  if (!result) {
    if (err) *err = VMAdapterErrorFromUERuntime(ueError);
    return nil;
  }
  return result;
}

- (NSDictionary *)ueInspectClassNamed:(NSString *)className
                        findInstances:(BOOL)findInstances
                        maxInstances:(NSUInteger)maxInstances
                               error:(NSError **)err {
  NSError *ueError = nil;
  NSDictionary *result = [VMUERuntime inspectClassNamed:className
                                         findInstances:findInstances
                                         maxInstances:maxInstances
                                                error:&ueError];
  if (!result) {
    if (err) *err = VMAdapterErrorFromUERuntime(ueError);
    return nil;
  }
  return result;
}

@end
