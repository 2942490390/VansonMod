#import "VMSwiftMetadata.h"

#import "../VMCoreAdapter.h"
#import "../Analysis/VMMachOImage.h"

#include <dispatch/dispatch.h>
#include <dlfcn.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

NSString *const VMSwiftMetadataErrorDomain = @"com.vanson.mod.agent.swiftmetadata";

static const NSUInteger kVMSSDefaultLimit = 50;
static const NSUInteger kVMSSMaxLimit = 200;
static const NSUInteger kVMSSMaxModules = 32;
static const NSUInteger kVMSSMaxEntriesPerModule = 8000;
static const NSUInteger kVMSSMaxTotalTypes = 16000;
static const NSUInteger kVMSSChunkEntries = 256;
static const NSUInteger kVMSSMaxCStringLength = 512;
static const NSUInteger kVMSSMaxFields = 256;
static const NSUInteger kVMSSMaxParentDepth = 8;

#pragma mark - Helpers

static NSError *VMSSError(VMSwiftMetadataErrorCode code, NSString *message) {
  return [NSError errorWithDomain:VMSwiftMetadataErrorDomain
                             code:code
                         userInfo:@{NSLocalizedDescriptionKey : message ?: @"swift metadata error"}];
}

static NSString *VMSSTrim(id raw) {
  if (![raw isKindOfClass:[NSString class]]) return @"";
  return [(NSString *)raw stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
}

static NSString *VMSSHex(uint64_t value) {
  return [NSString stringWithFormat:@"0x%llx", (unsigned long long)value];
}

static void VMSSBumpStat(NSMutableDictionary *stats, NSString *key) {
  NSNumber *current = stats[key];
  stats[key] = @((current ? current.unsignedLongLongValue : 0) + 1);
}

static BOOL VMSSIsSystemModulePath(NSString *path) {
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
static NSArray<NSDictionary *> *VMSSCandidateModules(NSArray<NSDictionary *> *modules,
                                                     NSString *moduleName,
                                                     NSString **scopeOut,
                                                     BOOL *systemSkippedOut) {
  NSString *wanted = VMSSTrim(moduleName);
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
      if (appModules.count < kVMSSMaxModules) [appModules addObject:module];
    } else if (!VMSSIsSystemModulePath(path)) {
      if (otherModules.count < kVMSSMaxModules) [otherModules addObject:module];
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

static NSError *VMSSListModulesErrorFromAdapter(NSError *error) {
  if (error && error.code == VMCoreAdapterErrorNotAttached) {
    return VMSSError(VMSwiftMetadataErrorNotAttached, error.localizedDescription ?: @"no process attached");
  }
  return VMSSError(VMSwiftMetadataErrorEngineFailure,
                   error.localizedDescription ?: @"failed to list modules");
}

static NSError *VMSSImageErrorFromImage(NSError *error, NSString *moduleName) {
  if (error && error.code == VMMachOImageErrorNotFound) {
    return VMSSError(VMSwiftMetadataErrorNotFound,
                     [NSString stringWithFormat:@"module not found: %@", moduleName ?: @""]);
  }
  return VMSSError(VMSwiftMetadataErrorEngineFailure,
                   error.localizedDescription ?: [NSString stringWithFormat:@"failed to parse module %@", moduleName ?: @""]);
}

#pragma mark - Demangler

typedef char *(*VMSSDemangleFn)(const char *, size_t, char *, size_t *, uint32_t);

/// 本地 swift_demangle 仅在符号存在时使用（dyld 默认空间或 dlopen libswiftCore/libswiftDemangle）；失败返回 NULL。
static VMSSDemangleFn VMSSDemangleFunction(void) {
  static VMSSDemangleFn fn = NULL;
  static dispatch_once_t onceToken;
  dispatch_once(&onceToken, ^{
    void *symbol = dlsym(RTLD_DEFAULT, "swift_demangle");
    if (!symbol) {
      const char *paths[] = {
        "/usr/lib/swift/libswiftCore.dylib",
        "/usr/lib/swift/libswiftDemangle.dylib"
      };
      const size_t pathCount = sizeof(paths) / sizeof(paths[0]);
      for (size_t i = 0; i < pathCount && !symbol; i++) {
        void *handle = dlopen(paths[i], RTLD_LAZY | RTLD_LOCAL);
        if (handle) symbol = dlsym(handle, "swift_demangle");
      }
    }
    if (symbol) {
      union {
        void *object;
        VMSSDemangleFn function;
      } bridge;
      bridge.object = symbol;
      fn = bridge.function;
    }
  });
  return fn;
}

static BOOL VMSSIsSwiftMangled(NSString *name) {
  if (name.length == 0) return NO;
  return [name hasPrefix:@"$s"] || [name hasPrefix:@"_$s"] ||
         [name hasPrefix:@"$S"] || [name hasPrefix:@"_T"];
}

/// 本地 demangler 可用才 demangle；返回 nil 表示保留 mangled。
static NSString *VMSSDemangleName(NSString *mangled) {
  if (!VMSSIsSwiftMangled(mangled)) return nil;
  VMSSDemangleFn fn = VMSSDemangleFunction();
  if (!fn) return nil;
  const char *cstr = mangled.UTF8String;
  if (!cstr) return nil;
  char *output = fn(cstr, strlen(cstr), NULL, NULL, 0);
  if (!output) return nil;
  NSString *demangled = [NSString stringWithUTF8String:output];
  free(output);
  if (demangled.length == 0 || [demangled isEqualToString:mangled]) return nil;
  return demangled;
}

#pragma mark - Remote reads

/// 读取远端 C 字符串；调用前必须已在模块 [minAddr, maxAddr) 范围内校验地址。
/// 返回 nil 表示地址越界/不可读/含控制字符；allowEmpty=YES 时允许空字符串（返回 @""）。
static NSString *VMSSReadCString(VMCoreAdapter *adapter,
                                 uint64_t addr,
                                 uint64_t minAddr,
                                 uint64_t maxAddr,
                                 BOOL allowEmpty) {
  if (addr < minAddr || addr >= maxAddr) return nil;
  if (addr < 0x10000ULL || addr >= 0x0000800000000000ULL) return nil;
  NSData *head = [adapter readRawMemoryAt:addr length:16 error:NULL];
  if (!head) head = [adapter readRawMemoryAt:addr length:8 error:NULL];
  if (!head) head = [adapter readRawMemoryAt:addr length:4 error:NULL];
  if (!head) head = [adapter readRawMemoryAt:addr length:2 error:NULL];
  if (!head) head = [adapter readRawMemoryAt:addr length:1 error:NULL];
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
  while (!sawNul && buffer.length < kVMSSMaxCStringLength) {
    NSUInteger want = MIN((NSUInteger)64, kVMSSMaxCStringLength - buffer.length);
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
  if (!foundNul) return nil;
  if (length == 0) return allowEmpty ? @"" : nil;
  NSString *string = [[NSString alloc] initWithBytes:bytes length:length encoding:NSUTF8StringEncoding];
  return string.length > 0 ? string : nil;
}

static void VMSSImageBounds(VMMachOImage *image, uint64_t *minOut, uint64_t *maxOut) {
  uint64_t minAddr = image.loadAddress;
  uint64_t maxAddr = image.textAddress + image.textSize;
  if (image.textAddress >= 0x10000ULL && image.textAddress < minAddr) minAddr = image.textAddress;
  for (NSDictionary *section in image.sections) {
    uint64_t address = [section[@"address"] unsignedLongLongValue];
    uint64_t size = [section[@"size"] unsignedLongLongValue];
    if (size == 0 || address < 0x10000ULL) continue;
    if (address < minAddr) minAddr = address;
    if (address + size > maxAddr) maxAddr = address + size;
  }
  if (maxAddr <= minAddr) maxAddr = minAddr + 0x1000ULL;
  if (minOut) *minOut = minAddr;
  if (maxOut) *maxOut = maxAddr;
}

#pragma mark - Swift descriptor parsing

static NSString *VMSSKindName(uint32_t kind) {
  switch (kind) {
    case 16: return @"class";
    case 17: return @"struct";
    case 18: return @"enum";
    default: return @"";
  }
}

/// 沿 parent 链提取 Swift 模块名（Module descriptor: flags(4), parent(4), name(4)）。
/// 只接受已校验 kind 的 ContextDescriptor；任何越界/不可读均返回 nil（不影响类型本身解析）。
static NSString *VMSSParseSwiftModule(VMCoreAdapter *adapter,
                                      uint64_t descAddr,
                                      uint64_t minAddr,
                                      uint64_t maxAddr) {
  uint64_t context = descAddr;
  for (NSUInteger depth = 0; depth < kVMSSMaxParentDepth; depth++) {
    if (context < minAddr || context >= maxAddr || (maxAddr - context) < 8) return nil;
    NSData *header = [adapter readRawMemoryAt:context length:8 error:NULL];
    if (!header || header.length != 8) return nil;
    const uint8_t *bytes = (const uint8_t *)header.bytes;
    uint32_t flags = 0;
    int32_t parentRel = 0;
    memcpy(&flags, bytes, 4);
    memcpy(&parentRel, bytes + 4, 4);
    uint32_t kind = flags & 0x1Fu;
    if (kind == 0) {
      if ((maxAddr - context) < 12) return nil;
      NSData *moduleHeader = [adapter readRawMemoryAt:context length:12 error:NULL];
      if (!moduleHeader || moduleHeader.length != 12) return nil;
      int32_t nameRel = 0;
      memcpy(&nameRel, (const uint8_t *)moduleHeader.bytes + 8, 4);
      if (nameRel == 0) return nil;
      int64_t target = (int64_t)(context + 8) + (int64_t)nameRel;
      if (target <= 0) return nil;
      return VMSSReadCString(adapter, (uint64_t)target, minAddr, maxAddr, NO);
    }
    if (kind == 16 || kind == 17 || kind == 18) {
      if (parentRel == 0) return nil;
      int64_t next = (int64_t)(context + 4) + (int64_t)parentRel;
      if (next <= 0) return nil;
      uint64_t nextAddr = (uint64_t)next;
      if (nextAddr < minAddr || nextAddr >= maxAddr) return nil;
      context = nextAddr;
      continue;
    }
    return nil;
  }
  return nil;
}

/// 解析 TypeContextDescriptor（20 字节前缀）并校验 flags/kind/地址范围/name 可读性。
static NSDictionary *VMSSParseDescriptor(VMCoreAdapter *adapter,
                                         uint64_t descAddr,
                                         uint64_t minAddr,
                                         uint64_t maxAddr,
                                         NSMutableDictionary *stats) {
  if ((descAddr & 3ULL) != 0) {
    VMSSBumpStat(stats, @"invalid_descriptors");
    return nil;
  }
  if (descAddr < minAddr || descAddr >= maxAddr || (maxAddr - descAddr) < 20) {
    VMSSBumpStat(stats, @"invalid_descriptors");
    return nil;
  }
  NSData *data = [adapter readRawMemoryAt:descAddr length:20 error:NULL];
  if (!data || data.length != 20) {
    VMSSBumpStat(stats, @"invalid_descriptors");
    return nil;
  }
  const uint8_t *bytes = (const uint8_t *)data.bytes;
  uint32_t flags = 0;
  int32_t nameRel = 0;
  int32_t fieldsRel = 0;
  memcpy(&flags, bytes + 0, 4);
  memcpy(&nameRel, bytes + 8, 4);
  memcpy(&fieldsRel, bytes + 16, 4);
  uint32_t kind = flags & 0x1Fu;
  if (kind != 16 && kind != 17 && kind != 18) {
    VMSSBumpStat(stats, @"invalid_descriptors");
    return nil;
  }
  if (nameRel == 0) {
    VMSSBumpStat(stats, @"invalid_descriptors");
    return nil;
  }
  int64_t nameTarget = (int64_t)(descAddr + 8) + (int64_t)nameRel;
  if (nameTarget <= 0) {
    VMSSBumpStat(stats, @"invalid_descriptors");
    return nil;
  }
  NSString *mangled = VMSSReadCString(adapter, (uint64_t)nameTarget, minAddr, maxAddr, NO);
  if (mangled.length == 0) {
    VMSSBumpStat(stats, @"invalid_descriptors");
    return nil;
  }
  uint64_t fieldsAddr = 0;
  if (fieldsRel != 0) {
    int64_t fieldsTarget = (int64_t)(descAddr + 16) + (int64_t)fieldsRel;
    if (fieldsTarget > 0) fieldsAddr = (uint64_t)fieldsTarget;
  }
  NSString *swiftModule = VMSSParseSwiftModule(adapter, descAddr, minAddr, maxAddr);
  NSString *demangled = VMSSDemangleName(mangled);
  NSString *displayName = demangled.length > 0 ? demangled : mangled;
  return @{
    @"name" : mangled,
    @"display_name" : displayName,
    @"demangled" : @(demangled.length > 0),
    @"swift_module" : swiftModule ?: @"",
    @"kind" : VMSSKindName(kind),
    @"kind_value" : @(kind),
    @"flags" : @(flags),
    @"address" : @(descAddr),
    @"fields_addr" : @(fieldsAddr),
    @"min_addr" : @(minAddr),
    @"max_addr" : @(maxAddr),
  };
}

/// 解析 FieldDescriptor：header 16 字节 + N × FieldRecord（flags(4)、typeRel(4)、nameRel(4)）。
/// 任何越界/不可读/非法 recordSize 时返回 fields=[] + partial=YES + note，不输出部分猜测结果。
static NSDictionary *VMSSParseFields(VMCoreAdapter *adapter,
                                     uint64_t fieldsAddr,
                                     uint64_t minAddr,
                                     uint64_t maxAddr,
                                     NSMutableDictionary *stats) {
  if (fieldsAddr == 0) {
    return @{
      @"fields" : @[],
      @"partial" : @NO,
      @"fields_available" : @NO,
      @"note" : @"type has no field descriptor (Fields pointer is null)",
    };
  }
  if ((fieldsAddr & 3ULL) != 0 || fieldsAddr < minAddr || fieldsAddr >= maxAddr ||
      (maxAddr - fieldsAddr) < 16) {
    VMSSBumpStat(stats, @"invalid_field_descriptors");
    return @{
      @"fields" : @[],
      @"partial" : @YES,
      @"fields_available" : @NO,
      @"note" : @"field descriptor pointer out of image bounds or unaligned",
    };
  }
  NSData *header = [adapter readRawMemoryAt:fieldsAddr length:16 error:NULL];
  if (!header || header.length != 16) {
    VMSSBumpStat(stats, @"invalid_field_descriptors");
    return @{
      @"fields" : @[],
      @"partial" : @YES,
      @"fields_available" : @NO,
      @"note" : @"field descriptor header unreadable",
    };
  }
  const uint8_t *hb = (const uint8_t *)header.bytes;
  uint16_t recordSize = 0;
  uint32_t numFields = 0;
  memcpy(&recordSize, hb + 10, 2);
  memcpy(&numFields, hb + 12, 4);
  if (recordSize < 12 || recordSize > 64) {
    VMSSBumpStat(stats, @"invalid_field_descriptors");
    return @{
      @"fields" : @[],
      @"partial" : @YES,
      @"fields_available" : @NO,
      @"note" : [NSString stringWithFormat:@"invalid field record size %u", (unsigned)recordSize],
    };
  }
  if (numFields > 4096) {
    VMSSBumpStat(stats, @"invalid_field_descriptors");
    return @{
      @"fields" : @[],
      @"partial" : @YES,
      @"fields_available" : @NO,
      @"note" : [NSString stringWithFormat:@"field count %u exceeds safety limit", numFields],
    };
  }
  NSUInteger parseCount = MIN((NSUInteger)numFields, kVMSSMaxFields);
  BOOL truncated = numFields > kVMSSMaxFields;
  NSMutableArray<NSDictionary *> *fields = [NSMutableArray arrayWithCapacity:parseCount];
  for (NSUInteger i = 0; i < parseCount; i++) {
    uint64_t recordAddr = fieldsAddr + 16 + (uint64_t)i * (uint64_t)recordSize;
    if (recordAddr < fieldsAddr || recordAddr >= maxAddr || (maxAddr - recordAddr) < 12) {
      VMSSBumpStat(stats, @"invalid_field_descriptors");
      return @{
        @"fields" : @[],
        @"partial" : @YES,
        @"fields_available" : @NO,
        @"note" : @"field record pointer out of image bounds",
      };
    }
    NSData *record = [adapter readRawMemoryAt:recordAddr length:12 error:NULL];
    if (!record || record.length != 12) {
      VMSSBumpStat(stats, @"invalid_field_descriptors");
      return @{
        @"fields" : @[],
        @"partial" : @YES,
        @"fields_available" : @NO,
        @"note" : @"field record unreadable",
      };
    }
    const uint8_t *rb = (const uint8_t *)record.bytes;
    int32_t typeRel = 0;
    int32_t nameRel = 0;
    memcpy(&typeRel, rb + 4, 4);
    memcpy(&nameRel, rb + 8, 4);
    if (typeRel == 0 || nameRel == 0) {
      VMSSBumpStat(stats, @"invalid_field_descriptors");
      return @{
        @"fields" : @[],
        @"partial" : @YES,
        @"fields_available" : @NO,
        @"note" : @"field record has null type or name relative pointer",
      };
    }
    int64_t typeTarget = (int64_t)(recordAddr + 4) + (int64_t)typeRel;
    int64_t nameTarget = (int64_t)(recordAddr + 8) + (int64_t)nameRel;
    if (typeTarget <= 0 || nameTarget <= 0) {
      VMSSBumpStat(stats, @"invalid_field_descriptors");
      return @{
        @"fields" : @[],
        @"partial" : @YES,
        @"fields_available" : @NO,
        @"note" : @"field record relative pointer underflow",
      };
    }
    NSString *fieldType = VMSSReadCString(adapter, (uint64_t)typeTarget, minAddr, maxAddr, NO);
    NSString *fieldName = VMSSReadCString(adapter, (uint64_t)nameTarget, minAddr, maxAddr, YES);
    if (fieldType.length == 0 || !fieldName) {
      VMSSBumpStat(stats, @"invalid_field_descriptors");
      return @{
        @"fields" : @[],
        @"partial" : @YES,
        @"fields_available" : @NO,
        @"note" : @"field type or name string unreadable in __swift5_fieldmd/__swift5_reflstr",
      };
    }
    [fields addObject:@{
      @"index" : @(i),
      @"name" : fieldName,
      @"type" : fieldType,
    }];
  }
  NSMutableDictionary *out = [@{
    @"fields" : [fields copy],
    @"partial" : @(truncated),
    @"fields_available" : @YES,
  } mutableCopy];
  if (truncated) {
    out[@"note"] = [NSString stringWithFormat:@"fields truncated to %lu", (unsigned long)kVMSSMaxFields];
  }
  return [out copy];
}

@implementation VMSwiftMetadata

+ (nullable NSDictionary *)searchTypesWithKeyword:(NSString *)keyword
                                      moduleName:(nullable NSString *)moduleName
                                           limit:(NSUInteger)limit
                                           error:(NSError **)err {
  NSString *trimmedKeyword = VMSSTrim(keyword);
  if (trimmedKeyword.length == 0) {
    if (err) *err = VMSSError(VMSwiftMetadataErrorInvalidArgument, @"keyword is required");
    return nil;
  }
  NSUInteger resultLimit = limit == 0 ? kVMSSDefaultLimit : limit;
  if (resultLimit > kVMSSMaxLimit) resultLimit = kVMSSMaxLimit;

  VMCoreAdapter *adapter = [VMCoreAdapter shared];
  NSError *modulesError = nil;
  NSDictionary *snapshot = [adapter listModulesWithError:&modulesError];
  if (!snapshot) {
    if (err) *err = VMSSListModulesErrorFromAdapter(modulesError);
    return nil;
  }
  NSArray<NSDictionary *> *modules = [snapshot[@"modules"] isKindOfClass:[NSArray class]] ? snapshot[@"modules"] : @[];
  NSString *scope = @"";
  BOOL systemSkipped = NO;
  NSArray<NSDictionary *> *candidates = VMSSCandidateModules(modules, moduleName, &scope, &systemSkipped);
  if (!candidates) {
    if (err) {
      *err = VMSSError(VMSwiftMetadataErrorNotFound,
                       [NSString stringWithFormat:@"module not found: %@", VMSSTrim(moduleName)]);
    }
    return nil;
  }

  NSMutableArray<NSDictionary *> *types = [NSMutableArray array];
  NSMutableDictionary *stats = [NSMutableDictionary dictionary];
  NSUInteger modulesScanned = 0;
  NSUInteger modulesWithSwift = 0;
  NSUInteger totalTypesParsed = 0;
  BOOL truncated = NO;
  BOOL stopAll = NO;

  for (NSDictionary *module in candidates) {
    if (stopAll) break;
    NSString *moduleNameValue = [module[@"name"] isKindOfClass:[NSString class]] ? module[@"name"] : @"";
    NSError *imageError = nil;
    VMMachOImage *image = [VMMachOImage imageForModuleName:moduleNameValue error:&imageError];
    if (!image) {
      if ([scope isEqualToString:@"explicit"]) {
        if (err) *err = VMSSImageErrorFromImage(imageError, moduleNameValue);
        return nil;
      }
      VMSSBumpStat(stats, @"module_parse_failures");
      continue;
    }
    modulesScanned++;
    if (image.encrypted) VMSSBumpStat(stats, @"encrypted_modules");
    uint64_t minAddr = 0, maxAddr = 0;
    VMSSImageBounds(image, &minAddr, &maxAddr);
    NSDictionary *section = [image sectionWithName:@"__swift5_types" segment:nil];
    if (!section) {
      VMSSBumpStat(stats, @"modules_without_swift_section");
      continue;
    }
    uint64_t sectionAddr = [section[@"address"] unsignedLongLongValue];
    uint64_t sectionSize = [section[@"size"] unsignedLongLongValue];
    if (sectionAddr < minAddr || sectionAddr >= maxAddr || sectionSize < 4) {
      VMSSBumpStat(stats, @"modules_without_swift_section");
      continue;
    }
    modulesWithSwift++;
    NSUInteger entriesInModule = (NSUInteger)(sectionSize / 4);
    if (entriesInModule > kVMSSMaxEntriesPerModule) {
      entriesInModule = kVMSSMaxEntriesPerModule;
      truncated = YES;
    }
    NSUInteger entriesRead = 0;
    while (entriesRead < entriesInModule && !stopAll) {
      if (totalTypesParsed >= kVMSSMaxTotalTypes) {
        truncated = YES;
        VMSSBumpStat(stats, @"total_type_scan_limit_reached");
        break;
      }
      NSUInteger remainingModule = entriesInModule - entriesRead;
      NSUInteger remainingTotal = kVMSSMaxTotalTypes - totalTypesParsed;
      NSUInteger chunkEntries = MIN(kVMSSChunkEntries, MIN(remainingModule, remainingTotal));
      if (chunkEntries == 0) break;
      NSData *chunk = [adapter readRawMemoryAt:sectionAddr + (uint64_t)entriesRead * 4
                                        length:chunkEntries * 4
                                         error:NULL];
      if (!chunk || chunk.length != chunkEntries * 4) {
        VMSSBumpStat(stats, @"swift_section_read_failures");
        break;
      }
      const uint8_t *bytes = (const uint8_t *)chunk.bytes;
      for (NSUInteger i = 0; i < chunkEntries; i++) {
        uint64_t entryAddr = sectionAddr + (uint64_t)(entriesRead + i) * 4;
        int32_t rel = 0;
        memcpy(&rel, bytes + i * 4, 4);
        if (rel == 0) {
          VMSSBumpStat(stats, @"invalid_descriptors");
          continue;
        }
        int64_t descTarget = (int64_t)entryAddr + (int64_t)rel;
        if (descTarget <= 0) {
          VMSSBumpStat(stats, @"invalid_descriptors");
          continue;
        }
        totalTypesParsed++;
        NSDictionary *desc = VMSSParseDescriptor(adapter, (uint64_t)descTarget, minAddr, maxAddr, stats);
        if (!desc) continue;
        NSString *mangled = desc[@"name"];
        NSString *display = desc[@"display_name"];
        BOOL matched = ([mangled rangeOfString:trimmedKeyword options:NSCaseInsensitiveSearch].location != NSNotFound) ||
                       ([display rangeOfString:trimmedKeyword options:NSCaseInsensitiveSearch].location != NSNotFound);
        if (!matched) continue;
        [types addObject:@{
          @"name" : mangled,
          @"display_name" : display,
          @"demangled" : desc[@"demangled"] ?: @NO,
          @"module" : image.moduleName ?: moduleNameValue,
          @"swift_module" : desc[@"swift_module"] ?: @"",
          @"kind" : desc[@"kind"] ?: @"",
          @"address" : VMSSHex([desc[@"address"] unsignedLongLongValue]),
        }];
        if (types.count >= resultLimit) {
          truncated = YES;
          stopAll = YES;
          break;
        }
      }
      entriesRead += chunkEntries;
      if (totalTypesParsed >= kVMSSMaxTotalTypes) {
        if (entriesRead < entriesInModule) truncated = YES;
        break;
      }
    }
  }

  NSMutableArray<NSString *> *notes = [NSMutableArray array];
  if (systemSkipped) [notes addObject:@"system modules skipped; pass moduleName to search a specific system module"];
  if (candidates.count == 0) [notes addObject:@"no app-scope modules available; pass moduleName to scan a specific module"];
  if (candidates.count > 0 && modulesWithSwift == 0) {
    [notes addObject:@"no __swift5_types section found in scanned modules"];
  }
  if ([scope isEqualToString:@"non_system"] && candidates.count > 0) {
    [notes addObject:@"no .app/ modules found; scanned non-system loaded modules"];
  }

  NSMutableDictionary *out = [@{
    @"keyword" : trimmedKeyword,
    @"scope" : scope ?: @"",
    @"modules_scanned" : @(modulesScanned),
    @"modules_with_swift" : @(modulesWithSwift),
    @"types_scanned" : @(totalTypesParsed),
    @"limit" : @(resultLimit),
    @"count" : @(types.count),
    @"truncated" : @(truncated),
    @"types" : [types copy],
    @"stats" : [stats copy],
    @"demangler_available" : @(VMSSDemangleFunction() != NULL),
  } mutableCopy];
  if (notes.count > 0) out[@"note"] = [notes componentsJoinedByString:@"; "];
  return [out copy];
}

+ (nullable NSDictionary *)inspectTypeNamed:(NSString *)typeName
                                 moduleName:(nullable NSString *)moduleName
                                      error:(NSError **)err {
  NSString *wanted = VMSSTrim(typeName);
  if (wanted.length == 0) {
    if (err) *err = VMSSError(VMSwiftMetadataErrorInvalidArgument, @"typeName is required");
    return nil;
  }

  VMCoreAdapter *adapter = [VMCoreAdapter shared];
  NSError *modulesError = nil;
  NSDictionary *snapshot = [adapter listModulesWithError:&modulesError];
  if (!snapshot) {
    if (err) *err = VMSSListModulesErrorFromAdapter(modulesError);
    return nil;
  }
  NSArray<NSDictionary *> *modules = [snapshot[@"modules"] isKindOfClass:[NSArray class]] ? snapshot[@"modules"] : @[];
  NSString *scope = @"";
  BOOL systemSkipped = NO;
  NSArray<NSDictionary *> *candidates = VMSSCandidateModules(modules, moduleName, &scope, &systemSkipped);
  if (!candidates) {
    if (err) {
      *err = VMSSError(VMSwiftMetadataErrorNotFound,
                       [NSString stringWithFormat:@"module not found: %@", VMSSTrim(moduleName)]);
    }
    return nil;
  }

  NSDictionary *fullMatch = nil;
  NSDictionary *simpleMatch = nil;
  NSUInteger simpleMatchCount = 0;
  NSMutableDictionary *stats = [NSMutableDictionary dictionary];
  NSUInteger modulesScanned = 0;
  NSUInteger modulesWithSwift = 0;
  NSUInteger totalTypesParsed = 0;
  BOOL stopAll = NO;

  for (NSDictionary *module in candidates) {
    if (stopAll) break;
    NSString *moduleNameValue = [module[@"name"] isKindOfClass:[NSString class]] ? module[@"name"] : @"";
    NSError *imageError = nil;
    VMMachOImage *image = [VMMachOImage imageForModuleName:moduleNameValue error:&imageError];
    if (!image) {
      if ([scope isEqualToString:@"explicit"]) {
        if (err) *err = VMSSImageErrorFromImage(imageError, moduleNameValue);
        return nil;
      }
      VMSSBumpStat(stats, @"module_parse_failures");
      continue;
    }
    modulesScanned++;
    if (image.encrypted) VMSSBumpStat(stats, @"encrypted_modules");
    uint64_t minAddr = 0, maxAddr = 0;
    VMSSImageBounds(image, &minAddr, &maxAddr);
    NSDictionary *section = [image sectionWithName:@"__swift5_types" segment:nil];
    if (!section) continue;
    uint64_t sectionAddr = [section[@"address"] unsignedLongLongValue];
    uint64_t sectionSize = [section[@"size"] unsignedLongLongValue];
    if (sectionAddr < minAddr || sectionAddr >= maxAddr || sectionSize < 4) continue;
    modulesWithSwift++;
    NSUInteger entriesInModule = (NSUInteger)(sectionSize / 4);
    if (entriesInModule > kVMSSMaxEntriesPerModule) entriesInModule = kVMSSMaxEntriesPerModule;
    NSUInteger entriesRead = 0;
    while (entriesRead < entriesInModule && !stopAll) {
      if (totalTypesParsed >= kVMSSMaxTotalTypes) {
        VMSSBumpStat(stats, @"total_type_scan_limit_reached");
        break;
      }
      NSUInteger remainingModule = entriesInModule - entriesRead;
      NSUInteger remainingTotal = kVMSSMaxTotalTypes - totalTypesParsed;
      NSUInteger chunkEntries = MIN(kVMSSChunkEntries, MIN(remainingModule, remainingTotal));
      if (chunkEntries == 0) break;
      NSData *chunk = [adapter readRawMemoryAt:sectionAddr + (uint64_t)entriesRead * 4
                                        length:chunkEntries * 4
                                         error:NULL];
      if (!chunk || chunk.length != chunkEntries * 4) {
        VMSSBumpStat(stats, @"swift_section_read_failures");
        break;
      }
      const uint8_t *bytes = (const uint8_t *)chunk.bytes;
      for (NSUInteger i = 0; i < chunkEntries; i++) {
        uint64_t entryAddr = sectionAddr + (uint64_t)(entriesRead + i) * 4;
        int32_t rel = 0;
        memcpy(&rel, bytes + i * 4, 4);
        if (rel == 0) {
          VMSSBumpStat(stats, @"invalid_descriptors");
          continue;
        }
        int64_t descTarget = (int64_t)entryAddr + (int64_t)rel;
        if (descTarget <= 0) {
          VMSSBumpStat(stats, @"invalid_descriptors");
          continue;
        }
        totalTypesParsed++;
        NSDictionary *desc = VMSSParseDescriptor(adapter, (uint64_t)descTarget, minAddr, maxAddr, stats);
        if (!desc) continue;
        NSString *mangled = desc[@"name"];
        NSString *display = desc[@"display_name"];
        BOOL full = NO;
        if ([wanted isEqualToString:mangled] || [wanted isEqualToString:display]) {
          full = YES;
        } else if ([mangled hasPrefix:@"_"] && [wanted isEqualToString:[mangled substringFromIndex:1]]) {
          full = YES;
        } else if ([wanted hasPrefix:@"_"] && wanted.length > 1) {
          NSString *stripped = [wanted substringFromIndex:1];
          if ([stripped isEqualToString:mangled] || [stripped isEqualToString:display]) full = YES;
        }
        if (full) {
          fullMatch = @{
            @"desc" : desc,
            @"module" : image.moduleName ?: moduleNameValue,
            @"match_mode" : @"full",
          };
          stopAll = YES;
          break;
        }
        NSString *simple = display;
        NSRange lastDot = [display rangeOfString:@"." options:NSBackwardsSearch];
        if (lastDot.location != NSNotFound && lastDot.location + 1 < display.length) {
          simple = [display substringFromIndex:lastDot.location + 1];
        }
        if ([wanted isEqualToString:simple] ||
            [wanted caseInsensitiveCompare:simple] == NSOrderedSame) {
          simpleMatchCount++;
          if (!simpleMatch) {
            simpleMatch = @{
              @"desc" : desc,
              @"module" : image.moduleName ?: moduleNameValue,
              @"match_mode" : @"simple_name",
            };
          }
        }
      }
      entriesRead += chunkEntries;
      if (totalTypesParsed >= kVMSSMaxTotalTypes) {
        VMSSBumpStat(stats, @"total_type_scan_limit_reached");
        break;
      }
    }
  }

  NSDictionary *chosen = fullMatch ?: simpleMatch;
  if (!chosen) {
    if (err) {
      NSMutableString *detail = [NSMutableString stringWithFormat:
        @"Swift type '%@' not found (scope=%@, types_scanned=%lu)",
        wanted, scope ?: @"", (unsigned long)totalTypesParsed];
      if (candidates.count > 0 && modulesWithSwift == 0) {
        [detail appendString:@"; no __swift5_types section found in scanned modules"];
      }
      *err = VMSSError(VMSwiftMetadataErrorNotFound, [detail copy]);
    }
    return nil;
  }

  NSDictionary *desc = chosen[@"desc"];
  uint64_t fieldsAddr = [desc[@"fields_addr"] unsignedLongLongValue];
  uint64_t minAddr = [desc[@"min_addr"] unsignedLongLongValue];
  uint64_t maxAddr = [desc[@"max_addr"] unsignedLongLongValue];
  NSDictionary *fieldsResult = VMSSParseFields(adapter, fieldsAddr, minAddr, maxAddr, stats);
  NSArray<NSDictionary *> *fields = fieldsResult[@"fields"] ?: @[];
  BOOL partial = [fieldsResult[@"partial"] boolValue];

  NSMutableArray<NSString *> *notes = [NSMutableArray array];
  NSString *fieldsNote = fieldsResult[@"note"];
  if ([fieldsNote isKindOfClass:[NSString class]] && fieldsNote.length > 0) [notes addObject:fieldsNote];
  [notes addObject:@"methods are not available from Swift type metadata"];
  if (!fullMatch && simpleMatchCount > 1) {
    [notes addObject:[NSString stringWithFormat:@"%lu types matched simple name; returned first (pass full mangled/demangled name or moduleName)",
                                                (unsigned long)simpleMatchCount]];
  }
  if (systemSkipped) [notes addObject:@"system modules skipped; pass moduleName to search a specific system module"];

  NSMutableDictionary *out = [@{
    @"type" : desc[@"name"] ?: wanted,
    @"name" : desc[@"name"] ?: wanted,
    @"display_name" : desc[@"display_name"] ?: wanted,
    @"demangled" : desc[@"demangled"] ?: @NO,
    @"module" : chosen[@"module"] ?: @"",
    @"swift_module" : desc[@"swift_module"] ?: @"",
    @"kind" : desc[@"kind"] ?: @"",
    @"address" : VMSSHex([desc[@"address"] unsignedLongLongValue]),
    @"match_mode" : chosen[@"match_mode"] ?: @"full",
    @"ambiguous" : @(!fullMatch && simpleMatchCount > 1),
    @"fields" : fields,
    @"field_count" : @(fields.count),
    @"fields_available" : fieldsResult[@"fields_available"] ?: @NO,
    @"methods" : @[],
    @"method_count" : @0,
    @"methods_available" : @NO,
    @"partial" : @(partial),
    @"types_scanned" : @(totalTypesParsed),
    @"modules_scanned" : @(modulesScanned),
    @"stats" : [stats copy],
    @"demangler_available" : @(VMSSDemangleFunction() != NULL),
  } mutableCopy];
  if (notes.count > 0) out[@"note"] = [notes componentsJoinedByString:@"; "];
  return [out copy];
}

@end
