#import "VMARM64CodeAnalyzer.h"

#import "../VMCoreAdapter.h"
#import "VMMachOImage.h"

#include <stdint.h>
#include <stdlib.h>
#include <string.h>

NSString *const VMARM64CodeAnalysisErrorDomain = @"com.vanson.mod.agent.arm64codeanalyzer";

static const NSUInteger kVMAnalyzeDefaultInstructions = 96;
static const NSUInteger kVMAnalyzeMaxInstructions = 180;
static const NSUInteger kVMAnalyzeDisasmChunk = 60;  // VMCoreAdapter disasmAt 上限 64
static const NSUInteger kVMAnalyzeMaxStringXrefs = 64;
static const NSUInteger kVMAnalyzeMaxXrefDecodes = 128;
static const NSUInteger kVMAnalyzeMaxBackScan = 64;
static const NSUInteger kVMXrefMaxStringMatches = 100;
static const NSUInteger kVMXrefMaxXrefs = 200;
static const NSUInteger kVMXrefMaxSlotReads = 128;
static const NSUInteger kVMXrefChunkBytes = 256u * 1024u;
static const uint64_t kVMXrefMaxSectionScanBytes = 16ULL * 1024ULL * 1024ULL;
static const uint64_t kVMXrefMaxTextScanBytes = 32ULL * 1024ULL * 1024ULL;

static NSError *VMCodeError(VMARM64CodeAnalysisErrorCode code, NSString *message) {
  return [NSError errorWithDomain:VMARM64CodeAnalysisErrorDomain
                             code:code
                         userInfo:@{NSLocalizedDescriptionKey : message ?: @"code analysis error"}];
}

static NSString *VMCodeHexString(uint64_t value) {
  return [NSString stringWithFormat:@"0x%llx", (unsigned long long)value];
}

static BOOL VMCodeParseHex(id raw, uint64_t *out) {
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

static int64_t VMCodeSignExtend(uint64_t value, unsigned bits) {
  uint64_t sign = 1ULL << (bits - 1);
  return (int64_t)((value ^ sign) - sign);
}

static BOOL VMCodeHexNibble(unichar c, uint8_t *out) {
  if (c >= '0' && c <= '9') { *out = (uint8_t)(c - '0'); return YES; }
  if (c >= 'A' && c <= 'F') { *out = (uint8_t)(c - 'A' + 10); return YES; }
  if (c >= 'a' && c <= 'f') { *out = (uint8_t)(c - 'a' + 10); return YES; }
  return NO;
}

/// 解析反汇编行 `hex`（内存字节序，如 FD7BBFA9）为 little-endian uint32。
static BOOL VMCodeDecodeHexWord(NSString *hex, uint32_t *out) {
  if (![hex isKindOfClass:[NSString class]] || hex.length != 8) return NO;
  uint8_t bytes[4] = {0};
  for (int i = 0; i < 4; i++) {
    uint8_t hi = 0, lo = 0;
    if (!VMCodeHexNibble([hex characterAtIndex:(NSUInteger)i * 2], &hi) ||
        !VMCodeHexNibble([hex characterAtIndex:(NSUInteger)i * 2 + 1], &lo)) {
      return NO;
    }
    bytes[i] = (uint8_t)((hi << 4) | lo);
  }
  if (out) {
    *out = (uint32_t)bytes[0] | ((uint32_t)bytes[1] << 8) |
           ((uint32_t)bytes[2] << 16) | ((uint32_t)bytes[3] << 24);
  }
  return YES;
}

static BOOL VMCodeIsPrologue(uint32_t insn) {
  if ((insn & 0xFFE07FFFu) == 0xA9807BFDu) return YES;
  if ((insn & 0xFFC07FFFu) == 0xA9007BFDu) return YES;
  if ((insn & 0xFF0003FFu) == 0xD10003FFu) return YES;
  if (insn == 0xD503237Fu) return YES;
  return NO;
}

static BOOL VMCodeDecodeADRP(uint32_t insn, uint64_t pc, uint32_t *rdOut, uint64_t *pageOut) {
  if ((insn & 0x9F000000u) != 0x90000000u) return NO;
  uint32_t rd = insn & 0x1Fu;
  uint64_t immlo = (insn >> 29) & 0x3u;
  uint64_t immhi = (insn >> 5) & 0x7FFFFu;
  int64_t imm = VMCodeSignExtend((immhi << 2) | immlo, 21) << 12;
  if (rdOut) *rdOut = rd;
  if (pageOut) *pageOut = (pc & ~0xFFFULL) + (uint64_t)imm;
  return YES;
}

static BOOL VMCodeDecodeADDImmediate64(uint32_t insn, uint32_t *rdOut, uint32_t *rnOut, uint64_t *immOut) {
  if ((insn & 0x7F800000u) != 0x11000000u) return NO;  // ADD (immediate), S=0
  if (((insn >> 31) & 0x1u) == 0) return NO;            // 仅 64 位地址运算用于 xref
  uint32_t rd = insn & 0x1Fu;
  uint32_t rn = (insn >> 5) & 0x1Fu;
  uint64_t imm12 = (insn >> 10) & 0xFFFu;
  BOOL shift = ((insn >> 22) & 0x1u) != 0;
  if (rdOut) *rdOut = rd;
  if (rnOut) *rnOut = rn;
  if (immOut) *immOut = imm12 << (shift ? 12 : 0);
  return YES;
}

static BOOL VMCodeDecodeLDRImmediate64(uint32_t insn, uint32_t *rtOut, uint32_t *rnOut, uint64_t *offsetOut) {
  if ((insn & 0xFFC00000u) != 0xF9400000u) return NO;  // LDR Xt, [Xn, #uimm]
  uint32_t rt = insn & 0x1Fu;
  uint32_t rn = (insn >> 5) & 0x1Fu;
  uint64_t imm12 = (insn >> 10) & 0xFFFu;
  if (rtOut) *rtOut = rt;
  if (rnOut) *rnOut = rn;
  if (offsetOut) *offsetOut = imm12 * 8ULL;
  return YES;
}

static BOOL VMCodeExtractHexTarget(NSString *mnemonic, uint64_t *out) {
  NSRange marker = [mnemonic rangeOfString:@"0x" options:NSBackwardsSearch];
  if (marker.location == NSNotFound) return NO;
  NSUInteger start = marker.location + 2;
  if (start >= mnemonic.length) return NO;
  NSMutableString *hex = [NSMutableString string];
  for (NSUInteger i = start; i < mnemonic.length; i++) {
    uint8_t nibble = 0;
    if (!VMCodeHexNibble([mnemonic characterAtIndex:i], &nibble)) break;
    [hex appendFormat:@"%c", [mnemonic characterAtIndex:i]];
  }
  if (hex.length == 0) return NO;
  const char *cstr = hex.UTF8String;
  char *end = NULL;
  unsigned long long value = strtoull(cstr, &end, 16);
  if (end == cstr || (end && *end != '\0')) return NO;
  if (out) *out = (uint64_t)value;
  return YES;
}

static BOOL VMCodeIsPrintableByte(uint8_t byte) {
  return byte >= 0x20 && byte <= 0x7E;
}

/// 从目标地址读取 C 字符串（要求 64 字节内以 NUL 结束且至少 2 个可打印 ASCII 字符）。
static NSString *VMCodeReadShortCString(VMCoreAdapter *adapter, uint64_t address) {
  if (address == 0) return nil;
  NSData *data = [adapter readRawMemoryAt:address length:64 error:NULL];
  if (!data || data.length < 2) return nil;
  const uint8_t *bytes = (const uint8_t *)data.bytes;
  NSUInteger nul = NSNotFound;
  for (NSUInteger i = 0; i < data.length; i++) {
    if (bytes[i] == 0) { nul = i; break; }
    if (!VMCodeIsPrintableByte(bytes[i])) return nil;
  }
  if (nul == NSNotFound || nul < 2) return nil;
  return [[NSString alloc] initWithBytes:bytes length:nul encoding:NSUTF8StringEncoding];
}

static void VMCodeAppendUniqueXref(NSMutableArray<NSDictionary *> *xrefs,
                                   uint64_t codeAddress,
                                   uint64_t moduleBase,
                                   NSString *kind,
                                   uint64_t stringAddress,
                                   NSString *string,
                                   uint64_t slotAddress,
                                   BOOL *truncated) {
  for (NSDictionary *existing in xrefs) {
    if ([existing[@"kind"] isEqualToString:kind] &&
        [existing[@"string"] isEqualToString:(string ?: @"")] &&
        [existing[@"code_address"] isEqualToString:VMCodeHexString(codeAddress)]) {
      return;
    }
  }
  if (xrefs.count >= kVMAnalyzeMaxStringXrefs) {
    if (truncated) *truncated = YES;
    return;
  }
  NSMutableDictionary *entry = [@{
    @"code_address" : VMCodeHexString(codeAddress),
    @"module_offset" : VMCodeHexString(moduleBase != 0 && codeAddress >= moduleBase ? codeAddress - moduleBase : codeAddress),
    @"kind" : kind ?: @"",
    @"string_address" : VMCodeHexString(stringAddress),
    @"string" : string ?: @"",
  } mutableCopy];
  if (slotAddress != 0) entry[@"slot_address"] = VMCodeHexString(slotAddress);
  [xrefs addObject:[entry copy]];
}

@implementation VMARM64CodeAnalyzer

#pragma mark - analyze_arm64_function

+ (nullable NSDictionary *)analyzeFunctionAtAddress:(uint64_t)address
                                    maxInstructions:(NSUInteger)maxInstructions
                                              error:(NSError **)err {
  if (address == 0) {
    if (err) *err = VMCodeError(VMARM64CodeAnalysisErrorInvalidArgument, @"address must be non-zero");
    return nil;
  }
  NSUInteger limit = maxInstructions == 0 ? kVMAnalyzeDefaultInstructions : maxInstructions;
  if (limit > kVMAnalyzeMaxInstructions) limit = kVMAnalyzeMaxInstructions;

  VMCoreAdapter *adapter = [VMCoreAdapter shared];
  NSDictionary *moduleInfo = [adapter moduleForAddress:address error:NULL];
  NSString *moduleName = [moduleInfo[@"module"] isKindOfClass:[NSString class]] ? moduleInfo[@"module"] : @"";
  uint64_t moduleBase = 0;
  if (!VMCodeParseHex(moduleInfo[@"base"], &moduleBase)) moduleBase = 0;

  // 向后最多 64 条指令寻找 prologue，确定函数起点；找不到则从 address 开始。
  // 若已解析到模块基址，扫描范围不越过模块基址。
  uint64_t functionStart = address;
  uint64_t lowestAddress = (moduleBase != 0 && address >= moduleBase) ? moduleBase : 0;
  uint64_t availableBytes = address - lowestAddress;
  NSUInteger backCount = (NSUInteger)MIN((uint64_t)kVMAnalyzeMaxBackScan, availableBytes / 4 + 1);
  if (backCount > 0) {
    uint64_t scanStart = address - (uint64_t)(backCount - 1) * 4;
    NSUInteger scanLength = backCount * 4;
    NSData *backData = [adapter readRawMemoryAt:scanStart length:scanLength error:NULL];
    if (backData.length == scanLength) {
      const uint8_t *bytes = (const uint8_t *)backData.bytes;
      for (NSInteger i = (NSInteger)backCount - 1; i >= 0; i--) {
        uint32_t insn = 0;
        memcpy(&insn, bytes + (NSUInteger)i * 4, sizeof(insn));
        if (VMCodeIsPrologue(insn)) {
          functionStart = scanStart + (uint64_t)i * 4;
          break;
        }
      }
    }
  }
  if (functionStart < address && (address - functionStart) / 4 >= limit) {
    functionStart = address;  // 避免函数起点过远导致 address 不在窗口内
  }

  NSMutableArray<NSDictionary *> *instructions = [NSMutableArray array];
  NSMutableArray<NSDictionary *> *prologueLines = [NSMutableArray array];
  NSMutableArray<NSDictionary *> *calls = [NSMutableArray array];
  NSMutableArray<NSDictionary *> *branches = [NSMutableArray array];
  NSMutableArray<NSDictionary *> *returns = [NSMutableArray array];
  NSMutableArray<NSDictionary *> *undecoded = [NSMutableArray array];
  NSMutableArray<NSDictionary *> *stringXrefs = [NSMutableArray array];
  NSMutableDictionary<NSNumber *, NSDictionary *> *adrpPages = [NSMutableDictionary dictionary];

  NSUInteger undecodedCount = 0;
  NSUInteger decodedADRP = 0;
  NSUInteger decodedADD = 0;
  NSUInteger decodedLDR = 0;
  NSUInteger slotReadAttempts = 0;
  BOOL stringXrefsTruncated = NO;
  NSString *functionEnd = @"";
  BOOL reachedReturn = NO;

  NSUInteger collected = 0;
  while (collected < limit && !reachedReturn) {
    NSUInteger chunk = MIN(kVMAnalyzeDisasmChunk, limit - collected);
    uint64_t chunkPC = functionStart + (uint64_t)collected * 4;
    NSError *disasmError = nil;
    NSDictionary *disasm = [adapter disasmAt:chunkPC count:(int)chunk error:&disasmError];
    if (!disasm) {
      if (collected == 0) {
        if (err) *err = disasmError ?: VMCodeError(VMARM64CodeAnalysisErrorEngineFailure, @"disassembly failed");
        return nil;
      }
      break;
    }
    NSArray<NSDictionary *> *lines = [disasm[@"lines"] isKindOfClass:[NSArray class]] ? disasm[@"lines"] : @[];
    if (lines.count == 0) break;

    for (NSDictionary *line in lines) {
      if (collected >= limit || reachedReturn) break;
      NSUInteger lineIndex = collected;
      collected++;

      uint64_t pc = 0;
      if (!VMCodeParseHex(line[@"address"], &pc)) pc = functionStart + (uint64_t)lineIndex * 4;
      uint64_t rva = moduleBase != 0 && pc >= moduleBase ? pc - moduleBase : pc;
      NSString *hex = [line[@"hex"] isKindOfClass:[NSString class]] ? line[@"hex"] : @"";
      NSString *rawMnemonic = [line[@"mnemonic"] isKindOfClass:[NSString class]] ? line[@"mnemonic"] : @"";
      NSString *mnemonic = [rawMnemonic stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
      uint64_t instructionOffset = functionStart <= pc ? pc - functionStart : 0;

      NSDictionary *entry = @{
        @"index" : @(lineIndex),
        @"address" : VMCodeHexString(pc),
        @"module_offset" : VMCodeHexString(rva),
        @"function_offset" : VMCodeHexString(instructionOffset),
        @"hex" : hex,
        @"mnemonic" : mnemonic,
      };
      [instructions addObject:entry];

      uint32_t insn = 0;
      BOOL hasWord = VMCodeDecodeHexWord(hex, &insn);
      BOOL isUndecoded = mnemonic.length == 0 || [mnemonic isEqualToString:@"???"] ||
                         [mnemonic hasPrefix:@".inst"] || [mnemonic hasPrefix:@"??"];
      if (hasWord && VMCodeIsPrologue(insn) && prologueLines.count < 8) {
        [prologueLines addObject:@{@"address" : VMCodeHexString(pc),
                                   @"module_offset" : VMCodeHexString(rva),
                                   @"hex" : hex,
                                   @"mnemonic" : mnemonic}];
      }
      if (isUndecoded) {
        undecodedCount++;
        if (undecoded.count < 20) {
          [undecoded addObject:@{@"address" : VMCodeHexString(pc), @"hex" : hex, @"mnemonic" : mnemonic}];
        }
      } else {
        // 调用
        if ([mnemonic hasPrefix:@"BL "] || [mnemonic hasPrefix:@"BLR "]) {
          if ([mnemonic hasPrefix:@"BL "]) {
            uint64_t target = 0;
            if (VMCodeExtractHexTarget(mnemonic, &target)) {
              [calls addObject:@{@"address" : VMCodeHexString(pc),
                                 @"module_offset" : VMCodeHexString(rva),
                                 @"type" : @"bl",
                                 @"mnemonic" : mnemonic,
                                 @"target" : VMCodeHexString(target)}];
            }
          } else {
            NSString *reg = [[mnemonic substringFromIndex:4] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
            [calls addObject:@{@"address" : VMCodeHexString(pc),
                               @"module_offset" : VMCodeHexString(rva),
                               @"type" : @"blr",
                               @"mnemonic" : mnemonic,
                               @"register" : reg ?: @""}];
          }
        } else if ([mnemonic hasPrefix:@"B "] || [mnemonic hasPrefix:@"B."] ||
                   [mnemonic hasPrefix:@"CBZ "] || [mnemonic hasPrefix:@"CBNZ "] ||
                   [mnemonic hasPrefix:@"TBZ "] || [mnemonic hasPrefix:@"TBNZ "] ||
                   [mnemonic hasPrefix:@"BR "]) {
          NSMutableDictionary *branch = [@{
            @"address" : VMCodeHexString(pc),
            @"module_offset" : VMCodeHexString(rva),
            @"mnemonic" : mnemonic,
          } mutableCopy];
          uint64_t target = 0;
          if (VMCodeExtractHexTarget(mnemonic, &target)) branch[@"target"] = VMCodeHexString(target);
          if ([mnemonic hasPrefix:@"BR "]) {
            branch[@"type"] = @"indirect";
            branch[@"register"] = [[mnemonic substringFromIndex:3] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]] ?: @"";
          } else if ([mnemonic hasPrefix:@"B."]) {
            branch[@"type"] = @"conditional";
          } else if ([mnemonic hasPrefix:@"B "]) {
            branch[@"type"] = @"unconditional";
          } else {
            branch[@"type"] = @"compare_test";
          }
          [branches addObject:[branch copy]];
        } else if ([mnemonic isEqualToString:@"RET"] || [mnemonic hasPrefix:@"RET "]) {
          [returns addObject:@{@"address" : VMCodeHexString(pc),
                               @"module_offset" : VMCodeHexString(rva),
                               @"mnemonic" : mnemonic}];
          if (pc >= address) {
            functionEnd = VMCodeHexString(pc);
            reachedReturn = YES;
          }
        }
      }

      if (hasWord && !isUndecoded) {
        uint32_t adrpRd = 0;
        uint64_t adrpPage = 0;
        if (VMCodeDecodeADRP(insn, pc, &adrpRd, &adrpPage)) {
          decodedADRP++;
          adrpPages[@(adrpRd)] = @{@"page" : @(adrpPage), @"index" : @(lineIndex)};
        } else {
          uint32_t rd = 0, rn = 0;
          uint64_t imm = 0;
          if (VMCodeDecodeADDImmediate64(insn, &rd, &rn, &imm)) {
            (void)rd;
            decodedADD++;
            NSDictionary *pageEntry = adrpPages[@(rn)];
            if (pageEntry) {
              NSUInteger adrpIndex = [pageEntry[@"index"] unsignedIntegerValue];
              if (lineIndex > adrpIndex && lineIndex - adrpIndex <= 8) {
                uint64_t target = [pageEntry[@"page"] unsignedLongLongValue] + imm;
                NSString *string = VMCodeReadShortCString(adapter, target);
                if (string.length > 0) {
                  VMCodeAppendUniqueXref(stringXrefs, pc, moduleBase, @"ADRP+ADD", target, string, 0, &stringXrefsTruncated);
                }
              }
            }
          }
          uint32_t rt = 0;
          uint64_t ldrOffset = 0;
          if (VMCodeDecodeLDRImmediate64(insn, &rt, &rn, &ldrOffset)) {
            (void)rt;
            decodedLDR++;
            NSDictionary *pageEntry = adrpPages[@(rn)];
            if (pageEntry) {
              NSUInteger adrpIndex = [pageEntry[@"index"] unsignedIntegerValue];
              if (lineIndex > adrpIndex && lineIndex - adrpIndex <= 8 && slotReadAttempts < kVMAnalyzeMaxXrefDecodes) {
                slotReadAttempts++;
                uint64_t slotAddress = [pageEntry[@"page"] unsignedLongLongValue] + ldrOffset;
                NSData *slotData = [adapter readRawMemoryAt:slotAddress length:8 error:NULL];
                if (slotData.length == 8) {
                  uint64_t pointer = 0;
                  memcpy(&pointer, slotData.bytes, sizeof(pointer));
                  NSString *string = VMCodeReadShortCString(adapter, pointer);
                  if (string.length > 0) {
                    VMCodeAppendUniqueXref(stringXrefs, pc, moduleBase, @"ADRP+LDR", pointer, string, slotAddress, &stringXrefsTruncated);
                  }
                }
              }
            }
          }
        }
      }
    }
    if (lines.count < chunk) break;
  }

  return @{
    @"address" : VMCodeHexString(address),
    @"function_start" : VMCodeHexString(functionStart),
    @"function_end" : functionEnd,
    @"module" : moduleName ?: @"",
    @"module_base" : VMCodeHexString(moduleBase),
    @"module_offset" : VMCodeHexString(moduleBase != 0 && address >= moduleBase ? address - moduleBase : address),
    @"max_instructions" : @(limit),
    @"instruction_count" : @(instructions.count),
    @"instructions" : [instructions copy],
    @"prologue" : [prologueLines copy],
    @"calls" : [calls copy],
    @"branches" : [branches copy],
    @"returns" : [returns copy],
    @"string_xrefs" : [stringXrefs copy],
    @"string_xrefs_truncated" : @(stringXrefsTruncated),
    @"xref_decoder" : @{
      @"adrp_decoded" : @(decodedADRP),
      @"add_decoded" : @(decodedADD),
      @"ldr_decoded" : @(decodedLDR),
      @"pointer_reads" : @(slotReadAttempts),
    },
    @"undecoded_count" : @(undecodedCount),
    @"undecoded_instructions" : [undecoded copy],
  };
}

#pragma mark - find_string_xrefs

/// 读取包含匹配地址的完整 C 字符串（向前最多 512 字节、向后最多 512 字节），返回 address/string。
static NSDictionary *VMCodeExtractContainingString(VMCoreAdapter *adapter,
                                                               uint64_t matchAddress,
                                                               uint64_t sectionAddress,
                                                               uint64_t sectionSize) {
  uint64_t sectionEnd = sectionAddress + sectionSize;
  uint64_t back = MIN((uint64_t)512, matchAddress > sectionAddress ? matchAddress - sectionAddress : 0);
  uint64_t windowStart = matchAddress - back;
  uint64_t windowEnd = MIN(sectionEnd, matchAddress + 512);
  if (windowEnd <= windowStart) return nil;
  NSUInteger length = (NSUInteger)(windowEnd - windowStart);
  NSData *data = [adapter readRawMemoryAt:windowStart length:length error:NULL];
  if (data.length < length) return nil;
  const uint8_t *bytes = (const uint8_t *)data.bytes;
  NSUInteger matchIndex = (NSUInteger)(matchAddress - windowStart);
  if (matchIndex >= data.length) return nil;
  NSInteger start = (NSInteger)matchIndex;
  while (start > 0 && bytes[start - 1] != 0) start--;
  NSUInteger end = matchIndex;
  while (end < data.length && bytes[end] != 0) {
    if (!VMCodeIsPrintableByte(bytes[end])) return nil;
    end++;
  }
  if (end == data.length || end <= (NSUInteger)start) return nil;
  NSUInteger stringLen = end - (NSUInteger)start;
  if (stringLen < 2) return nil;
  NSString *string = [[NSString alloc] initWithBytes:bytes + start length:stringLen encoding:NSUTF8StringEncoding];
  if (string.length == 0) return nil;
  return @{@"address" : @(windowStart + (uint64_t)start), @"string" : string};
}

static BOOL VMCodeMatchContainsTarget(NSArray<NSDictionary *> *matches,
                                      uint64_t target,
                                      uint64_t *stringStartOut,
                                      NSString **stringOut) {
  for (NSDictionary *match in matches) {
    uint64_t start = [match[@"address"] unsignedLongLongValue];
    NSString *string = match[@"string"];
    NSUInteger byteLen = [string lengthOfBytesUsingEncoding:NSUTF8StringEncoding] + 1;
    if (target >= start && target < start + byteLen) {
      if (stringStartOut) *stringStartOut = start;
      if (stringOut) *stringOut = string;
      return YES;
    }
  }
  return NO;
}

static void VMCodeAppendScanXref(NSMutableArray<NSDictionary *> *xrefs,
                                 uint64_t codeAddress,
                                 uint64_t moduleBase,
                                 NSString *kind,
                                 uint64_t stringAddress,
                                 NSString *string,
                                 uint64_t slotAddress,
                                 BOOL *truncated) {
  if (xrefs.count >= kVMXrefMaxXrefs) {
    if (truncated) *truncated = YES;
    return;
  }
  NSMutableDictionary *entry = [@{
    @"code_address" : VMCodeHexString(codeAddress),
    @"module_offset" : VMCodeHexString(moduleBase != 0 && codeAddress >= moduleBase ? codeAddress - moduleBase : codeAddress),
    @"kind" : kind ?: @"",
    @"string_address" : VMCodeHexString(stringAddress),
    @"string" : string ?: @"",
  } mutableCopy];
  if (slotAddress != 0) entry[@"slot_address"] = VMCodeHexString(slotAddress);
  [xrefs addObject:[entry copy]];
}

+ (nullable NSDictionary *)findStringXrefs:(NSString *)needle
                                 moduleName:(nullable NSString *)moduleName
                                      error:(NSError **)err {
  NSString *trimmedNeedle = [needle isKindOfClass:[NSString class]]
                                ? needle
                                : @"";
  if (trimmedNeedle.length == 0) {
    if (err) *err = VMCodeError(VMARM64CodeAnalysisErrorInvalidArgument, @"needle is required");
    return nil;
  }
  NSData *needleData = [trimmedNeedle dataUsingEncoding:NSUTF8StringEncoding];
  if (needleData.length == 0 || needleData.length > 1024) {
    if (err) *err = VMCodeError(VMARM64CodeAnalysisErrorInvalidArgument, @"needle length must be within 1..1024 UTF-8 bytes");
    return nil;
  }

  VMMachOImage *image = [VMMachOImage imageForModuleName:moduleName error:err];
  if (!image) return nil;
  VMCoreAdapter *adapter = [VMCoreAdapter shared];

  NSMutableArray<NSDictionary *> *matchEntries = [NSMutableArray array];
  NSMutableSet<NSNumber *> *seenStringStarts = [NSMutableSet set];
  NSMutableArray<NSString *> *sectionsScanned = [NSMutableArray array];
  BOOL matchesTruncated = NO;
  BOOL scanLimited = NO;
  BOOL readAnySection = NO;
  BOOL sawTargetSection = NO;

  for (NSDictionary *section in image.sections) {
    NSString *sectname = section[@"sectname"];
    if (![sectname isEqualToString:@"__cstring"] && ![sectname isEqualToString:@"__objc_methname"]) continue;
    sawTargetSection = YES;
    if (![sectionsScanned containsObject:sectname]) [sectionsScanned addObject:sectname];
    uint64_t sectionAddress = [section[@"address"] unsignedLongLongValue];
    uint64_t sectionSize = [section[@"size"] unsignedLongLongValue];
    if (sectionSize == 0) continue;
    uint64_t scanSize = MIN(sectionSize, kVMXrefMaxSectionScanBytes);
    if (scanSize < sectionSize) scanLimited = YES;

    NSUInteger overlap = needleData.length > 1 ? needleData.length - 1 : 0;
    NSData *carry = [NSData data];
    uint64_t offset = 0;
    while (offset < scanSize && matchEntries.count < kVMXrefMaxStringMatches) {
      NSUInteger chunkLength = (NSUInteger)MIN((uint64_t)kVMXrefChunkBytes, scanSize - offset);
      NSData *chunk = [adapter readRawMemoryAt:sectionAddress + offset length:chunkLength error:NULL];
      if (!chunk || chunk.length == 0) {
        if (offset == 0) break;
        break;
      }
      readAnySection = YES;
      NSMutableData *window = [NSMutableData dataWithData:carry];
      [window appendData:chunk];
      uint64_t windowBase = sectionAddress + offset - carry.length;
      NSUInteger searchFrom = 0;
      while (searchFrom + needleData.length <= window.length) {
        NSRange range = NSMakeRange(searchFrom, window.length - searchFrom);
        NSRange found = [window rangeOfData:needleData options:0 range:range];
        if (found.location == NSNotFound) break;
        uint64_t matchAddress = windowBase + found.location;
        NSDictionary *extracted = VMCodeExtractContainingString(adapter, matchAddress, sectionAddress, sectionSize);
        if (extracted) {
          uint64_t stringAddress = [extracted[@"address"] unsignedLongLongValue];
          NSNumber *key = @(stringAddress);
          if (![seenStringStarts containsObject:key]) {
            [seenStringStarts addObject:key];
            [matchEntries addObject:extracted];
            if (matchEntries.count >= kVMXrefMaxStringMatches) {
              matchesTruncated = YES;
              break;
            }
          }
        }
        searchFrom = found.location + 1;
      }
      if (matchesTruncated) break;
      if (overlap > 0) {
        NSUInteger carryLen = MIN(overlap, window.length);
        carry = [window subdataWithRange:NSMakeRange(window.length - carryLen, carryLen)];
      }
      offset += chunkLength;
    }
    if (matchEntries.count >= kVMXrefMaxStringMatches) {
      matchesTruncated = YES;
      break;
    }
  }

  if (sawTargetSection && !readAnySection) {
    if (err) *err = VMCodeError(VMARM64CodeAnalysisErrorEngineFailure, @"failed to read __cstring/__objc_methname sections");
    return nil;
  }

  NSMutableArray<NSDictionary *> *matchesOutput = [NSMutableArray arrayWithCapacity:matchEntries.count];
  for (NSDictionary *match in matchEntries) {
    uint64_t address = [match[@"address"] unsignedLongLongValue];
    [matchesOutput addObject:@{
      @"address" : VMCodeHexString(address),
      @"module_offset" : VMCodeHexString(address >= image.loadAddress ? address - image.loadAddress : address),
      @"string" : match[@"string"] ?: @"",
    }];
  }

  NSMutableArray<NSDictionary *> *xrefs = [NSMutableArray array];
  BOOL xrefsTruncated = NO;
  BOOL textScanLimited = NO;
  BOOL textReadFailed = NO;
  NSUInteger instructionsScanned = 0;
  NSUInteger adrpCount = 0;
  NSUInteger addCount = 0;
  NSUInteger ldrCount = 0;
  NSUInteger slotReadAttempts = 0;
  NSString *textNote = @"";

  NSDictionary *textSection = [image sectionWithName:@"__text" segment:@"__TEXT"];
  if (!textSection) {
    for (NSDictionary *section in image.sections) {
      if ([section[@"sectname"] isEqualToString:@"__text"]) {
        uint64_t address = [section[@"address"] unsignedLongLongValue];
        uint64_t size = [section[@"size"] unsignedLongLongValue];
        textSection = @{@"address" : @(address), @"size" : @(size)};
        break;
      }
    }
  }

  if (textSection && matchEntries.count > 0) {
    uint64_t textAddress = [textSection[@"address"] unsignedLongLongValue];
    uint64_t textSize = [textSection[@"size"] unsignedLongLongValue];
    uint64_t scanSize = MIN(textSize, kVMXrefMaxTextScanBytes);
    if (scanSize < textSize) textScanLimited = YES;
    NSMutableDictionary<NSNumber *, NSDictionary *> *adrpPages = [NSMutableDictionary dictionary];
    NSUInteger instructionIndex = 0;
    uint64_t offset = 0;
    while (offset + 4 <= scanSize && xrefs.count < kVMXrefMaxXrefs) {
      NSUInteger chunkLength = (NSUInteger)MIN((uint64_t)kVMXrefChunkBytes, scanSize - offset);
      chunkLength &= ~(NSUInteger)3u;
      if (chunkLength < 4) break;
      NSData *chunk = [adapter readRawMemoryAt:textAddress + offset length:chunkLength error:NULL];
      if (!chunk || chunk.length < 4) {
        if (offset == 0) textReadFailed = YES;
        break;
      }
      const uint8_t *bytes = (const uint8_t *)chunk.bytes;
      NSUInteger bytesLength = chunk.length & ~(NSUInteger)3u;
      for (NSUInteger i = 0; i + 4 <= bytesLength; i += 4) {
        if (xrefs.count >= kVMXrefMaxXrefs) {
          xrefsTruncated = YES;
          break;
        }
        uint64_t pc = textAddress + offset + i;
        uint32_t insn = 0;
        memcpy(&insn, bytes + i, sizeof(insn));
        instructionIndex++;
        instructionsScanned++;

        uint32_t adrpRd = 0;
        uint64_t adrpPage = 0;
        if (VMCodeDecodeADRP(insn, pc, &adrpRd, &adrpPage)) {
          adrpCount++;
          adrpPages[@(adrpRd)] = @{@"page" : @(adrpPage), @"index" : @(instructionIndex)};
          continue;
        }

        uint32_t rd = 0, rn = 0;
        uint64_t imm = 0;
        if (VMCodeDecodeADDImmediate64(insn, &rd, &rn, &imm)) {
          (void)rd;
          addCount++;
          NSDictionary *pageEntry = adrpPages[@(rn)];
          if (pageEntry) {
            NSUInteger adrpIndex = [pageEntry[@"index"] unsignedIntegerValue];
            if (instructionIndex > adrpIndex && instructionIndex - adrpIndex <= 8) {
              uint64_t target = [pageEntry[@"page"] unsignedLongLongValue] + imm;
              uint64_t stringStart = 0;
              NSString *string = nil;
              if (VMCodeMatchContainsTarget(matchEntries, target, &stringStart, &string)) {
                VMCodeAppendScanXref(xrefs, pc, image.loadAddress, @"ADRP+ADD", stringStart, string, 0, &xrefsTruncated);
              }
            }
          }
          continue;
        }

        uint32_t rt = 0;
        uint64_t ldrOffset = 0;
        if (VMCodeDecodeLDRImmediate64(insn, &rt, &rn, &ldrOffset)) {
          (void)rt;
          ldrCount++;
          NSDictionary *pageEntry = adrpPages[@(rn)];
          if (pageEntry) {
            NSUInteger adrpIndex = [pageEntry[@"index"] unsignedIntegerValue];
            if (instructionIndex > adrpIndex && instructionIndex - adrpIndex <= 8 && slotReadAttempts < kVMXrefMaxSlotReads) {
              slotReadAttempts++;
              uint64_t slotAddress = [pageEntry[@"page"] unsignedLongLongValue] + ldrOffset;
              NSData *slotData = [adapter readRawMemoryAt:slotAddress length:8 error:NULL];
              if (slotData.length == 8) {
                uint64_t pointer = 0;
                memcpy(&pointer, slotData.bytes, sizeof(pointer));
                uint64_t stringStart = 0;
                NSString *string = nil;
                if (VMCodeMatchContainsTarget(matchEntries, pointer, &stringStart, &string)) {
                  VMCodeAppendScanXref(xrefs, pc, image.loadAddress, @"ADRP+LDR", stringStart, string, slotAddress, &xrefsTruncated);
                }
              }
            }
          }
        }
      }
      offset += bytesLength;
      if (textScanLimited) { /* 仅扫描窗口内指令，保持行为确定 */ }    }
  } else if (!textSection) {
    textNote = @"__text section not found";
  }
  if (textReadFailed) textNote = @"failed to read __text section";
  if (textScanLimited) {
    textNote = textNote.length > 0 ? [textNote stringByAppendingString:@"; __text scan limited to 32MB"]
                                   : @"__text scan limited to 32MB";
  }

  NSMutableDictionary *out = [@{
    @"module" : image.moduleName ?: @"",
    @"module_path" : image.modulePath ?: @"",
    @"needle" : trimmedNeedle,
    @"matches" : [matchesOutput copy],
    @"matches_count" : @(matchesOutput.count),
    @"matches_truncated" : @(matchesTruncated),
    @"sections_scanned" : [sectionsScanned copy],
    @"xrefs" : [xrefs copy],
    @"xref_count" : @(xrefs.count),
    @"xrefs_truncated" : @(xrefsTruncated),
    @"text_scan_limited" : @(textScanLimited),
    @"decoder" : @{
      @"instructions_scanned" : @(instructionsScanned),
      @"adrp_decoded" : @(adrpCount),
      @"add_decoded" : @(addCount),
      @"ldr_decoded" : @(ldrCount),
      @"pointer_reads" : @(slotReadAttempts),
    },
  } mutableCopy];
  if (textNote.length > 0) out[@"note"] = textNote;
  if (!sawTargetSection) out[@"note"] = @"no __cstring/__objc_methname sections found";
  if (scanLimited) {
    NSString *existing = out[@"note"];
    out[@"note"] = existing.length > 0 ? [existing stringByAppendingString:@"; string section scan limited to 16MB"]
                                       : @"string section scan limited to 16MB";
  }
  return [out copy];
}

@end
