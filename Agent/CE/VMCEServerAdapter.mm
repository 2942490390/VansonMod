#import "VMCEServerAdapter.h"

#import "VMCESHandleTable.h"
#import "../VMCoreAdapter.h"
#import "../VMDesktopLog.h"
#import "../../include/VMMemoryEngine.h"

#include <mach/mach.h>
#include <mach/mach_vm.h>
#include <mach/vm_region.h>
#include <stdlib.h>

extern "C" {
kern_return_t mach_vm_region_recurse(vm_map_t target_task,
                                     mach_vm_address_t *address,
                                     mach_vm_size_t *size,
                                     uint32_t *nesting_depth,
                                     vm_region_recurse_info_t info,
                                     mach_msg_type_number_t *infoCnt);
kern_return_t mach_vm_protect(vm_map_t target_task,
                              mach_vm_address_t address,
                              mach_vm_size_t size,
                              boolean_t set_maximum,
                              vm_prot_t new_protection);
}

static const NSUInteger kVMCERegionCap = 65536;

static NSString *const VMCESAdapterErrorDomain = @"com.vanson.mod.agent.ce.adapter";

static NSError *VMCESAdapterError(NSInteger code, NSString *message) {
  return [NSError errorWithDomain:VMCESAdapterErrorDomain
                             code:code
                         userInfo:@{NSLocalizedDescriptionKey : message ?: @"CE adapter error"}];
}

static uint32_t VMCERegionProtectionFromVM(vm_prot_t protection) {
  BOOL read = (protection & VM_PROT_READ) != 0;
  BOOL write = (protection & VM_PROT_WRITE) != 0;
  BOOL execute = (protection & VM_PROT_EXECUTE) != 0;
  if (!read) return CES_PAGE_NOACCESS;
  if (execute) return write ? CES_PAGE_EXECUTE_READWRITE : CES_PAGE_EXECUTE_READ;
  return write ? CES_PAGE_READWRITE : CES_PAGE_READONLY;
}

static vm_prot_t VMCEDefaultVMProtection(uint32_t windowsProtection) {
  switch (windowsProtection) {
    case CES_PAGE_NOACCESS: return VM_PROT_NONE;
    case CES_PAGE_READONLY: return VM_PROT_READ;
    case CES_PAGE_READWRITE:
    case CES_PAGE_WRITECOPY: return VM_PROT_READ | VM_PROT_WRITE;
    case CES_PAGE_EXECUTE: return VM_PROT_EXECUTE;
    case CES_PAGE_EXECUTE_READ: return VM_PROT_READ | VM_PROT_EXECUTE;
    case CES_PAGE_EXECUTE_READWRITE:
      return VM_PROT_READ | VM_PROT_WRITE | VM_PROT_EXECUTE;
    default: return VM_PROT_READ;
  }
}

#pragma mark - Payloads

@implementation VMCESProcessHandle
- (instancetype)initWithPID:(int32_t)pid {
  self = [super init];
  if (self) {
    _pid = pid;
  }
  return self;
}
@end

@implementation VMCESProcessEntry
@end

@implementation VMCESProcessSnapshot {
  NSArray<VMCESProcessEntry *> *_entries;
  NSInteger _iterator;
  NSLock *_lock;
}

- (instancetype)initWithEntries:(NSArray<VMCESProcessEntry *> *)entries {
  self = [super init];
  if (self) {
    _entries = [entries copy] ?: @[];
    _iterator = 0;
    _lock = [[NSLock alloc] init];
  }
  return self;
}

- (void)resetIterator {
  [_lock lock];
  _iterator = 0;
  [_lock unlock];
}

- (nullable VMCESProcessEntry *)nextEntry {
  [_lock lock];
  VMCESProcessEntry *entry = nil;
  if (_iterator >= 0 && (NSUInteger)_iterator < _entries.count) {
    entry = _entries[(NSUInteger)_iterator];
    _iterator++;
  }
  [_lock unlock];
  return entry;
}

@end

@implementation VMCESModuleEntry
@end

@implementation VMCESModuleSnapshot {
  NSArray<VMCESModuleEntry *> *_entries;
  NSInteger _iterator;
  NSLock *_lock;
}

- (instancetype)initWithEntries:(NSArray<VMCESModuleEntry *> *)entries {
  self = [super init];
  if (self) {
    _entries = [entries copy] ?: @[];
    _iterator = 0;
    _lock = [[NSLock alloc] init];
  }
  return self;
}

- (void)resetIterator {
  [_lock lock];
  _iterator = 0;
  [_lock unlock];
}

- (nullable VMCESModuleEntry *)nextEntry {
  [_lock lock];
  VMCESModuleEntry *entry = nil;
  if (_iterator >= 0 && (NSUInteger)_iterator < _entries.count) {
    entry = _entries[(NSUInteger)_iterator];
    _iterator++;
  }
  [_lock unlock];
  return entry;
}

@end

@implementation VMCESRegionItem
@end

#pragma mark - Adapter

@interface VMCEServerAdapter ()
- (BOOL)vm_ensureAttachedToPID:(int32_t)pid;
- (VMCESProcessHandle *)vm_processHandleForReadWrite:(uint32_t)handle error:(NSError **)err;
- (NSArray<VMCESRegionItem *> *)vm_collectRegionsForTask:(mach_port_t)task limit:(NSUInteger)limit;
@end

@implementation VMCEServerAdapter {
  NSLock *_attachLock;
}

+ (instancetype)shared {
  static VMCEServerAdapter *instance;
  static dispatch_once_t onceToken;
  dispatch_once(&onceToken, ^{
    instance = [[VMCEServerAdapter alloc] init];
  });
  return instance;
}

- (instancetype)init {
  self = [super init];
  if (self) {
    _attachLock = [[NSLock alloc] init];
  }
  return self;
}

- (VMCESHandleTable *)handles {
  return [VMCESHandleTable shared];
}

- (BOOL)isJailbroken {
  return [[VMMemoryEngine shared] isDeviceJailbroken];
}

#pragma mark - Attach / handle

/// 保证共享引擎已附加到 pid；同 pid 已附加时不重复 attach（避免清空会话）。
- (BOOL)vm_ensureAttachedToPID:(int32_t)pid {
  if (pid <= 0) return NO;
  [_attachLock lock];
  VMMemoryEngine *engine = [VMMemoryEngine shared];
  if (engine.targetTask != MACH_PORT_NULL && engine.targetPid == (pid_t)pid) {
    [_attachLock unlock];
    return YES;
  }
  BOOL wasAttachedToOther = (engine.targetTask != MACH_PORT_NULL);
  pid_t previousPid = engine.targetPid;
  NSError *error = nil;
  NSDictionary *attached = [[VMCoreAdapter shared] attachProcessWithPID:(pid_t)pid error:&error];
  if (!attached) {
    [[VMDesktopLog shared] logChannel:@"CE"
                               format:@"附加失败 pid=%d (%@)",
                                      pid, error.localizedDescription ?: @"unknown error"];
    [_attachLock unlock];
    return NO;
  }
  NSString *processName = [VMMemoryEngine shared].currentProcessName ?: @"";
  if (wasAttachedToOther) {
    [[VMDesktopLog shared] logChannel:@"CE"
                               format:@"进程附加 pid=%d (%@)，原目标 pid=%d 已切换（共享引擎：会重置 MCP/CE 扫描会话）",
                                      pid, processName, (int)previousPid];
  } else {
    [[VMDesktopLog shared] logChannel:@"CE"
                               format:@"进程附加 pid=%d (%@)（共享引擎：与 MCP 共用目标进程）",
                                      pid, processName];
  }
  [_attachLock unlock];
  return YES;
}

- (uint32_t)openProcessWithPID:(int32_t)pid {
  if (pid <= 0) return 0;
  VMCESHandleTable *handles = self.handles;
  uint32_t existing = [handles findHandleWithType:vmces_htProcessHandle
                                         matching:^BOOL(id payload) {
                                           return [(VMCESProcessHandle *)payload pid] == pid;
                                         }];
  if (existing != 0) {
    [[VMDesktopLog shared] logChannel:@"CE"
                               format:@"OPENPROCESS 复用已打开句柄 pid=%d handle=%u",
                                      pid, existing];
    return existing;
  }
  if (![self vm_ensureAttachedToPID:pid]) return 0;
  VMCESProcessHandle *process = [[VMCESProcessHandle alloc] initWithPID:pid];
  uint32_t handle = [handles addHandleWithType:vmces_htProcessHandle payload:process];
  if (handle != 0) {
    [[VMDesktopLog shared] logChannel:@"CE"
                               format:@"OPENPROCESS pid=%d handle=%u", pid, handle];
  }
  return handle;
}

- (BOOL)isProcessHandle:(uint32_t)handle {
  return [self.handles typeForHandle:handle] == vmces_htProcessHandle;
}

- (int32_t)pidForProcessHandle:(uint32_t)handle {
  VMCESProcessHandle *process = [self.handles payloadForHandle:handle
                                                  expectedType:vmces_htProcessHandle];
  return process ? process.pid : 0;
}

/// 读写前按句柄 pid 校正共享引擎目标（被 MCP/其它连接切走时重新附加）。
- (nullable VMCESProcessHandle *)vm_processHandleForReadWrite:(uint32_t)handle
                                                         error:(NSError **)err {
  VMCESProcessHandle *process = [self.handles payloadForHandle:handle
                                                     expectedType:vmces_htProcessHandle];
  if (!process || process.pid <= 0) {
    if (err) *err = VMCESAdapterError(1, [NSString stringWithFormat:@"invalid process handle %u", handle]);
    return nil;
  }
  if (![self vm_ensureAttachedToPID:process.pid]) {
    if (err) *err = VMCESAdapterError(2, [NSString stringWithFormat:@"attach failed for pid %d", process.pid]);
    return nil;
  }
  return process;
}

#pragma mark - Snapshots

- (uint32_t)createProcessSnapshot {
  NSArray<NSDictionary *> *processes = [[VMCoreAdapter shared] listProcessesWithError:NULL];
  NSMutableArray<VMCESProcessEntry *> *entries = [NSMutableArray arrayWithCapacity:processes.count];
  for (NSDictionary *item in processes) {
    VMCESProcessEntry *entry = [[VMCESProcessEntry alloc] init];
    entry.pid = [item[@"pid"] intValue];
    NSString *name = item[@"name"];
    entry.name = [name isKindOfClass:[NSString class]] && name.length ? name : @"unknown";
    [entries addObject:entry];
  }
  VMCESProcessSnapshot *snapshot = [[VMCESProcessSnapshot alloc] initWithEntries:entries];
  uint32_t handle = [self.handles addHandleWithType:vmces_htTHSProcess payload:snapshot];
  [[VMDesktopLog shared] logChannel:@"CE"
                             format:@"进程枚举 count=%lu handle=%u",
                                    (unsigned long)entries.count, handle];
  return handle;
}

- (uint32_t)createThreadSnapshot {
  VMCESProcessSnapshot *snapshot = [[VMCESProcessSnapshot alloc] initWithEntries:@[]];
  uint32_t handle = [self.handles addHandleWithType:vmces_htTHSThread payload:snapshot];
  [[VMDesktopLog shared] logChannel:@"CE" format:@"线程快照为空（当前环境不支持线程枚举）"];
  return handle;
}

- (uint32_t)createModuleSnapshotForPID:(uint32_t)pid firstOnly:(BOOL)firstOnly {
  if (pid == 0) return 0;
  if (![self vm_ensureAttachedToPID:(int32_t)pid]) return 0;
  NSError *error = nil;
  NSDictionary *result = [[VMCoreAdapter shared] listModulesWithError:&error];
  if (!result) {
    [[VMDesktopLog shared] logChannel:@"CE"
                               format:@"模块枚举失败 pid=%u (%@)",
                                      pid, error.localizedDescription ?: @"unknown error"];
    return 0;
  }
  NSArray<NSDictionary *> *modules = result[@"modules"];
  NSMutableArray<VMCESModuleEntry *> *entries = [NSMutableArray arrayWithCapacity:modules.count];
  for (NSDictionary *module in modules) {
    NSString *baseText = module[@"base"];
    uint64_t base = 0;
    if ([baseText isKindOfClass:[NSString class]]) {
      base = strtoull(baseText.UTF8String, NULL, 0);
    }
    NSString *path = module[@"path"];
    NSString *name = module[@"name"];
    NSString *displayName = ([path isKindOfClass:[NSString class]] && path.length) ? path : name;
    VMCESModuleEntry *entry = [[VMCESModuleEntry alloc] init];
    entry.baseAddress = base;
    entry.moduleSize = (uint32_t)[module[@"size"] unsignedIntValue];
    entry.fileOffset = 0;
    entry.part = 0;
    entry.name = displayName.length ? displayName : @"unknown";
    [entries addObject:entry];
    if (firstOnly) break;
  }
  VMCESModuleSnapshot *snapshot = [[VMCESModuleSnapshot alloc] initWithEntries:entries];
  uint32_t handle = [self.handles addHandleWithType:vmces_htTHSModule payload:snapshot];
  [[VMDesktopLog shared] logChannel:@"CE"
                             format:@"模块枚举 pid=%u count=%lu handle=%u",
                                    pid, (unsigned long)entries.count, handle];
  return handle;
}

#pragma mark - Memory read / write

- (nullable NSData *)readMemoryForHandle:(uint32_t)handle
                                 address:(uint64_t)address
                                    size:(uint32_t)size
                                   error:(NSError **)err {
  if (size == 0) {
    if (err) *err = VMCESAdapterError(3, @"read size is zero");
    return nil;
  }
  if (size > 64u * 1024u * 1024u) {
    if (err) *err = VMCESAdapterError(4, @"read size exceeds 64MB cap");
    return nil;
  }
  VMCESProcessHandle *process = [self vm_processHandleForReadWrite:handle error:err];
  if (!process) return nil;
  return [[VMCoreAdapter shared] readRawMemoryAt:address length:size error:err];
}

- (int32_t)writeMemoryForHandle:(uint32_t)handle
                        address:(uint64_t)address
                           data:(NSData *)data
                          error:(NSError **)err {
  if (data.length == 0) {
    if (err) *err = VMCESAdapterError(3, @"write data is empty");
    return 0;
  }
  if (data.length > 16u * 1024u * 1024u) {
    if (err) *err = VMCESAdapterError(4, @"write size exceeds 16MB cap");
    return 0;
  }
  VMCESProcessHandle *process = [self vm_processHandleForReadWrite:handle error:err];
  if (!process) return 0;
  NSDictionary *result = [[VMCoreAdapter shared] writeRawMemory:data toAddress:address error:err];
  if (!result) return 0;
  int32_t written = [result[@"written"] intValue];
  return written;
}

- (BOOL)changeMemoryProtectionForHandle:(uint32_t)handle
                                address:(uint64_t)address
                                   size:(uint32_t)size
                      windowsProtection:(uint32_t)protection
                          oldProtection:(uint32_t *)oldProtection
                                  error:(NSError **)err {
  if (oldProtection) *oldProtection = 0;
  if (size == 0) {
    if (err) *err = VMCESAdapterError(3, @"protection size is zero");
    return NO;
  }
  VMCESProcessHandle *process = [self vm_processHandleForReadWrite:handle error:err];
  if (!process) return NO;
  VMCESRegionItem *before = [self queryRegionForHandle:handle address:address];
  if (oldProtection && before) *oldProtection = before.protection;

  mach_port_t task = [VMMemoryEngine shared].targetTask;
  if (task == MACH_PORT_NULL) {
    if (err) *err = VMCESAdapterError(2, @"no process attached");
    return NO;
  }
  vm_prot_t newProtection = VMCEDefaultVMProtection(protection);
  kern_return_t kr = mach_vm_protect(task, (mach_vm_address_t)address, (mach_vm_size_t)size,
                                     FALSE, newProtection);
  if (kr != KERN_SUCCESS) {
    if (err) {
      *err = VMCESAdapterError(5, [NSString stringWithFormat:@"mach_vm_protect failed (%d)", (int)kr]);
    }
    return NO;
  }
  return YES;
}

#pragma mark - Regions

- (NSArray<VMCESRegionItem *> *)vm_collectRegionsForTask:(mach_port_t)task limit:(NSUInteger)limit {
  NSMutableArray<VMCESRegionItem *> *items = [NSMutableArray array];
  if (task == MACH_PORT_NULL) return items;

  mach_vm_address_t address = 0;
  mach_vm_size_t size = 0;
  uint32_t depth = 0;
  NSUInteger guard = 0;
  const NSUInteger guardCap = limit * 4 + 4096;

  while (items.count < limit && guard < guardCap) {
    guard++;
    vm_region_submap_info_data_64_t info;
    mach_msg_type_number_t count = VM_REGION_SUBMAP_INFO_COUNT_64;
    kern_return_t kr = mach_vm_region_recurse(task, &address, &size, &depth,
                                             (vm_region_recurse_info_t)&info, &count);
    if (kr != KERN_SUCCESS) break;
    if (info.is_submap) {
      depth++;
      continue;
    }
    if (size > 0) {
      VMCESRegionItem *item = [[VMCESRegionItem alloc] init];
      item.baseAddress = (uint64_t)address;
      item.size = (uint64_t)size;
      item.protection = VMCERegionProtectionFromVM(info.protection);
      item.type = CES_MEM_PRIVATE;
      [items addObject:item];
      address += size;
    }
    if (size == 0) break;
  }
  return items;
}

- (nullable VMCESRegionItem *)queryRegionForHandle:(uint32_t)handle
                                           address:(uint64_t)address {
  VMCESProcessHandle *process = [self vm_processHandleForReadWrite:handle error:NULL];
  if (!process) return nil;
  mach_port_t task = [VMMemoryEngine shared].targetTask;
  NSArray<VMCESRegionItem *> *regions = [self vm_collectRegionsForTask:task limit:kVMCERegionCap];
  VMCESRegionItem *nextRegion = nil;
  for (VMCESRegionItem *item in regions) {
    if (address >= item.baseAddress && address < item.baseAddress + item.size) {
      return item;
    }
    if (address < item.baseAddress) {
      nextRegion = item;
      break;
    }
  }
  if (nextRegion) {
    // 位于两个映射之间的空洞：按 CEServer 惯例返回 PAGE_NOACCESS 区域。
    VMCESRegionItem *gap = [[VMCESRegionItem alloc] init];
    gap.baseAddress = address;
    gap.size = nextRegion.baseAddress > address ? nextRegion.baseAddress - address : 0;
    gap.protection = CES_PAGE_NOACCESS;
    gap.type = 0;
    return gap;
  }
  return nil;
}

- (NSArray<VMCESRegionItem *> *)regionsForHandle:(uint32_t)handle flags:(uint8_t)flags {
  VMCESProcessHandle *process = [self vm_processHandleForReadWrite:handle error:NULL];
  if (!process) return @[];
  mach_port_t task = [VMMemoryEngine shared].targetTask;
  NSArray<VMCESRegionItem *> *regions = [self vm_collectRegionsForTask:task limit:kVMCERegionCap];
  if (flags & VQE_NOSHARED) {
    NSMutableArray<VMCESRegionItem *> *filtered = [NSMutableArray arrayWithCapacity:regions.count];
    for (VMCESRegionItem *item in regions) {
      if (item.type != CES_MEM_MAPPED) [filtered addObject:item];
    }
    return filtered;
  }
  return regions;
}

- (NSString *)modulePathForAddress:(uint64_t)address {
  NSDictionary *result = [[VMCoreAdapter shared] listModulesWithError:NULL];
  NSArray<NSDictionary *> *modules = result[@"modules"];
  for (NSDictionary *module in modules) {
    NSString *baseText = module[@"base"];
    if (![baseText isKindOfClass:[NSString class]]) continue;
    uint64_t base = strtoull(baseText.UTF8String, NULL, 0);
    uint64_t size = (uint64_t)[module[@"size"] unsignedLongLongValue];
    if (address >= base && address < base + size) {
      NSString *path = module[@"path"];
      if ([path isKindOfClass:[NSString class]] && path.length) return path;
      NSString *name = module[@"name"];
      return [name isKindOfClass:[NSString class]] ? name : @"";
    }
  }
  return @"";
}

@end
