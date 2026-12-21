#import "VMToolRegistry.h"

#import "VMCoreAdapter.h"
#import "VMAgentSettings.h"
#import "VMAuditLog.h"
#import "VMMiddleware.h"
#import "VMReportStore.h"
#import "VMToolDefinition.h"

#include <math.h>
#include <stdlib.h>
#include <string.h>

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

/// 通用 u64 参数解析：支持 NSNumber、十进制、0x/裸十六进制（含 a-f 时）。
static BOOL VMParseU64Value(id raw, uint64_t *out) {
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

/// RVA 偏移按十六进制解析（支持 `0x` 前缀或裸十六进制）。
static BOOL VMParseHexOffsetValue(id raw, uint64_t *out) {
  if ([raw isKindOfClass:[NSNumber class]]) {
    if (out) *out = [(NSNumber *)raw unsignedLongLongValue];
    return YES;
  }
  if (![raw isKindOfClass:[NSString class]]) return NO;
  NSString *text = [(NSString *)raw stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
  if (text.length == 0) return NO;
  const char *cstr = text.UTF8String;
  char *end = NULL;
  int base = ([text hasPrefix:@"0x"] || [text hasPrefix:@"0X"]) ? 0 : 16;
  unsigned long long value = strtoull(cstr, &end, base);
  if (end == cstr || (end && *end != '\0')) return NO;
  if (out) *out = (uint64_t)value;
  return YES;
}

static VMToolGuard VMModuleGuard(void) {
  return [^BOOL(NSDictionary *args, NSError **err) {
    NSString *module = args[@"module"];
    if ([module isKindOfClass:[NSString class]] &&
        module.length > 0 &&
        [[module stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] length] > 0) {
      return YES;
    }
    if (err) *err = VMToolError(VMToolRegistryErrorGuardRejected, @"argument 'module' is missing or invalid");
    return NO;
  } copy];
}

static VMToolGuard VMModuleOffsetGuard(void) {
  VMToolGuard moduleGuard = VMModuleGuard();
  return [^BOOL(NSDictionary *args, NSError **err) {
    if (!moduleGuard(args, err)) return NO;
    uint64_t offset = 0;
    if (VMParseHexOffsetValue(args[@"offset"], &offset)) return YES;
    if (err) *err = VMToolError(VMToolRegistryErrorGuardRejected,
                                @"argument 'offset' is missing or invalid (expected hex offset)");
    return NO;
  } copy];
}

/// 内部旧外部别名（`vm_*`）-> 旧内部规范名（供 callTool 保持旧 Skill 语义）。
static NSDictionary<NSString *, NSString *> *VMLegacyCanonicalByExternalAlias(void) {
  static NSDictionary<NSString *, NSString *> *map;
  static dispatch_once_t onceToken;
  dispatch_once(&onceToken, ^{
    map = @{
      @"vm_memory_read" : @"read_mem",
      @"vm_memory_write" : @"write_mem",
      @"vm_memory_scan" : @"search",
      @"vm_memory_scan_results" : @"search_results",
      @"vm_pointer_chain" : @"pointer_chain",
      @"vm_disasm" : @"disasm",
      @"vm_watchpoint_set" : @"watchpoint_set",
      @"vm_watchpoint_clear" : @"watchpoint_clear",
      @"vm_watchpoint_hits" : @"watchpoint_hits",
      @"vm_probe_env" : @"probe_env",
      @"vm_list_modules" : @"list_modules",
      @"vm_attach_process" : @"attach",
      @"vm_detach_process" : @"detach",
      @"vm_get_report" : @"get_report",
    };
  });
  return map;
}

/// MCP 对外可接受的旧名/别名 -> Pro 4.6.1 规范名。
/// 注意：6 个无 Pro 对应的旧工具（detach/get_report/vm_symbolicate_address/
/// vm_module_for_address/vm_report_list/vm_rva_read）故意不在此表中，MCP 层会拒绝。
static NSDictionary<NSString *, NSString *> *VMMCPProAliasByExternalName(void) {
  static NSDictionary<NSString *, NSString *> *map;
  static dispatch_once_t onceToken;
  dispatch_once(&onceToken, ^{
    map = @{
      @"read_mem" : @"read_memory_hex",
      @"vm_memory_read" : @"read_memory_hex",
      @"write_mem" : @"write_memory_value",
      @"vm_memory_write" : @"write_memory_value",
      @"search" : @"search_memory_exact",
      @"vm_memory_scan" : @"search_memory_exact",
      @"search_results" : @"get_search_results",
      @"vm_memory_scan_results" : @"get_search_results",
      @"pointer_chain" : @"search_pointer_chains",
      @"vm_pointer_chain" : @"search_pointer_chains",
      @"disasm" : @"disassemble_address",
      @"vm_disasm" : @"disassemble_address",
      @"vm_disasm_rva" : @"disassemble_address",
      @"watchpoint_set" : @"set_hardware_watchpoint",
      @"vm_watchpoint_set" : @"set_hardware_watchpoint",
      @"watchpoint_clear" : @"set_hardware_watchpoint",
      @"vm_watchpoint_clear" : @"set_hardware_watchpoint",
      @"watchpoint_hits" : @"get_watchpoint_hits",
      @"vm_watchpoint_hits" : @"get_watchpoint_hits",
      @"probe_env" : @"get_process_context",
      @"vm_probe_env" : @"get_process_context",
      @"vm_list_modules" : @"list_modules",
      @"attach" : @"switch_process",
      @"vm_attach_process" : @"switch_process",
      @"vm_list_processes" : @"list_processes",
      @"vm_rva_patch" : @"save_rva_patch",
      @"vm_script_execute" : @"run_script",
    };
  });
  return map;
}

/// Pro 4.6.1 的 44 个规范名（顺序与 `方案/P11_PRO_TOOLS_SNAPSHOT.md` 一致）。
static NSArray<NSString *> *VMProToolNamesInOrder(void) {
  static NSArray<NSString *> *names;
  static dispatch_once_t onceToken;
  dispatch_once(&onceToken, ^{
    names = @[
      @"list_processes", @"get_process_context", @"list_modules", @"switch_process",
      @"reattach_target_process", @"read_memory_hex", @"search_memory_exact",
      @"get_search_results", @"clear_search", @"search_nearby", @"fuzzy_search_memory",
      @"search_signature", @"dissect_struct", @"search_pointer_chains", @"read_pointer_chain",
      @"disassemble_address", @"assemble_arm64", @"analyze_arm64_function", @"scan_functions",
      @"find_string_xrefs", @"read_registers", @"get_watchpoint_hits",
      @"set_hardware_watchpoint", @"audit_process_integrity", @"detect_frameworks",
      @"il2cpp_search_symbols", @"il2cpp_inspect_class", @"objc_search_classes",
      @"objc_inspect_class", @"swift_search_types", @"swift_inspect_type",
      @"ue_search_objects", @"ue_inspect_class", @"search_bundle_scripts",
      @"write_memory_value", @"lock_memory_value", @"run_script", @"stop_running_script",
      @"list_toolbox_items", @"save_rva_patch", @"save_pointer_chain",
      @"save_signature_patch", @"save_script", @"manage_toolbox_item",
    ];
  });
  return names;
}

static NSSet<NSString *> *VMProToolNameSet(void) {
  static NSSet<NSString *> *set;
  static dispatch_once_t onceToken;
  dispatch_once(&onceToken, ^{
    set = [NSSet setWithArray:VMProToolNamesInOrder()];
  });
  return set;
}

/// 写闸门 10 名单（`mcpAllowWrite=NO` 时隐藏并拒绝）；按 Pro 规范名判定。
static BOOL VMMCPToolRequiresWriteAccess(NSString *proName) {
  static NSSet<NSString *> *names;
  static dispatch_once_t onceToken;
  dispatch_once(&onceToken, ^{
    names = [NSSet setWithArray:@[
      @"set_hardware_watchpoint", @"write_memory_value", @"lock_memory_value",
      @"run_script", @"stop_running_script", @"save_rva_patch",
      @"save_pointer_chain", @"save_signature_patch", @"save_script",
      @"manage_toolbox_item",
    ]];
  });
  return proName.length > 0 && [names containsObject:proName];
}

static NSError *VMNotImplementedError(NSString *toolName) {
  return VMToolError(VMToolRegistryErrorNotImplemented,
                     [NSString stringWithFormat:@"tool '%@' is not implemented yet (NotImplemented)",
                                                toolName ?: @"?"]);
}

static NSError *VMUnsupportedError(NSString *message) {
  return VMToolError(VMToolRegistryErrorUnsupported, message ?: @"unsupported in current environment");
}

static NSString *VMTrimmedString(id raw) {
  if (![raw isKindOfClass:[NSString class]]) return nil;
  return [(NSString *)raw stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
}

static NSString *VMStringFromArgument(id raw) {
  if ([raw isKindOfClass:[NSString class]]) return (NSString *)raw;
  if ([raw isKindOfClass:[NSNumber class]]) return [(NSNumber *)raw stringValue];
  return nil;
}

static BOOL VMExplicitBool(NSDictionary *args, NSString *key, BOOL fallback) {
  id raw = args[key];
  if (!raw || raw == [NSNull null]) return fallback;
  return [raw boolValue];
}

static NSInteger VMExplicitInteger(NSDictionary *args, NSString *key, NSInteger fallback) {
  id raw = args[key];
  if (!raw || raw == [NSNull null]) return fallback;
  if ([raw isKindOfClass:[NSNumber class]]) return [(NSNumber *)raw integerValue];
  if ([raw isKindOfClass:[NSString class]]) return [(NSString *)raw integerValue];
  return fallback;
}

static VMToolGuard VMCombineGuards(NSArray *guards) {
  NSArray *copied = [guards copy];
  return [^BOOL(NSDictionary *args, NSError **err) {
    for (VMToolGuard guard in copied) {
      if (!guard(args, err)) return NO;
    }
    return YES;
  } copy];
}

static VMToolGuard VMRequiredStringGuard(NSString *key) {
  return [^BOOL(NSDictionary *args, NSError **err) {
    NSString *value = VMTrimmedString(args[key]);
    if (value.length > 0) return YES;
    if (err) {
      *err = VMToolError(VMToolRegistryErrorGuardRejected,
                         [NSString stringWithFormat:@"argument '%@' is required", key]);
    }
    return NO;
  } copy];
}

static VMToolGuard VMRequiredValueGuard(NSString *key) {
  return [^BOOL(NSDictionary *args, NSError **err) {
    id raw = args[key];
    if ([raw isKindOfClass:[NSString class]] || [raw isKindOfClass:[NSNumber class]]) return YES;
    if (err) {
      *err = VMToolError(VMToolRegistryErrorGuardRejected,
                         [NSString stringWithFormat:@"argument '%@' is required", key]);
    }
    return NO;
  } copy];
}

static VMToolGuard VMRequiredArrayGuard(NSString *key) {
  return [^BOOL(NSDictionary *args, NSError **err) {
    id raw = args[key];
    if ([raw isKindOfClass:[NSArray class]] && [(NSArray *)raw count] > 0) return YES;
    if (err) {
      *err = VMToolError(VMToolRegistryErrorGuardRejected,
                         [NSString stringWithFormat:@"argument '%@' must be a non-empty array", key]);
    }
    return NO;
  } copy];
}

static NSString *VMHexFromBytes(NSData *data) {
  const uint8_t *bytes = (const uint8_t *)data.bytes;
  NSMutableString *hex = [NSMutableString stringWithCapacity:data.length * 2];
  for (NSUInteger i = 0; i < data.length; i++) {
    [hex appendFormat:@"%02X", bytes[i]];
  }
  return hex;
}

static NSString *VMASCIIFromBytes(NSData *data) {
  const uint8_t *bytes = (const uint8_t *)data.bytes;
  NSMutableString *text = [NSMutableString stringWithCapacity:data.length];
  for (NSUInteger i = 0; i < data.length; i++) {
    uint8_t c = bytes[i];
    if (c >= 0x20 && c <= 0x7E) {
      [text appendFormat:@"%c", c];
    } else {
      [text appendString:@"."];
    }
  }
  return text;
}

static BOOL VMIsSystemProcessPath(NSString *path) {
  if (path.length == 0) return NO;
  static NSArray<NSString *> *prefixes;
  static dispatch_once_t onceToken;
  dispatch_once(&onceToken, ^{
    prefixes = @[ @"/usr/", @"/System/", @"/sbin/", @"/bin/", @"/private/preboot/" ];
  });
  for (NSString *prefix in prefixes) {
    if ([path hasPrefix:prefix]) return YES;
  }
  return NO;
}

static NSDictionary *VMDataTypeProperty(NSString *defaultValue, NSString *allowed) {
  return @{@"type" : @"string",
           @"description" : allowed ?: @"数据类型：I8|I16|I32|I64|U8|U16|U32|U64|F32|F64|String",
           @"default" : defaultValue ?: @"I32"};
}

#pragma mark - Private interface

@interface VMToolRegistry ()

- (void)vm_addLegacyTool:(NSString *)name
                    desc:(NSString *)desc
                  schema:(NSDictionary *)schema
             annotations:(NSDictionary *)annotations
                   guard:(nullable VMToolGuard)guard
                 handler:(VMToolHandler)handler;

- (void)vm_addProTool:(NSString *)name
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
- (void)vm_registerExtraTools;
- (void)vm_registerRVATools;
- (void)vm_registerScriptTools;

- (void)vm_registerProProcessTools;
- (void)vm_registerProSearchTools;
- (void)vm_registerProPointerTools;
- (void)vm_registerProDisasmTools;
- (void)vm_registerProDebugTools;
- (void)vm_registerProReflectionTools;
- (void)vm_registerProWriteTools;
- (void)vm_registerProToolboxTools;

- (nullable NSString *)vm_proNameForRequestName:(NSString *)name;
- (nullable NSString *)vm_legacyNameForRequestName:(NSString *)name;
- (id)vm_executeDefinition:(VMToolDefinition *)def
                      name:(NSString *)canonicalName
                      args:(nullable NSDictionary *)args
                     error:(NSError **)err;
- (NSDictionary *)vm_normalizedProArgsForRequestName:(NSString *)requestName
                                              args:(NSDictionary *)args
                                           proName:(NSString *)proName;

- (id)vm_summarizedResult:(id)result tool:(NSString *)name;
- (NSDictionary *)vm_summaryForPayload:(id)payload handle:(NSString *)handle;
- (BOOL)vm_isJailbroken;

@end

#pragma mark - VMToolRegistry

@implementation VMToolRegistry {
  NSMutableDictionary<NSString *, VMToolDefinition *> *_proTools;
  NSMutableDictionary<NSString *, VMToolDefinition *> *_legacyTools;
  NSLock *_toolsLock;
  BOOL _environmentKnown;
  BOOL _jailbroken;
  NSString *_lastTargetBundleID;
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
    [registry vm_registerExtraTools];
    [registry vm_registerRVATools];
    [registry vm_registerScriptTools];

    [registry vm_registerProProcessTools];
    [registry vm_registerProSearchTools];
    [registry vm_registerProPointerTools];
    [registry vm_registerProDisasmTools];
    [registry vm_registerProDebugTools];
    [registry vm_registerProReflectionTools];
    [registry vm_registerProWriteTools];
    [registry vm_registerProToolboxTools];
  });
}

- (instancetype)init {
  self = [super init];
  if (self) {
    _proTools = [NSMutableDictionary dictionary];
    _legacyTools = [NSMutableDictionary dictionary];
    _toolsLock = [[NSLock alloc] init];
  }
  return self;
}

- (void)registerTool:(VMToolDefinition *)def {
  if (def.name.length == 0) return;
  [_toolsLock lock];
  _legacyTools[def.name] = def;
  [_toolsLock unlock];
}

- (void)vm_addLegacyTool:(NSString *)name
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

- (void)vm_addProTool:(NSString *)name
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
  [_toolsLock lock];
  _proTools[name] = def;
  [_toolsLock unlock];
}

- (NSArray<NSDictionary *> *)listTools {
  return [self listToolsWithIncludeRestricted:NO];
}

- (NSArray<NSDictionary *> *)listToolsWithIncludeRestricted:(BOOL)includeRestricted {
  [VMToolRegistry setup];
  BOOL showRestricted = includeRestricted || [self vm_isJailbroken];

  NSDictionary<NSString *, VMToolDefinition *> *snapshot;
  [_toolsLock lock];
  snapshot = [_legacyTools copy];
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

/// 将 MCP 外部名称解析为 Pro 规范工具名（无 Pro 对应旧名返回 nil）。
- (NSString *)vm_proNameForRequestName:(NSString *)name {
  if (![name isKindOfClass:[NSString class]] || name.length == 0) return nil;
  if ([VMProToolNameSet() containsObject:name]) return name;
  return VMMCPProAliasByExternalName()[name];
}

/// 内部旧名称/别名解析为旧内部规范名（供内置 Skill/Orchestrator 保留旧语义）。
- (NSString *)vm_legacyNameForRequestName:(NSString *)name {
  if (![name isKindOfClass:[NSString class]] || name.length == 0) return nil;
  NSString *mapped = VMLegacyCanonicalByExternalAlias()[name];
  if (mapped.length > 0) return mapped;
  [_toolsLock lock];
  BOOL exists = _legacyTools[name] != nil;
  [_toolsLock unlock];
  return exists ? name : nil;
}

- (NSString *)canonicalToolNameForName:(NSString *)name {
  return [self vm_proNameForRequestName:name];
}

- (NSArray<NSDictionary *> *)listMCPTools {
  [VMToolRegistry setup];
  BOOL allowWrite = [VMAgentSettings sharedSettings].mcpAllowWrite;

  NSDictionary<NSString *, VMToolDefinition *> *snapshot;
  [_toolsLock lock];
  snapshot = [_proTools copy];
  [_toolsLock unlock];

  NSArray<NSString *> *orderedNames = VMProToolNamesInOrder();
  NSMutableArray<NSDictionary *> *items = [NSMutableArray arrayWithCapacity:orderedNames.count];
  for (NSString *name in orderedNames) {
    if (!allowWrite && VMMCPToolRequiresWriteAccess(name)) continue;
    VMToolDefinition *def = snapshot[name];
    if (!def) continue;
    [items addObject:@{@"name" : def.name,
                       @"description" : def.desc ?: @"",
                       @"input_schema" : def.inputSchema ?: @{},
                       @"annotations" : def.annotations ?: @{}}];
  }
  return items;
}

- (id)callMCPTool:(NSString *)name args:(NSDictionary *)args error:(NSError **)err {
  [VMToolRegistry setup];
  NSString *proName = [self vm_proNameForRequestName:name];
  if (proName.length == 0) {
    if (err) {
      *err = VMToolError(VMToolRegistryErrorUnknownTool,
                         [NSString stringWithFormat:@"Method not found: tool '%@' is not available over MCP (-32601)",
                                                    name ?: @""]);
    }
    return nil;
  }
  if (VMMCPToolRequiresWriteAccess(proName) && ![VMAgentSettings sharedSettings].mcpAllowWrite) {
    if (err) {
      *err = VMToolError(VMToolRegistryErrorWriteDisabled,
                         @"MCP 写入与断点工具已禁用：请在设置中开启「允许 MCP 写入与断点」");
    }
    return nil;
  }
  VMToolDefinition *def;
  [_toolsLock lock];
  def = _proTools[proName];
  [_toolsLock unlock];
  if (!def) {
    if (err) {
      *err = VMToolError(VMToolRegistryErrorUnknownTool,
                         [NSString stringWithFormat:@"Method not found: tool '%@' is not registered (-32601)", proName]);
    }
    return nil;
  }
  NSDictionary *normalized = [self vm_normalizedProArgsForRequestName:name
                                                                   args:args ?: @{}
                                                                proName:proName];
  return [self vm_executeDefinition:def name:proName args:normalized error:err];
}

/// 兼容旧别名的参数形态（合并工具/旧别名映射到 Pro 名后的最小归一化）。
- (NSDictionary *)vm_normalizedProArgsForRequestName:(NSString *)requestName
                                              args:(NSDictionary *)args
                                           proName:(NSString *)proName {
  NSMutableDictionary *normalized = [args mutableCopy];
  if (([requestName isEqualToString:@"watchpoint_clear"] ||
       [requestName isEqualToString:@"vm_watchpoint_clear"]) &&
      !normalized[@"action"]) {
    normalized[@"action"] = @"remove";
  }
  if (([requestName isEqualToString:@"watchpoint_set"] ||
       [requestName isEqualToString:@"vm_watchpoint_set"]) &&
      !normalized[@"action"]) {
    normalized[@"action"] = @"add";
  }
  if ([requestName isEqualToString:@"vm_rva_patch"]) {
    if (!normalized[@"note"]) normalized[@"note"] = @"MCP RVA patch";
    if (!normalized[@"applyNow"]) normalized[@"applyNow"] = @YES;
  }
  (void)proName;
  return [normalized copy];
}

- (id)vm_executeDefinition:(VMToolDefinition *)def
                      name:(NSString *)canonicalName
                      args:(NSDictionary *)args
                     error:(NSError **)err {
  NSDictionary *callArgs = args ?: @{};
  NSError *guardError = nil;
  if (def.guard && !def.guard(callArgs, &guardError)) {
    if (err) {
      *err = guardError ?: VMToolError(VMToolRegistryErrorGuardRejected,
                                       [NSString stringWithFormat:@"tool '%@' guard rejected the call", canonicalName]);
    }
    return nil;
  }
  NSError *rateError = nil;
  if (![[VMMiddleware shared] allowTool:canonicalName error:&rateError]) {
    if (err) *err = rateError ?: VMToolError(VMToolRegistryErrorRateLimited, @"rate limited");
    return nil;
  }

  [[VMMiddleware shared] auditBegin:canonicalName args:callArgs];
  NSTimeInterval start = [NSDate timeIntervalSinceReferenceDate];
  NSError *handlerError = nil;
  id rawResult = def.handler(callArgs, &handlerError);
  id result = handlerError ? nil : [self vm_summarizedResult:rawResult tool:canonicalName];
  double durationMs = ([NSDate timeIntervalSinceReferenceDate] - start) * 1000.0;
  [[VMMiddleware shared] auditEnd:canonicalName result:result error:handlerError durationMs:durationMs];

  if (handlerError) {
    if (err) *err = handlerError;
    return nil;
  }
  return result;
}

/// 越狱状态缓存；直接读取当前环境快照（不触发工具审计）。
- (BOOL)vm_isJailbroken {
  [_toolsLock lock];
  BOOL known = _environmentKnown;
  BOOL jailbroken = _jailbroken;
  [_toolsLock unlock];
  if (known) return jailbroken;

  NSDictionary *environment = [[VMCoreAdapter shared] probeEnvWithError:NULL];
  BOOL detected = [environment isKindOfClass:[NSDictionary class]] ? [environment[@"jailbroken"] boolValue] : NO;

  [_toolsLock lock];
  _environmentKnown = YES;
  _jailbroken = detected;
  [_toolsLock unlock];
  return detected;
}

- (id)callTool:(NSString *)name args:(NSDictionary *)args error:(NSError **)err {
  [VMToolRegistry setup];
  if (name.length == 0) {
    if (err) *err = VMToolError(VMToolRegistryErrorUnknownTool, @"tool name is empty");
    return nil;
  }
  VMToolDefinition *def = nil;
  NSString *canonicalName = nil;

  NSString *legacyName = [self vm_legacyNameForRequestName:name];
  if (legacyName.length > 0) {
    [_toolsLock lock];
    def = _legacyTools[legacyName];
    [_toolsLock unlock];
    if (def) canonicalName = legacyName;
  }
  if (!def) {
    NSString *proName = [self vm_proNameForRequestName:name];
    if (proName.length > 0) {
      [_toolsLock lock];
      def = _proTools[proName];
      [_toolsLock unlock];
      if (def) canonicalName = proName;
    }
  }
  if (!def) {
    if (err) {
      *err = VMToolError(VMToolRegistryErrorUnknownTool,
                         [NSString stringWithFormat:@"tool '%@' is not registered", name]);
    }
    return nil;
  }
  return [self vm_executeDefinition:def name:canonicalName args:args error:err];
}

#pragma mark - 工具注册（域 A：内存读写）

- (void)vm_registerMemoryTools {
  [self vm_addLegacyTool:@"read_mem"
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

  [self vm_addLegacyTool:@"write_mem"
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
  [self vm_addLegacyTool:@"search"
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

  [self vm_addLegacyTool:@"search_results"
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
  [self vm_addLegacyTool:@"pointer_chain"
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

  [self vm_addLegacyTool:@"disasm"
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
  [self vm_addLegacyTool:@"watchpoint_set"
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

  [self vm_addLegacyTool:@"watchpoint_clear"
              desc:@"按地址清除观察点"
            schema:VMObjectSchema(@{@"address" : VMAddressProperty(@"观察地址")}, @[ @"address" ])
       annotations:VMAnnotations(NO, NO, YES, NO)
             guard:VMAddressGuard()
           handler:^id(NSDictionary *args, NSError **err) {
             uint64_t address = 0;
             VMParseAddressValue(args[@"address"], &address);
             return [[VMCoreAdapter shared] clearWatchpointAt:address error:err];
           }];

  [self vm_addLegacyTool:@"watchpoint_hits"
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
  [self vm_addLegacyTool:@"probe_env"
              desc:@"探测运行环境：越狱状态、观察点可用性、槽位、搜索范围"
            schema:VMObjectSchema(@{}, @[])
       annotations:VMAnnotations(YES, NO, YES, NO)
             guard:nil
           handler:^id(NSDictionary *args, NSError **err) {
             return [[VMCoreAdapter shared] probeEnvWithError:err];
           }];

  [self vm_addLegacyTool:@"list_modules"
              desc:@"列出目标进程已加载模块（name/base/end/size/path）"
            schema:VMObjectSchema(@{}, @[])
       annotations:VMAnnotations(YES, NO, YES, NO)
             guard:nil
           handler:^id(NSDictionary *args, NSError **err) {
             return [[VMCoreAdapter shared] listModulesWithError:err];
           }];

  [self vm_addLegacyTool:@"attach"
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

  [self vm_addLegacyTool:@"detach"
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
  [self vm_addLegacyTool:@"get_report"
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

#pragma mark - 工具注册（域 G：进程/符号/报告扩展）

- (void)vm_registerExtraTools {
  [self vm_addLegacyTool:@"vm_list_processes"
              desc:@"列出系统进程（pid / name / path / bundle_id）"
            schema:VMObjectSchema(@{}, @[])
       annotations:VMAnnotations(YES, NO, YES, NO)
             guard:nil
           handler:^id(NSDictionary *args, NSError **err) {
             NSArray<NSDictionary *> *processes = [[VMCoreAdapter shared] listProcessesWithError:err];
             if (!processes) return nil;
             return @{@"count" : @(processes.count), @"processes" : processes};
           }];

  [self vm_addLegacyTool:@"vm_symbolicate_address"
              desc:@"将绝对地址符号化为 Module + 0xOFFSET"
            schema:VMObjectSchema(@{@"address" : VMAddressProperty(@"目标地址")}, @[ @"address" ])
       annotations:VMAnnotations(YES, NO, YES, NO)
             guard:VMAddressGuard()
           handler:^id(NSDictionary *args, NSError **err) {
             uint64_t address = 0;
             VMParseAddressValue(args[@"address"], &address);
             return [[VMCoreAdapter shared] symbolicateAddress:address error:err];
           }];

  [self vm_addLegacyTool:@"vm_module_for_address"
              desc:@"查询地址所属模块与模块内偏移"
            schema:VMObjectSchema(@{@"address" : VMAddressProperty(@"目标地址")}, @[ @"address" ])
       annotations:VMAnnotations(YES, NO, YES, NO)
             guard:VMAddressGuard()
           handler:^id(NSDictionary *args, NSError **err) {
             uint64_t address = 0;
             VMParseAddressValue(args[@"address"], &address);
             return [[VMCoreAdapter shared] moduleForAddress:address error:err];
           }];

  [self vm_addLegacyTool:@"vm_report_list"
              desc:@"按 cursor 增量列举被摘要化的报告（不含 payload）"
            schema:VMObjectSchema(@{@"cursor" : @{@"type" : @"string",
                                                  @"description" : @"上次返回的最后一项 cursor；首次不传"},
                                    @"limit" : @{@"type" : @"integer",
                                                 @"minimum" : @1,
                                                 @"maximum" : @100,
                                                 @"default" : @24}},
                                  @[])
       annotations:VMAnnotations(YES, NO, YES, NO)
             guard:nil
           handler:^id(NSDictionary *args, NSError **err) {
             NSString *cursor = [args[@"cursor"] isKindOfClass:[NSString class]] ? args[@"cursor"] : nil;
             int limit = args[@"limit"] ? [args[@"limit"] intValue] : 24;
             if (limit < 1) limit = 1;
             if (limit > 100) limit = 100;
             NSArray<NSDictionary *> *reports =
                 [[VMReportStore shared] getReportsWithCursor:cursor limit:limit error:err];
             if (!reports) return nil;
             return @{@"count" : @(reports.count), @"reports" : reports};
           }];
}

#pragma mark - 工具注册（域 H：RVA 读取/反汇编/补丁）

- (void)vm_registerRVATools {
  [self vm_addLegacyTool:@"vm_disasm_rva"
              desc:@"从模块 + RVA 偏移起反汇编 N 条 ARM64 指令"
            schema:VMObjectSchema(@{@"module" : @{@"type" : @"string",
                                                  @"description" : @"模块名或路径，如 VansonMod 或 /usr/lib/dyld"},
                                    @"offset" : VMAddressProperty(@"模块内十六进制偏移（如 0x1A2B 或 1A2B）"),
                                    @"count" : @{@"type" : @"integer",
                                                 @"minimum" : @1,
                                                 @"maximum" : @64,
                                                 @"default" : @8}},
                                  @[ @"module", @"offset" ])
       annotations:VMAnnotations(YES, NO, YES, NO)
             guard:VMModuleOffsetGuard()
           handler:^id(NSDictionary *args, NSError **err) {
             uint64_t offset = 0;
             VMParseHexOffsetValue(args[@"offset"], &offset);
             int count = args[@"count"] ? [args[@"count"] intValue] : 8;
             return [[VMCoreAdapter shared] disasmRVAWithModule:args[@"module"]
                                                         offset:offset
                                                          count:count
                                                          error:err];
           }];

  [self vm_addLegacyTool:@"vm_rva_read"
              desc:@"读取模块内 RVA 的十六进制字节（1..4096 字节）"
            schema:VMObjectSchema(@{@"module" : @{@"type" : @"string",
                                                  @"description" : @"模块名或路径"},
                                    @"offset" : VMAddressProperty(@"模块内十六进制偏移"),
                                    @"length" : @{@"type" : @"integer",
                                                  @"minimum" : @1,
                                                  @"maximum" : @4096,
                                                  @"default" : @32}},
                                  @[ @"module", @"offset" ])
       annotations:VMAnnotations(YES, NO, YES, NO)
             guard:VMModuleOffsetGuard()
           handler:^id(NSDictionary *args, NSError **err) {
             uint64_t offset = 0;
             VMParseHexOffsetValue(args[@"offset"], &offset);
             int length = args[@"length"] ? [args[@"length"] intValue] : 32;
             return [[VMCoreAdapter shared] readRVAWithModule:args[@"module"]
                                                       offset:offset
                                                       length:length
                                                        error:err];
           }];

  [self vm_addLegacyTool:@"vm_rva_patch"
              desc:@"向模块 RVA 写入补丁字节（需开启允许 MCP 写入与断点且越狱环境）"
            schema:VMObjectSchema(@{@"module" : @{@"type" : @"string",
                                                  @"description" : @"模块名或路径"},
                                    @"offset" : VMAddressProperty(@"模块内十六进制偏移"),
                                    @"patchHex" : @{@"type" : @"string",
                                                    @"description" : @"十六进制补丁字节，如 \"1F 20 03 D5\" 或 \"1f2003d5\""}},
                                  @[ @"module", @"offset", @"patchHex" ])
       annotations:VMAnnotations(NO, YES, YES, NO)
             guard:^BOOL(NSDictionary *args, NSError **err) {
               uint64_t offset = 0;
               if (!VMParseHexOffsetValue(args[@"offset"], &offset)) {
                 if (err) *err = VMToolError(VMToolRegistryErrorGuardRejected, @"argument 'offset' is missing or invalid");
                 return NO;
               }
               NSString *module = args[@"module"];
               if (![module isKindOfClass:[NSString class]] || module.length == 0) {
                 if (err) *err = VMToolError(VMToolRegistryErrorGuardRejected, @"argument 'module' is missing or invalid");
                 return NO;
               }
               NSString *patchHex = args[@"patchHex"];
               if (![patchHex isKindOfClass:[NSString class]] || patchHex.length == 0) {
                 if (err) *err = VMToolError(VMToolRegistryErrorGuardRejected, @"argument 'patchHex' is missing");
                 return NO;
               }
               return YES;
             }
           handler:^id(NSDictionary *args, NSError **err) {
             uint64_t offset = 0;
             VMParseHexOffsetValue(args[@"offset"], &offset);
             return [[VMCoreAdapter shared] patchRVAWithModule:args[@"module"]
                                                        offset:offset
                                                      patchHex:args[@"patchHex"]
                                                         error:err];
           }];
}

#pragma mark - 工具注册（域 I：脚本执行）

- (void)vm_registerScriptTools {
  [self vm_addLegacyTool:@"vm_script_execute"
              desc:@"执行 JavaScript 脚本（高风险：需开启允许 MCP 写入与断点且越狱环境）"
            schema:VMObjectSchema(@{@"script" : @{@"type" : @"string",
                                                   @"description" : @"JavaScript 源码（可访问 vm.* 导出接口）"}},
                                  @[ @"script" ])
       annotations:VMAnnotations(NO, YES, NO, YES)
             guard:^BOOL(NSDictionary *args, NSError **err) {
               NSString *script = args[@"script"];
               if ([script isKindOfClass:[NSString class]] && script.length > 0) return YES;
               if (err) *err = VMToolError(VMToolRegistryErrorGuardRejected, @"argument 'script' is missing");
               return NO;
             }
           handler:^id(NSDictionary *args, NSError **err) {
             return [[VMCoreAdapter shared] executeScript:args[@"script"] error:err];
           }];
}

#pragma mark - 工具注册（Pro 44 壳：进程与上下文）

- (void)vm_registerProProcessTools {
  [self vm_addProTool:@"list_processes"
                 desc:@"List running iOS processes with PID, name, and bundleID (read-only)."
               schema:VMObjectSchema(@{
                        @"includeInstalled" : @{@"type" : @"boolean",
                                                @"description" : @"Also list installed but not running user apps"},
                        @"includeSystem" : @{@"type" : @"boolean",
                                             @"description" : @"Include system daemons (default false)",
                                             @"default" : @NO},
                        @"query" : @{@"type" : @"string",
                                     @"description" : @"Optional case-insensitive process/bundle filter"},
                      },
                      @[])
          annotations:VMAnnotations(YES, NO, YES, NO)
                guard:nil
              handler:^id(NSDictionary *args, NSError **err) {
                NSArray<NSDictionary *> *processes = [[VMCoreAdapter shared] listProcessesWithError:err];
                if (!processes) return nil;
                NSString *query = [VMTrimmedString(args[@"query"]) lowercaseString];
                BOOL includeSystem = VMExplicitBool(args, @"includeSystem", NO);
                BOOL includeInstalled = VMExplicitBool(args, @"includeInstalled", NO);
                NSMutableArray<NSDictionary *> *filtered = [NSMutableArray array];
                for (NSDictionary *process in processes) {
                  NSString *path = [process[@"path"] isKindOfClass:[NSString class]] ? process[@"path"] : @"";
                  if (!includeSystem && VMIsSystemProcessPath(path)) continue;
                  if (query.length > 0) {
                    NSString *haystack = [NSString stringWithFormat:@"%@ %@ %@",
                                                                    process[@"name"] ?: @"",
                                                                    process[@"bundle_id"] ?: @"",
                                                                    path]
                                             .lowercaseString;
                    if ([haystack rangeOfString:query].location == NSNotFound) continue;
                  }
                  [filtered addObject:process];
                }
                NSMutableDictionary *out = [@{@"count" : @(filtered.count),
                                              @"processes" : [filtered copy]} mutableCopy];
                if (includeInstalled) {
                  out[@"include_installed"] = @YES;
                  out[@"include_installed_supported"] = @NO;
                  out[@"note"] = @"includeInstalled is not supported yet; only running processes are returned";
                }
                return [out copy];
              }];

  [self vm_addProTool:@"get_process_context"
                 desc:@"Inspect currently attached target process, PID, main module base, search hit count, and lock count."
               schema:VMObjectSchema(@{}, @[])
          annotations:VMAnnotations(YES, NO, YES, NO)
                guard:nil
              handler:^id(NSDictionary *args, NSError **err) {
                return [[VMCoreAdapter shared] processContextWithError:err];
              }];

  [self vm_addProTool:@"list_modules"
                 desc:@"List loaded Mach-O modules and base addresses in the attached process (max 200)."
               schema:VMObjectSchema(@{
                        @"filter" : @{@"type" : @"string",
                                      @"description" : @"Optional module name filter"},
                        @"limit" : @{@"type" : @"integer",
                                     @"minimum" : @1,
                                     @"maximum" : @200,
                                     @"description" : @"Max modules to return"},
                      },
                      @[])
          annotations:VMAnnotations(YES, NO, YES, NO)
                guard:nil
              handler:^id(NSDictionary *args, NSError **err) {
                NSDictionary *snapshot = [[VMCoreAdapter shared] listModulesWithError:err];
                if (!snapshot) return nil;
                NSArray<NSDictionary *> *modules = [snapshot[@"modules"] isKindOfClass:[NSArray class]]
                                                        ? snapshot[@"modules"]
                                                        : @[];
                NSString *filter = [VMTrimmedString(args[@"filter"]) lowercaseString];
                NSMutableArray<NSDictionary *> *matched = [NSMutableArray array];
                for (NSDictionary *module in modules) {
                  if (filter.length > 0) {
                    NSString *haystack = [NSString stringWithFormat:@"%@ %@",
                                                                    module[@"name"] ?: @"",
                                                                    module[@"path"] ?: @""]
                                             .lowercaseString;
                    if ([haystack rangeOfString:filter].location == NSNotFound) continue;
                  }
                  [matched addObject:module];
                }
                NSInteger limit = VMExplicitInteger(args, @"limit", 200);
                if (limit <= 0) limit = 200;
                if (limit > 200) limit = 200;
                NSUInteger count = MIN((NSUInteger)limit, matched.count);
                NSArray<NSDictionary *> *items = count > 0
                                                     ? [matched subarrayWithRange:NSMakeRange(0, count)]
                                                     : @[];
                return @{@"count" : @(items.count),
                         @"total" : @(matched.count),
                         @"modules" : items};
              }];

  [self vm_addProTool:@"switch_process"
                 desc:@"Attach to another running iOS process by PID, name, or bundleID."
               schema:VMObjectSchema(@{
                        @"bundleID" : @{@"type" : @"string",
                                        @"description" : @"App bundle identifier"},
                        @"name" : @{@"type" : @"string",
                                    @"description" : @"Executable name substring"},
                        @"pid" : @{@"type" : @"integer",
                                   @"minimum" : @1,
                                   @"description" : @"Target process PID"},
                      },
                      @[])
          annotations:VMAnnotations(NO, YES, NO, NO)
                guard:^BOOL(NSDictionary *args, NSError **err) {
                  if (VMExplicitInteger(args, @"pid", 0) > 0) return YES;
                  if (VMTrimmedString(args[@"bundleID"]).length > 0) return YES;
                  if (VMTrimmedString(args[@"name"]).length > 0) return YES;
                  if (err) {
                    *err = VMToolError(VMToolRegistryErrorGuardRejected,
                                       @"one of 'pid', 'name', or 'bundleID' is required");
                  }
                  return NO;
                }
              handler:^id(NSDictionary *args, NSError **err) {
                NSInteger requestedPid = VMExplicitInteger(args, @"pid", 0);
                NSString *bundleID = VMTrimmedString(args[@"bundleID"]);
                NSString *name = VMTrimmedString(args[@"name"]);
                pid_t targetPid = (pid_t)requestedPid;
                NSString *matchedBy = requestedPid > 0 ? @"pid" : @"";
                if (targetPid <= 0) {
                  NSArray<NSDictionary *> *processes = [[VMCoreAdapter shared] listProcessesWithError:err];
                  if (!processes) return nil;
                  pid_t bestPid = 0;
                  NSString *bestBundle = nil;
                  NSString *bestMatchedBy = nil;
                  for (NSDictionary *process in processes) {
                    pid_t pid = (pid_t)[process[@"pid"] intValue];
                    if (pid <= 0) continue;
                    NSString *processBundle = process[@"bundle_id"] ?: @"";
                    NSString *processName = process[@"name"] ?: @"";
                    BOOL match = NO;
                    NSString *mode = nil;
                    if (bundleID.length > 0 && [processBundle isEqualToString:bundleID]) {
                      match = YES;
                      mode = @"bundleID";
                    } else if (name.length > 0 &&
                               [processName rangeOfString:name options:NSCaseInsensitiveSearch].location != NSNotFound) {
                      match = YES;
                      mode = @"name";
                    }
                    if (match && pid > bestPid) {
                      bestPid = pid;
                      bestBundle = processBundle;
                      bestMatchedBy = mode;
                    }
                  }
                  if (bestPid <= 0) {
                    if (err) {
                      *err = VMToolError(VMToolRegistryErrorHandlerFailed,
                                         @"no running process matched the requested pid/name/bundleID");
                    }
                    return nil;
                  }
                  targetPid = bestPid;
                  matchedBy = bestMatchedBy ?: @"";
                  NSDictionary *attached = [[VMCoreAdapter shared] attachProcessWithPID:targetPid error:err];
                  if (!attached) return nil;
                  if (bestBundle.length > 0) {
                    [_toolsLock lock];
                    _lastTargetBundleID = [bestBundle copy];
                    [_toolsLock unlock];
                  }
                  NSMutableDictionary *out = [attached mutableCopy];
                  out[@"matched_by"] = matchedBy;
                  return [out copy];
                }
                NSDictionary *attached = [[VMCoreAdapter shared] attachProcessWithPID:targetPid error:err];
                if (!attached) return nil;
                NSString *attachedBundle = attached[@"bundle_id"];
                if ([attachedBundle isKindOfClass:[NSString class]] && attachedBundle.length > 0) {
                  [_toolsLock lock];
                  _lastTargetBundleID = [attachedBundle copy];
                  [_toolsLock unlock];
                }
                NSMutableDictionary *out = [attached mutableCopy];
                out[@"matched_by"] = matchedBy;
                return [out copy];
              }];

  [self vm_addProTool:@"reattach_target_process"
                 desc:@"Reattach to the latest running PID of the target app after restart."
               schema:VMObjectSchema(@{
                        @"bundleID" : @{@"type" : @"string",
                                        @"description" : @"Optional bundleID"},
                      },
                      @[])
          annotations:VMAnnotations(NO, YES, NO, NO)
                guard:nil
              handler:^id(NSDictionary *args, NSError **err) {
                NSString *requestedBundle = VMTrimmedString(args[@"bundleID"]);
                NSString *targetBundle = requestedBundle;
                if (targetBundle.length == 0) {
                  [_toolsLock lock];
                  targetBundle = [_lastTargetBundleID copy];
                  [_toolsLock unlock];
                }
                if (targetBundle.length == 0) {
                  NSDictionary *environment = [[VMCoreAdapter shared] probeEnvWithError:NULL];
                  NSString *current = environment[@"bundle_id"];
                  if ([current isKindOfClass:[NSString class]]) targetBundle = current;
                }
                if (targetBundle.length == 0) {
                  if (err) {
                    *err = VMToolError(VMToolRegistryErrorHandlerFailed,
                                       @"no target bundleID available; pass 'bundleID' or attach a process first");
                  }
                  return nil;
                }
                NSArray<NSDictionary *> *processes = [[VMCoreAdapter shared] listProcessesWithError:err];
                if (!processes) return nil;
                pid_t bestPid = 0;
                for (NSDictionary *process in processes) {
                  pid_t pid = (pid_t)[process[@"pid"] intValue];
                  if (pid <= bestPid) continue;
                  NSString *processBundle = process[@"bundle_id"];
                  if (![processBundle isKindOfClass:[NSString class]]) continue;
                  if (![processBundle isEqualToString:targetBundle]) continue;
                  bestPid = pid;
                }
                if (bestPid <= 0) {
                  if (err) {
                    *err = VMToolError(VMToolRegistryErrorHandlerFailed,
                                       [NSString stringWithFormat:@"no running process found for bundleID '%@'", targetBundle]);
                  }
                  return nil;
                }
                NSDictionary *attached = [[VMCoreAdapter shared] attachProcessWithPID:bestPid error:err];
                if (!attached) return nil;
                [_toolsLock lock];
                _lastTargetBundleID = [targetBundle copy];
                [_toolsLock unlock];
                NSMutableDictionary *out = [attached mutableCopy];
                out[@"bundle_id"] = targetBundle;
                return [out copy];
              }];
}

#pragma mark - 工具注册（Pro 44 壳：内存读取与搜索）

- (void)vm_registerProSearchTools {
  VMToolGuard readHexGuard = [^BOOL(NSDictionary *args, NSError **err) {
    uint64_t address = 0;
    if (VMParseAddressValue(args[@"address"], &address)) return YES;
    NSString *moduleName = VMTrimmedString(args[@"moduleName"]);
    uint64_t offset = 0;
    if (moduleName.length > 0 && VMParseHexOffsetValue(args[@"offsetHex"], &offset)) return YES;
    if (err) {
      *err = VMToolError(VMToolRegistryErrorGuardRejected,
                         @"either 'address' or 'moduleName'+'offsetHex' is required");
    }
    return NO;
  } copy];
  [self vm_addProTool:@"read_memory_hex"
                 desc:@"Read raw hex bytes and ASCII at a 64-bit address or module+offset (max 4096 bytes)."
               schema:VMObjectSchema(@{
                        @"address" : @{@"type" : @"string",
                                       @"description" : @"Hex address (e.g. 0x104000000)"},
                        @"length" : @{@"type" : @"integer",
                                      @"minimum" : @1,
                                      @"maximum" : @4096,
                                      @"default" : @64,
                                      @"description" : @"Byte count to read (default 64)"},
                        @"moduleName" : @{@"type" : @"string",
                                          @"description" : @"Optional module name when using offsetHex"},
                        @"offsetHex" : @{@"type" : @"string",
                                         @"description" : @"Optional hex offset relative to moduleName"},
                      },
                      @[])
          annotations:VMAnnotations(YES, NO, YES, NO)
                guard:readHexGuard
              handler:^id(NSDictionary *args, NSError **err) {
                NSString *moduleName = VMTrimmedString(args[@"moduleName"]);
                id offsetRaw = args[@"offsetHex"];
                BOOL useModule = moduleName.length > 0 && offsetRaw != nil;
                NSInteger length = VMExplicitInteger(args, @"length", 64);
                if (length < 1 || length > 4096) {
                  if (err) {
                    *err = VMToolError(VMToolRegistryErrorHandlerFailed,
                                       @"length must be within 1..4096");
                  }
                  return nil;
                }
                // 旧别名 read_mem / vm_memory_read 兼容：带 type 且不带 length/module 时走标量读取。
                NSString *legacyType = VMTrimmedString(args[@"type"]);
                if (!useModule && args[@"length"] == nil && legacyType.length > 0) {
                  uint64_t address = 0;
                  VMParseAddressValue(args[@"address"], &address);
                  return [[VMCoreAdapter shared] readMemWithAddress:address type:legacyType error:err];
                }
                uint64_t address = 0;
                if (useModule) {
                  NSNumber *base = [[VMCoreAdapter shared] moduleBaseAddressForModule:moduleName error:err];
                  if (!base) return nil;
                  uint64_t offset = 0;
                  if (!VMParseHexOffsetValue(offsetRaw, &offset)) {
                    if (err) {
                      *err = VMToolError(VMToolRegistryErrorHandlerFailed, @"offsetHex is invalid");
                    }
                    return nil;
                  }
                  address = base.unsignedLongLongValue + offset;
                } else {
                  VMParseAddressValue(args[@"address"], &address);
                }
                NSData *data = [[VMCoreAdapter shared] readRawMemoryAt:address
                                                                length:(NSUInteger)length
                                                                 error:err];
                if (!data) return nil;
                NSMutableDictionary *out = [@{
                  @"address" : [NSString stringWithFormat:@"0x%llx", (unsigned long long)address],
                  @"length" : @(data.length),
                  @"hex" : VMHexFromBytes(data) ?: @"",
                  @"ascii" : VMASCIIFromBytes(data) ?: @"",
                } mutableCopy];
                if (useModule) {
                  out[@"module"] = moduleName;
                  out[@"offsetHex"] = args[@"offsetHex"];
                }
                return [out copy];
              }];

  [self vm_addProTool:@"search_memory_exact"
                 desc:@"Search or refine exact values in attached process memory (I8/I16/I32/I64/F32/F64/String)."
               schema:VMObjectSchema(@{
                        @"dataType" : VMDataTypeProperty(@"I32", @"I8|I16|I32|I64|U8|U16|U32|U64|F32|F64|String (default I32)"),
                        @"refine" : @{@"type" : @"boolean",
                                      @"description" : @"Refine existing search results (default false)",
                                      @"default" : @NO},
                        @"value" : @{@"type" : @"string",
                                     @"description" : @"Target value expression"},
                      },
                      @[ @"value" ])
          annotations:VMAnnotations(NO, NO, NO, NO)
                guard:VMRequiredValueGuard(@"value")
              handler:^id(NSDictionary *args, NSError **err) {
                // 旧别名 search / vm_memory_scan 兼容：带 condition/type 时走旧搜索语义。
                if (args[@"condition"] != nil || (args[@"type"] != nil && args[@"dataType"] == nil)) {
                  return [[VMCoreAdapter shared] searchWithValue:args[@"value"]
                                                            type:VMTrimmedString(args[@"type"]) ?: @"u32"
                                                       condition:VMTrimmedString(args[@"condition"]) ?: @"eq"
                                                           error:err];
                }
                NSString *dataType = VMTrimmedString(args[@"dataType"]) ?: @"I32";
                BOOL refine = VMExplicitBool(args, @"refine", NO);
                NSString *value = VMStringFromArgument(args[@"value"]) ?: @"";
                return [[VMCoreAdapter shared] searchExactWithValue:value
                                                               type:dataType
                                                             refine:refine
                                                              error:err];
              }];

  [self vm_addProTool:@"get_search_results"
                 desc:@"Fetch current memory search hits with live values (max 50 per page)."
               schema:VMObjectSchema(@{
                        @"dataType" : @{@"type" : @"string",
                                        @"description" : @"Optional display data type"},
                        @"limit" : @{@"type" : @"integer",
                                     @"minimum" : @1,
                                     @"maximum" : @50,
                                     @"default" : @50,
                                     @"description" : @"Max results to return"},
                        @"offset" : @{@"type" : @"integer",
                                      @"minimum" : @0,
                                      @"default" : @0,
                                      @"description" : @"Pagination offset"},
                      },
                      @[])
          annotations:VMAnnotations(YES, NO, YES, NO)
                guard:nil
              handler:^id(NSDictionary *args, NSError **err) {
                NSInteger offset = VMExplicitInteger(args, @"offset", 0);
                if (offset < 0) offset = 0;
                NSInteger limit = VMExplicitInteger(args, @"limit", 50);
                if (limit <= 0) limit = 50;
                if (limit > 50) limit = 50;
                NSString *dataType = VMTrimmedString(args[@"dataType"]);
                return [[VMCoreAdapter shared] getSearchResultsWithOffset:(NSUInteger)offset
                                                                     limit:(NSUInteger)limit
                                                                  dataType:dataType.length > 0 ? dataType : nil
                                                                     error:err];
              }];

  [self vm_addProTool:@"clear_search"
                 desc:@"Clear current memory search results session."
               schema:VMObjectSchema(@{}, @[])
          annotations:VMAnnotations(NO, NO, YES, NO)
                guard:nil
              handler:^id(NSDictionary *args, NSError **err) {
                return [[VMCoreAdapter shared] clearSearchWithError:err];
              }];

  [self vm_addProTool:@"search_nearby"
                 desc:@"Search for a secondary value within +/- range bytes of existing search hits."
               schema:VMObjectSchema(@{
                        @"dataType" : VMDataTypeProperty(@"I32", @"Data type (default I32)"),
                        @"range" : @{@"type" : @"string",
                                     @"default" : @"0x200",
                                     @"description" : @"Hex or decimal byte range (default 0x200)"},
                        @"value" : @{@"type" : @"string",
                                     @"description" : @"Nearby value to match"},
                      },
                      @[ @"value" ])
          annotations:VMAnnotations(NO, NO, NO, NO)
                guard:VMRequiredValueGuard(@"value")
              handler:^id(NSDictionary *args, NSError **err) {
                uint64_t range = 0x200;
                id rawRange = args[@"range"];
                if (rawRange != nil) {
                  if (!VMParseU64Value(rawRange, &range) || range == 0) {
                    if (err) {
                      *err = VMToolError(VMToolRegistryErrorHandlerFailed,
                                         @"range must be a positive hex/decimal number");
                    }
                    return nil;
                  }
                }
                NSString *dataType = VMTrimmedString(args[@"dataType"]) ?: @"I32";
                NSString *value = VMStringFromArgument(args[@"value"]) ?: @"";
                return [[VMCoreAdapter shared] searchNearbyWithValue:value
                                                                 type:dataType
                                                                range:range
                                                                error:err];
              }];

  [self vm_addProTool:@"fuzzy_search_memory"
                 desc:@"Initialize or refine a fuzzy unknown-value memory scan (init/changed/unchanged/increased/decreased)."
               schema:VMObjectSchema(@{
                        @"action" : @{@"type" : @"string",
                                      @"enum" : @[ @"init", @"changed", @"unchanged", @"increased", @"decreased" ],
                                      @"description" : @"init|changed|unchanged|increased|decreased"},
                        @"dataType" : VMDataTypeProperty(@"I32", @"Data type (default I32)"),
                      },
                      @[ @"action" ])
          annotations:VMAnnotations(NO, NO, NO, NO)
                guard:VMRequiredStringGuard(@"action")
              handler:^id(NSDictionary *args, NSError **err) {
                NSString *action = [VMTrimmedString(args[@"action"]) lowercaseString];
                NSSet<NSString *> *allowed = [NSSet setWithArray:@[ @"init", @"changed", @"unchanged",
                                                                    @"increased", @"decreased" ]];
                if (![allowed containsObject:action]) {
                  if (err) {
                    *err = VMToolError(VMToolRegistryErrorGuardRejected,
                                       @"action must be init|changed|unchanged|increased|decreased");
                  }
                  return nil;
                }
                NSString *dataType = VMTrimmedString(args[@"dataType"]) ?: @"I32";
                return [[VMCoreAdapter shared] fuzzySearchWithAction:action type:dataType error:err];
              }];

  [self vm_addProTool:@"search_signature"
                 desc:@"Scan attached process memory or a specific Mach-O module for a 64-bit AOB hex signature with ?? wildcards."
               schema:VMObjectSchema(@{
                        @"dataType" : @{@"type" : @"string",
                                        @"description" : @"Optional value type at match+offset"},
                        @"moduleName" : @{@"type" : @"string",
                                          @"description" : @"Optional Mach-O module filter"},
                        @"offset" : @{@"type" : @"integer",
                                      @"description" : @"Optional relative offset from match"},
                        @"pattern" : @{@"type" : @"string",
                                       @"description" : @"Hex pattern with wildcards, e.g. FD 7B BF A9 ?? ?? ?? ??"},
                      },
                      @[ @"pattern" ])
          annotations:VMAnnotations(NO, NO, NO, NO)
                guard:VMRequiredStringGuard(@"pattern")
              handler:^id(NSDictionary *args, NSError **err) {
                uint64_t offset = 0;
                if (args[@"offset"] != nil && !VMParseU64Value(args[@"offset"], &offset)) {
                  if (err) {
                    *err = VMToolError(VMToolRegistryErrorHandlerFailed, @"offset is invalid");
                  }
                  return nil;
                }
                NSString *moduleName = VMTrimmedString(args[@"moduleName"]);
                NSString *dataType = VMTrimmedString(args[@"dataType"]);
                return [[VMCoreAdapter shared] searchSignatureWithPattern:args[@"pattern"]
                                                                    module:moduleName.length > 0 ? moduleName : nil
                                                                    offset:(NSUInteger)offset
                                                                  dataType:dataType.length > 0 ? dataType : nil
                                                                     error:err];
              }];

  VMToolGuard dissectGuard = [^BOOL(NSDictionary *args, NSError **err) {
    uint64_t address = 0;
    if (VMParseAddressValue(args[@"address"], &address)) return YES;
    if (err) *err = VMToolError(VMToolRegistryErrorGuardRejected, @"argument 'address' is missing or invalid");
    return NO;
  } copy];
  [self vm_addProTool:@"dissect_struct"
                 desc:@"Dissect a memory struct at address as I32/F32/I64/Pointer/UTF-8 slots."
               schema:VMObjectSchema(@{
                        @"address" : @{@"type" : @"string",
                                       @"description" : @"Base hex address"},
                        @"length" : @{@"type" : @"integer",
                                      @"minimum" : @1,
                                      @"maximum" : @256,
                                      @"default" : @96,
                                      @"description" : @"Byte window (default 96, max 256)"},
                      },
                      @[ @"address" ])
          annotations:VMAnnotations(YES, NO, YES, NO)
                guard:dissectGuard
              handler:^id(NSDictionary *args, NSError **err) {
                uint64_t address = 0;
                VMParseAddressValue(args[@"address"], &address);
                NSInteger length = VMExplicitInteger(args, @"length", 96);
                if (length < 1 || length > 256) {
                  if (err) {
                    *err = VMToolError(VMToolRegistryErrorHandlerFailed, @"length must be within 1..256");
                  }
                  return nil;
                }
                NSData *data = [[VMCoreAdapter shared] readRawMemoryAt:address
                                                                length:(NSUInteger)length
                                                                 error:err];
                if (!data) return nil;
                const uint8_t *bytes = (const uint8_t *)data.bytes;
                NSMutableArray<NSDictionary *> *slots = [NSMutableArray array];
                for (NSUInteger offset = 0; offset + 4 <= data.length; offset += 4) {
                  uint32_t u32 = 0;
                  float f32 = 0;
                  memcpy(&u32, bytes + offset, sizeof(u32));
                  memcpy(&f32, bytes + offset, sizeof(f32));
                  NSNumber *floatValue = isfinite(f32) ? @(f32) : nil;
                  [slots addObject:@{
                    @"offset" : @(offset),
                    @"offset_hex" : [NSString stringWithFormat:@"0x%lx", (unsigned long)offset],
                    @"i32" : @((int32_t)u32),
                    @"u32" : @(u32),
                    @"f32" : floatValue ?: @"nan",
                    @"hex" : [NSString stringWithFormat:@"%08X", u32],
                  }];
                }
                NSMutableArray<NSDictionary *> *pointers = [NSMutableArray array];
                for (NSUInteger offset = 0; offset + 8 <= data.length; offset += 8) {
                  uint64_t pointer = 0;
                  memcpy(&pointer, bytes + offset, sizeof(pointer));
                  [pointers addObject:@{
                    @"offset" : @(offset),
                    @"offset_hex" : [NSString stringWithFormat:@"0x%lx", (unsigned long)offset],
                    @"pointer" : [NSString stringWithFormat:@"0x%llx", (unsigned long long)pointer],
                    @"i64" : @((int64_t)pointer),
                    @"u64" : @(pointer),
                  }];
                }
                NSString *ascii = VMASCIIFromBytes(data) ?: @"";
                return @{@"address" : [NSString stringWithFormat:@"0x%llx", (unsigned long long)address],
                         @"length" : @(data.length),
                         @"hex" : VMHexFromBytes(data) ?: @"",
                         @"ascii" : ascii,
                         @"utf8" : ascii,
                         @"slots" : slots,
                         @"pointers" : pointers};
              }];
}

#pragma mark - 工具注册（Pro 44 壳：指针链）

- (void)vm_registerProPointerTools {
  VMToolGuard chainGuard = [^BOOL(NSDictionary *args, NSError **err) {
    uint64_t target = 0;
    if (VMParseAddressValue(args[@"targetAddress"], &target) ||
        VMParseAddressValue(args[@"address"], &target)) {
      return YES;
    }
    if (err) {
      *err = VMToolError(VMToolRegistryErrorGuardRejected,
                         @"argument 'targetAddress' is required and must be a valid address");
    }
    return NO;
  } copy];
  [self vm_addProTool:@"search_pointer_chains"
                 desc:@"Run 64-bit multi-level static pointer chain scan toward targetAddress."
               schema:VMObjectSchema(@{
                        @"maxDepth" : @{@"type" : @"integer",
                                        @"minimum" : @1,
                                        @"maximum" : @5,
                                        @"default" : @3,
                                        @"description" : @"Max chain levels (1-5, default 3)"},
                        @"maxOffset" : @{@"type" : @"string",
                                         @"default" : @"0x1000",
                                         @"description" : @"Max offset hex/dec (default 0x1000)"},
                        @"maxResults" : @{@"type" : @"integer",
                                          @"minimum" : @1,
                                          @"description" : @"Max chains returned"},
                        @"moduleName" : @{@"type" : @"string",
                                          @"description" : @"Optional anchor module name"},
                        @"targetAddress" : @{@"type" : @"string",
                                             @"description" : @"Target hex address"},
                      },
                      @[ @"targetAddress" ])
          annotations:VMAnnotations(YES, NO, YES, NO)
                guard:chainGuard
              handler:^id(NSDictionary *args, NSError **err) {
                uint64_t target = 0;
                id targetRaw = args[@"targetAddress"] ?: args[@"address"];
                VMParseAddressValue(targetRaw, &target);
                NSInteger maxDepth = VMExplicitInteger(args, @"maxDepth", 0);
                if (args[@"maxDepth"] == nil && args[@"depth"] != nil) {
                  maxDepth = VMExplicitInteger(args, @"depth", 3);
                }
                if (maxDepth <= 0) maxDepth = 3;
                if (maxDepth < 1) maxDepth = 1;
                if (maxDepth > 5) maxDepth = 5;
                uint32_t maxOffset = 0x1000;
                if (args[@"maxOffset"] != nil) {
                  uint64_t parsed = 0;
                  if (!VMParseU64Value(args[@"maxOffset"], &parsed) || parsed > 0xFFFFFFFFULL) {
                    if (err) {
                      *err = VMToolError(VMToolRegistryErrorHandlerFailed,
                                         @"maxOffset must be a valid 32-bit hex/decimal number");
                    }
                    return nil;
                  }
                  maxOffset = (uint32_t)parsed;
                }
                NSInteger maxResults = VMExplicitInteger(args, @"maxResults", 0);
                if (maxResults < 0) maxResults = 0;
                NSString *moduleName = VMTrimmedString(args[@"moduleName"]);
                return [[VMCoreAdapter shared] searchPointerChainsWithTargetAddress:target
                                                                           maxDepth:(int)maxDepth
                                                                          maxOffset:maxOffset
                                                                         maxResults:(NSUInteger)maxResults
                                                                         moduleName:moduleName.length > 0 ? moduleName : nil
                                                                              error:err];
              }];

  [self vm_addProTool:@"read_pointer_chain"
                 desc:@"Dereference a module+offset pointer chain and read the live final value."
               schema:VMObjectSchema(@{
                        @"baseAddress" : @{@"type" : @"string",
                                           @"description" : @"Optional raw hex base address"},
                        @"dataType" : VMDataTypeProperty(@"I32", @"Final value data type (default I32)"),
                        @"moduleName" : @{@"type" : @"string",
                                          @"description" : @"Anchor module name"},
                        @"offsets" : @{@"type" : @"array",
                                       @"items" : @{@"type" : @[ @"string", @"integer" ]},
                                       @"description" : @"Array of hex/decimal offsets"},
                      },
                      @[ @"offsets" ])
          annotations:VMAnnotations(YES, NO, YES, NO)
                guard:VMRequiredArrayGuard(@"offsets")
              handler:^id(NSDictionary *args, NSError **err) {
                NSString *moduleName = VMTrimmedString(args[@"moduleName"]);
                NSString *baseAddress = VMTrimmedString(args[@"baseAddress"]);
                if (moduleName.length == 0 && baseAddress.length == 0) {
                  if (err) {
                    *err = VMToolError(VMToolRegistryErrorHandlerFailed,
                                       @"moduleName or baseAddress is required");
                  }
                  return nil;
                }
                NSString *dataType = VMTrimmedString(args[@"dataType"]) ?: @"I32";
                return [[VMCoreAdapter shared] resolvePointerChainWithModule:moduleName.length > 0 ? moduleName : nil
                                                                   baseAddress:baseAddress.length > 0 ? baseAddress : nil
                                                                       offsets:args[@"offsets"]
                                                                      dataType:dataType
                                                                         error:err];
              }];
}

#pragma mark - 工具注册（Pro 44 壳：反汇编与代码分析）

- (void)vm_registerProDisasmTools {
  VMToolGuard disasmGuard = [^BOOL(NSDictionary *args, NSError **err) {
    uint64_t address = 0;
    if (VMParseAddressValue(args[@"address"], &address)) return YES;
    NSString *moduleName = VMTrimmedString(args[@"moduleName"]) ?: VMTrimmedString(args[@"module"]);
    id offsetRaw = args[@"offsetHex"] ?: args[@"offset"];
    uint64_t offset = 0;
    if (moduleName.length > 0 && offsetRaw && VMParseHexOffsetValue(offsetRaw, &offset)) return YES;
    if (err) {
      *err = VMToolError(VMToolRegistryErrorGuardRejected,
                         @"either 'address' or 'moduleName'+'offsetHex' is required");
    }
    return NO;
  } copy];
  [self vm_addProTool:@"disassemble_address"
                 desc:@"Disassemble ARM64/ARM64e instructions at an address or module+offset."
               schema:VMObjectSchema(@{
                        @"address" : @{@"type" : @"string",
                                       @"description" : @"Hex address"},
                        @"count" : @{@"type" : @"integer",
                                     @"minimum" : @1,
                                     @"maximum" : @48,
                                     @"default" : @12,
                                     @"description" : @"Instruction count (default 12, max 48)"},
                        @"moduleName" : @{@"type" : @"string",
                                          @"description" : @"Optional module name"},
                        @"offsetHex" : @{@"type" : @"string",
                                         @"description" : @"Optional RVA hex offset"},
                      },
                      @[])
          annotations:VMAnnotations(YES, NO, YES, NO)
                guard:disasmGuard
              handler:^id(NSDictionary *args, NSError **err) {
                NSInteger count = VMExplicitInteger(args, @"count", 12);
                if (count <= 0) count = 12;
                if (count > 48) count = 48;
                NSString *moduleName = VMTrimmedString(args[@"moduleName"]) ?: VMTrimmedString(args[@"module"]);
                id offsetRaw = args[@"offsetHex"] ?: args[@"offset"];
                if (moduleName.length > 0 && offsetRaw != nil) {
                  uint64_t offset = 0;
                  if (!VMParseHexOffsetValue(offsetRaw, &offset)) {
                    if (err) {
                      *err = VMToolError(VMToolRegistryErrorHandlerFailed, @"offsetHex is invalid");
                    }
                    return nil;
                  }
                  return [[VMCoreAdapter shared] disasmRVAWithModule:moduleName
                                                               offset:offset
                                                                count:(int)count
                                                                error:err];
                }
                uint64_t address = 0;
                if (!VMParseAddressValue(args[@"address"], &address)) {
                  if (err) {
                    *err = VMToolError(VMToolRegistryErrorHandlerFailed, @"address is invalid");
                  }
                  return nil;
                }
                return [[VMCoreAdapter shared] disasmAt:address count:(int)count error:err];
              }];

  [self vm_addProTool:@"assemble_arm64"
                 desc:@"Assemble ARM64/ARM64e assembly mnemonics into little-endian machine code hex."
               schema:VMObjectSchema(@{
                        @"asm" : @{@"type" : @"string",
                                   @"description" : @"ARM64 instructions separated by ; or newline"},
                      },
                      @[ @"asm" ])
          annotations:VMAnnotations(YES, NO, YES, NO)
                guard:VMRequiredStringGuard(@"asm")
              handler:^id(NSDictionary *args, NSError **err) {
                return [[VMCoreAdapter shared] assembleARM64:args[@"asm"] error:err];
              }];

  [self vm_addProTool:@"analyze_arm64_function"
                 desc:@"Analyze ARM64 function prologue, calls, branches, and string xrefs around address."
               schema:VMObjectSchema(@{
                        @"address" : @{@"type" : @"string",
                                       @"description" : @"Hex address inside target function"},
                        @"maxInstructions" : @{@"type" : @"integer",
                                               @"minimum" : @1,
                                               @"maximum" : @180,
                                               @"default" : @96,
                                               @"description" : @"Max instructions (default 96, max 180)"},
                        @"moduleName" : @{@"type" : @"string",
                                          @"description" : @"Optional module name"},
                        @"offsetHex" : @{@"type" : @"string",
                                         @"description" : @"Optional RVA hex offset"},
                      },
                      @[])
          annotations:VMAnnotations(YES, NO, YES, NO)
                guard:^BOOL(NSDictionary *args, NSError **err) {
                  uint64_t address = 0;
                  if (VMParseAddressValue(args[@"address"], &address)) return YES;
                  NSString *moduleName = VMTrimmedString(args[@"moduleName"]);
                  uint64_t offset = 0;
                  if (moduleName.length > 0 && args[@"offsetHex"] != nil &&
                      VMParseHexOffsetValue(args[@"offsetHex"], &offset)) {
                    return YES;
                  }
                  if (err) {
                    *err = VMToolError(VMToolRegistryErrorGuardRejected,
                                       @"either 'address' or 'moduleName'+'offsetHex' is required");
                  }
                  return NO;
                }
              handler:^id(NSDictionary *args, NSError **err) {
                uint64_t address = 0;
                NSString *moduleName = VMTrimmedString(args[@"moduleName"]);
                id offsetRaw = args[@"offsetHex"];
                if (moduleName.length > 0 && offsetRaw != nil) {
                  uint64_t offset = 0;
                  if (!VMParseHexOffsetValue(offsetRaw, &offset)) {
                    if (err) *err = VMToolError(VMToolRegistryErrorHandlerFailed, @"offsetHex is invalid");
                    return nil;
                  }
                  NSNumber *base = [[VMCoreAdapter shared] moduleBaseAddressForModule:moduleName error:err];
                  if (!base) return nil;
                  address = base.unsignedLongLongValue + offset;
                } else if (!VMParseAddressValue(args[@"address"], &address)) {
                  if (err) *err = VMToolError(VMToolRegistryErrorHandlerFailed, @"address is invalid");
                  return nil;
                }
                NSInteger maxInstructions = VMExplicitInteger(args, @"maxInstructions", 96);
                if (maxInstructions <= 0) maxInstructions = 96;
                if (maxInstructions > 180) maxInstructions = 180;
                return [[VMCoreAdapter shared] analyzeARM64FunctionAtAddress:address
                                                             maxInstructions:(NSUInteger)maxInstructions
                                                                       error:err];
              }];

  [self vm_addProTool:@"scan_functions"
                 desc:@"Scan Mach-O __TEXT function starts / prologue table in a module."
               schema:VMObjectSchema(@{
                        @"maxCount" : @{@"type" : @"integer",
                                        @"minimum" : @1,
                                        @"default" : @80,
                                        @"description" : @"Max entries (default 80)"},
                        @"moduleName" : @{@"type" : @"string",
                                          @"description" : @"Target module name"},
                      },
                      @[])
          annotations:VMAnnotations(YES, NO, YES, NO)
                guard:nil
              handler:^id(NSDictionary *args, NSError **err) {
                NSString *moduleName = VMTrimmedString(args[@"moduleName"]);
                NSInteger maxCount = VMExplicitInteger(args, @"maxCount", 80);
                if (maxCount <= 0) maxCount = 80;
                return [[VMCoreAdapter shared] scanFunctionsInModule:moduleName.length > 0 ? moduleName : nil
                                                             maxCount:(NSUInteger)maxCount
                                                                error:err];
              }];

  [self vm_addProTool:@"find_string_xrefs"
                 desc:@"Find C-string / selector matches and ARM64 ADRP+ADD/LDR code cross-references in a module."
               schema:VMObjectSchema(@{
                        @"moduleName" : @{@"type" : @"string",
                                          @"description" : @"Target module name"},
                        @"needle" : @{@"type" : @"string",
                                      @"description" : @"Substring to search in __cstring / __objc_methname"},
                      },
                      @[ @"needle" ])
          annotations:VMAnnotations(YES, NO, YES, NO)
                guard:VMRequiredStringGuard(@"needle")
              handler:^id(NSDictionary *args, NSError **err) {
                NSString *moduleName = VMTrimmedString(args[@"moduleName"]);
                return [[VMCoreAdapter shared] findStringXrefs:args[@"needle"]
                                                    moduleName:moduleName.length > 0 ? moduleName : nil
                                                         error:err];
              }];

  [self vm_addProTool:@"read_registers"
                 desc:@"Snapshot ARM64 GPRs (X0-X28, FP, LR, SP, PC) of target process threads."
               schema:VMObjectSchema(@{
                        @"threadIndex" : @{@"type" : @"integer",
                                           @"minimum" : @0,
                                           @"default" : @0,
                                           @"description" : @"Optional thread index (default 0)"},
                      },
                      @[])
          annotations:VMAnnotations(YES, NO, YES, NO)
                guard:nil
              handler:^id(NSDictionary *args, NSError **err) {
                if (![self vm_isJailbroken]) {
                  if (err) *err = VMUnsupportedError(@"read_registers requires jailbreak in current environment");
                  return nil;
                }
                NSInteger threadIndex = VMExplicitInteger(args, @"threadIndex", 0);
                if (threadIndex < 0) {
                  if (err) *err = VMToolError(VMToolRegistryErrorHandlerFailed, @"threadIndex must be >= 0");
                  return nil;
                }
                return [[VMCoreAdapter shared] readRegisterSnapshotForThread:threadIndex error:err];
              }];
}

#pragma mark - 工具注册（Pro 44 壳：调试与完整性）

- (void)vm_registerProDebugTools {
  [self vm_addProTool:@"get_watchpoint_hits"
                 desc:@"Fetch captured ARM64 hardware watchpoint / execution breakpoint hits with registers and module+RVA."
               schema:VMObjectSchema(@{}, @[])
          annotations:VMAnnotations(YES, NO, YES, NO)
                guard:nil
              handler:^id(NSDictionary *args, NSError **err) {
                if (![self vm_isJailbroken]) {
                  if (err) *err = VMUnsupportedError(@"get_watchpoint_hits requires jailbreak (hardware watchpoints unavailable)");
                  return nil;
                }
                int cursor = (int)VMExplicitInteger(args, @"cursor", 0);
                return [[VMCoreAdapter shared] getWatchpointHitsWithCursor:cursor error:err];
              }];

  VMToolGuard watchpointGuard = [^BOOL(NSDictionary *args, NSError **err) {
    NSString *action = [VMTrimmedString(args[@"action"]) lowercaseString];
    NSSet<NSString *> *allowed = [NSSet setWithArray:@[ @"add", @"remove", @"clear", @"ignore_pc" ]];
    if ([allowed containsObject:action]) return YES;
    if (err) {
      *err = VMToolError(VMToolRegistryErrorGuardRejected,
                         @"argument 'action' is required and must be add|remove|clear|ignore_pc");
    }
    return NO;
  } copy];
  [self vm_addProTool:@"set_hardware_watchpoint"
                 desc:@"Manage ARM64 hardware watchpoints & execution breakpoints (add/remove/clear/ignore_pc)."
               schema:VMObjectSchema(@{
                        @"action" : @{@"type" : @"string",
                                      @"enum" : @[ @"add", @"remove", @"clear", @"ignore_pc" ],
                                      @"description" : @"add|remove|clear|ignore_pc"},
                        @"address" : @{@"type" : @"string",
                                       @"description" : @"Hex address (for add)"},
                        @"moduleName" : @{@"type" : @"string",
                                          @"description" : @"Optional module name for RVA"},
                        @"offsetHex" : @{@"type" : @"string",
                                         @"description" : @"Optional hex RVA offset"},
                        @"pc" : @{@"type" : @"string",
                                  @"description" : @"Hex PC address for ignore_pc"},
                        @"size" : @{@"type" : @"integer",
                                    @"enum" : @[ @1, @2, @4, @8 ],
                                    @"default" : @4,
                                    @"description" : @"Watch byte width: 1, 2, 4, or 8 (default 4)"},
                        @"slotIndex" : @{@"type" : @"integer",
                                         @"minimum" : @0,
                                         @"maximum" : @3,
                                         @"description" : @"Hardware slot index (0-3, for remove)"},
                        @"type" : @{@"type" : @"string",
                                    @"enum" : @[ @"write", @"read", @"readwrite", @"exec" ],
                                    @"default" : @"write",
                                    @"description" : @"write|read|readwrite|exec (default write)"},
                      },
                      @[ @"action" ])
          annotations:VMAnnotations(NO, YES, NO, NO)
                guard:watchpointGuard
              handler:^id(NSDictionary *args, NSError **err) {
                if (![self vm_isJailbroken]) {
                  if (err) {
                    *err = VMUnsupportedError(@"set_hardware_watchpoint requires jailbreak (hardware watchpoints unavailable)");
                  }
                  return nil;
                }
                NSString *action = [VMTrimmedString(args[@"action"]) lowercaseString];
                VMCoreAdapter *adapter = [VMCoreAdapter shared];

                if ([action isEqualToString:@"clear"]) {
                  return [adapter clearAllWatchpointsWithError:err];
                }
                if ([action isEqualToString:@"ignore_pc"]) {
                  if (err) *err = VMUnsupportedError(@"ignore_pc is not supported by current engine");
                  return nil;
                }
                if ([action isEqualToString:@"remove"]) {
                  if (args[@"slotIndex"] != nil) {
                    NSInteger slot = VMExplicitInteger(args, @"slotIndex", -1);
                    if (slot < 0 || slot > 3) {
                      if (err) {
                        *err = VMToolError(VMToolRegistryErrorHandlerFailed,
                                           @"slotIndex must be within 0..3");
                      }
                      return nil;
                    }
                    return [adapter clearWatchpointAtSlot:slot error:err];
                  }
                  uint64_t address = 0;
                  BOOL hasAddress = VMParseAddressValue(args[@"address"], &address);
                  NSString *moduleName = VMTrimmedString(args[@"moduleName"]);
                  if (!hasAddress && moduleName.length > 0 && args[@"offsetHex"] != nil) {
                    NSNumber *base = [adapter moduleBaseAddressForModule:moduleName error:err];
                    if (!base) return nil;
                    uint64_t offset = 0;
                    if (!VMParseHexOffsetValue(args[@"offsetHex"], &offset)) {
                      if (err) {
                        *err = VMToolError(VMToolRegistryErrorHandlerFailed, @"offsetHex is invalid");
                      }
                      return nil;
                    }
                    address = base.unsignedLongLongValue + offset;
                    hasAddress = YES;
                  }
                  if (!hasAddress) {
                    if (err) {
                      *err = VMToolError(VMToolRegistryErrorHandlerFailed,
                                         @"remove requires 'slotIndex' or 'address'/'moduleName'+'offsetHex'");
                    }
                    return nil;
                  }
                  return [adapter clearWatchpointAt:address error:err];
                }

                // action == add
                uint64_t address = 0;
                BOOL hasAddress = VMParseAddressValue(args[@"address"], &address);
                NSString *moduleName = VMTrimmedString(args[@"moduleName"]);
                if (!hasAddress && moduleName.length > 0 && args[@"offsetHex"] != nil) {
                  NSNumber *base = [adapter moduleBaseAddressForModule:moduleName error:err];
                  if (!base) return nil;
                  uint64_t offset = 0;
                  if (!VMParseHexOffsetValue(args[@"offsetHex"], &offset)) {
                    if (err) {
                      *err = VMToolError(VMToolRegistryErrorHandlerFailed, @"offsetHex is invalid");
                    }
                    return nil;
                  }
                  address = base.unsignedLongLongValue + offset;
                  hasAddress = YES;
                }
                if (!hasAddress) {
                  if (err) {
                    *err = VMToolError(VMToolRegistryErrorHandlerFailed,
                                       @"add requires 'address' or 'moduleName'+'offsetHex'");
                  }
                  return nil;
                }
                NSString *mode = VMTrimmedString(args[@"mode"]);
                if (mode.length == 0) {
                  NSString *type = [VMTrimmedString(args[@"type"]) lowercaseString];
                  if (type.length == 0) type = @"write";
                  if ([type isEqualToString:@"exec"]) {
                    if (err) *err = VMUnsupportedError(@"exec breakpoints are not supported by current engine");
                    return nil;
                  }
                  NSString *shortType = nil;
                  if ([type isEqualToString:@"write"] || [type isEqualToString:@"w"]) {
                    shortType = @"w";
                  } else if ([type isEqualToString:@"read"] || [type isEqualToString:@"r"]) {
                    shortType = @"r";
                  } else if ([type isEqualToString:@"readwrite"] || [type isEqualToString:@"rw"] ||
                             [type isEqualToString:@"wr"]) {
                    shortType = @"rw";
                  } else {
                    if (err) {
                      *err = VMToolError(VMToolRegistryErrorHandlerFailed,
                                         @"type must be write|read|readwrite|exec");
                    }
                    return nil;
                  }
                  NSInteger size = VMExplicitInteger(args, @"size", 4);
                  if (size != 1 && size != 2 && size != 4 && size != 8) {
                    if (err) {
                      *err = VMToolError(VMToolRegistryErrorHandlerFailed,
                                         @"size must be one of 1, 2, 4, 8");
                    }
                    return nil;
                  }
                  mode = [NSString stringWithFormat:@"%@:%ld", shortType, (long)size];
                }
                return [adapter setWatchpointAt:address mode:mode error:err];
              }];

  [self vm_addProTool:@"audit_process_integrity"
                 desc:@"Audit loaded modules, injected dylibs, and __TEXT patch diffs in the target process."
               schema:VMObjectSchema(@{
                        @"checkTextDiff" : @{@"type" : @"boolean",
                                             @"description" : @"Compare runtime __TEXT vs disk image"},
                        @"moduleName" : @{@"type" : @"string",
                                          @"description" : @"Optional module to diff __TEXT"},
                      },
                      @[])
          annotations:VMAnnotations(YES, NO, YES, NO)
                guard:nil
              handler:^id(NSDictionary *args, NSError **err) {
                BOOL checkTextDiff = VMExplicitBool(args, @"checkTextDiff", NO);
                NSString *moduleName = VMTrimmedString(args[@"moduleName"]);
                return [[VMCoreAdapter shared] auditProcessIntegrityWithTextDiff:checkTextDiff
                                                                      moduleName:moduleName.length > 0 ? moduleName : nil
                                                                           error:err];
              }];

  [self vm_addProTool:@"detect_frameworks"
                 desc:@"Fingerprint target app runtime frameworks (Unity IL2CPP, Unreal Engine, Swift, ObjC, Flutter, Cocos, Lua/JS)."
               schema:VMObjectSchema(@{}, @[])
          annotations:VMAnnotations(YES, NO, YES, NO)
                guard:nil
              handler:^id(NSDictionary *args, NSError **err) {
                return [[VMCoreAdapter shared] detectFrameworksWithError:err];
              }];
}

#pragma mark - 工具注册（Pro 44 壳：运行时反射）

- (void)vm_registerProReflectionTools {
  [self vm_addProTool:@"il2cpp_search_symbols"
                 desc:@"Search Unity IL2CPP runtime metadata classes/methods/fields by keyword."
               schema:VMObjectSchema(@{
                        @"keyword" : @{@"type" : @"string"},
                        @"kind" : @{@"type" : @"string",
                                    @"enum" : @[ @"class", @"method", @"field", @"all" ]},
                        @"limit" : @{@"type" : @"integer", @"minimum" : @1},
                      },
                      @[ @"keyword" ])
          annotations:VMAnnotations(YES, NO, YES, NO)
                guard:VMRequiredStringGuard(@"keyword")
              handler:^id(NSDictionary *args, NSError **err) {
                NSString *keyword = VMTrimmedString(args[@"keyword"]) ?: @"";
                NSString *kind = VMTrimmedString(args[@"kind"]).lowercaseString;
                NSInteger limit = VMExplicitInteger(args, @"limit", 50);
                if (limit < 1) limit = 50;
                return [[VMCoreAdapter shared] il2cppSearchSymbolsWithKeyword:keyword
                                                                         kind:kind.length > 0 ? kind : nil
                                                                        limit:(NSUInteger)limit
                                                                        error:err];
              }];

  [self vm_addProTool:@"il2cpp_inspect_class"
                 desc:@"Inspect fields, offsets, methods, and live instances of a Unity IL2CPP class."
               schema:VMObjectSchema(@{
                        @"className" : @{@"type" : @"string"},
                        @"findInstances" : @{@"type" : @"boolean"},
                        @"maxInstances" : @{@"type" : @"integer", @"minimum" : @1},
                      },
                      @[ @"className" ])
          annotations:VMAnnotations(YES, NO, YES, NO)
                guard:VMRequiredStringGuard(@"className")
              handler:^id(NSDictionary *args, NSError **err) {
                NSString *className = VMTrimmedString(args[@"className"]) ?: @"";
                BOOL findInstances = VMExplicitBool(args, @"findInstances", NO);
                NSInteger maxInstances = VMExplicitInteger(args, @"maxInstances", 20);
                if (maxInstances < 1) maxInstances = 20;
                return [[VMCoreAdapter shared] il2cppInspectClassNamed:className
                                                         findInstances:findInstances
                                                         maxInstances:(NSUInteger)maxInstances
                                                                error:err];
              }];

  [self vm_addProTool:@"objc_search_classes"
                 desc:@"Search Objective-C runtime classes by keyword."
               schema:VMObjectSchema(@{
                        @"keyword" : @{@"type" : @"string"},
                        @"limit" : @{@"type" : @"integer", @"minimum" : @1},
                        @"moduleName" : @{@"type" : @"string"},
                      },
                      @[ @"keyword" ])
          annotations:VMAnnotations(YES, NO, YES, NO)
                guard:VMRequiredStringGuard(@"keyword")
              handler:^id(NSDictionary *args, NSError **err) {
                NSString *keyword = VMTrimmedString(args[@"keyword"]) ?: @"";
                NSString *moduleName = VMTrimmedString(args[@"moduleName"]);
                NSInteger limit = VMExplicitInteger(args, @"limit", 50);
                if (limit < 1) limit = 50;
                return [[VMCoreAdapter shared] objcSearchClassesWithKeyword:keyword
                                                                 moduleName:moduleName.length > 0 ? moduleName : nil
                                                                      limit:(NSUInteger)limit
                                                                      error:err];
              }];

  [self vm_addProTool:@"objc_inspect_class"
                 desc:@"Inspect ivars, methods, and live instances of an Objective-C class."
               schema:VMObjectSchema(@{
                        @"className" : @{@"type" : @"string"},
                        @"findInstances" : @{@"type" : @"boolean"},
                        @"maxInstances" : @{@"type" : @"integer", @"minimum" : @1},
                        @"moduleName" : @{@"type" : @"string"},
                      },
                      @[ @"className" ])
          annotations:VMAnnotations(YES, NO, YES, NO)
                guard:VMRequiredStringGuard(@"className")
              handler:^id(NSDictionary *args, NSError **err) {
                NSString *className = VMTrimmedString(args[@"className"]) ?: @"";
                NSString *moduleName = VMTrimmedString(args[@"moduleName"]);
                BOOL findInstances = VMExplicitBool(args, @"findInstances", NO);
                NSInteger maxInstances = VMExplicitInteger(args, @"maxInstances", 20);
                if (maxInstances < 1) maxInstances = 20;
                return [[VMCoreAdapter shared] objcInspectClassNamed:className
                                                          moduleName:moduleName.length > 0 ? moduleName : nil
                                                       findInstances:findInstances
                                                       maxInstances:(NSUInteger)maxInstances
                                                               error:err];
              }];

  [self vm_addProTool:@"swift_search_types"
                 desc:@"Search Swift nominal types in Mach-O reflection metadata."
               schema:VMObjectSchema(@{
                        @"keyword" : @{@"type" : @"string"},
                        @"limit" : @{@"type" : @"integer", @"minimum" : @1},
                        @"moduleName" : @{@"type" : @"string"},
                      },
                      @[ @"keyword" ])
          annotations:VMAnnotations(YES, NO, YES, NO)
                guard:VMRequiredStringGuard(@"keyword")
              handler:^id(NSDictionary *args, NSError **err) {
                NSString *keyword = VMTrimmedString(args[@"keyword"]) ?: @"";
                NSString *moduleName = VMTrimmedString(args[@"moduleName"]);
                NSInteger limit = VMExplicitInteger(args, @"limit", 50);
                if (limit < 1) limit = 50;
                return [[VMCoreAdapter shared] swiftSearchTypesWithKeyword:keyword
                                                                moduleName:moduleName.length > 0 ? moduleName : nil
                                                                     limit:(NSUInteger)limit
                                                                     error:err];
              }];

  [self vm_addProTool:@"swift_inspect_type"
                 desc:@"Inspect stored fields and methods of a Swift type."
               schema:VMObjectSchema(@{
                        @"moduleName" : @{@"type" : @"string"},
                        @"typeName" : @{@"type" : @"string"},
                      },
                      @[ @"typeName" ])
          annotations:VMAnnotations(YES, NO, YES, NO)
                guard:VMRequiredStringGuard(@"typeName")
              handler:^id(NSDictionary *args, NSError **err) {
                NSString *typeName = VMTrimmedString(args[@"typeName"]) ?: @"";
                NSString *moduleName = VMTrimmedString(args[@"moduleName"]);
                return [[VMCoreAdapter shared] swiftInspectTypeNamed:typeName
                                                         moduleName:moduleName.length > 0 ? moduleName : nil
                                                              error:err];
              }];

  [self vm_addProTool:@"ue_search_objects"
                 desc:@"Search Unreal Engine 4/5 GObjects reflection table."
               schema:VMObjectSchema(@{
                        @"classFilter" : @{@"type" : @"string"},
                        @"keyword" : @{@"type" : @"string"},
                        @"limit" : @{@"type" : @"integer", @"minimum" : @1},
                      },
                      @[ @"keyword" ])
          annotations:VMAnnotations(YES, NO, YES, NO)
                guard:VMRequiredStringGuard(@"keyword")
              handler:^id(NSDictionary *args, NSError **err) {
                NSString *keyword = VMTrimmedString(args[@"keyword"]) ?: @"";
                NSString *classFilter = VMTrimmedString(args[@"classFilter"]);
                NSInteger limit = VMExplicitInteger(args, @"limit", 50);
                if (limit < 1) limit = 50;
                return [[VMCoreAdapter shared] ueSearchObjectsWithKeyword:keyword
                                                              classFilter:classFilter.length > 0 ? classFilter : nil
                                                                    limit:(NSUInteger)limit
                                                                    error:err];
              }];

  [self vm_addProTool:@"ue_inspect_class"
                 desc:@"Inspect Unreal Engine UClass properties, UFunctions, and live instances."
               schema:VMObjectSchema(@{
                        @"className" : @{@"type" : @"string"},
                        @"findInstances" : @{@"type" : @"boolean"},
                        @"maxInstances" : @{@"type" : @"integer", @"minimum" : @1},
                      },
                      @[ @"className" ])
          annotations:VMAnnotations(YES, NO, YES, NO)
                guard:VMRequiredStringGuard(@"className")
              handler:^id(NSDictionary *args, NSError **err) {
                NSString *className = VMTrimmedString(args[@"className"]) ?: @"";
                BOOL findInstances = VMExplicitBool(args, @"findInstances", NO);
                NSInteger maxInstances = VMExplicitInteger(args, @"maxInstances", 20);
                if (maxInstances < 1) maxInstances = 20;
                return [[VMCoreAdapter shared] ueInspectClassNamed:className
                                                     findInstances:findInstances
                                                     maxInstances:(NSUInteger)maxInstances
                                                            error:err];
              }];

  [self vm_addProTool:@"search_bundle_scripts"
                 desc:@"Search embedded Lua/JS/JSON/plist scripts inside the target app bundle."
               schema:VMObjectSchema(@{
                        @"extension" : @{@"type" : @"string"},
                        @"keyword" : @{@"type" : @"string"},
                        @"limit" : @{@"type" : @"integer", @"minimum" : @1},
                      },
                      @[ @"keyword" ])
          annotations:VMAnnotations(YES, NO, YES, NO)
                guard:VMRequiredStringGuard(@"keyword")
              handler:^id(NSDictionary *args, NSError **err) {
                NSString *keyword = VMTrimmedString(args[@"keyword"]) ?: @"";
                NSString *extension = VMTrimmedString(args[@"extension"]);
                NSInteger limit = VMExplicitInteger(args, @"limit", 50);
                if (limit < 1) limit = 50;
                return [[VMCoreAdapter shared] searchBundleScriptsWithKeyword:keyword
                                                                    extension:extension.length > 0 ? extension : nil
                                                                        limit:(NSUInteger)limit
                                                                        error:err];
              }];
}

#pragma mark - 工具注册（Pro 44 壳：写入与执行）

- (void)vm_registerProWriteTools {
  VMToolGuard writeGuard = [^BOOL(NSDictionary *args, NSError **err) {
    uint64_t address = 0;
    if (!VMParseAddressValue(args[@"address"], &address)) {
      if (err) *err = VMToolError(VMToolRegistryErrorGuardRejected, @"argument 'address' is missing or invalid");
      return NO;
    }
    id value = args[@"value"];
    if (![value isKindOfClass:[NSString class]] && ![value isKindOfClass:[NSNumber class]]) {
      if (err) *err = VMToolError(VMToolRegistryErrorGuardRejected, @"argument 'value' is required");
      return NO;
    }
    return YES;
  } copy];
  [self vm_addProTool:@"write_memory_value"
                 desc:@"Write a typed value to a target process memory address (undoable)."
               schema:VMObjectSchema(@{
                        @"address" : @{@"type" : @"string",
                                       @"description" : @"Hex address"},
                        @"dataType" : VMDataTypeProperty(@"I32", @"I8|I16|I32|I64|U8|U16|U32|U64|F32|F64|String (default I32)"),
                        @"reason" : @{@"type" : @"string",
                                      @"description" : @"Short audit note"},
                        @"value" : @{@"type" : @"string",
                                     @"description" : @"New value to write"},
                      },
                      @[ @"address", @"value" ])
          annotations:VMAnnotations(NO, YES, NO, NO)
                guard:writeGuard
              handler:^id(NSDictionary *args, NSError **err) {
                uint64_t address = 0;
                VMParseAddressValue(args[@"address"], &address);
                NSString *dataType = VMTrimmedString(args[@"dataType"]) ?: VMTrimmedString(args[@"type"]) ?: @"I32";
                NSDictionary *written = [[VMCoreAdapter shared] writeMemWithAddress:address
                                                                               type:dataType
                                                                              value:args[@"value"]
                                                                              error:err];
                if (!written) return nil;
                NSString *reason = VMTrimmedString(args[@"reason"]);
                if (reason.length == 0) return written;
                NSMutableDictionary *out = [written mutableCopy];
                out[@"reason"] = reason;
                return [out copy];
              }];

  VMToolGuard lockGuard = [^BOOL(NSDictionary *args, NSError **err) {
    uint64_t address = 0;
    if (!VMParseAddressValue(args[@"address"], &address)) {
      if (err) *err = VMToolError(VMToolRegistryErrorGuardRejected, @"argument 'address' is missing or invalid");
      return NO;
    }
    id value = args[@"value"];
    if (![value isKindOfClass:[NSString class]] && ![value isKindOfClass:[NSNumber class]]) {
      if (err) *err = VMToolError(VMToolRegistryErrorGuardRejected, @"argument 'value' is required");
      return NO;
    }
    return YES;
  } copy];
  [self vm_addProTool:@"lock_memory_value"
                 desc:@"Lock a target memory address to a constant value in the lock engine."
               schema:VMObjectSchema(@{
                        @"address" : @{@"type" : @"string",
                                       @"description" : @"Hex address"},
                        @"dataType" : VMDataTypeProperty(@"I32", @"Data type (default I32)"),
                        @"note" : @{@"type" : @"string",
                                    @"description" : @"Optional display label"},
                        @"value" : @{@"type" : @"string",
                                     @"description" : @"Locked value"},
                      },
                      @[ @"address", @"value" ])
          annotations:VMAnnotations(NO, YES, NO, NO)
                guard:lockGuard
              handler:^id(NSDictionary *args, NSError **err) {
                uint64_t address = 0;
                VMParseAddressValue(args[@"address"], &address);
                NSString *dataType = VMTrimmedString(args[@"dataType"]) ?: @"I32";
                NSString *value = VMStringFromArgument(args[@"value"]) ?: @"";
                NSString *note = VMTrimmedString(args[@"note"]) ?: @"";
                return [[VMCoreAdapter shared] lockMemoryValueAt:address
                                                            value:value
                                                             type:dataType
                                                             note:note
                                                            error:err];
              }];

  [self vm_addProTool:@"run_script"
                 desc:@"Execute a VansonMod JavaScript (.vmsc) automation script against the attached process."
               schema:VMObjectSchema(@{
                        @"code" : @{@"type" : @"string",
                                    @"description" : @"JavaScript source code"},
                        @"match_note" : @{@"type" : @"string",
                                          @"description" : @"Optional saved script name to run"},
                        @"reason" : @{@"type" : @"string",
                                      @"description" : @"Optional audit note"},
                      },
                      @[])
          annotations:VMAnnotations(NO, YES, NO, YES)
                guard:nil
              handler:^id(NSDictionary *args, NSError **err) {
                if (![self vm_isJailbroken]) {
                  if (err) *err = VMUnsupportedError(@"run_script is unavailable in current environment (requires jailbreak)");
                  return nil;
                }
                id rawCode = args[@"code"];
                NSString *code = [rawCode isKindOfClass:[NSString class]] ? (NSString *)rawCode : nil;
                NSString *matchNote = VMTrimmedString(args[@"match_note"]);
                NSDictionary *result = [[VMCoreAdapter shared] runScriptWithCode:code
                                                                       matchNote:matchNote.length > 0 ? matchNote : nil
                                                                           error:err];
                if (!result) return nil;
                NSString *reason = VMTrimmedString(args[@"reason"]);
                if (reason.length == 0) return result;
                NSMutableDictionary *out = [result mutableCopy];
                out[@"reason"] = reason;
                return [out copy];
              }];

  [self vm_addProTool:@"stop_running_script"
                 desc:@"Immediately stop any currently running VansonMod JS automation script."
               schema:VMObjectSchema(@{}, @[])
          annotations:VMAnnotations(NO, NO, YES, NO)
                guard:nil
              handler:^id(NSDictionary *args, NSError **err) {
                if (![self vm_isJailbroken]) {
                  if (err) *err = VMUnsupportedError(@"stop_running_script is unavailable in current environment (requires jailbreak)");
                  return nil;
                }
                return [[VMCoreAdapter shared] stopRunningScriptWithError:err];
              }];
}

#pragma mark - 工具注册（Pro 44 壳：Toolbox / 补丁保存）

- (void)vm_registerProToolboxTools {
  [self vm_addProTool:@"list_toolbox_items"
                 desc:@"List saved locks, RVA patches, pointer chains, AOB signatures, and scripts in Toolbox."
               schema:VMObjectSchema(@{
                        @"category" : @{@"type" : @"string",
                                        @"enum" : @[ @"all", @"lock", @"rva", @"pointer", @"signature", @"script", @"dylib" ],
                                        @"description" : @"Optional: all|lock|rva|pointer|signature|script|dylib"},
                        @"query" : @{@"type" : @"string"},
                      },
                      @[])
          annotations:VMAnnotations(YES, NO, YES, NO)
                guard:nil
              handler:^id(NSDictionary *args, NSError **err) {
                NSString *category = VMTrimmedString(args[@"category"]) ?: @"all";
                if (category.length == 0) category = @"all";
                NSString *query = VMTrimmedString(args[@"query"]);
                return [[VMCoreAdapter shared] listToolboxItemsWithCategory:category
                                                                      query:query.length > 0 ? query : nil
                                                                      error:err];
              }];

  VMToolGuard saveRVAGuard = [^BOOL(NSDictionary *args, NSError **err) {
    NSString *moduleName = VMTrimmedString(args[@"moduleName"]) ?: VMTrimmedString(args[@"module"]);
    if (moduleName.length == 0) {
      if (err) *err = VMToolError(VMToolRegistryErrorGuardRejected, @"argument 'moduleName' is required");
      return NO;
    }
    id offsetRaw = args[@"offsetHex"] ?: args[@"offset"];
    uint64_t offset = 0;
    if (offsetRaw == nil || !VMParseHexOffsetValue(offsetRaw, &offset)) {
      if (err) *err = VMToolError(VMToolRegistryErrorGuardRejected, @"argument 'offsetHex' is missing or invalid");
      return NO;
    }
    NSString *patchHex = VMTrimmedString(args[@"patchHex"]);
    if (patchHex.length == 0) {
      if (err) *err = VMToolError(VMToolRegistryErrorGuardRejected, @"argument 'patchHex' is required");
      return NO;
    }
    BOOL legacyShape = (args[@"module"] != nil || args[@"offset"] != nil);
    if (!legacyShape && VMTrimmedString(args[@"note"]).length == 0) {
      if (err) *err = VMToolError(VMToolRegistryErrorGuardRejected, @"argument 'note' is required");
      return NO;
    }
    return YES;
  } copy];
  [self vm_addProTool:@"save_rva_patch"
                 desc:@"Save an ARM64 module+RVA patch into VansonMod Pro Toolbox (and optionally apply immediately)."
               schema:VMObjectSchema(@{
                        @"applyNow" : @{@"type" : @"boolean",
                                        @"default" : @NO,
                                        @"description" : @"Apply immediately in memory (default false)"},
                        @"moduleName" : @{@"type" : @"string",
                                          @"description" : @"Target Mach-O module (e.g. UnityFramework)"},
                        @"note" : @{@"type" : @"string",
                                    @"description" : @"Human-readable patch title"},
                        @"offsetHex" : @{@"type" : @"string",
                                         @"description" : @"Hex RVA offset (e.g. 0x17A1860)"},
                        @"originalHex" : @{@"type" : @"string",
                                           @"description" : @"Optional original ARM64 hex bytes"},
                        @"patchHex" : @{@"type" : @"string",
                                        @"description" : @"Replacement ARM64 hex bytes"},
                      },
                      @[ @"moduleName", @"note", @"offsetHex", @"patchHex" ])
          annotations:VMAnnotations(NO, YES, NO, NO)
                guard:saveRVAGuard
              handler:^id(NSDictionary *args, NSError **err) {
                NSString *moduleName = VMTrimmedString(args[@"moduleName"]) ?: VMTrimmedString(args[@"module"]);
                uint64_t offset = 0;
                id offsetRaw = args[@"offsetHex"] ?: args[@"offset"];
                VMParseHexOffsetValue(offsetRaw, &offset);
                NSString *patchHex = VMTrimmedString(args[@"patchHex"]) ?: @"";
                NSString *originalHex = VMTrimmedString(args[@"originalHex"]) ?: @"";
                NSString *note = VMTrimmedString(args[@"note"]) ?: @"MCP RVA patch";
                BOOL applyNow = VMExplicitBool(args, @"applyNow", NO);
                return [[VMCoreAdapter shared] saveRVAPatchWithModule:moduleName
                                                               offset:offset
                                                             patchHex:patchHex
                                                          originalHex:originalHex
                                                                 note:note
                                                             applyNow:applyNow
                                                                error:err];
              }];

  VMToolGuard savePointerGuard = VMCombineGuards(@[
    VMRequiredStringGuard(@"moduleName"),
    VMRequiredStringGuard(@"baseOffset"),
    VMRequiredStringGuard(@"note"),
    VMRequiredArrayGuard(@"offsets"),
    [^BOOL(NSDictionary *args, NSError **err) {
      uint64_t baseOffset = 0;
      if (VMParseHexOffsetValue(args[@"baseOffset"], &baseOffset)) return YES;
      if (err) {
        *err = VMToolError(VMToolRegistryErrorGuardRejected,
                           @"argument 'baseOffset' must be a valid hex offset");
      }
      return NO;
    } copy]
  ]);
  [self vm_addProTool:@"save_pointer_chain"
                 desc:@"Save a verified static 64-bit pointer chain into VansonMod Pro Toolbox."
               schema:VMObjectSchema(@{
                        @"baseOffset" : @{@"type" : @"string",
                                          @"description" : @"Hex static base offset inside module"},
                        @"dataType" : VMDataTypeProperty(@"I32", @"I8|I16|I32|I64|F32|F64 (default I32)"),
                        @"lockValue" : @{@"type" : @"string",
                                         @"description" : @"Optional lock value"},
                        @"moduleName" : @{@"type" : @"string",
                                          @"description" : @"Anchor module name"},
                        @"note" : @{@"type" : @"string",
                                    @"description" : @"Pointer display title"},
                        @"offsets" : @{@"type" : @"array",
                                       @"items" : @{@"type" : @[ @"string", @"integer" ]},
                                       @"description" : @"Array of hex/decimal offsets"},
                      },
                      @[ @"baseOffset", @"moduleName", @"note", @"offsets" ])
          annotations:VMAnnotations(NO, NO, NO, NO)
                guard:savePointerGuard
              handler:^id(NSDictionary *args, NSError **err) {
                NSString *moduleName = VMTrimmedString(args[@"moduleName"]);
                NSString *baseOffset = VMTrimmedString(args[@"baseOffset"]);
                NSArray *offsets = [args[@"offsets"] isKindOfClass:[NSArray class]] ? args[@"offsets"] : @[];
                NSString *dataType = VMTrimmedString(args[@"dataType"]);
                NSString *note = VMTrimmedString(args[@"note"]);
                NSString *lockValue = VMTrimmedString(args[@"lockValue"]);
                return [[VMCoreAdapter shared] savePointerChainWithModule:moduleName
                                                            baseOffsetHex:baseOffset
                                                                 offsets:offsets
                                                                dataType:dataType
                                                                    note:note
                                                               lockValue:lockValue.length > 0 ? lockValue : nil
                                                                   error:err];
              }];

  VMToolGuard saveSignatureGuard = VMCombineGuards(@[
    VMRequiredStringGuard(@"note"),
    VMRequiredStringGuard(@"signature")
  ]);
  [self vm_addProTool:@"save_signature_patch"
                 desc:@"Save a 64-bit AOB hex signature entry into VansonMod Pro Toolbox."
               schema:VMObjectSchema(@{
                        @"dataType" : VMDataTypeProperty(@"I32", @"Data type (default I32)"),
                        @"moduleName" : @{@"type" : @"string",
                                          @"description" : @"Optional Mach-O module filter"},
                        @"note" : @{@"type" : @"string",
                                    @"description" : @"Signature display title"},
                        @"offset" : @{@"type" : @"integer",
                                      @"description" : @"Relative byte offset from signature match"},
                        @"signature" : @{@"type" : @"string",
                                         @"description" : @"AOB hex pattern with ?? wildcards"},
                      },
                      @[ @"note", @"signature" ])
          annotations:VMAnnotations(NO, NO, NO, NO)
                guard:saveSignatureGuard
              handler:^id(NSDictionary *args, NSError **err) {
                NSString *signature = VMTrimmedString(args[@"signature"]);
                NSString *note = VMTrimmedString(args[@"note"]);
                NSString *moduleName = VMTrimmedString(args[@"moduleName"]);
                NSInteger offset = VMExplicitInteger(args, @"offset", 0);
                NSString *dataType = VMTrimmedString(args[@"dataType"]);
                return [[VMCoreAdapter shared] saveSignaturePatchWithSignature:signature
                                                                          note:note
                                                                    moduleName:moduleName.length > 0 ? moduleName : nil
                                                                        offset:offset
                                                                      dataType:dataType
                                                                         error:err];
              }];

  VMToolGuard saveScriptGuard = VMCombineGuards(@[
    VMRequiredStringGuard(@"code"),
    VMRequiredStringGuard(@"note")
  ]);
  [self vm_addProTool:@"save_script"
                 desc:@"Save a VansonMod JavaScript (.vmsc) script into Toolbox."
               schema:VMObjectSchema(@{
                        @"code" : @{@"type" : @"string",
                                    @"description" : @"JavaScript source code"},
                        @"note" : @{@"type" : @"string",
                                    @"description" : @"Script display title"},
                      },
                      @[ @"code", @"note" ])
          annotations:VMAnnotations(NO, NO, NO, NO)
                guard:saveScriptGuard
              handler:^id(NSDictionary *args, NSError **err) {
                NSString *note = VMTrimmedString(args[@"note"]) ?: @"";
                return [[VMCoreAdapter shared] saveScriptWithCode:args[@"code"] note:note error:err];
              }];

  VMToolGuard manageGuard = [^BOOL(NSDictionary *args, NSError **err) {
    NSString *action = [VMTrimmedString(args[@"action"]) lowercaseString];
    NSSet<NSString *> *actions = [NSSet setWithArray:@[ @"delete", @"update", @"toggle", @"apply", @"restore" ]];
    if (![actions containsObject:action]) {
      if (err) {
        *err = VMToolError(VMToolRegistryErrorGuardRejected,
                           @"argument 'action' is required and must be delete|update|toggle|apply|restore");
      }
      return NO;
    }
    NSString *category = [VMTrimmedString(args[@"category"]) lowercaseString];
    NSSet<NSString *> *categories = [NSSet setWithArray:@[ @"lock", @"rva", @"pointer", @"signature", @"script", @"dylib" ]];
    if (![categories containsObject:category]) {
      if (err) {
        *err = VMToolError(VMToolRegistryErrorGuardRejected,
                           @"argument 'category' is required and must be lock|rva|pointer|signature|script|dylib");
      }
      return NO;
    }
    return YES;
  } copy];
  [self vm_addProTool:@"manage_toolbox_item"
                 desc:@"Update, apply/restore, or delete an existing Toolbox item (lock, rva, pointer, signature, script, dylib)."
               schema:VMObjectSchema(@{
                        @"action" : @{@"type" : @"string",
                                      @"enum" : @[ @"delete", @"update", @"toggle", @"apply", @"restore" ],
                                      @"description" : @"delete|update|toggle|apply|restore"},
                        @"category" : @{@"type" : @"string",
                                        @"enum" : @[ @"lock", @"rva", @"pointer", @"signature", @"script", @"dylib" ],
                                        @"description" : @"lock|rva|pointer|signature|script|dylib"},
                        @"enabled" : @{@"type" : @"boolean",
                                       @"description" : @"Optional enabled flag when action=toggle"},
                        @"match_note" : @{@"type" : @"string",
                                          @"description" : @"Item title/note or pluginID substring"},
                        @"new_note" : @{@"type" : @"string",
                                        @"description" : @"Optional new note when action=update"},
                        @"value" : @{@"type" : @"string",
                                     @"description" : @"Optional new value/hex/code when action=update"},
                      },
                      @[ @"action", @"category" ])
          annotations:VMAnnotations(NO, YES, NO, NO)
                guard:manageGuard
              handler:^id(NSDictionary *args, NSError **err) {
                NSString *action = VMTrimmedString(args[@"action"]);
                NSString *category = VMTrimmedString(args[@"category"]);
                NSString *matchNote = VMTrimmedString(args[@"match_note"]);
                NSString *newNote = nil;
                if (args[@"new_note"] != nil && args[@"new_note"] != [NSNull null]) {
                  newNote = VMTrimmedString(args[@"new_note"]) ?: @"";
                }
                NSString *value = nil;
                if (args[@"value"] != nil && args[@"value"] != [NSNull null]) {
                  value = VMStringFromArgument(args[@"value"]);
                }
                NSNumber *enabled = nil;
                if (args[@"enabled"] != nil && args[@"enabled"] != [NSNull null]) {
                  enabled = @([args[@"enabled"] boolValue]);
                }
                return [[VMCoreAdapter shared] manageToolboxItemWithAction:action
                                                                   category:category
                                                                  matchNote:matchNote.length > 0 ? matchNote : nil
                                                                    newNote:newNote
                                                                      value:value
                                                                    enabled:enabled
                                                                      error:err];
              }];
}

#pragma mark - 摘要化

/// 结果 JSON > 4KB 时落盘并返回摘要；get_report 自身豁免，避免句柄套娃。
/// Skill 内部调用需要原始数据（hits / modules / items），按线程上下文跳过摘要。
- (id)vm_summarizedResult:(id)result tool:(NSString *)name {
  if (!result || [name isEqualToString:@"get_report"]) return result;
  // Pro 原始字节/结构视图直接返回完整内容，避免外部 MCP 客户端拿到无法取回的 report handle。
  if ([name isEqualToString:@"read_memory_hex"] || [name isEqualToString:@"dissect_struct"]) return result;
  if ([name isEqualToString:@"list_toolbox_items"]) return result;
  if ([name isEqualToString:@"objc_search_classes"] || [name isEqualToString:@"objc_inspect_class"] ||
      [name isEqualToString:@"search_bundle_scripts"] || [name isEqualToString:@"run_script"] ||
      [name isEqualToString:@"swift_search_types"] || [name isEqualToString:@"swift_inspect_type"] ||
      [name isEqualToString:@"il2cpp_search_symbols"] || [name isEqualToString:@"il2cpp_inspect_class"] ||
      [name isEqualToString:@"ue_search_objects"] || [name isEqualToString:@"ue_inspect_class"]) {
    return result;
  }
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
