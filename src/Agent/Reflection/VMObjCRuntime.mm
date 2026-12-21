#import "VMObjCRuntime.h"

#import "../VMCoreAdapter.h"
#import "../Analysis/VMMachOImage.h"

#include <dispatch/dispatch.h>
#include <mach/mach.h>
#include <mach/vm_region.h>
#include <stdint.h>
#include <string.h>

extern "C" {
kern_return_t mach_vm_region_recurse(vm_map_t target_task,
                                     mach_vm_address_t *address,
                                     mach_vm_size_t *size,
                                     uint32_t *nesting_depth,
                                     vm_region_recurse_info_t info,
                                     mach_msg_type_number_t *infoCnt);
}

NSString *const VMObjCRuntimeErrorDomain = @"com.vanson.mod.agent.objcruntime";

static const uint64_t kVMORFastDataMask = 0x00007ffffffffff8ULL;
static const NSUInteger kVMORDefaultSearchLimit = 50;
static const NSUInteger kVMORMaxSearchLimit = 200;
static const NSUInteger kVMORMaxModules = 32;
static const NSUInteger kVMORMaxClassEntriesPerModule = 8000;
static const NSUInteger kVMORMaxTotalClasses = 16000;
static const NSUInteger kVMORClassListChunkEntries = 256;
static const NSUInteger kVMORMaxCStringLength = 256;
static const NSUInteger kVMORMaxMethodsPerClass = 250;
static const NSUInteger kVMORMaxIvarsPerClass = 250;
static const NSUInteger kVMORMaxProtocolsPerClass = 64;
static const NSUInteger kVMORMaxSuperChain = 32;
static const NSUInteger kVMORDefaultMaxInstances = 20;
static const NSUInteger kVMORMaxInstancesCap = 100;
static const NSUInteger kVMORInstanceChunkBytes = 1u * 1024u * 1024u;
static const uint64_t kVMORInstanceMaxBytes = 64ULL * 1024ULL * 1024ULL;
static const NSTimeInterval kVMORInstanceTimeLimit = 2.0;
static const NSUInteger kVMORInstanceMaxRegions = 20000;

#pragma mark - Helpers

static NSError *VMORError(VMObjCRuntimeErrorCode code, NSString *message) {
  return [NSError errorWithDomain:VMObjCRuntimeErrorDomain
                             code:code
                         userInfo:@{NSLocalizedDescriptionKey : message ?: @"objc runtime error"}];
}

static NSString *VMORTrim(id raw) {
  if (![raw isKindOfClass:[NSString class]]) return @"";
  return [(NSString *)raw stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
}

static NSString *VMORHex(uint64_t value) {
  return [NSString stringWithFormat:@"0x%llx", (unsigned long long)value];
}

static void VMORBumpStat(NSMutableDictionary *stats, NSString *key) {
  NSNumber *current = stats[key];
  stats[key] = @((current ? current.unsignedLongLongValue : 0) + 1);
}

static BOOL VMORReadU64(VMCoreAdapter *adapter, uint64_t addr, uint64_t *out) {
  NSData *data = [adapter readRawMemoryAt:addr length:8 error:NULL];
  if (!data || data.length != 8) return NO;
  uint64_t value = 0;
  memcpy(&value, data.bytes, 8);
  if (out) *out = value;
  return YES;
}

/// 只读 C 字符串（要求以 NUL 结尾、无控制字符、长度 1..255）。失败返回 nil。
static NSString *VMORReadCString(VMCoreAdapter *adapter, uint64_t addr) {
  if (addr < 0x10000ULL || addr >= 0x0000800000000000ULL) return nil;
  NSData *head = [adapter readRawMemoryAt:addr length:16 error:NULL];
  if (!head) head = [adapter readRawMemoryAt:addr length:8 error:NULL];
  if (!head || head.length == 0) return nil;
  NSMutableData *buffer = [head mutableCopy];
  BOOL sawNul = NO;
  const uint8_t *bytes = (const uint8_t *)buffer.bytes;
  for (NSUInteger i = 0; i < buffer.length; i++) {
    if (bytes[i] == 0) {
      sawNul = YES;
      break;
    }
  }
  while (!sawNul && buffer.length < kVMORMaxCStringLength) {
    NSUInteger want = MIN((NSUInteger)64, kVMORMaxCStringLength - buffer.length);
    NSData *more = [adapter readRawMemoryAt:addr + buffer.length length:want error:NULL];
    if (!more || more.length == 0) break;
    NSUInteger previousLength = buffer.length;
    [buffer appendData:more];
    bytes = (const uint8_t *)buffer.bytes;
    for (NSUInteger i = previousLength; i < buffer.length; i++) {
      if (bytes[i] == 0) {
        sawNul = YES;
        break;
      }
    }
  }
  bytes = (const uint8_t *)buffer.bytes;
  NSUInteger length = 0;
  BOOL foundNul = NO;
  while (length < buffer.length) {
    uint8_t c = bytes[length];
    if (c == 0) {
      foundNul = YES;
      break;
    }
    if (c < 0x20 || c == 0x7f) return nil;
    length++;
  }
  if (!foundNul || length == 0) return nil;
  NSString *string = [[NSString alloc] initWithBytes:bytes length:length encoding:NSUTF8StringEncoding];
  return string.length > 0 ? string : nil;
}

/// 解析远端 objc_class -> class_ro_t（兼容直接 ro 与 class_rw_t / rw_ext 包装）。
static NSDictionary *VMORParseClassInfo(VMCoreAdapter *adapter, uint64_t classAddr) {
  NSData *classData = [adapter readRawMemoryAt:classAddr length:40 error:NULL];
  if (!classData || classData.length != 40) return nil;
  const uint8_t *cb = (const uint8_t *)classData.bytes;
  uint64_t isa = 0, superclass = 0, bits = 0;
  memcpy(&isa, cb + 0, 8);
  memcpy(&superclass, cb + 8, 8);
  memcpy(&bits, cb + 32, 8);
  uint64_t dataPtr = bits & kVMORFastDataMask;
  if (dataPtr < 0x10000ULL) return nil;

  uint64_t candidates[8];
  NSUInteger candidateCount = 0;
  candidates[candidateCount++] = dataPtr;
  NSData *rwData = [adapter readRawMemoryAt:dataPtr length:32 error:NULL];
  if (rwData && rwData.length >= 32) {
    const uint8_t *rb = (const uint8_t *)rwData.bytes;
    for (NSUInteger offset = 8; offset <= 24 && candidateCount < 8; offset += 8) {
      uint64_t value = 0;
      memcpy(&value, rb + offset, 8);
      if (value == 0) continue;
      if ((value & 1ULL) != 0) {
        uint64_t ext = value & ~1ULL;
        if (ext >= 0x10000ULL) {
          uint64_t roFromExt = 0;
          if (VMORReadU64(adapter, ext, &roFromExt) && roFromExt >= 0x10000ULL) {
            uint64_t candidate = roFromExt & kVMORFastDataMask;
            if (candidate >= 0x10000ULL) candidates[candidateCount++] = candidate;
          }
        }
      } else {
        uint64_t candidate = value & kVMORFastDataMask;
        if (candidate >= 0x10000ULL) candidates[candidateCount++] = candidate;
      }
    }
  }

  for (NSUInteger index = 0; index < candidateCount; index++) {
    uint64_t roAddr = candidates[index];
    if (roAddr < 0x10000ULL) continue;
    NSData *roData = [adapter readRawMemoryAt:roAddr length:72 error:NULL];
    if (!roData || roData.length != 72) continue;
    const uint8_t *rob = (const uint8_t *)roData.bytes;
    uint32_t flags = 0, instanceStart = 0, instanceSize = 0;
    memcpy(&flags, rob + 0, 4);
    memcpy(&instanceStart, rob + 4, 4);
    memcpy(&instanceSize, rob + 8, 4);
    if (instanceSize > 0x2000000u || instanceStart > 0x100000u || instanceSize < instanceStart) continue;
    uint64_t namePtr = 0, baseMethods = 0, baseProtocols = 0, ivarsPtr = 0, baseProperties = 0;
    memcpy(&namePtr, rob + 24, 8);
    memcpy(&baseMethods, rob + 32, 8);
    memcpy(&baseProtocols, rob + 40, 8);
    memcpy(&ivarsPtr, rob + 48, 8);
    memcpy(&baseProperties, rob + 64, 8);
    NSString *name = VMORReadCString(adapter, namePtr);
    if (name.length == 0) continue;
    return @{
      @"address" : @(classAddr),
      @"isa" : @(isa),
      @"superclass" : @(superclass),
      @"ro" : @(roAddr),
      @"name" : name,
      @"flags" : @(flags),
      @"instance_start" : @(instanceStart),
      @"instance_size" : @(instanceSize),
      @"base_methods" : @(baseMethods),
      @"base_protocols" : @(baseProtocols),
      @"ivars" : @(ivarsPtr),
      @"base_properties" : @(baseProperties),
    };
  }
  return nil;
}

/// 解析 method_list_t（支持传统 24 字节 method_t 与相对偏移 12 字节相对方法列表；
/// 小方法列表/shared cache 偏移方法列表明确计入 stats 并跳过）。
static NSArray<NSDictionary *> *VMORReadMethods(VMCoreAdapter *adapter,
                                                uint64_t listAddr,
                                                NSUInteger cap,
                                                NSMutableDictionary *stats) {
  if (listAddr == 0) return @[];
  NSData *header = [adapter readRawMemoryAt:listAddr length:8 error:NULL];
  if (!header || header.length != 8) {
    VMORBumpStat(stats, @"unreadable_method_lists");
    return @[];
  }
  uint32_t raw = 0, count = 0;
  memcpy(&raw, header.bytes, 4);
  memcpy(&count, ((const uint8_t *)header.bytes) + 4, 4);
  if ((raw & 0x80000000u) != 0) {
    VMORBumpStat(stats, @"unsupported_small_method_lists");
    return @[];
  }
  BOOL relative = (raw & 0x40000000u) != 0;
  NSUInteger entsize = raw & 0x0000FFFCu;
  if (relative) {
    if (entsize < 12) entsize = 12;
  } else if (entsize < 24) {
    entsize = 24;
  }
  if (entsize > 128) {
    VMORBumpStat(stats, @"unsupported_method_entry_size");
    return @[];
  }
  NSUInteger take = MIN((NSUInteger)count, cap);
  if ((NSUInteger)count > cap) VMORBumpStat(stats, @"methods_truncated");
  NSMutableArray<NSDictionary *> *out = [NSMutableArray arrayWithCapacity:take];
  NSUInteger readLength = MIN(entsize, (NSUInteger)64);

  for (NSUInteger i = 0; i < take; i++) {
    uint64_t entryAddr = listAddr + 8 + (uint64_t)i * (uint64_t)entsize;
    NSData *entry = [adapter readRawMemoryAt:entryAddr length:readLength error:NULL];
    if (!entry || entry.length < (relative ? (NSUInteger)12 : (NSUInteger)24)) {
      VMORBumpStat(stats, @"unreadable_method_entries");
      continue;
    }
    const uint8_t *eb = (const uint8_t *)entry.bytes;
    NSString *name = nil;
    NSString *types = nil;
    uint64_t imp = 0;
    if (relative) {
      int32_t nameOff = 0, typesOff = 0, impOff = 0;
      memcpy(&nameOff, eb + 0, 4);
      memcpy(&typesOff, eb + 4, 4);
      memcpy(&impOff, eb + 8, 4);
      int64_t nameTarget = (int64_t)entryAddr + (int64_t)nameOff;
      if (nameTarget > 0) {
        name = VMORReadCString(adapter, (uint64_t)nameTarget);
        if (name.length == 0) {
          uint64_t selRef = 0;
          if (VMORReadU64(adapter, (uint64_t)nameTarget, &selRef)) {
            name = VMORReadCString(adapter, selRef);
          }
        }
      }
      if (name.length == 0) {
        VMORBumpStat(stats, @"unresolved_method_names");
        continue;
      }
      int64_t typesTarget = (int64_t)(entryAddr + 4) + (int64_t)typesOff;
      if (typesTarget > 0) types = VMORReadCString(adapter, (uint64_t)typesTarget);
      imp = (uint64_t)((int64_t)(entryAddr + 8) + (int64_t)impOff);
    } else {
      uint64_t namePtr = 0, typesPtr = 0, impPtr = 0;
      memcpy(&namePtr, eb + 0, 8);
      memcpy(&typesPtr, eb + 8, 8);
      memcpy(&impPtr, eb + 16, 8);
      name = VMORReadCString(adapter, namePtr);
      if (name.length == 0) {
        VMORBumpStat(stats, @"unresolved_method_names");
        continue;
      }
      types = VMORReadCString(adapter, typesPtr);
      imp = impPtr;
    }
    [out addObject:@{@"name" : name, @"types" : types ?: @"", @"imp" : VMORHex(imp)}];
  }
  return [out copy];
}

/// 解析 ivar_list_t（32 字节 ivar_t：offset 指针 + name + type + alignment_raw + size）。
static NSArray<NSDictionary *> *VMORReadIvars(VMCoreAdapter *adapter,
                                               uint64_t listAddr,
                                               NSUInteger cap,
                                               NSMutableDictionary *stats) {
  if (listAddr == 0) return @[];
  NSData *header = [adapter readRawMemoryAt:listAddr length:8 error:NULL];
  if (!header || header.length != 8) {
    VMORBumpStat(stats, @"unreadable_ivar_lists");
    return @[];
  }
  uint32_t raw = 0, count = 0;
  memcpy(&raw, header.bytes, 4);
  memcpy(&count, ((const uint8_t *)header.bytes) + 4, 4);
  if ((raw & 0xC0000000u) != 0) {
    VMORBumpStat(stats, @"unsupported_relative_ivar_lists");
    return @[];
  }
  NSUInteger entsize = raw & 0x0000FFFCu;
  if (entsize < 32) entsize = 32;
  if (entsize > 128) {
    VMORBumpStat(stats, @"unsupported_ivar_entry_size");
    return @[];
  }
  NSUInteger take = MIN((NSUInteger)count, cap);
  if ((NSUInteger)count > cap) VMORBumpStat(stats, @"ivars_truncated");
  NSMutableArray<NSDictionary *> *out = [NSMutableArray arrayWithCapacity:take];
  for (NSUInteger i = 0; i < take; i++) {
    uint64_t entryAddr = listAddr + 8 + (uint64_t)i * (uint64_t)entsize;
    NSData *entry = [adapter readRawMemoryAt:entryAddr length:32 error:NULL];
    if (!entry || entry.length != 32) {
      VMORBumpStat(stats, @"unreadable_ivar_entries");
      continue;
    }
    const uint8_t *eb = (const uint8_t *)entry.bytes;
    uint64_t offsetPtr = 0, namePtr = 0, typePtr = 0;
    uint32_t alignmentRaw = 0, size = 0;
    memcpy(&offsetPtr, eb + 0, 8);
    memcpy(&namePtr, eb + 8, 8);
    memcpy(&typePtr, eb + 16, 8);
    memcpy(&alignmentRaw, eb + 24, 4);
    memcpy(&size, eb + 28, 4);
    NSString *name = VMORReadCString(adapter, namePtr);
    if (name.length == 0) {
      VMORBumpStat(stats, @"unresolved_ivar_names");
      continue;
    }
    NSString *type = VMORReadCString(adapter, typePtr);
    int32_t offset = 0;
    if (offsetPtr >= 0x10000ULL) {
      NSData *offsetData = [adapter readRawMemoryAt:offsetPtr length:4 error:NULL];
      if (offsetData && offsetData.length == 4) memcpy(&offset, offsetData.bytes, 4);
    }
    [out addObject:@{
      @"name" : name,
      @"type" : type ?: @"",
      @"offset" : @((NSInteger)offset),
      @"size" : @(size),
      @"alignment_raw" : @(alignmentRaw),
    }];
  }
  return [out copy];
}

/// 解析 protocol_list_t（count + protocol_t* 数组；protocol_t name 在偏移 +8）。
static NSArray<NSString *> *VMORReadProtocols(VMCoreAdapter *adapter, uint64_t listAddr, NSUInteger cap) {
  if (listAddr == 0) return @[];
  uint64_t count = 0;
  if (!VMORReadU64(adapter, listAddr, &count)) return @[];
  NSUInteger take = (NSUInteger)MIN(count, (uint64_t)cap);
  NSMutableArray<NSString *> *out = [NSMutableArray arrayWithCapacity:take];
  for (NSUInteger i = 0; i < take; i++) {
    uint64_t protocolRef = 0;
    if (!VMORReadU64(adapter, listAddr + 8 + (uint64_t)i * 8, &protocolRef)) continue;
    if (protocolRef < 0x10000ULL) continue;
    NSString *name = VMORReadCString(adapter, protocolRef + 8);
    if (name.length > 0) [out addObject:name];
  }
  return [out copy];
}

static BOOL VMORIsSystemModulePath(NSString *path) {
  if (path.length == 0) return NO;
  static NSArray<NSString *> *prefixes;
  static dispatch_once_t onceToken;
  dispatch_once(&onceToken, ^{
    prefixes = @[
      @"/usr/lib/", @"/usr/libexec/", @"/System/Library/", @"/System/",
      @"/sbin/", @"/bin/", @"/private/preboot/"
    ];
  });
  for (NSString *prefix in prefixes) {
    if ([path hasPrefix:prefix]) return YES;
  }
  return NO;
}

/// 选择待扫描模块；返回 nil 表示显式 moduleName 未找到。
static NSArray<NSDictionary *> *VMORCandidateModules(NSArray<NSDictionary *> *modules,
                                                     NSString *moduleName,
                                                     NSString **scopeOut,
                                                     BOOL *systemSkippedOut) {
  NSString *wanted = VMORTrim(moduleName);
  if (wanted.length > 0) {
    NSString *wantedLast = [wanted lastPathComponent];
    for (NSDictionary *module in modules) {
      NSString *name = [module[@"name"] isKindOfClass:[NSString class]] ? module[@"name"] : @"";
      NSString *path = [module[@"path"] isKindOfClass:[NSString class]] ? module[@"path"] : @"";
      if ([name isEqualToString:wanted] || [path isEqualToString:wanted] ||
          [[path lastPathComponent] isEqualToString:wanted] || [name isEqualToString:wantedLast]) {
        if (scopeOut) *scopeOut = @"explicit";
        if (systemSkippedOut) *systemSkippedOut = NO;
        return @[ module ];
      }
    }
    for (NSDictionary *module in modules) {
      NSString *name = [module[@"name"] isKindOfClass:[NSString class]] ? module[@"name"] : @"";
      NSString *path = [module[@"path"] isKindOfClass:[NSString class]] ? module[@"path"] : @"";
      if ([name caseInsensitiveCompare:wanted] == NSOrderedSame ||
          [[path lastPathComponent] caseInsensitiveCompare:wanted] == NSOrderedSame) {
        if (scopeOut) *scopeOut = @"explicit";
        if (systemSkippedOut) *systemSkippedOut = NO;
        return @[ module ];
      }
    }
    return nil;
  }

  NSMutableArray<NSDictionary *> *appModules = [NSMutableArray array];
  NSMutableArray<NSDictionary *> *otherModules = [NSMutableArray array];
  BOOL systemSkipped = NO;
  for (NSDictionary *module in modules) {
    NSString *path = [module[@"path"] isKindOfClass:[NSString class]] ? module[@"path"] : @"";
    if ([path rangeOfString:@".app/"].location != NSNotFound) {
      if (appModules.count < kVMORMaxModules) [appModules addObject:module];
    } else if (!VMORIsSystemModulePath(path)) {
      if (otherModules.count < kVMORMaxModules) [otherModules addObject:module];
    } else {
      systemSkipped = YES;
    }
  }
  if (systemSkippedOut) *systemSkippedOut = systemSkipped;
  if (appModules.count > 0) {
    if (scopeOut) *scopeOut = @"app";
    return [appModules copy];
  }
  if (scopeOut) *scopeOut = @"non_system";
  return [otherModules copy];
}

static uint64_t VMORClassListAddress(VMMachOImage *image, uint64_t *sizeOut) {
  NSDictionary *section = [image sectionWithName:@"__objc_classlist" segment:nil];
  if (!section) return 0;
  uint64_t size = [section[@"size"] unsignedLongLongValue];
  if (size < 8) return 0;
  if (sizeOut) *sizeOut = size;
  return [section[@"address"] unsignedLongLongValue];
}

static NSError *VMORListModulesErrorFromAdapter(NSError *error) {
  if (error && error.code == VMCoreAdapterErrorNotAttached) {
    return VMORError(VMObjCRuntimeErrorNotAttached, error.localizedDescription ?: @"no process attached");
  }
  return VMORError(VMObjCRuntimeErrorEngineFailure,
                   error.localizedDescription ?: @"failed to list modules");
}

static NSError *VMORImageErrorFromImage(NSError *error, NSString *moduleName) {
  if (error && error.code == VMMachOImageErrorNotFound) {
    return VMORError(VMObjCRuntimeErrorNotFound,
                     [NSString stringWithFormat:@"module not found: %@", moduleName ?: @""]);
  }
  return VMORError(VMObjCRuntimeErrorEngineFailure,
                   error.localizedDescription ?: [NSString stringWithFormat:@"failed to parse module %@", moduleName ?: @""]);
}

#pragma mark - Instances

/// 有界扫描可写内存区域的实例：按 1MB 分块、总扫描 ≤64MB、时间 ≤2s、实例数 ≤maxInstances。
static NSDictionary *VMORScanInstances(VMCoreAdapter *adapter,
                                       uint64_t classAddr,
                                       NSUInteger maxInstances) {
  NSMutableArray<NSString *> *instances = [NSMutableArray array];
  uint64_t scannedBytes = 0;
  NSUInteger regionsScanned = 0;
  BOOL truncated = NO;
  BOOL timeLimited = NO;
  NSString *scanError = @"";
  mach_port_t task = [adapter targetTaskPort];
  if (task == MACH_PORT_NULL) {
    scanError = @"no process attached";
  } else {
    NSDate *startDate = [NSDate date];
    mach_vm_address_t address = 0;
    mach_vm_size_t size = 0;
    uint32_t depth = 0;
    NSUInteger guard = 0;
    BOOL stopAll = NO;
    while (guard < kVMORInstanceMaxRegions && !stopAll) {
      guard++;
      vm_region_submap_info_data_64_t info;
      mach_msg_type_number_t count = VM_REGION_SUBMAP_INFO_COUNT_64;
      kern_return_t kr = mach_vm_region_recurse(task, &address, &size, &depth,
                                                (vm_region_recurse_info_t)&info, &count);
      if (kr != KERN_SUCCESS) {
        if (guard == 1) {
          scanError = [NSString stringWithFormat:@"mach_vm_region_recurse failed (%d)", (int)kr];
        }
        break;
      }
      if (info.is_submap) {
        depth++;
        continue;
      }
      if (size == 0) break;
      uint64_t regionBase = (uint64_t)address;
      uint64_t regionSize = (uint64_t)size;
      address += size;
      BOOL readableWritable = ((info.protection & VM_PROT_READ) != 0) &&
                              ((info.protection & VM_PROT_WRITE) != 0);
      if (!readableWritable) continue;
      if (scannedBytes >= kVMORInstanceMaxBytes) {
        truncated = YES;
        break;
      }
      if ([[NSDate date] timeIntervalSinceDate:startDate] >= kVMORInstanceTimeLimit) {
        timeLimited = YES;
        truncated = YES;
        break;
      }
      regionsScanned++;
      uint64_t remainingBudget = kVMORInstanceMaxBytes - scannedBytes;
      uint64_t bytesToScan = MIN(regionSize, remainingBudget);
      if (bytesToScan < regionSize) truncated = YES;
      uint64_t offset = 0;
      while (offset + 8 <= bytesToScan && instances.count < maxInstances) {
        if ([[NSDate date] timeIntervalSinceDate:startDate] >= kVMORInstanceTimeLimit) {
          timeLimited = YES;
          truncated = YES;
          stopAll = YES;
          break;
        }
        NSUInteger chunkLength = (NSUInteger)MIN((uint64_t)kVMORInstanceChunkBytes, bytesToScan - offset);
        chunkLength &= ~(NSUInteger)7u;
        if (chunkLength < 8) break;
        NSData *chunk = [adapter readRawMemoryAt:regionBase + offset length:chunkLength error:NULL];
        if (!chunk || chunk.length < 8) break;
        scannedBytes += chunk.length;
        const uint8_t *bytes = (const uint8_t *)chunk.bytes;
        NSUInteger alignedLength = chunk.length & ~(NSUInteger)7u;
        for (NSUInteger i = 0; i + 8 <= alignedLength; i += 8) {
          uint64_t value = 0;
          memcpy(&value, bytes + i, 8);
          if (value != classAddr) continue;
          [instances addObject:VMORHex(regionBase + offset + (uint64_t)i)];
          if (instances.count >= maxInstances) {
            truncated = YES;
            break;
          }
        }
        if (instances.count >= maxInstances) break;
        offset += alignedLength;
        if (offset >= bytesToScan) break;
      }
      if (instances.count >= maxInstances) stopAll = YES;
    }
  }
  return @{
    @"instances" : [instances copy],
    @"count" : @(instances.count),
    @"max_instances" : @(maxInstances),
    @"truncated" : @(truncated),
    @"time_limited" : @(timeLimited),
    @"scanned_bytes" : @((unsigned long long)scannedBytes),
    @"regions_scanned" : @(regionsScanned),
    @"note_scan_error" : scanError ?: @"",
  };
}

@implementation VMObjCRuntime

+ (nullable NSDictionary *)searchClassesWithKeyword:(NSString *)keyword
                                         moduleName:(nullable NSString *)moduleName
                                              limit:(NSUInteger)limit
                                              error:(NSError **)err {
  NSString *trimmedKeyword = VMORTrim(keyword);
  if (trimmedKeyword.length == 0) {
    if (err) *err = VMORError(VMObjCRuntimeErrorInvalidArgument, @"keyword is required");
    return nil;
  }
  NSUInteger resultLimit = limit == 0 ? kVMORDefaultSearchLimit : limit;
  if (resultLimit > kVMORMaxSearchLimit) resultLimit = kVMORMaxSearchLimit;

  VMCoreAdapter *adapter = [VMCoreAdapter shared];
  NSError *modulesError = nil;
  NSDictionary *snapshot = [adapter listModulesWithError:&modulesError];
  if (!snapshot) {
    if (err) *err = VMORListModulesErrorFromAdapter(modulesError);
    return nil;
  }
  NSArray<NSDictionary *> *modules = [snapshot[@"modules"] isKindOfClass:[NSArray class]] ? snapshot[@"modules"] : @[];
  NSString *scope = @"";
  BOOL systemSkipped = NO;
  NSArray<NSDictionary *> *candidates = VMORCandidateModules(modules, moduleName, &scope, &systemSkipped);
  if (!candidates) {
    if (err) {
      *err = VMORError(VMObjCRuntimeErrorNotFound,
                       [NSString stringWithFormat:@"module not found: %@", VMORTrim(moduleName)]);
    }
    return nil;
  }

  NSMutableArray<NSDictionary *> *classes = [NSMutableArray array];
  NSMutableDictionary *stats = [NSMutableDictionary dictionary];
  NSUInteger modulesScanned = 0;
  NSUInteger modulesWithObjC = 0;
  NSUInteger totalClassesParsed = 0;
  BOOL truncated = NO;
  BOOL stopAll = NO;

  for (NSDictionary *module in candidates) {
    if (stopAll) break;
    NSString *moduleNameValue = [module[@"name"] isKindOfClass:[NSString class]] ? module[@"name"] : @"";
    NSError *imageError = nil;
    VMMachOImage *image = [VMMachOImage imageForModuleName:moduleNameValue error:&imageError];
    if (!image) {
      if (scope.length > 0 && [scope isEqualToString:@"explicit"]) {
        if (err) *err = VMORImageErrorFromImage(imageError, moduleNameValue);
        return nil;
      }
      VMORBumpStat(stats, @"module_parse_failures");
      continue;
    }
    modulesScanned++;
    uint64_t classListSize = 0;
    uint64_t classListAddr = VMORClassListAddress(image, &classListSize);
    if (classListAddr == 0) {
      VMORBumpStat(stats, @"modules_without_objc_section");
      continue;
    }
    modulesWithObjC++;
    NSUInteger entriesInModule = (NSUInteger)(classListSize / 8);
    if (entriesInModule > kVMORMaxClassEntriesPerModule) {
      entriesInModule = kVMORMaxClassEntriesPerModule;
      truncated = YES;
    }
    NSUInteger moduleEntriesRead = 0;
    while (moduleEntriesRead < entriesInModule && !stopAll) {
      if (totalClassesParsed >= kVMORMaxTotalClasses) {
        truncated = YES;
        VMORBumpStat(stats, @"total_class_scan_limit_reached");
        break;
      }
      NSUInteger remainingModule = entriesInModule - moduleEntriesRead;
      NSUInteger remainingTotal = kVMORMaxTotalClasses - totalClassesParsed;
      NSUInteger chunkEntries = MIN(kVMORClassListChunkEntries, MIN(remainingModule, remainingTotal));
      if (chunkEntries == 0) break;
      NSData *chunk = [adapter readRawMemoryAt:classListAddr + (uint64_t)moduleEntriesRead * 8
                                        length:chunkEntries * 8
                                         error:NULL];
      if (!chunk || chunk.length != chunkEntries * 8) {
        VMORBumpStat(stats, @"class_list_read_failures");
        break;
      }
      const uint8_t *bytes = (const uint8_t *)chunk.bytes;
      for (NSUInteger i = 0; i < chunkEntries; i++) {
        uint64_t classPtr = 0;
        memcpy(&classPtr, bytes + i * 8, 8);
        if (classPtr < 0x10000ULL) continue;
        totalClassesParsed++;
        NSDictionary *info = VMORParseClassInfo(adapter, classPtr);
        if (!info) {
          VMORBumpStat(stats, @"class_parse_failures");
          continue;
        }
        NSString *name = info[@"name"];
        if ([name rangeOfString:trimmedKeyword options:NSCaseInsensitiveSearch].location == NSNotFound) continue;
        NSString *superclassName = @"";
        uint64_t superAddr = [info[@"superclass"] unsignedLongLongValue];
        if (superAddr >= 0x10000ULL) {
          NSDictionary *superInfo = VMORParseClassInfo(adapter, superAddr);
          if (superInfo) superclassName = superInfo[@"name"] ?: @"";
        }
        [classes addObject:@{
          @"name" : name,
          @"address" : VMORHex(classPtr),
          @"module" : image.moduleName ?: moduleNameValue,
          @"superclass" : superclassName,
        }];
        if (classes.count >= resultLimit) {
          truncated = YES;
          stopAll = YES;
          break;
        }
      }
      moduleEntriesRead += chunkEntries;
      if (totalClassesParsed >= kVMORMaxTotalClasses) {
        if (moduleEntriesRead < entriesInModule) truncated = YES;
        break;
      }
    }
  }

  NSMutableArray<NSString *> *notes = [NSMutableArray array];
  if (systemSkipped) [notes addObject:@"system modules skipped; pass moduleName to search a specific system module"];
  if (candidates.count == 0) [notes addObject:@"no app-scope modules available; pass moduleName to scan a specific module"];
  if (candidates.count > 0 && modulesWithObjC == 0) {
    [notes addObject:@"no __objc_classlist section found in scanned modules"];
  }
  if (scope.length > 0 && [scope isEqualToString:@"non_system"] && candidates.count > 0) {
    [notes addObject:@"no .app/ modules found; scanned non-system loaded modules"];
  }
  NSMutableDictionary *out = [@{
    @"keyword" : trimmedKeyword,
    @"scope" : scope ?: @"",
    @"modules_scanned" : @(modulesScanned),
    @"modules_with_objc" : @(modulesWithObjC),
    @"classes_scanned" : @(totalClassesParsed),
    @"limit" : @(resultLimit),
    @"count" : @(classes.count),
    @"truncated" : @(truncated),
    @"classes" : [classes copy],
    @"stats" : [stats copy],
  } mutableCopy];
  if (notes.count > 0) out[@"note"] = [notes componentsJoinedByString:@"; "];
  return [out copy];
}

+ (nullable NSDictionary *)inspectClassNamed:(NSString *)className
                                  moduleName:(nullable NSString *)moduleName
                               findInstances:(BOOL)findInstances
                               maxInstances:(NSUInteger)maxInstances
                                       error:(NSError **)err {
  NSString *wanted = VMORTrim(className);
  if (wanted.length == 0) {
    if (err) *err = VMORError(VMObjCRuntimeErrorInvalidArgument, @"className is required");
    return nil;
  }
  NSUInteger instanceCap = maxInstances == 0 ? kVMORDefaultMaxInstances : maxInstances;
  if (instanceCap > kVMORMaxInstancesCap) instanceCap = kVMORMaxInstancesCap;

  VMCoreAdapter *adapter = [VMCoreAdapter shared];
  NSError *modulesError = nil;
  NSDictionary *snapshot = [adapter listModulesWithError:&modulesError];
  if (!snapshot) {
    if (err) *err = VMORListModulesErrorFromAdapter(modulesError);
    return nil;
  }
  NSArray<NSDictionary *> *modules = [snapshot[@"modules"] isKindOfClass:[NSArray class]] ? snapshot[@"modules"] : @[];
  NSString *scope = @"";
  BOOL systemSkipped = NO;
  NSArray<NSDictionary *> *candidates = VMORCandidateModules(modules, moduleName, &scope, &systemSkipped);
  if (!candidates) {
    if (err) {
      *err = VMORError(VMObjCRuntimeErrorNotFound,
                       [NSString stringWithFormat:@"module not found: %@", VMORTrim(moduleName)]);
    }
    return nil;
  }

  NSDictionary *foundInfo = nil;
  uint64_t foundClassAddr = 0;
  NSString *foundModule = @"";
  NSMutableDictionary *stats = [NSMutableDictionary dictionary];
  NSUInteger modulesScanned = 0;
  NSUInteger modulesWithObjC = 0;
  NSUInteger totalClassesParsed = 0;
  BOOL stopAll = NO;

  for (NSDictionary *module in candidates) {
    if (stopAll) break;
    NSString *moduleNameValue = [module[@"name"] isKindOfClass:[NSString class]] ? module[@"name"] : @"";
    NSError *imageError = nil;
    VMMachOImage *image = [VMMachOImage imageForModuleName:moduleNameValue error:&imageError];
    if (!image) {
      if ([scope isEqualToString:@"explicit"]) {
        if (err) *err = VMORImageErrorFromImage(imageError, moduleNameValue);
        return nil;
      }
      VMORBumpStat(stats, @"module_parse_failures");
      continue;
    }
    modulesScanned++;
    uint64_t classListSize = 0;
    uint64_t classListAddr = VMORClassListAddress(image, &classListSize);
    if (classListAddr == 0) continue;
    modulesWithObjC++;
    NSUInteger entriesInModule = (NSUInteger)(classListSize / 8);
    if (entriesInModule > kVMORMaxClassEntriesPerModule) entriesInModule = kVMORMaxClassEntriesPerModule;
    NSUInteger moduleEntriesRead = 0;
    while (moduleEntriesRead < entriesInModule && !stopAll) {
      if (totalClassesParsed >= kVMORMaxTotalClasses) {
        VMORBumpStat(stats, @"total_class_scan_limit_reached");
        break;
      }
      NSUInteger remainingModule = entriesInModule - moduleEntriesRead;
      NSUInteger remainingTotal = kVMORMaxTotalClasses - totalClassesParsed;
      NSUInteger chunkEntries = MIN(kVMORClassListChunkEntries, MIN(remainingModule, remainingTotal));
      if (chunkEntries == 0) break;
      NSData *chunk = [adapter readRawMemoryAt:classListAddr + (uint64_t)moduleEntriesRead * 8
                                        length:chunkEntries * 8
                                         error:NULL];
      if (!chunk || chunk.length != chunkEntries * 8) {
        VMORBumpStat(stats, @"class_list_read_failures");
        break;
      }
      const uint8_t *bytes = (const uint8_t *)chunk.bytes;
      for (NSUInteger i = 0; i < chunkEntries; i++) {
        uint64_t classPtr = 0;
        memcpy(&classPtr, bytes + i * 8, 8);
        if (classPtr < 0x10000ULL) continue;
        totalClassesParsed++;
        NSDictionary *info = VMORParseClassInfo(adapter, classPtr);
        if (!info) {
          VMORBumpStat(stats, @"class_parse_failures");
          continue;
        }
        NSString *name = info[@"name"];
        if ([name isEqualToString:wanted]) {
          foundInfo = info;
          foundClassAddr = classPtr;
          foundModule = image.moduleName ?: moduleNameValue;
          stopAll = YES;
          break;
        }
      }
      moduleEntriesRead += chunkEntries;
    }
  }

  if (!foundInfo) {
    if (err) {
      NSString *detail = [NSString stringWithFormat:@"ObjC class '%@' not found (scope=%@, classes_scanned=%lu)",
                                                    wanted, scope ?: @"", (unsigned long)totalClassesParsed];
      if (candidates.count > 0 && modulesWithObjC == 0) {
        detail = [detail stringByAppendingString:@"; no __objc_classlist section found in scanned modules"];
      }
      *err = VMORError(VMObjCRuntimeErrorNotFound, detail);
    }
    return nil;
  }

  NSMutableArray<NSString *> *superChain = [NSMutableArray array];
  NSMutableSet<NSNumber *> *seenAddresses = [NSMutableSet set];
  uint64_t superAddr = [foundInfo[@"superclass"] unsignedLongLongValue];
  while (superAddr >= 0x10000ULL && superChain.count < kVMORMaxSuperChain) {
    NSNumber *key = @(superAddr);
    if ([seenAddresses containsObject:key]) break;
    [seenAddresses addObject:key];
    NSDictionary *superInfo = VMORParseClassInfo(adapter, superAddr);
    if (!superInfo) break;
    NSString *superName = superInfo[@"name"];
    if (superName.length > 0) [superChain addObject:superName];
    superAddr = [superInfo[@"superclass"] unsignedLongLongValue];
  }

  NSArray<NSString *> *protocols = VMORReadProtocols(adapter,
                                                     [foundInfo[@"base_protocols"] unsignedLongLongValue],
                                                     kVMORMaxProtocolsPerClass);
  NSArray<NSDictionary *> *ivars = VMORReadIvars(adapter,
                                                 [foundInfo[@"ivars"] unsignedLongLongValue],
                                                 kVMORMaxIvarsPerClass,
                                                 stats);
  NSArray<NSDictionary *> *instanceMethods = VMORReadMethods(adapter,
                                                             [foundInfo[@"base_methods"] unsignedLongLongValue],
                                                             kVMORMaxMethodsPerClass,
                                                             stats);
  NSMutableArray<NSDictionary *> *classMethods = [NSMutableArray array];
  NSMutableArray<NSString *> *notes = [NSMutableArray array];
  uint64_t metaAddr = [foundInfo[@"isa"] unsignedLongLongValue];
  if (metaAddr >= 0x10000ULL) {
    NSDictionary *metaInfo = VMORParseClassInfo(adapter, metaAddr);
    if (metaInfo) {
      [classMethods addObjectsFromArray:VMORReadMethods(adapter,
                                                        [metaInfo[@"base_methods"] unsignedLongLongValue],
                                                        kVMORMaxMethodsPerClass,
                                                        stats)];
    } else {
      [notes addObject:@"meta class unreadable; class methods omitted"];
    }
  }
  if (systemSkipped) [notes addObject:@"system modules skipped; pass moduleName to search a specific system module"];

  NSMutableDictionary *out = [@{
    @"class" : foundInfo[@"name"] ?: wanted,
    @"address" : VMORHex(foundClassAddr),
    @"module" : foundModule ?: @"",
    @"instance_start" : foundInfo[@"instance_start"] ?: @0,
    @"instance_size" : foundInfo[@"instance_size"] ?: @0,
    @"superclass_chain" : [superChain copy],
    @"protocols" : protocols ?: @[],
    @"protocol_count" : @(protocols.count),
    @"ivars" : ivars ?: @[],
    @"ivar_count" : @(ivars.count),
    @"instance_methods" : instanceMethods ?: @[],
    @"instance_method_count" : @(instanceMethods.count),
    @"class_methods" : [classMethods copy],
    @"class_method_count" : @(classMethods.count),
    @"classes_scanned" : @(totalClassesParsed),
    @"modules_scanned" : @(modulesScanned),
    @"stats" : [stats copy],
  } mutableCopy];
  if (findInstances) {
    NSDictionary *scan = VMORScanInstances(adapter, foundClassAddr, instanceCap);
    out[@"instances"] = scan[@"instances"] ?: @[];
    out[@"instance_count"] = scan[@"count"] ?: @0;
    out[@"instance_scan"] = scan;
    if ([scan[@"note_scan_error"] isKindOfClass:[NSString class]] &&
        [(NSString *)scan[@"note_scan_error"] length] > 0) {
      [notes addObject:scan[@"note_scan_error"]];
    }
  }
  if (notes.count > 0) out[@"note"] = [notes componentsJoinedByString:@"; "];
  return [out copy];
}

@end
