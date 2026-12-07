#import "VMToolRegistry.h"

#import "VMCoreAdapter.h"
#import "VMAuditLog.h"
#import "VMMiddleware.h"
#import "VMReportStore.h"
#import "VMToolDefinition.h"

#include <stdlib.h>

static const NSUInteger kVMReportThreshold = 4096;
static const NSTimeInterval kVMReportTTL = 3600.0;

NSString *const VMToolRegistryErrorDomain = @"com.vanson.mod.agent.toolregistry";

#pragma mark - Schema helpers

static NSDictionary *VMAddressProperty(NSString *desc) {
  return @{@"type" : @[ @"string", @"integer" ], @"description" : desc};
}

static NSDictionary *VMTypeProperty(void) {
  return @{@"type" : @"string",
           @"description" : @"数据类型：i8/i16/i32/i64、u8/u16/u32/u64、f32/f64、str，或 hex[:N]（默认 16 字节）",
           @"default" : @"u32"};
}

static NSDictionary *VMObjectSchema(NSDictionary *properties, NSArray<NSString *> *required) {
  return @{@"type" : @"object",
           @"properties" : properties ?: @{},
           @"required" : required ?: @[],
           @"additionalProperties" : @NO};
}

static NSDictionary *VMAnnotations(BOOL readOnly, BOOL destructive, BOOL idempotent, BOOL openWorld) {
  return @{@"readOnly" : @(readOnly),
           @"destructive" : @(destructive),
           @"idempotent" : @(idempotent),
           @"openWorld" : @(openWorld)};
}

static NSError *VMToolError(VMToolRegistryErrorCode code, NSString *desc) {
  return [NSError errorWithDomain:VMToolRegistryErrorDomain
                             code:code
                         userInfo:@{NSLocalizedDescriptionKey : desc ?: @"tool error"}];
}

static BOOL VMParseAddressValue(id raw, uint64_t *out) {
  if ([raw isKindOfClass:[NSNumber class]]) {
    if (out) *out = [(NSNumber *)raw unsignedLongLongValue];
    return YES;
  }
  if (![raw isKindOfClass:[NSString class]]) return NO;
  NSString *text = [(NSString *)raw stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
  if (text.length == 0) return NO;
  NSString *lower = text.lowercaseString;
  int base = 10;
  if ([lower hasPrefix:@"0x"]) {
    base = 0;
  } else if ([lower rangeOfCharacterFromSet:[NSCharacterSet characterSetWithCharactersInString:@"abcdef"]].location != NSNotFound) {
    base = 16;
  }
  const char *cstr = text.UTF8String;
  char *end = NULL;
  unsigned long long value = strtoull(cstr, &end, base);
  if (end == cstr || (end && *end != '\0')) return NO;
  if (out) *out = (uint64_t)value;
  return YES;
}

static VMToolGuard VMAddressGuard(void) {
  return [^BOOL(NSDictionary *args, NSError **err) {
    uint64_t value = 0;
    if (VMParseAddressValue(args[@"address"], &value)) return YES;
    if (err) *err = VMToolError(VMToolRegistryErrorGuardRejected, @"argument 'address' is missing or invalid");
    return NO;
  } copy];
}

#pragma mark - Private interface

@interface VMToolRegistry ()

- (void)vm_addTool:(NSString *)name
              desc:(NSString *)desc
            schema:(NSDictionary *)schema
       annotations:(NSDictionary *)annotations
             guard:(nullable VMToolGuard)guard
           handler:(VMToolHandler)handler;

- (void)vm_registerMemoryTools;
- (void)vm_registerSearchTools;
- (void)vm_registerInspectTools;
- (void)vm_registerWatchpointTools;
- (void)vm_registerSessionTools;
- (void)vm_registerReportTools;

- (id)vm_summarizedResult:(id)result tool:(NSString *)name;
- (NSDictionary *)vm_summaryForPayload:(id)payload handle:(NSString *)handle;
- (BOOL)vm_isJailbroken;

@end

#pragma mark - VMToolRegistry

@implementation VMToolRegistry {
  NSMutableDictionary<NSString *, VMToolDefinition *> *_tools;
  NSLock *_toolsLock;
  BOOL _environmentKnown;
  BOOL _jailbroken;
}

+ (instancetype)shared {
  static VMToolRegistry *instance;
  static dispatch_once_t onceToken;
  dispatch_once(&onceToken, ^{
    instance = [[VMToolRegistry alloc] init];
  });
  return instance;
}

+ (void)setup {
  static dispatch_once_t onceToken;
  dispatch_once(&onceToken, ^{
    VMToolRegistry *registry = [VMToolRegistry shared];
    [registry vm_registerMemoryTools];
    [registry vm_registerSearchTools];
    [registry vm_registerInspectTools];
    [registry vm_registerWatchpointTools];
    [registry vm_registerSessionTools];
    [registry vm_registerReportTools];
  });
}

- (instancetype)init {
  self = [super init];
  if (self) {
    _tools = [NSMutableDictionary dictionary];
    _toolsLock = [[NSLock alloc] init];
  }
  return self;
}

- (void)registerTool:(VMToolDefinition *)def {
  if (def.name.length == 0) return;
  [_toolsLock lock];
  _tools[def.name] = def;
  [_toolsLock unlock];
}

- (void)vm_addTool:(NSString *)name
              desc:(NSString *)desc
            schema:(NSDictionary *)schema
       annotations:(NSDictionary *)annotations
             guard:(VMToolGuard)guard
           handler:(VMToolHandler)handler {
  if (name.length == 0 || !handler) return;
  VMToolDefinition *def = [[VMToolDefinition alloc] init];
  def.name = name;
  def.desc = desc;
  def.inputSchema = schema;
  def.annotations = annotations;
  def.guard = guard;
  def.handler = handler;
  [self registerTool:def];
}

- (NSArray<NSDictionary *> *)listTools {
  return [self listToolsWithIncludeRestricted:NO];
}

- (NSArray<NSDictionary *> *)listToolsWithIncludeRestricted:(BOOL)includeRestricted {
  [VMToolRegistry setup];
  BOOL showRestricted = includeRestricted || [self vm_isJailbroken];

  NSDictionary<NSString *, VMToolDefinition *> *snapshot;
  [_toolsLock lock];
  snapshot = [_tools copy];
  [_toolsLock unlock];

  NSArray<NSString *> *names = [snapshot.allKeys sortedArrayUsingSelector:@selector(compare:)];
  NSMutableArray<NSDictionary *> *items = [NSMutableArray arrayWithCapacity:names.count];
  for (NSString *name in names) {
    if (!showRestricted && [name hasPrefix:@"rva_"]) continue;
    VMToolDefinition *def = snapshot[name];
    [items addObject:@{@"name" : def.name,
                       @"description" : def.desc ?: @"",
                       @"input_schema" : def.inputSchema ?: @{},
                       @"annotations" : def.annotations ?: @{}}];
  }
  return items;
}

/// 越狱状态缓存；依据 probe_env 工具返回的 jailbroken 字段。
- (BOOL)vm_isJailbroken {
  [_toolsLock lock];
  BOOL known = _environmentKnown;
  BOOL jailbroken = _jailbroken;
  [_toolsLock unlock];
  if (known) return jailbroken;

  NSError *error = nil;
  id environment = [self callTool:@"probe_env" args:@{} error:&error];
  BOOL detected = [environment isKindOfClass:[NSDictionary class]] ? [environment[@"jailbroken"] boolValue] : NO;

  [_toolsLock lock];
  _environmentKnown = YES;
  _jailbroken = detected;
  [_toolsLock unlock];
  return detected;
}

- (id)callTool:(NSString *)name args:(NSDictionary *)args error:(NSError **)err {
  if (name.length == 0) {
    if (err) *err = VMToolError(VMToolRegistryErrorUnknownTool, @"tool name is empty");
    return nil;
  }
  VMToolDefinition *def;
  [_toolsLock lock];
  def = _tools[name];
  [_toolsLock unlock];
  if (!def) {
    if (err) {
      *err = VMToolError(VMToolRegistryErrorUnknownTool,
                         [NSString stringWithFormat:@"tool '%@' is not registered", name]);
    }
    return nil;
  }

  NSDictionary *callArgs = args ?: @{};
  NSError *guardError = nil;
  if (def.guard && !def.guard(callArgs, &guardError)) {
    if (err) {
      *err = guardError ?: VMToolError(VMToolRegistryErrorGuardRejected,
                                       [NSString stringWithFormat:@"tool '%@' guard rejected the call", name]);
    }
    return nil;
  }
  NSError *rateError = nil;
  if (![[VMMiddleware shared] allowTool:name error:&rateError]) {
    if (err) *err = rateError ?: VMToolError(VMToolRegistryErrorRateLimited, @"rate limited");
    return nil;
  }

  [[VMMiddleware shared] auditBegin:name args:callArgs];
  NSTimeInterval start = [NSDate timeIntervalSinceReferenceDate];
  NSError *handlerError = nil;
  id rawResult = def.handler(callArgs, &handlerError);
  id result = handlerError ? nil : [self vm_summarizedResult:rawResult tool:name];
  double durationMs = ([NSDate timeIntervalSinceReferenceDate] - start) * 1000.0;
  [[VMMiddleware shared] auditEnd:name result:result error:handlerError durationMs:durationMs];

  if (handlerError) {
    if (err) *err = handlerError;
    return nil;
  }
  return result;
}

#pragma mark - 工具注册（域 A：内存读写）

- (void)vm_registerMemoryTools {
  [self vm_addTool:@"read_mem"
              desc:@"读取目标进程内存，返回 value 与 hex"
            schema:VMObjectSchema(@{@"address" : VMAddressProperty(@"目标地址，支持 0x 前缀或十进制"),
                                    @"type" : VMTypeProperty()},
                                  @[ @"address" ])
       annotations:VMAnnotations(YES, NO, YES, NO)
             guard:VMAddressGuard()
           handler:^id(NSDictionary *args, NSError **err) {
             uint64_t address = 0;
             VMParseAddressValue(args[@"address"], &address);
             return [[VMCoreAdapter shared] readMemWithAddress:address
                                                          type:args[@"type"] ?: @"u32"
                                                         error:err];
           }];

  [self vm_addTool:@"write_mem"
              desc:@"写入目标进程内存，返回写入前的 old_value"
            schema:VMObjectSchema(@{@"address" : VMAddressProperty(@"目标地址"),
                                    @"type" : VMTypeProperty(),
                                    @"value" : @{@"type" : @[ @"string", @"number" ],
                                                 @"description" : @"写入值；hex 类型传十六进制字符串"}},
                                  @[ @"address", @"value" ])
       annotations:VMAnnotations(NO, YES, NO, NO)
             guard:VMAddressGuard()
           handler:^id(NSDictionary *args, NSError **err) {
             uint64_t address = 0;
             VMParseAddressValue(args[@"address"], &address);
             return [[VMCoreAdapter shared] writeMemWithAddress:address
                                                           type:args[@"type"] ?: @"u32"
                                                          value:args[@"value"]
                                                          error:err];
           }];
}

#pragma mark - 工具注册（域 B：搜索）

- (void)vm_registerSearchTools {
  [self vm_addTool:@"search"
              desc:@"新建搜索或在上次结果上筛选（eq/range 可新建；gt/lt/inc/dec/chg/unchanged 需已有结果）"
            schema:VMObjectSchema(@{@"value" : @{@"type" : @[ @"string", @"number" ],
                                                 @"description" : @"搜索值；range 用 min,max 或 min~max"},
                                    @"type" : VMTypeProperty(),
                                    @"condition" : @{@"type" : @"string",
                                                     @"enum" : @[ @"eq", @"range", @"gt", @"lt",
                                                                  @"inc", @"dec", @"chg", @"unchanged" ],
                                                     @"default" : @"eq"}},
                                  @[ @"value" ])
       annotations:VMAnnotations(NO, NO, NO, NO)
             guard:nil
           handler:^id(NSDictionary *args, NSError **err) {
             return [[VMCoreAdapter shared] searchWithValue:args[@"value"]
                                                       type:args[@"type"] ?: @"u32"
                                                  condition:args[@"condition"] ?: @"eq"
                                                      error:err];
           }];

  [self vm_addTool:@"search_results"
              desc:@"分页读取当前结果集前 N 条（结果集由引擎落盘）"
            schema:VMObjectSchema(@{@"limit" : @{@"type" : @"integer",
                                                 @"minimum" : @1,
                                                 @"maximum" : @500,
                                                 @"default" : @50}},
                                  @[])
       annotations:VMAnnotations(YES, NO, YES, NO)
             guard:nil
           handler:^id(NSDictionary *args, NSError **err) {
             int limit = args[@"limit"] ? [args[@"limit"] intValue] : 50;
             return [[VMCoreAdapter shared] getSearchResultsWithLimit:limit error:err];
           }];
}

#pragma mark - 工具注册（域 C：指针链与反汇编）

- (void)vm_registerInspectTools {
  [self vm_addTool:@"pointer_chain"
              desc:@"从目标地址反向搜索多级指针链（内部会重建全局内存快照，耗时）"
            schema:VMObjectSchema(@{@"address" : VMAddressProperty(@"目标地址"),
                                    @"depth" : @{@"type" : @"integer",
                                                 @"minimum" : @1,
                                                 @"maximum" : @8,
                                                 @"default" : @3}},
                                  @[ @"address" ])
       annotations:VMAnnotations(YES, NO, YES, NO)
             guard:VMAddressGuard()
           handler:^id(NSDictionary *args, NSError **err) {
             uint64_t address = 0;
             VMParseAddressValue(args[@"address"], &address);
             int depth = args[@"depth"] ? [args[@"depth"] intValue] : 3;
             return [[VMCoreAdapter shared] pointerChainFrom:address depth:depth error:err];
           }];

  [self vm_addTool:@"disasm"
              desc:@"反汇编指定地址起的 N 条 ARM64 指令"
            schema:VMObjectSchema(@{@"address" : VMAddressProperty(@"起始地址"),
                                    @"count" : @{@"type" : @"integer",
                                                 @"minimum" : @1,
                                                 @"maximum" : @64,
                                                 @"default" : @8}},
                                  @[ @"address" ])
       annotations:VMAnnotations(YES, NO, YES, NO)
             guard:VMAddressGuard()
           handler:^id(NSDictionary *args, NSError **err) {
             uint64_t address = 0;
             VMParseAddressValue(args[@"address"], &address);
             int count = args[@"count"] ? [args[@"count"] intValue] : 8;
             return [[VMCoreAdapter shared] disasmAt:address count:count error:err];
           }];
}

#pragma mark - 工具注册（域 D：硬件观察点）

- (void)vm_registerWatchpointTools {
  [self vm_addTool:@"watchpoint_set"
              desc:@"设置 DBGWVR 数据观察点（mode: w/r/rw，可带 :1|:2|:4|:8 宽度，默认 w:4）"
            schema:VMObjectSchema(@{@"address" : VMAddressProperty(@"观察地址"),
                                    @"mode" : @{@"type" : @"string",
                                                @"pattern" : @"^[rw]{1,2}(:[1248])?$",
                                                @"default" : @"w"}},
                                  @[ @"address" ])
       annotations:VMAnnotations(NO, YES, NO, NO)
             guard:VMAddressGuard()
           handler:^id(NSDictionary *args, NSError **err) {
             uint64_t address = 0;
             VMParseAddressValue(args[@"address"], &address);
             return [[VMCoreAdapter shared] setWatchpointAt:address
                                                       mode:args[@"mode"] ?: @"w"
                                                      error:err];
           }];

  [self vm_addTool:@"watchpoint_clear"
              desc:@"按地址清除观察点"
            schema:VMObjectSchema(@{@"address" : VMAddressProperty(@"观察地址")}, @[ @"address" ])
       annotations:VMAnnotations(NO, NO, YES, NO)
             guard:VMAddressGuard()
           handler:^id(NSDictionary *args, NSError **err) {
             uint64_t address = 0;
             VMParseAddressValue(args[@"address"], &address);
             return [[VMCoreAdapter shared] clearWatchpointAt:address error:err];
           }];

  [self vm_addTool:@"watchpoint_hits"
              desc:@"按 cursor 增量拉取观察点命中（首次传 0）"
            schema:VMObjectSchema(@{@"cursor" : @{@"type" : @"integer",
                                                  @"minimum" : @0,
                                                  @"default" : @0}},
                                  @[])
       annotations:VMAnnotations(YES, NO, YES, NO)
             guard:nil
           handler:^id(NSDictionary *args, NSError **err) {
             int cursor = args[@"cursor"] ? [args[@"cursor"] intValue] : 0;
             return [[VMCoreAdapter shared] getWatchpointHitsWithCursor:cursor error:err];
           }];
}

#pragma mark - 工具注册（域 E：环境与会话）

- (void)vm_registerSessionTools {
  [self vm_addTool:@"probe_env"
              desc:@"探测运行环境：越狱状态、观察点可用性、槽位、搜索范围"
            schema:VMObjectSchema(@{}, @[])
       annotations:VMAnnotations(YES, NO, YES, NO)
             guard:nil
           handler:^id(NSDictionary *args, NSError **err) {
             return [[VMCoreAdapter shared] probeEnvWithError:err];
           }];

  [self vm_addTool:@"list_modules"
              desc:@"列出目标进程已加载模块（name/base/end/size/path）"
            schema:VMObjectSchema(@{}, @[])
       annotations:VMAnnotations(YES, NO, YES, NO)
             guard:nil
           handler:^id(NSDictionary *args, NSError **err) {
             return [[VMCoreAdapter shared] listModulesWithError:err];
           }];

  [self vm_addTool:@"attach"
              desc:@"附加到目标进程（会先拆除旧的观察点会话）"
            schema:VMObjectSchema(@{@"pid" : @{@"type" : @"integer",
                                               @"minimum" : @1,
                                               @"description" : @"目标进程 pid"}},
                                  @[ @"pid" ])
       annotations:VMAnnotations(NO, YES, NO, NO)
             guard:^BOOL(NSDictionary *args, NSError **err) {
               if ([args[@"pid"] intValue] > 0) return YES;
               if (err) *err = VMToolError(VMToolRegistryErrorGuardRejected, @"argument 'pid' is missing or invalid");
               return NO;
             }
           handler:^id(NSDictionary *args, NSError **err) {
             pid_t pid = (pid_t)[args[@"pid"] intValue];
             return [[VMCoreAdapter shared] attachProcessWithPID:pid error:err];
           }];

  [self vm_addTool:@"detach"
              desc:@"分离目标进程并释放观察点"
            schema:VMObjectSchema(@{}, @[])
       annotations:VMAnnotations(NO, YES, YES, NO)
             guard:nil
           handler:^id(NSDictionary *args, NSError **err) {
             return [[VMCoreAdapter shared] detachProcessWithError:err];
           }];
}

#pragma mark - 工具注册（域 F：报告句柄）

- (void)vm_registerReportTools {
  [self vm_addTool:@"get_report"
              desc:@"按 handle 拉取被摘要化的完整结果"
            schema:VMObjectSchema(@{@"handle" : @{@"type" : @"string",
                                                   @"description" : @"vm://report/<uuid>"}},
                                  @[ @"handle" ])
       annotations:VMAnnotations(YES, NO, YES, NO)
             guard:^BOOL(NSDictionary *args, NSError **err) {
               NSString *handle = args[@"handle"];
               if ([handle isKindOfClass:[NSString class]] && handle.length > 0) return YES;
               if (err) *err = VMToolError(VMToolRegistryErrorGuardRejected, @"argument 'handle' is missing");
               return NO;
             }
           handler:^id(NSDictionary *args, NSError **err) {
             return [[VMReportStore shared] getReportWithHandle:args[@"handle"] error:err];
           }];
}

#pragma mark - 摘要化

/// 结果 JSON > 4KB 时落盘并返回摘要；get_report 自身豁免，避免句柄套娃。
/// Skill 内部调用需要原始数据（hits / modules / items），按线程上下文跳过摘要。
- (id)vm_summarizedResult:(id)result tool:(NSString *)name {
  if (!result || [name isEqualToString:@"get_report"]) return result;
  if ([VMAuditLog currentSkill].length > 0) return result;
  if (![NSJSONSerialization isValidJSONObject:result]) return result;
  NSData *json = [NSJSONSerialization dataWithJSONObject:result options:0 error:NULL];
  if (!json || json.length <= kVMReportThreshold) return result;

  NSDictionary *payload = [result isKindOfClass:[NSDictionary class]] ? result : @{@"items" : result};
  NSError *error = nil;
  NSString *handle = [[VMReportStore shared] putReport:payload type:name ttl:kVMReportTTL error:&error];
  if (handle.length == 0) return result;  // 落盘失败时不截断，避免丢数据
  return [self vm_summaryForPayload:result handle:handle];
}

- (NSDictionary *)vm_summaryForPayload:(id)payload handle:(NSString *)handle {
  NSArray *items = nil;
  if ([payload isKindOfClass:[NSDictionary class]]) {
    id candidate = ((NSDictionary *)payload)[@"items"];
    if ([candidate isKindOfClass:[NSArray class]]) items = candidate;
  } else if ([payload isKindOfClass:[NSArray class]]) {
    items = payload;
  }
  NSUInteger count = items.count;
  NSArray *sample = count > 0 ? [items subarrayWithRange:NSMakeRange(0, MIN((NSUInteger)3, count))] : @[];
  return @{@"truncated" : @YES,
           @"count" : @(count),
           @"sample" : sample,
           @"handle" : handle,
           @"note" : @"use handle to fetch full result"};
}

@end
