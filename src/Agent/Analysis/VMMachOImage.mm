#import "VMMachOImage.h"

#import "../VMCoreAdapter.h"

#include <mach-o/loader.h>
#include <stdlib.h>
#include <string.h>

NSString *const VMMachOImageErrorDomain = @"com.vanson.mod.agent.machoimage";

static const NSUInteger kVMMachOMaxLoadCommandsBytes = 8u * 1024u * 1024u;
static const NSUInteger kVMMachOMaxFunctionStartsBytes = 4u * 1024u * 1024u;
static const NSUInteger kVMMachOMaxPrologueScanBytes = 32u * 1024u * 1024u;
static const NSUInteger kVMMachOPrologueChunkBytes = 256u * 1024u;
static const NSUInteger kVMMachOMaxFunctionEntries = 2000;

static NSError *VMMachOError(VMMachOImageErrorCode code, NSString *message) {
  return [NSError errorWithDomain:VMMachOImageErrorDomain
                             code:code
                         userInfo:@{NSLocalizedDescriptionKey : message ?: @"Mach-O error"}];
}

static BOOL VMMachOParseHexAddress(id raw, uint64_t *out) {
  if ([raw isKindOfClass:[NSNumber class]]) {
    if (out) *out = [(NSNumber *)raw unsignedLongLongValue];
    return YES;
  }
  if (![raw isKindOfClass:[NSString class]]) return NO;
  NSString *text = [(NSString *)raw stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
  if (text.length == 0) return NO;
  const char *cstr = text.UTF8String;
  char *end = NULL;
  unsigned long long value = strtoull(cstr, &end, 0);
  if (end == cstr || (end && *end != '\0')) return NO;
  if (out) *out = (uint64_t)value;
  return YES;
}

static NSString *VMMachOHexString(uint64_t value) {
  return [NSString stringWithFormat:@"0x%llx", (unsigned long long)value];
}

static NSString *VMMachOFixedName(const char *name, size_t maxLen) {
  size_t len = 0;
  while (len < maxLen && name[len] != '\0') len++;
  return [[NSString alloc] initWithBytes:name length:len encoding:NSUTF8StringEncoding] ?: @"";
}

/// 与现有反汇编器一致的 ARM64 函数 prologue 模式（仅在本模块内用于回退扫描）。
static BOOL VMMachOIsARM64Prologue(uint32_t insn) {
  if ((insn & 0xFFE07FFFu) == 0xA9807BFDu) return YES;  // STP X29, X30, [SP, #-imm]!
  if ((insn & 0xFFC07FFFu) == 0xA9007BFDu) return YES;  // STP X29, X30, [SP, #imm]
  if ((insn & 0xFF0003FFu) == 0xD10003FFu) return YES;  // SUB SP, SP, #imm
  if (insn == 0xD503237Fu) return YES;                  // PACIBSP
  return NO;
}

@interface VMMachOImage ()
@property (nonatomic, copy, readwrite) NSString *moduleName;
@property (nonatomic, copy, readwrite) NSString *modulePath;
@property (nonatomic, assign, readwrite) uint64_t loadAddress;
@property (nonatomic, assign, readwrite) uint64_t textAddress;
@property (nonatomic, assign, readwrite) uint64_t textSize;
@property (nonatomic, assign, readwrite) uint64_t textVMAddress;
@property (nonatomic, assign, readwrite) uint64_t textFileOffset;
@property (nonatomic, assign, readwrite) BOOL encrypted;
@property (nonatomic, assign, readwrite) BOOL hasFunctionStarts;
@property (nonatomic, assign, readwrite) uint64_t functionStartsAddress;
@property (nonatomic, assign, readwrite) uint32_t functionStartsSize;
@property (nonatomic, strong, readwrite) NSArray<NSDictionary *> *sections;
@property (nonatomic, strong) NSArray<NSDictionary *> *segments;
@property (nonatomic, assign) uint64_t slide;
- (BOOL)vm_loadMetadataWithAdapter:(VMCoreAdapter *)adapter error:(NSError **)err;
- (uint64_t)vm_runtimeAddressForFileOffset:(uint64_t)fileOffset;
@end

@implementation VMMachOImage

+ (nullable instancetype)imageForModuleName:(nullable NSString *)moduleName error:(NSError **)err {
  VMCoreAdapter *adapter = [VMCoreAdapter shared];
  NSDictionary *snapshot = [adapter listModulesWithError:err];
  if (!snapshot) return nil;
  NSArray<NSDictionary *> *modules = [snapshot[@"modules"] isKindOfClass:[NSArray class]] ? snapshot[@"modules"] : @[];
  if (modules.count == 0) {
    if (err) *err = VMMachOError(VMMachOImageErrorNotFound, @"no loaded modules available");
    return nil;
  }

  NSDictionary *selected = nil;
  NSString *wanted = [moduleName isKindOfClass:[NSString class]]
                         ? [moduleName stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]]
                         : @"";
  if (wanted.length > 0) {
    NSString *wantedLast = [wanted lastPathComponent];
    for (NSDictionary *module in modules) {
      NSString *name = [module[@"name"] isKindOfClass:[NSString class]] ? module[@"name"] : @"";
      NSString *path = [module[@"path"] isKindOfClass:[NSString class]] ? module[@"path"] : @"";
      if ([name isEqualToString:wanted] || [path isEqualToString:wanted] ||
          [[path lastPathComponent] isEqualToString:wanted] || [name isEqualToString:wantedLast]) {
        selected = module;
        break;
      }
    }
    if (!selected) {
      for (NSDictionary *module in modules) {
        NSString *name = [module[@"name"] isKindOfClass:[NSString class]] ? module[@"name"] : @"";
        NSString *path = [module[@"path"] isKindOfClass:[NSString class]] ? module[@"path"] : @"";
        if ([name caseInsensitiveCompare:wanted] == NSOrderedSame ||
            [[path lastPathComponent] caseInsensitiveCompare:wanted] == NSOrderedSame) {
          selected = module;
          break;
        }
      }
    }
    if (!selected) {
      if (err) {
        *err = VMMachOError(VMMachOImageErrorNotFound,
                            [NSString stringWithFormat:@"module not found: %@", wanted]);
      }
      return nil;
    }
  } else {
    NSDictionary *context = [adapter processContextWithError:NULL];
    NSString *mainBase = [context[@"main_module_base"] isKindOfClass:[NSString class]] ? context[@"main_module_base"] : @"";
    if (mainBase.length > 0) {
      for (NSDictionary *module in modules) {
        NSString *base = [module[@"base"] isKindOfClass:[NSString class]] ? module[@"base"] : @"";
        if ([base caseInsensitiveCompare:mainBase] == NSOrderedSame) {
          selected = module;
          break;
        }
      }
    }
    if (!selected) selected = modules.firstObject;
  }

  uint64_t loadAddress = 0;
  if (!VMMachOParseHexAddress(selected[@"base"], &loadAddress) || loadAddress == 0) {
    if (err) *err = VMMachOError(VMMachOImageErrorInvalidImage, @"invalid module base address");
    return nil;
  }

  VMMachOImage *image = [[VMMachOImage alloc] init];
  image.moduleName = [selected[@"name"] isKindOfClass:[NSString class]] ? selected[@"name"] : @"";
  image.modulePath = [selected[@"path"] isKindOfClass:[NSString class]] ? selected[@"path"] : @"";
  image.loadAddress = loadAddress;
  if (![image vm_loadMetadataWithAdapter:adapter error:err]) return nil;
  return image;
}

- (BOOL)vm_loadMetadataWithAdapter:(VMCoreAdapter *)adapter error:(NSError **)err {
  NSData *headerData = [adapter readRawMemoryAt:self.loadAddress
                                          length:sizeof(struct mach_header_64)
                                           error:err];
  if (!headerData) return NO;
  if (headerData.length != sizeof(struct mach_header_64)) {
    if (err) *err = VMMachOError(VMMachOImageErrorInvalidImage, @"short Mach-O header read");
    return NO;
  }
  struct mach_header_64 header;
  memcpy(&header, headerData.bytes, sizeof(header));
  if (header.magic != MH_MAGIC_64) {
    if (err) *err = VMMachOError(VMMachOImageErrorInvalidImage,
                                 [NSString stringWithFormat:@"unsupported Mach-O magic 0x%x (expected MH_MAGIC_64)",
                                                            header.magic]);
    return NO;
  }
  if (header.ncmds == 0 || header.sizeofcmds < sizeof(struct load_command) ||
      header.sizeofcmds > kVMMachOMaxLoadCommandsBytes) {
    if (err) *err = VMMachOError(VMMachOImageErrorInvalidImage, @"invalid Mach-O load command table size");
    return NO;
  }
  NSData *cmdsData = [adapter readRawMemoryAt:self.loadAddress + sizeof(struct mach_header_64)
                                        length:header.sizeofcmds
                                         error:err];
  if (!cmdsData) return NO;
  if (cmdsData.length != header.sizeofcmds) {
    if (err) *err = VMMachOError(VMMachOImageErrorEngineFailure, @"short Mach-O load commands read");
    return NO;
  }

  const uint8_t *bytes = (const uint8_t *)cmdsData.bytes;
  NSUInteger cursor = 0;
  NSMutableArray<NSDictionary *> *segments = [NSMutableArray array];
  NSMutableArray<NSDictionary *> *rawSections = [NSMutableArray array];
  BOOL foundText = NO;
  BOOL foundFunctionStarts = NO;
  uint64_t functionStartsDataOffset = 0;
  uint32_t functionStartsSize = 0;
  BOOL encrypted = NO;

  for (uint32_t index = 0; index < header.ncmds; index++) {
    if (cursor + sizeof(struct load_command) > cmdsData.length) {
      if (err) *err = VMMachOError(VMMachOImageErrorInvalidImage, @"truncated load command header");
      return NO;
    }
    struct load_command lc;
    memcpy(&lc, bytes + cursor, sizeof(lc));
    if (lc.cmdsize < sizeof(struct load_command) || cursor + lc.cmdsize > cmdsData.length) {
      if (err) *err = VMMachOError(VMMachOImageErrorInvalidImage, @"invalid load command size");
      return NO;
    }
    const uint8_t *cmdBytes = bytes + cursor;
    if (lc.cmd == LC_SEGMENT_64) {
      if (lc.cmdsize < sizeof(struct segment_command_64)) {
        if (err) *err = VMMachOError(VMMachOImageErrorInvalidImage, @"truncated LC_SEGMENT_64");
        return NO;
      }
      struct segment_command_64 seg;
      memcpy(&seg, cmdBytes, sizeof(seg));
      NSString *segName = VMMachOFixedName(seg.segname, sizeof(seg.segname));
      NSUInteger sectionBytes = (NSUInteger)seg.nsects * sizeof(struct section_64);
      if (sizeof(struct segment_command_64) + sectionBytes > lc.cmdsize) {
        if (err) *err = VMMachOError(VMMachOImageErrorInvalidImage, @"section table exceeds LC_SEGMENT_64 size");
        return NO;
      }
      [segments addObject:@{
        @"name" : segName,
        @"vmaddr" : @(seg.vmaddr),
        @"vmsize" : @(seg.vmsize),
        @"fileoff" : @(seg.fileoff),
        @"filesize" : @(seg.filesize),
      }];
      if ([segName isEqualToString:@"__TEXT"]) {
        foundText = YES;
        self.textVMAddress = seg.vmaddr;
        self.textSize = seg.vmsize;
        self.textFileOffset = seg.fileoff;
      }
      for (uint32_t s = 0; s < seg.nsects; s++) {
        struct section_64 sect;
        memcpy(&sect, cmdBytes + sizeof(struct segment_command_64) + (NSUInteger)s * sizeof(struct section_64),
               sizeof(sect));
        [rawSections addObject:@{
          @"sectname" : VMMachOFixedName(sect.sectname, sizeof(sect.sectname)),
          @"segname" : VMMachOFixedName(sect.segname, sizeof(sect.segname)),
          @"vmaddr" : @(sect.addr),
          @"size" : @(sect.size),
          @"offset" : @(sect.offset),
        }];
      }
    } else if (lc.cmd == LC_FUNCTION_STARTS) {
      if (lc.cmdsize < sizeof(struct linkedit_data_command)) {
        if (err) *err = VMMachOError(VMMachOImageErrorInvalidImage, @"truncated LC_FUNCTION_STARTS");
        return NO;
      }
      struct linkedit_data_command linkedit;
      memcpy(&linkedit, cmdBytes, sizeof(linkedit));
      foundFunctionStarts = YES;
      functionStartsDataOffset = linkedit.dataoff;
      functionStartsSize = linkedit.datasize;
    } else if (lc.cmd == LC_ENCRYPTION_INFO_64 || lc.cmd == LC_ENCRYPTION_INFO) {
      if (lc.cmdsize >= sizeof(struct encryption_info_command_64)) {
        struct encryption_info_command_64 enc;
        memcpy(&enc, cmdBytes, sizeof(enc));
        if (enc.cryptid != 0) encrypted = YES;
      } else if (lc.cmdsize >= sizeof(struct encryption_info_command)) {
        struct encryption_info_command enc;
        memcpy(&enc, cmdBytes, sizeof(enc));
        if (enc.cryptid != 0) encrypted = YES;
      }
    }
    cursor += lc.cmdsize;
  }

  if (!foundText || self.textSize == 0) {
    if (err) *err = VMMachOError(VMMachOImageErrorInvalidImage, @"__TEXT segment not found in Mach-O image");
    return NO;
  }
  self.slide = self.loadAddress - self.textVMAddress;
  self.textAddress = self.textVMAddress + self.slide;
  self.encrypted = encrypted;
  self.segments = [segments copy];

  NSMutableArray<NSDictionary *> *sections = [NSMutableArray arrayWithCapacity:rawSections.count];
  for (NSDictionary *raw in rawSections) {
    uint64_t rawAddress = [raw[@"vmaddr"] unsignedLongLongValue];
    [sections addObject:@{
      @"sectname" : raw[@"sectname"] ?: @"",
      @"segname" : raw[@"segname"] ?: @"",
      @"address" : @(rawAddress + self.slide),
      @"size" : raw[@"size"] ?: @0,
      @"file_offset" : raw[@"offset"] ?: @0,
    }];
  }
  self.sections = [sections copy];

  if (foundFunctionStarts && functionStartsSize > 0) {
    uint64_t runtimeAddress = [self vm_runtimeAddressForFileOffset:functionStartsDataOffset];
    if (runtimeAddress != 0) {
      self.hasFunctionStarts = YES;
      self.functionStartsAddress = runtimeAddress;
      self.functionStartsSize = functionStartsSize;
    }
  }
  return YES;
}

- (uint64_t)vm_runtimeAddressForFileOffset:(uint64_t)fileOffset {
  for (NSDictionary *seg in self.segments) {
    uint64_t fileoff = [seg[@"fileoff"] unsignedLongLongValue];
    uint64_t filesize = [seg[@"filesize"] unsignedLongLongValue];
    if (filesize == 0) continue;
    if (fileOffset >= fileoff && fileOffset < fileoff + filesize) {
      uint64_t vmaddr = [seg[@"vmaddr"] unsignedLongLongValue];
      return vmaddr + self.slide + (fileOffset - fileoff);
    }
  }
  return 0;
}

- (nullable NSDictionary *)sectionWithName:(NSString *)sectname segment:(nullable NSString *)segname {
  for (NSDictionary *section in self.sections) {
    if (![section[@"sectname"] isEqualToString:sectname]) continue;
    if (segname.length > 0 && ![section[@"segname"] isEqualToString:segname]) continue;
    uint64_t address = [section[@"address"] unsignedLongLongValue];
    uint64_t size = [section[@"size"] unsignedLongLongValue];
    return @{
      @"sectname" : section[@"sectname"] ?: @"",
      @"segname" : section[@"segname"] ?: @"",
      @"address" : @(address),
      @"address_hex" : VMMachOHexString(address),
      @"size" : @(size),
      @"file_offset" : section[@"file_offset"] ?: @0,
    };
  }
  return nil;
}

- (nullable NSDictionary *)scanFunctionsWithMaxCount:(NSUInteger)maxCount error:(NSError **)err {
  NSUInteger limit = maxCount == 0 ? 80 : maxCount;
  if (limit > kVMMachOMaxFunctionEntries) limit = kVMMachOMaxFunctionEntries;

  NSMutableDictionary *base = [@{
    @"module" : self.moduleName ?: @"",
    @"module_path" : self.modulePath ?: @"",
    @"load_address" : VMMachOHexString(self.loadAddress),
    @"text_size" : @(self.textSize),
    @"encrypted" : @(self.encrypted),
    @"max_count" : @(limit),
  } mutableCopy];

  if (self.hasFunctionStarts) {
    if (self.functionStartsSize > kVMMachOMaxFunctionStartsBytes) {
      if (err) {
        *err = VMMachOError(VMMachOImageErrorUnsupported,
                            [NSString stringWithFormat:@"LC_FUNCTION_STARTS table too large (%u bytes)",
                                                       self.functionStartsSize]);
      }
      return nil;
    }
    NSData *table = [[VMCoreAdapter shared] readRawMemoryAt:self.functionStartsAddress
                                                     length:self.functionStartsSize
                                                      error:err];
    if (!table) return nil;
    const uint8_t *bytes = (const uint8_t *)table.bytes;
    NSUInteger length = table.length;
    NSUInteger cursor = 0;
    uint64_t accumulated = 0;
    NSMutableArray<NSDictionary *> *functions = [NSMutableArray array];
    BOOL truncated = NO;
    BOOL terminated = NO;
    while (cursor < length) {
      uint64_t delta = 0;
      unsigned shift = 0;
      BOOL ok = NO;
      for (int b = 0; b < 10 && cursor < length; b++) {
        uint8_t byte = bytes[cursor++];
        delta |= ((uint64_t)(byte & 0x7Fu)) << shift;
        shift += 7;
        if ((byte & 0x80u) == 0) {
          ok = YES;
          break;
        }
      }
      if (!ok) break;
      if (delta == 0) {
        terminated = YES;
        break;
      }
      if (functions.count >= limit) {
        truncated = YES;
        break;
      }
      accumulated += delta;
      uint64_t runtimeAddress = self.loadAddress + accumulated;
      [functions addObject:@{
        @"index" : @(functions.count),
        @"address" : VMMachOHexString(runtimeAddress),
        @"offset" : VMMachOHexString(accumulated),
        @"rva" : VMMachOHexString(accumulated),
      }];
    }
    (void)terminated;
    base[@"source"] = @"lc_function_starts";
    base[@"count"] = @(functions.count);
    base[@"truncated"] = @(truncated);
    base[@"functions"] = [functions copy];
    return [base copy];
  }

  if (self.encrypted) {
    base[@"source"] = @"none";
    base[@"count"] = @0;
    base[@"truncated"] = @NO;
    base[@"functions"] = @[];
    base[@"note"] = @"module is encrypted and has no LC_FUNCTION_STARTS; prologue fallback skipped";
    return [base copy];
  }

  // 无 LC_FUNCTION_STARTS：在 __TEXT 上按 prologue 模式回退扫描。
  uint64_t scanSize = MIN(self.textSize, (uint64_t)kVMMachOMaxPrologueScanBytes);
  BOOL scanLimited = scanSize < self.textSize;
  NSMutableArray<NSDictionary *> *functions = [NSMutableArray array];
  BOOL truncated = scanLimited;
  uint64_t offset = 0;
  while (offset + 4 <= scanSize && functions.count < limit) {
    NSUInteger chunkLength = (NSUInteger)MIN((uint64_t)kVMMachOPrologueChunkBytes, scanSize - offset);
    chunkLength &= ~(NSUInteger)3u;
    if (chunkLength < 4) break;
    NSData *chunk = [[VMCoreAdapter shared] readRawMemoryAt:self.textAddress + offset
                                                    length:chunkLength
                                                     error:NULL];
    if (!chunk || chunk.length < 4) {
      if (offset == 0) {
        if (err) *err = VMMachOError(VMMachOImageErrorEngineFailure, @"failed to read __TEXT for prologue scan");
        return nil;
      }
      truncated = YES;
      break;
    }
    const uint8_t *bytes = (const uint8_t *)chunk.bytes;
    NSUInteger bytesLength = chunk.length & ~(NSUInteger)3u;
    for (NSUInteger i = 0; i + 4 <= bytesLength; i += 4) {
      uint32_t insn = 0;
      memcpy(&insn, bytes + i, sizeof(insn));
      if (!VMMachOIsARM64Prologue(insn)) continue;
      if (functions.count >= limit) {
        truncated = YES;
        break;
      }
      uint64_t rva = offset + i;
      [functions addObject:@{
        @"index" : @(functions.count),
        @"address" : VMMachOHexString(self.loadAddress + rva),
        @"offset" : VMMachOHexString(rva),
        @"rva" : VMMachOHexString(rva),
      }];
    }
    if (functions.count >= limit && offset + bytesLength < scanSize) truncated = YES;
    offset += bytesLength;
  }
  base[@"source"] = @"prologue_scan";
  base[@"count"] = @(functions.count);
  base[@"truncated"] = @(truncated);
  base[@"functions"] = [functions copy];
  if (scanLimited) base[@"note"] = @"prologue scan limited to first 32MB of __TEXT";
  return [base copy];
}

@end
