#import "VMARM64Assembler.h"

#include <errno.h>
#include <limits.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

NSString *const VMARM64AssemblerErrorDomain = @"com.vanson.mod.agent.arm64assembler";

static const NSUInteger kVMASMMaxInstructions = 256;

static NSError *VMASMError(VMARM64AssemblerErrorCode code, NSInteger line, NSString *message) {
  NSString *text = message ?: @"assembler error";
  if (line > 0) {
    text = [NSString stringWithFormat:@"line %ld: %@", (long)line, text];
  }
  return [NSError errorWithDomain:VMARM64AssemblerErrorDomain
                             code:code
                         userInfo:@{NSLocalizedDescriptionKey : text}];
}

static NSString *VMASMTrim(NSString *text) {
  if (![text isKindOfClass:[NSString class]]) return @"";
  return [text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
}

typedef struct {
  int num;      // 0..30, 31 = SP/ZR
  BOOL is64;
  BOOL isSP;
  BOOL isZR;
} VMASMReg;

static BOOL VMASMParseReg(NSString *token, VMASMReg *out) {
  NSString *text = VMASMTrim(token).lowercaseString;
  if (text.length == 0) return NO;
  VMASMReg reg = {0, YES, NO, NO};
  if ([text isEqualToString:@"sp"]) {
    reg.num = 31; reg.is64 = YES; reg.isSP = YES;
  } else if ([text isEqualToString:@"wsp"]) {
    reg.num = 31; reg.is64 = NO; reg.isSP = YES;
  } else if ([text isEqualToString:@"xzr"]) {
    reg.num = 31; reg.is64 = YES; reg.isZR = YES;
  } else if ([text isEqualToString:@"wzr"]) {
    reg.num = 31; reg.is64 = NO; reg.isZR = YES;
  } else if ([text isEqualToString:@"fp"]) {
    reg.num = 29; reg.is64 = YES;
  } else if ([text isEqualToString:@"lr"]) {
    reg.num = 30; reg.is64 = YES;
  } else {
    unichar prefix = [text characterAtIndex:0];
    if ((prefix != 'x' && prefix != 'w') || text.length < 2 || text.length > 3) return NO;
    NSString *digits = [text substringFromIndex:1];
    NSCharacterSet *nonDigits = [[NSCharacterSet decimalDigitCharacterSet] invertedSet];
    if ([digits rangeOfCharacterFromSet:nonDigits].location != NSNotFound) return NO;
    NSInteger number = digits.integerValue;
    if (number < 0 || number > 30) return NO;  // 显式 x31/w31 非法，使用 sp/xzr
    reg.num = (int)number;
    reg.is64 = (prefix == 'x');
  }
  if (out) *out = reg;
  return YES;
}

static BOOL VMASMParseMagnitude(NSString *token, BOOL *isNegative, uint64_t *magnitude) {
  NSString *text = VMASMTrim(token);
  if ([text hasPrefix:@"#"]) text = VMASMTrim([text substringFromIndex:1]);
  if (text.length == 0) return NO;
  BOOL negative = NO;
  if ([text hasPrefix:@"+"]) {
    text = VMASMTrim([text substringFromIndex:1]);
  } else if ([text hasPrefix:@"-"]) {
    negative = YES;
    text = VMASMTrim([text substringFromIndex:1]);
  }
  if (text.length == 0) return NO;
  int base = 10;
  if (text.length > 2 && ([text hasPrefix:@"0x"] || [text hasPrefix:@"0X"])) {
    base = 16;
    text = [text substringFromIndex:2];
  }
  if (text.length == 0) return NO;
  const char *cstr = text.UTF8String;
  char *end = NULL;
  errno = 0;
  unsigned long long value = strtoull(cstr, &end, base);
  if (errno == ERANGE || end == cstr || (end && *end != '\0')) return NO;
  if (isNegative) *isNegative = negative;
  if (magnitude) *magnitude = (uint64_t)value;
  return YES;
}

static BOOL VMASMParseSigned(NSString *token, int64_t *out) {
  BOOL negative = NO;
  uint64_t magnitude = 0;
  if (!VMASMParseMagnitude(token, &negative, &magnitude)) return NO;
  if (negative) {
    if (magnitude > (1ULL << 63)) return NO;
    if (magnitude == (1ULL << 63)) {
      if (out) *out = INT64_MIN;
    } else {
      if (out) *out = -(int64_t)magnitude;
    }
  } else {
    if (magnitude > (uint64_t)INT64_MAX) return NO;
    if (out) *out = (int64_t)magnitude;
  }
  return YES;
}

static BOOL VMASMParseUnsigned(NSString *token, uint64_t *out) {
  BOOL negative = NO;
  uint64_t magnitude = 0;
  if (!VMASMParseMagnitude(token, &negative, &magnitude)) return NO;
  if (negative) return NO;
  if (out) *out = magnitude;
  return YES;
}

/// 拆分逗号分隔的操作数；方括号内部逗号不拆分。
static NSArray<NSString *> *VMASMSplitOperands(NSString *text, NSInteger line, NSError **err) {
  NSString *trimmed = VMASMTrim(text);
  if (trimmed.length == 0) return @[];
  NSMutableArray<NSString *> *parts = [NSMutableArray array];
  NSInteger depth = 0;
  NSUInteger start = 0;
  for (NSUInteger i = 0; i < trimmed.length; i++) {
    unichar c = [trimmed characterAtIndex:i];
    if (c == '[' || c == '{') depth++;
    else if (c == ']' || c == '}') {
      depth--;
      if (depth < 0) {
        if (err) *err = VMASMError(VMARM64AssemblerErrorSyntax, line, @"unbalanced brackets in operands");
        return nil;
      }
    } else if (c == ',' && depth == 0) {
      NSString *part = VMASMTrim([trimmed substringWithRange:NSMakeRange(start, i - start)]);
      if (part.length == 0) {
        if (err) *err = VMASMError(VMARM64AssemblerErrorSyntax, line, @"empty operand between commas");
        return nil;
      }
      [parts addObject:part];
      start = i + 1;
    }
  }
  if (depth != 0) {
    if (err) *err = VMASMError(VMARM64AssemblerErrorSyntax, line, @"unbalanced brackets in operands");
    return nil;
  }
  NSString *last = VMASMTrim([trimmed substringFromIndex:start]);
  if (last.length == 0) {
    if (err) *err = VMASMError(VMARM64AssemblerErrorSyntax, line, @"trailing comma in operands");
    return nil;
  }
  [parts addObject:last];
  return [parts copy];
}

static BOOL VMASMParseShift(NSString *token, NSInteger line, NSInteger *shift, NSError **err) {
  NSString *text = VMASMTrim(token);
  NSArray<NSString *> *pieces = [text componentsSeparatedByCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
  NSMutableArray<NSString *> *words = [NSMutableArray array];
  for (NSString *piece in pieces) {
    if (piece.length > 0) [words addObject:piece];
  }
  if (words.count != 2 || ![words[0].lowercaseString isEqualToString:@"lsl"]) {
    if (err) *err = VMASMError(VMARM64AssemblerErrorUnsupportedOperand, line,
                               [NSString stringWithFormat:@"expected shift form 'lsl #imm', got '%@'", token]);
    return NO;
  }
  uint64_t value = 0;
  if (!VMASMParseUnsigned(words[1], &value) || value > 63) {
    if (err) *err = VMASMError(VMARM64AssemblerErrorSyntax, line, @"invalid shift amount");
    return NO;
  }
  if (shift) *shift = (NSInteger)value;
  return YES;
}

static BOOL VMASMExpectOperandCount(NSArray<NSString *> *ops, NSUInteger expected, NSInteger line, NSString *mnemonic, NSError **err) {
  if (ops.count == expected) return YES;
  if (err) {
    *err = VMASMError(VMARM64AssemblerErrorSyntax, line,
                      [NSString stringWithFormat:@"%@ expects %lu operands, got %lu",
                                                 mnemonic, (unsigned long)expected, (unsigned long)ops.count]);
  }
  return NO;
}

static BOOL VMASMResolveLabelOrOffset(NSString *token,
                                      NSInteger currentOffset,
                                      NSDictionary<NSString *, NSNumber *> *labels,
                                      int64_t *displacement,
                                      NSInteger line,
                                      NSError **err) {
  NSString *text = VMASMTrim(token);
  if ([text hasPrefix:@"#"]) {
    int64_t value = 0;
    if (!VMASMParseSigned(text, &value)) {
      if (err) *err = VMASMError(VMARM64AssemblerErrorSyntax, line,
                                 [NSString stringWithFormat:@"invalid immediate '%@'", token]);
      return NO;
    }
    if (displacement) *displacement = value;
    return YES;
  }
  NSNumber *labelOffset = labels[text];
  if (labelOffset) {
    if (displacement) *displacement = (int64_t)labelOffset.integerValue - (int64_t)currentOffset;
    return YES;
  }
  if (err) {
    *err = VMASMError(VMARM64AssemblerErrorSyntax, line,
                      [NSString stringWithFormat:@"target '%@' must be #byte_offset or a label defined in input", token]);
  }
  return NO;
}

static BOOL VMASMParseCondition(NSString *suffix, int *cond) {
  static NSDictionary<NSString *, NSNumber *> *conditions;
  static dispatch_once_t onceToken;
  dispatch_once(&onceToken, ^{
    conditions = @{
      @"eq" : @0, @"ne" : @1, @"cs" : @2, @"hs" : @2, @"cc" : @3, @"lo" : @3,
      @"mi" : @4, @"pl" : @5, @"vs" : @6, @"vc" : @7, @"hi" : @8, @"ls" : @9,
      @"ge" : @10, @"lt" : @11, @"gt" : @12, @"le" : @13, @"al" : @14, @"nv" : @15,
    };
  });
  NSNumber *value = conditions[suffix.lowercaseString];
  if (!value) return NO;
  if (cond) *cond = value.intValue;
  return YES;
}

/// 解析 `[xn, #imm]` / `[xn]` / `[xn, #imm]!` / `[xn], #imm`；mode: 0=offset, 1=pre, 2=post。
static BOOL VMASMParseMemOperand(NSString *bracketToken,
                                 NSString *postToken,
                                 BOOL allowPrePost,
                                 BOOL *hasPost,
                                 NSInteger line,
                                 VMASMReg *baseOut,
                                 int64_t *offsetOut,
                                 int *modeOut,
                                 NSError **err) {
  NSString *text = VMASMTrim(bracketToken);
  BOOL preIndex = NO;
  if ([text hasSuffix:@"!"]) {
    preIndex = YES;
    text = VMASMTrim([text substringToIndex:text.length - 1]);
  }
  if (![text hasPrefix:@"["] || ![text hasSuffix:@"]"] || text.length < 3) {
    if (err) *err = VMASMError(VMARM64AssemblerErrorSyntax, line,
                               [NSString stringWithFormat:@"invalid memory operand '%@'", bracketToken]);
    return NO;
  }
  if (preIndex && !allowPrePost) {
    if (err) *err = VMASMError(VMARM64AssemblerErrorUnsupportedOperand, line, @"pre-index addressing is not supported for this instruction");
    return NO;
  }
  NSString *inner = VMASMTrim([text substringWithRange:NSMakeRange(1, text.length - 2)]);
  if (inner.length == 0) {
    if (err) *err = VMASMError(VMARM64AssemblerErrorSyntax, line, @"empty memory operand");
    return NO;
  }
  NSArray<NSString *> *parts = [inner componentsSeparatedByString:@","];
  if (parts.count > 2) {
    if (err) *err = VMASMError(VMARM64AssemblerErrorUnsupportedOperand, line, @"unsupported memory operand form");
    return NO;
  }
  VMASMReg base = {0, YES, NO, NO};
  if (!VMASMParseReg(parts[0], &base) || !base.is64) {
    if (err) *err = VMASMError(VMARM64AssemblerErrorSyntax, line, @"memory base register must be Xn or SP");
    return NO;
  }
  int64_t offset = 0;
  BOOL hasInlineOffset = NO;
  if (parts.count == 2) {
    hasInlineOffset = YES;
    if (!VMASMParseSigned(parts[1], &offset)) {
      if (err) *err = VMASMError(VMARM64AssemblerErrorSyntax, line, @"invalid memory offset");
      return NO;
    }
  }
  NSString *postTrimmed = VMASMTrim(postToken);
  BOOL postIndex = postTrimmed.length > 0;
  if (preIndex && postIndex) {
    if (err) *err = VMASMError(VMARM64AssemblerErrorSyntax, line, @"cannot combine pre-index '!' and post-index offset");
    return NO;
  }
  if (postIndex) {
    if (!allowPrePost) {
      if (err) *err = VMASMError(VMARM64AssemblerErrorUnsupportedOperand, line, @"post-index addressing is not supported for this instruction");
      return NO;
    }
    if (hasInlineOffset) {
      if (err) *err = VMASMError(VMARM64AssemblerErrorSyntax, line, @"post-index form must be [Xn], #imm");
      return NO;
    }
    if (!VMASMParseSigned(postToken, &offset)) {
      if (err) *err = VMASMError(VMARM64AssemblerErrorSyntax, line, @"invalid post-index offset");
      return NO;
    }
  }
  if (baseOut) *baseOut = base;
  if (offsetOut) *offsetOut = offset;
  if (modeOut) *modeOut = postIndex ? 2 : (preIndex ? 1 : 0);
  if (hasPost) *hasPost = hasInlineOffset;
  return YES;
}

static uint32_t VMASMEncodeADRPImm(int64_t pageDelta, int rd, NSError **err, NSInteger line) {
  if (pageDelta % 4096 != 0) {
    if (err) *err = VMASMError(VMARM64AssemblerErrorImmediateOutOfRange, line, @"adrp immediate must be a multiple of 4096 bytes");
    return 0;
  }
  int64_t pages = pageDelta / 4096;
  if (pages < -(1 << 20) || pages > ((1 << 20) - 1)) {
    if (err) *err = VMASMError(VMARM64AssemblerErrorImmediateOutOfRange, line, @"adrp page delta out of range");
    return 0;
  }
  uint32_t imm21 = (uint32_t)(pages & 0x1FFFFF);
  uint32_t immlo = imm21 & 0x3;
  uint32_t immhi = (imm21 >> 2) & 0x7FFFF;
  return 0x90000000u | (immlo << 29) | (immhi << 5) | (uint32_t)rd;
}

static uint32_t VMASMEncodeADRImm(int64_t byteOffset, int rd, NSError **err, NSInteger line) {
  if (byteOffset < -(1 << 20) || byteOffset > ((1 << 20) - 1)) {
    if (err) *err = VMASMError(VMARM64AssemblerErrorImmediateOutOfRange, line, @"adr offset out of range");
    return 0;
  }
  uint32_t imm21 = (uint32_t)(byteOffset & 0x1FFFFF);
  uint32_t immlo = imm21 & 0x3;
  uint32_t immhi = (imm21 >> 2) & 0x7FFFF;
  return 0x10000000u | (immlo << 29) | (immhi << 5) | (uint32_t)rd;
}

static NSNumber *VMASMEncodeOne(NSString *mnemonic,
                                           NSArray<NSString *> *ops,
                                           NSInteger offset,
                                           NSDictionary<NSString *, NSNumber *> *labels,
                                           NSInteger line,
                                           NSError **err) {
  // 无操作数指令
  if ([mnemonic isEqualToString:@"nop"]) {
    if (!VMASMExpectOperandCount(ops, 0, line, mnemonic, err)) return nil;
    return @(0xD503201Fu);
  }
  if ([mnemonic isEqualToString:@"ret"]) {
    if (ops.count > 1) {
      if (err) *err = VMASMError(VMARM64AssemblerErrorSyntax, line, @"ret expects 0 or 1 operand");
      return nil;
    }
    int rn = 30;
    if (ops.count == 1) {
      VMASMReg reg;
      if (!VMASMParseReg(ops[0], &reg) || !reg.is64 || reg.isSP || reg.isZR) {
        if (err) *err = VMASMError(VMARM64AssemblerErrorSyntax, line, @"ret operand must be an X register");
        return nil;
      }
      rn = reg.num;
    }
    return @(0xD65F0000u | ((uint32_t)rn << 5));
  }
  if ([mnemonic isEqualToString:@"br"] || [mnemonic isEqualToString:@"blr"]) {
    if (!VMASMExpectOperandCount(ops, 1, line, mnemonic, err)) return nil;
    VMASMReg reg;
    if (!VMASMParseReg(ops[0], &reg) || !reg.is64 || reg.isSP || reg.isZR) {
      if (err) *err = VMASMError(VMARM64AssemblerErrorSyntax, line, @"branch register operand must be an X register");
      return nil;
    }
    uint32_t base = [mnemonic isEqualToString:@"br"] ? 0xD61F0000u : 0xD63F0000u;
    return @(base | ((uint32_t)reg.num << 5));
  }
  if ([mnemonic isEqualToString:@"brk"] || [mnemonic isEqualToString:@"svc"]) {
    if (!VMASMExpectOperandCount(ops, 1, line, mnemonic, err)) return nil;
    uint64_t imm = 0;
    if (!VMASMParseUnsigned(ops[0], &imm) || imm > 0xFFFF) {
      if (err) *err = VMASMError(VMARM64AssemblerErrorImmediateOutOfRange, line, @"immediate must be 0..65535");
      return nil;
    }
    uint32_t base = [mnemonic isEqualToString:@"brk"] ? 0xD4200000u : 0xD4000001u;
    return @(base | (((uint32_t)imm & 0xFFFFu) << 5));
  }

  // B / BL / B.cond
  if ([mnemonic isEqualToString:@"b"] || [mnemonic isEqualToString:@"bl"] || [mnemonic hasPrefix:@"b."]) {
    if (!VMASMExpectOperandCount(ops, 1, line, mnemonic, err)) return nil;
    int64_t disp = 0;
    if (!VMASMResolveLabelOrOffset(ops[0], offset, labels, &disp, line, err)) return nil;
    if (disp % 4 != 0) {
      if (err) *err = VMASMError(VMARM64AssemblerErrorImmediateOutOfRange, line, @"branch displacement must be 4-byte aligned");
      return nil;
    }
    if ([mnemonic hasPrefix:@"b."]) {
      int cond = 0;
      if (!VMASMParseCondition([mnemonic substringFromIndex:2], &cond)) {
        if (err) *err = VMASMError(VMARM64AssemblerErrorUnsupportedMnemonic, line,
                                   [NSString stringWithFormat:@"unsupported condition '%@'", mnemonic]);
        return nil;
      }
      int64_t imm19 = disp / 4;
      if (imm19 < -(1 << 18) || imm19 > ((1 << 18) - 1)) {
        if (err) *err = VMASMError(VMARM64AssemblerErrorImmediateOutOfRange, line, @"conditional branch displacement out of range (±1MB)");
        return nil;
      }
      return @(0x54000000u | (((uint32_t)imm19 & 0x7FFFFu) << 5) | (uint32_t)cond);
    }
    int64_t imm26 = disp / 4;
    if (imm26 < -(1 << 25) || imm26 > ((1 << 25) - 1)) {
      if (err) *err = VMASMError(VMARM64AssemblerErrorImmediateOutOfRange, line, @"branch displacement out of range (±128MB)");
      return nil;
    }
    uint32_t base = [mnemonic isEqualToString:@"bl"] ? 0x94000000u : 0x14000000u;
    return @(base | ((uint32_t)imm26 & 0x03FFFFFFu));
  }

  // CBZ / CBNZ
  if ([mnemonic isEqualToString:@"cbz"] || [mnemonic isEqualToString:@"cbnz"]) {
    if (!VMASMExpectOperandCount(ops, 2, line, mnemonic, err)) return nil;
    VMASMReg rt;
    if (!VMASMParseReg(ops[0], &rt) || rt.isSP || rt.isZR) {
      if (err) *err = VMASMError(VMARM64AssemblerErrorSyntax, line, @"cbz/cbnz operand must be a GPR");
      return nil;
    }
    int64_t disp = 0;
    if (!VMASMResolveLabelOrOffset(ops[1], offset, labels, &disp, line, err)) return nil;
    if (disp % 4 != 0) {
      if (err) *err = VMASMError(VMARM64AssemblerErrorImmediateOutOfRange, line, @"cbz/cbnz displacement must be 4-byte aligned");
      return nil;
    }
    int64_t imm19 = disp / 4;
    if (imm19 < -(1 << 18) || imm19 > ((1 << 18) - 1)) {
      if (err) *err = VMASMError(VMARM64AssemblerErrorImmediateOutOfRange, line, @"cbz/cbnz displacement out of range (±1MB)");
      return nil;
    }
    BOOL isNZ = [mnemonic isEqualToString:@"cbnz"];
    uint32_t base = rt.is64 ? (isNZ ? 0xB5000000u : 0xB4000000u)
                            : (isNZ ? 0x35000000u : 0x34000000u);
    return @(base | (((uint32_t)imm19 & 0x7FFFFu) << 5) | (uint32_t)rt.num);
  }

  // TBZ / TBNZ
  if ([mnemonic isEqualToString:@"tbz"] || [mnemonic isEqualToString:@"tbnz"]) {
    if (!VMASMExpectOperandCount(ops, 3, line, mnemonic, err)) return nil;
    VMASMReg rt;
    if (!VMASMParseReg(ops[0], &rt) || rt.isSP || rt.isZR) {
      if (err) *err = VMASMError(VMARM64AssemblerErrorSyntax, line, @"tbz/tbnz operand must be a GPR");
      return nil;
    }
    uint64_t bit = 0;
    if (!VMASMParseUnsigned(ops[1], &bit) || bit > 63) {
      if (err) *err = VMASMError(VMARM64AssemblerErrorImmediateOutOfRange, line, @"bit index must be 0..63");
      return nil;
    }
    if (!rt.is64 && bit >= 32) {
      if (err) *err = VMASMError(VMARM64AssemblerErrorUnsupportedOperand, line, @"W register bit index must be 0..31");
      return nil;
    }
    int64_t disp = 0;
    if (!VMASMResolveLabelOrOffset(ops[2], offset, labels, &disp, line, err)) return nil;
    if (disp % 4 != 0) {
      if (err) *err = VMASMError(VMARM64AssemblerErrorImmediateOutOfRange, line, @"tbz/tbnz displacement must be 4-byte aligned");
      return nil;
    }
    int64_t imm14 = disp / 4;
    if (imm14 < -(1 << 13) || imm14 > ((1 << 13) - 1)) {
      if (err) *err = VMASMError(VMARM64AssemblerErrorImmediateOutOfRange, line, @"tbz/tbnz displacement out of range (±32KB)");
      return nil;
    }
    BOOL isNZ = [mnemonic isEqualToString:@"tbnz"];
    uint32_t base = isNZ ? 0x37000000u : 0x36000000u;
    uint32_t b5 = (uint32_t)((bit >> 5) & 1u);
    uint32_t b40 = (uint32_t)(bit & 0x1Fu);
    return @(base | (b5 << 31) | (b40 << 19) | (((uint32_t)imm14 & 0x3FFFu) << 5) | (uint32_t)rt.num);
  }

  // ADR / ADRP
  if ([mnemonic isEqualToString:@"adr"] || [mnemonic isEqualToString:@"adrp"]) {
    if (!VMASMExpectOperandCount(ops, 2, line, mnemonic, err)) return nil;
    VMASMReg rd;
    if (!VMASMParseReg(ops[0], &rd) || !rd.is64 || rd.isSP || rd.isZR) {
      if (err) *err = VMASMError(VMARM64AssemblerErrorSyntax, line, @"adr/adrp destination must be an X register");
      return nil;
    }
    int64_t value = 0;
    if ([mnemonic isEqualToString:@"adr"]) {
      if (!VMASMResolveLabelOrOffset(ops[1], offset, labels, &value, line, err)) return nil;
      uint32_t insn = VMASMEncodeADRImm(value, rd.num, err, line);
      if (err && *err) return nil;
      return @(insn);
    }
    NSString *target = VMASMTrim(ops[1]);
    if (![target hasPrefix:@"#"] && labels[target] != nil) {
      int64_t labelOffset = labels[target].integerValue;
      int64_t pcPage = (int64_t)offset & ~0xFFFLL;
      int64_t targetPage = labelOffset & ~0xFFFLL;
      value = targetPage - pcPage;
    } else if (!VMASMParseSigned(target, &value)) {
      if (err) *err = VMASMError(VMARM64AssemblerErrorSyntax, line, @"adrp target must be #page_delta or label");
      return nil;
    }
    uint32_t insn = VMASMEncodeADRPImm(value, rd.num, err, line);
    if (err && *err) return nil;
    return @(insn);
  }

  // ADD / ADDS / SUB / SUBS (immediate)
  if ([mnemonic isEqualToString:@"add"] || [mnemonic isEqualToString:@"adds"] ||
      [mnemonic isEqualToString:@"sub"] || [mnemonic isEqualToString:@"subs"]) {
    if (ops.count != 3 && ops.count != 4) {
      if (err) *err = VMASMError(VMARM64AssemblerErrorSyntax, line,
                                 [NSString stringWithFormat:@"%@ expects 3 or 4 operands", mnemonic]);
      return nil;
    }
    VMASMReg rd, rn;
    if (!VMASMParseReg(ops[0], &rd) || !VMASMParseReg(ops[1], &rn) || rd.is64 != rn.is64 || rd.isZR || rn.isZR) {
      if (err) *err = VMASMError(VMARM64AssemblerErrorSyntax, line, @"add/sub operands must be matching-width GPR/SP registers");
      return nil;
    }
    uint64_t imm = 0;
    if (!VMASMParseUnsigned(ops[2], &imm) || imm > 0xFFF) {
      if (err) *err = VMASMError(VMARM64AssemblerErrorImmediateOutOfRange, line, @"add/sub immediate must be 0..4095");
      return nil;
    }
    NSInteger shift = 0;
    if (ops.count == 4 && !VMASMParseShift(ops[3], line, &shift, err)) return nil;
    if (shift != 0 && shift != 12) {
      if (err) *err = VMASMError(VMARM64AssemblerErrorImmediateOutOfRange, line, @"add/sub shift must be 0 or 12");
      return nil;
    }
    BOOL S = [mnemonic hasSuffix:@"s"];
    if (S && (rd.isSP || rn.isSP)) {
      if (err) *err = VMASMError(VMARM64AssemblerErrorUnsupportedOperand, line, @"ADDS/SUBS cannot use SP operands");
      return nil;
    }
    BOOL sub = [mnemonic hasPrefix:@"sub"];
    uint32_t insn = (rd.is64 ? 0x80000000u : 0u) |
                    (sub ? 0x40000000u : 0u) |
                    (S ? 0x20000000u : 0u) |
                    0x11000000u |
                    ((shift == 12 ? 1u : 0u) << 22) |
                    (((uint32_t)imm & 0xFFFu) << 10) |
                    ((uint32_t)rn.num << 5) |
                    (uint32_t)rd.num;
    return @(insn);
  }

  // MOVZ / MOVN / MOVK
  if ([mnemonic isEqualToString:@"movz"] || [mnemonic isEqualToString:@"movn"] || [mnemonic isEqualToString:@"movk"]) {
    if (ops.count != 2 && ops.count != 3) {
      if (err) *err = VMASMError(VMARM64AssemblerErrorSyntax, line,
                                 [NSString stringWithFormat:@"%@ expects 2 or 3 operands", mnemonic]);
      return nil;
    }
    VMASMReg rd;
    if (!VMASMParseReg(ops[0], &rd) || rd.isSP || rd.isZR) {
      if (err) *err = VMASMError(VMARM64AssemblerErrorSyntax, line, @"movz/movn/movk destination must be a GPR");
      return nil;
    }
    uint64_t imm = 0;
    if (!VMASMParseUnsigned(ops[1], &imm) || imm > 0xFFFF) {
      if (err) *err = VMASMError(VMARM64AssemblerErrorImmediateOutOfRange, line, @"move immediate must be 0..65535");
      return nil;
    }
    NSInteger shift = 0;
    if (ops.count == 3 && !VMASMParseShift(ops[2], line, &shift, err)) return nil;
    if (shift != 0 && shift != 16 && shift != 32 && shift != 48) {
      if (err) *err = VMASMError(VMARM64AssemblerErrorImmediateOutOfRange, line, @"move shift must be 0/16/32/48");
      return nil;
    }
    if (!rd.is64 && shift >= 32) {
      if (err) *err = VMASMError(VMARM64AssemblerErrorUnsupportedOperand, line, @"32-bit move cannot shift by 32/48");
      return nil;
    }
    uint32_t base = 0;
    if ([mnemonic isEqualToString:@"movz"]) base = rd.is64 ? 0xD2800000u : 0x52800000u;
    else if ([mnemonic isEqualToString:@"movn"]) base = rd.is64 ? 0x92800000u : 0x12800000u;
    else base = rd.is64 ? 0xF2800000u : 0x72800000u;
    uint32_t hw = (uint32_t)(shift / 16);
    return @(base | (hw << 21) | (((uint32_t)imm & 0xFFFFu) << 5) | (uint32_t)rd.num);
  }

  // MOV alias
  if ([mnemonic isEqualToString:@"mov"]) {
    if (!VMASMExpectOperandCount(ops, 2, line, mnemonic, err)) return nil;
    VMASMReg rd;
    if (!VMASMParseReg(ops[0], &rd)) {
      if (err) *err = VMASMError(VMARM64AssemblerErrorSyntax, line, @"invalid mov destination");
      return nil;
    }
    if ([VMASMTrim(ops[1]) hasPrefix:@"#"]) {
      int64_t value = 0;
      if (!VMASMParseSigned(ops[1], &value)) {
        if (err) *err = VMASMError(VMARM64AssemblerErrorSyntax, line, @"invalid mov immediate");
        return nil;
      }
      if (rd.isSP || rd.isZR) {
        if (err) *err = VMASMError(VMARM64AssemblerErrorUnsupportedOperand, line, @"mov immediate destination cannot be SP/XZR");
        return nil;
      }
      if (value >= 0 && value <= 0xFFFF) {
        uint32_t base = rd.is64 ? 0xD2800000u : 0x52800000u;
        return @(base | (((uint32_t)value & 0xFFFFu) << 5) | (uint32_t)rd.num);
      }
      if (value < 0 && value >= -65536) {
        uint16_t inv = (uint16_t)((~(uint64_t)value) & 0xFFFFu);
        uint32_t base = rd.is64 ? 0x92800000u : 0x12800000u;
        return @(base | (((uint32_t)inv) << 5) | (uint32_t)rd.num);
      }
      if (err) *err = VMASMError(VMARM64AssemblerErrorUnsupportedOperand, line,
                                 @"mov immediate requires a single MOVZ/MOVN-encodable value; use movz/movk explicitly");
      return nil;
    }
    VMASMReg rm;
    if (!VMASMParseReg(ops[1], &rm) || rd.is64 != rm.is64) {
      if (err) *err = VMASMError(VMARM64AssemblerErrorSyntax, line, @"mov register operands must have matching width");
      return nil;
    }
    if ((rd.isSP || rm.isSP) && (rd.isZR || rm.isZR)) {
      if (err) *err = VMASMError(VMARM64AssemblerErrorUnsupportedOperand, line, @"mov cannot mix SP and ZR operands");
      return nil;
    }
    if (rd.isSP || rm.isSP) {
      // mov Xd, SP / mov SP, Xn 使用 ADD (immediate) 别名编码。
      uint32_t base = rd.is64 ? 0x91000000u : 0x11000000u;
      return @(base | ((uint32_t)rm.num << 5) | (uint32_t)rd.num);
    }
    uint32_t base = rd.is64 ? 0xAA0003E0u : 0x2A0003E0u;  // ORR Xd, XZR, Xm
    return @(base | ((uint32_t)rm.num << 16) | (uint32_t)rd.num);
  }

  // LDR / STR (immediate unsigned offset or literal)
  if ([mnemonic isEqualToString:@"ldr"] || [mnemonic isEqualToString:@"str"]) {
    if (!VMASMExpectOperandCount(ops, 2, line, mnemonic, err)) return nil;
    VMASMReg rt;
    if (!VMASMParseReg(ops[0], &rt) || rt.isSP) {
      if (err) *err = VMASMError(VMARM64AssemblerErrorSyntax, line, @"ldr/str destination/source must be X/W/XZR/WZR (not SP)");
      return nil;
    }
    NSString *second = VMASMTrim(ops[1]);
    BOOL isLoad = [mnemonic isEqualToString:@"ldr"];
    if (![second hasPrefix:@"["]) {
      if (!isLoad) {
        if (err) *err = VMASMError(VMARM64AssemblerErrorSyntax, line, @"str requires a memory operand");
        return nil;
      }
      int64_t disp = 0;
      if (!VMASMResolveLabelOrOffset(second, offset, labels, &disp, line, err)) return nil;
      if (disp % 4 != 0) {
        if (err) *err = VMASMError(VMARM64AssemblerErrorImmediateOutOfRange, line, @"ldr literal displacement must be 4-byte aligned");
        return nil;
      }
      int64_t imm19 = disp / 4;
      if (imm19 < -(1 << 18) || imm19 > ((1 << 18) - 1)) {
        if (err) *err = VMASMError(VMARM64AssemblerErrorImmediateOutOfRange, line, @"ldr literal displacement out of range (±1MB)");
        return nil;
      }
      uint32_t base = rt.is64 ? 0x58000000u : 0x18000000u;
      return @(base | (((uint32_t)imm19 & 0x7FFFFu) << 5) | (uint32_t)rt.num);
    }
    if (ops.count != 2) {
      if (err) *err = VMASMError(VMARM64AssemblerErrorSyntax, line, @"unexpected post-index operand");
      return nil;
    }
    VMASMReg baseReg;
    int64_t memOffset = 0;
    int mode = 0;
    if (!VMASMParseMemOperand(ops[1], @"", NO, NULL, line, &baseReg, &memOffset, &mode, err)) return nil;
    NSInteger scale = rt.is64 ? 8 : 4;
    if (memOffset < 0 || (memOffset % scale) != 0) {
      if (err) *err = VMASMError(VMARM64AssemblerErrorUnsupportedOperand, line, @"ldr/str offset must be a non-negative multiple of access size");
      return nil;
    }
    uint64_t imm12 = (uint64_t)(memOffset / scale);
    if (imm12 > 0xFFF) {
      if (err) *err = VMASMError(VMARM64AssemblerErrorImmediateOutOfRange, line, @"ldr/str unsigned offset out of range");
      return nil;
    }
    uint32_t base = 0;
    if (isLoad) base = rt.is64 ? 0xF9400000u : 0xB9400000u;
    else base = rt.is64 ? 0xF9000000u : 0xB9000000u;
    return @(base | (((uint32_t)imm12) << 10) | ((uint32_t)baseReg.num << 5) | (uint32_t)rt.num);
  }

  // STP / LDP
  if ([mnemonic isEqualToString:@"stp"] || [mnemonic isEqualToString:@"ldp"]) {
    if (ops.count != 3 && ops.count != 4) {
      if (err) *err = VMASMError(VMARM64AssemblerErrorSyntax, line,
                                 [NSString stringWithFormat:@"%@ expects 3 or 4 operands", mnemonic]);
      return nil;
    }
    VMASMReg rt1, rt2;
    if (!VMASMParseReg(ops[0], &rt1) || !VMASMParseReg(ops[1], &rt2) ||
        rt1.isSP || rt2.isSP || rt1.isZR || rt2.isZR || rt1.is64 != rt2.is64) {
      if (err) *err = VMASMError(VMARM64AssemblerErrorSyntax, line, @"stp/ldp operands must be matching-width GPR pairs (not SP)");
      return nil;
    }
    VMASMReg baseReg;
    int64_t memOffset = 0;
    int mode = 0;
    NSString *postToken = ops.count == 4 ? ops[3] : @"";
    if (!VMASMParseMemOperand(ops[2], postToken, YES, NULL, line, &baseReg, &memOffset, &mode, err)) return nil;
    NSInteger scale = rt1.is64 ? 8 : 4;
    if (memOffset % scale != 0) {
      if (err) *err = VMASMError(VMARM64AssemblerErrorImmediateOutOfRange, line, @"stp/ldp offset must be a multiple of access size");
      return nil;
    }
    int64_t imm7 = memOffset / scale;
    if (imm7 < -64 || imm7 > 63) {
      if (err) *err = VMASMError(VMARM64AssemblerErrorImmediateOutOfRange, line, @"stp/ldp offset out of range");
      return nil;
    }
    BOOL isLoad = [mnemonic isEqualToString:@"ldp"];
    uint32_t base = 0;
    if (isLoad) {
      if (rt1.is64) base = (mode == 1) ? 0xA9C00000u : (mode == 2 ? 0xA8C00000u : 0xA9400000u);
      else base = (mode == 1) ? 0x29C00000u : (mode == 2 ? 0x28C00000u : 0x29400000u);
    } else {
      if (rt1.is64) base = (mode == 1) ? 0xA9800000u : (mode == 2 ? 0xA8800000u : 0xA9000000u);
      else base = (mode == 1) ? 0x29800000u : (mode == 2 ? 0x28800000u : 0x29000000u);
    }
    uint32_t immField = (uint32_t)(imm7 & 0x7F) << 15;
    return @(base | immField | ((uint32_t)rt2.num << 10) | ((uint32_t)baseReg.num << 5) | (uint32_t)rt1.num);
  }

  if (err) {
    *err = VMASMError(VMARM64AssemblerErrorUnsupportedMnemonic, line,
                      [NSString stringWithFormat:@"unsupported mnemonic '%@'", mnemonic]);
  }
  return nil;
}

@implementation VMARM64Assembler

+ (NSDictionary *)assemble:(NSString *)source error:(NSError **)err {
  if (![source isKindOfClass:[NSString class]] || VMASMTrim(source).length == 0) {
    if (err) *err = VMASMError(VMARM64AssemblerErrorEmptyInput, 0, @"assembly input is empty");
    return nil;
  }

  NSMutableArray<NSDictionary *> *lines = [NSMutableArray array];
  NSMutableDictionary<NSString *, NSNumber *> *labels = [NSMutableDictionary dictionary];
  NSArray<NSString *> *rawLines = [source componentsSeparatedByCharactersInSet:[NSCharacterSet newlineCharacterSet]];
  NSInteger offset = 0;
  NSInteger lineNo = 0;
  NSCharacterSet *whitespace = [NSCharacterSet whitespaceCharacterSet];
  NSCharacterSet *alnum = [NSCharacterSet alphanumericCharacterSet];

  for (NSString *rawLine in rawLines) {
    lineNo++;
    NSString *lineText = rawLine;
    NSRange comment = [lineText rangeOfString:@"//"];
    if (comment.location != NSNotFound) lineText = [lineText substringToIndex:comment.location];
    NSArray<NSString *> *segments = [lineText componentsSeparatedByString:@";"];
    for (NSString *segment in segments) {
      NSString *text = VMASMTrim(segment);
      if (text.length == 0) continue;

      // 支持 `label:` 独立定义或用 `label: instr` 同行定义。
      NSRange colon = [text rangeOfString:@":"];
      if (colon.location != NSNotFound) {
        NSString *label = VMASMTrim([text substringToIndex:colon.location]);
        NSString *rest = VMASMTrim([text substringFromIndex:colon.location + 1]);
        BOOL validLabel = label.length > 0;
        if (validLabel) {
          unichar first = [label characterAtIndex:0];
          if (!([[NSCharacterSet letterCharacterSet] characterIsMember:first] || first == '_')) validLabel = NO;
          for (NSUInteger i = 1; validLabel && i < label.length; i++) {
            unichar c = [label characterAtIndex:i];
            if (!([alnum characterIsMember:c] || c == '_' || c == '.' || c == '$')) validLabel = NO;
          }
        }
        if (!validLabel) {
          if (err) *err = VMASMError(VMARM64AssemblerErrorSyntax, lineNo, @"invalid label definition");
          return nil;
        }
        if (labels[label] != nil) {
          if (err) *err = VMASMError(VMARM64AssemblerErrorSyntax, lineNo,
                                     [NSString stringWithFormat:@"duplicate label '%@'", label]);
          return nil;
        }
        labels[label] = @(offset);
        if (rest.length == 0) continue;
        text = rest;
      }

      NSRange ws = [text rangeOfCharacterFromSet:whitespace];
      NSString *mnemonic = nil;
      NSString *operandText = @"";
      if (ws.location == NSNotFound) {
        mnemonic = text.lowercaseString;
      } else {
        mnemonic = [[text substringToIndex:ws.location] lowercaseString];
        operandText = VMASMTrim([text substringFromIndex:ws.location]);
      }
      if (mnemonic.length == 0) {
        if (err) *err = VMASMError(VMARM64AssemblerErrorSyntax, lineNo, @"missing mnemonic");
        return nil;
      }
      NSArray<NSString *> *operands = VMASMSplitOperands(operandText, lineNo, err);
      if (!operands) return nil;
      if (lines.count >= kVMASMMaxInstructions) {
        if (err) *err = VMASMError(VMARM64AssemblerErrorImmediateOutOfRange, lineNo,
                                   [NSString stringWithFormat:@"too many instructions (max %lu)",
                                                              (unsigned long)kVMASMMaxInstructions]);
        return nil;
      }
      [lines addObject:@{@"line" : @(lineNo),
                         @"source" : text,
                         @"mnemonic" : mnemonic,
                         @"operands" : operands ?: @[],
                         @"offset" : @(offset)}];
      offset += 4;
    }
  }

  if (lines.count == 0) {
    if (err) *err = VMASMError(VMARM64AssemblerErrorEmptyInput, 0, @"assembly input contains no instructions");
    return nil;
  }

  NSMutableArray<NSDictionary *> *results = [NSMutableArray arrayWithCapacity:lines.count];
  NSMutableArray<NSNumber *> *allBytes = [NSMutableArray array];
  NSMutableString *hexOutput = [NSMutableString stringWithCapacity:lines.count * 8];
  for (NSDictionary *line in lines) {
    NSInteger lineNoValue = [line[@"line"] integerValue];
    NSInteger offsetValue = [line[@"offset"] integerValue];
    NSError *encodeError = nil;
    NSNumber *encoded = VMASMEncodeOne(line[@"mnemonic"], line[@"operands"], offsetValue, labels, lineNoValue, &encodeError);
    if (!encoded) {
      if (err) *err = encodeError ?: VMASMError(VMARM64AssemblerErrorSyntax, lineNoValue, @"encoding failed");
      return nil;
    }
    uint32_t insn = encoded.unsignedIntValue;
    uint8_t bytes[4] = {
      (uint8_t)(insn & 0xFF), (uint8_t)((insn >> 8) & 0xFF),
      (uint8_t)((insn >> 16) & 0xFF), (uint8_t)((insn >> 24) & 0xFF),
    };
    NSString *hex = [NSString stringWithFormat:@"%02X%02X%02X%02X", bytes[0], bytes[1], bytes[2], bytes[3]];
    [hexOutput appendString:hex];
    for (int i = 0; i < 4; i++) [allBytes addObject:@(bytes[i])];
    [results addObject:@{
      @"index" : @(results.count),
      @"line" : @(lineNoValue),
      @"source" : line[@"source"] ?: @"",
      @"hex" : hex,
      @"opcode" : [NSString stringWithFormat:@"0x%08X", insn],
      @"word" : @(insn),
    }];
  }
  return @{
    @"count" : @(results.count),
    @"hex" : [hexOutput copy],
    @"bytes" : [allBytes copy],
    @"instructions" : [results copy],
  };
}

@end
