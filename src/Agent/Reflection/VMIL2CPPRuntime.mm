#import "VMIL2CPPRuntime.h"

#import "../VMCoreAdapter.h"

#include <stdint.h>
#include <stdlib.h>
#include <string.h>

NSString *const VMIL2CPPRuntimeErrorDomain = @"com.vanson.mod.agent.il2cppruntime";

static const uint32_t kVMIL2CPPSanity = 0xFAB11BAFu;
static const uint64_t kVMIL2CPPMinHeaderSize = 168;
static const NSUInteger kVMIL2CPPMaxCStringLength = 512;
static const NSUInteger kVMIL2CPPDefaultLimit = 50;
static const NSUInteger kVMIL2CPPMaxLimit = 200;
static const NSUInteger kVMIL2CPPMaxScanTypeDefs = 100000;
static const NSUInteger kVMIL2CPPMaxScanMethods = 300000;
static const NSUInteger kVMIL2CPPMaxScanFields = 300000;
static const NSUInteger kVMIL2CPPMaxFieldsPerClass = 256;
static const NSUInteger kVMIL2CPPMaxMethodsPerClass = 256;
static const NSUInteger kVMIL2CPPDefaultMaxInstances = 20;
static const NSUInteger kVMIL2CPPMaxInstancesCap = 100;

/// 各 metadata 版本/子版本的记录布局（由 IL2CPP metadata 结构定义整理，仅使用已校验字段）。
typedef struct {
  int version;
  const char *layoutName;
  uint32_t typeStride;
  uint32_t typeFieldStartOffset;
  uint32_t typeMethodStartOffset;
  uint32_t typeFieldCountOffset;
  uint32_t typeMethodCountOffset;
  uint32_t methodStride;
  uint32_t methodParameterCountOffset;
  uint32_t fieldStride;
} VMIL2CPPLayout;

static const VMIL2CPPLayout kVMIL2CPPLayout240 = {
  24, "24.0", 104, 48, 52, 84, 80, 56, 54, 16
};
static const VMIL2CPPLayout kVMIL2CPPLayout241 = {
  24, "24.1", 100, 44, 48, 80, 76, 52, 50, 12
};
static const VMIL2CPPLayout kVMIL2CPPLayout242 = {
  24, "24.2+", 92, 36, 40, 72, 68, 32, 30, 12
};
static const VMIL2CPPLayout kVMIL2CPPLayout27 = {
  27, "27", 88, 32, 36, 68, 64, 32, 30, 12
};
static const VMIL2CPPLayout kVMIL2CPPLayout29 = {
  29, "29", 88, 32, 36, 68, 64, 32, 30, 12
};
static const VMIL2CPPLayout kVMIL2CPPLayout31 = {
  31, "31", 88, 32, 36, 68, 64, 36, 34, 12
};

@interface VMIL2CPPMetadata : NSObject {
@public
  const uint8_t *bytes;
  uint64_t fileLength;
  int32_t headerVersion;
  VMIL2CPPLayout layout;
  uint32_t stringOffset;
  uint32_t stringSize;
  uint32_t typeDefOffset;
  uint32_t typeDefSize;
  uint32_t methodsOffset;
  uint32_t methodsSize;
  uint32_t fieldsOffset;
  uint32_t fieldsSize;
  uint32_t typeCount;
  uint32_t methodCount;
  uint32_t fieldCount;
}
@property (nonatomic, copy) NSString *path;
@property (nonatomic, strong) NSData *data;
@end

@implementation VMIL2CPPMetadata
@end

#pragma mark - Helpers

static NSError *VMIL2CPPError(VMIL2CPPRuntimeErrorCode code, NSString *message) {
  return [NSError errorWithDomain:VMIL2CPPRuntimeErrorDomain
                             code:code
                         userInfo:@{NSLocalizedDescriptionKey : message ?: @"il2cpp runtime error"}];
}

static NSString *VMIL2CPPTrim(id raw) {
  if (![raw isKindOfClass:[NSString class]]) return @"";
  return [(NSString *)raw stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
}

static void VMIL2CPPBumpStat(NSMutableDictionary *stats, NSString *key) {
  NSNumber *current = stats[key];
  stats[key] = @((current ? current.unsignedLongLongValue : 0) + 1);
}

static BOOL VMIL2CPPReadU16At(const uint8_t *bytes, uint64_t length, uint64_t offset, uint16_t *out) {
  if (!bytes || offset > length || length - offset < 2) return NO;
  uint16_t value = 0;
  memcpy(&value, bytes + offset, 2);
  if (out) *out = value;
  return YES;
}

static BOOL VMIL2CPPReadU32At(const uint8_t *bytes, uint64_t length, uint64_t offset, uint32_t *out) {
  if (!bytes || offset > length || length - offset < 4) return NO;
  uint32_t value = 0;
  memcpy(&value, bytes + offset, 4);
  if (out) *out = value;
  return YES;
}

static BOOL VMIL2CPPReadI32At(const uint8_t *bytes, uint64_t length, uint64_t offset, int32_t *out) {
  if (!bytes || offset > length || length - offset < 4) return NO;
  int32_t value = 0;
  memcpy(&value, bytes + offset, 4);
  if (out) *out = value;
  return YES;
}

/// string table 内按索引定位 NUL 结尾字符串区间（要求可打印、无控制字符、长度 <= 512）。
static BOOL VMIL2CPPStringRange(VMIL2CPPMetadata *meta,
                                uint32_t index,
                                uint64_t *startOut,
                                uint64_t *endOut) {
  if (!meta || meta->stringSize == 0) return NO;
  if (index >= meta->stringSize) return NO;
  uint64_t start = (uint64_t)meta->stringOffset + index;
  uint64_t limit = (uint64_t)meta->stringOffset + meta->stringSize;
  if (limit > meta->fileLength || start >= limit) return NO;
  uint64_t cap = start + kVMIL2CPPMaxCStringLength;
  if (cap > limit) cap = limit;
  for (uint64_t cursor = start; cursor < cap; cursor++) {
    uint8_t c = meta->bytes[cursor];
    if (c == 0) {
      if (startOut) *startOut = start;
      if (endOut) *endOut = cursor;
      return YES;
    }
    if (c < 0x20 || c == 0x7f) return NO;
  }
  return NO;
}

static NSString *VMIL2CPPString(VMIL2CPPMetadata *meta, uint32_t index, BOOL allowEmpty) {
  uint64_t start = 0, end = 0;
  if (!VMIL2CPPStringRange(meta, index, &start, &end)) return nil;
  NSUInteger length = (NSUInteger)(end - start);
  if (length == 0) return allowEmpty ? @"" : nil;
  NSString *string = [[NSString alloc] initWithBytes:meta->bytes + start
                                              length:length
                                            encoding:NSUTF8StringEncoding];
  return string.length > 0 ? string : nil;
}

/// 在 string table 指定索引的 C 字符串内做 ASCII 大小写不敏感子串匹配（避免为未命中项分配 NSString）。
static BOOL VMIL2CPPContainsCaseInsensitive(VMIL2CPPMetadata *meta,
                                            uint32_t index,
                                            const char *needle,
                                            size_t needleLength) {
  uint64_t start = 0, end = 0;
  if (!needle || needleLength == 0) return NO;
  if (!VMIL2CPPStringRange(meta, index, &start, &end)) return NO;
  uint64_t length = end - start;
  if (length < (uint64_t)needleLength) return NO;
  const uint8_t *haystack = meta->bytes + start;
  for (uint64_t i = 0; i + (uint64_t)needleLength <= length; i++) {
    size_t j = 0;
    for (; j < needleLength; j++) {
      uint8_t a = haystack[i + j];
      uint8_t b = (uint8_t)needle[j];
      if (a >= 'A' && a <= 'Z') a = (uint8_t)(a + 32);
      if (b >= 'A' && b <= 'Z') b = (uint8_t)(b + 32);
      if (a != b) break;
    }
    if (j == needleLength) return YES;
  }
  return NO;
}

static BOOL VMIL2CPPReadTypeDef(VMIL2CPPMetadata *meta,
                                uint32_t index,
                                uint32_t *nameIndex,
                                uint32_t *namespaceIndex,
                                int32_t *fieldStart,
                                int32_t *methodStart,
                                uint16_t *fieldNum,
                                uint16_t *methodNum) {
  if (!meta || index >= meta->typeCount) return NO;
  uint64_t base = (uint64_t)meta->typeDefOffset + (uint64_t)index * meta->layout.typeStride;
  if (base > meta->fileLength || meta->fileLength - base < meta->layout.typeStride) return NO;
  if (!VMIL2CPPReadU32At(meta->bytes, meta->fileLength, base + 0, nameIndex)) return NO;
  if (!VMIL2CPPReadU32At(meta->bytes, meta->fileLength, base + 4, namespaceIndex)) return NO;
  if (!VMIL2CPPReadI32At(meta->bytes, meta->fileLength, base + meta->layout.typeFieldStartOffset, fieldStart)) return NO;
  if (!VMIL2CPPReadI32At(meta->bytes, meta->fileLength, base + meta->layout.typeMethodStartOffset, methodStart)) return NO;
  if (!VMIL2CPPReadU16At(meta->bytes, meta->fileLength, base + meta->layout.typeFieldCountOffset, fieldNum)) return NO;
  if (!VMIL2CPPReadU16At(meta->bytes, meta->fileLength, base + meta->layout.typeMethodCountOffset, methodNum)) return NO;
  return YES;
}

static BOOL VMIL2CPPReadMethodDef(VMIL2CPPMetadata *meta,
                                  uint32_t index,
                                  uint32_t *nameIndex,
                                  int32_t *declaringType,
                                  int32_t *returnType,
                                  uint16_t *parameterCount) {
  if (!meta || index >= meta->methodCount) return NO;
  uint64_t base = (uint64_t)meta->methodsOffset + (uint64_t)index * meta->layout.methodStride;
  if (base > meta->fileLength || meta->fileLength - base < meta->layout.methodStride) return NO;
  if (!VMIL2CPPReadU32At(meta->bytes, meta->fileLength, base + 0, nameIndex)) return NO;
  if (!VMIL2CPPReadI32At(meta->bytes, meta->fileLength, base + 4, declaringType)) return NO;
  if (!VMIL2CPPReadI32At(meta->bytes, meta->fileLength, base + 8, returnType)) return NO;
  if (!VMIL2CPPReadU16At(meta->bytes, meta->fileLength, base + meta->layout.methodParameterCountOffset, parameterCount)) return NO;
  return YES;
}

static BOOL VMIL2CPPReadFieldDef(VMIL2CPPMetadata *meta,
                                 uint32_t index,
                                 uint32_t *nameIndex,
                                 int32_t *typeIndex) {
  if (!meta || index >= meta->fieldCount) return NO;
  uint64_t base = (uint64_t)meta->fieldsOffset + (uint64_t)index * meta->layout.fieldStride;
  if (base > meta->fileLength || meta->fileLength - base < meta->layout.fieldStride) return NO;
  if (!VMIL2CPPReadU32At(meta->bytes, meta->fileLength, base + 0, nameIndex)) return NO;
  if (!VMIL2CPPReadI32At(meta->bytes, meta->fileLength, base + 4, typeIndex)) return NO;
  return YES;
}

static NSString *VMIL2CPPTypeFullName(VMIL2CPPMetadata *meta, uint32_t typeIndex) {
  uint32_t nameIndex = 0, namespaceIndex = 0;
  if (!VMIL2CPPReadTypeDef(meta, typeIndex, &nameIndex, &namespaceIndex, NULL, NULL, NULL, NULL)) {
    return nil;
  }
  NSString *name = VMIL2CPPString(meta, nameIndex, NO);
  NSString *namespaceValue = VMIL2CPPString(meta, namespaceIndex, YES);
  if (name.length == 0 || !namespaceValue) return nil;
  if (namespaceValue.length > 0) return [NSString stringWithFormat:@"%@.%@", namespaceValue, name];
  return name;
}

#pragma mark - Metadata file location

static NSString *VMIL2CPPBundleRootFromExecutable(NSString *executablePath) {
  if (executablePath.length == 0) return nil;
  NSRange appRange = [executablePath rangeOfString:@".app/" options:NSCaseInsensitiveSearch];
  if (appRange.location != NSNotFound) {
    return [executablePath substringToIndex:appRange.location + 4];
  }
  NSRange appexRange = [executablePath rangeOfString:@".appex/" options:NSCaseInsensitiveSearch];
  if (appexRange.location != NSNotFound) {
    return [executablePath substringToIndex:appexRange.location + 6];
  }
  return [executablePath stringByDeletingLastPathComponent];
}

#pragma mark - Layout validation & header parse

static BOOL VMIL2CPPValidateLayoutCandidate(VMIL2CPPMetadata *meta, const VMIL2CPPLayout *layout) {
  if (!meta || !layout) return NO;
  if (layout->typeStride == 0 || layout->methodStride == 0 || layout->fieldStride == 0) return NO;
  if (meta->typeDefSize % layout->typeStride != 0) return NO;
  if (meta->methodsSize % layout->methodStride != 0) return NO;
  if (meta->fieldsSize % layout->fieldStride != 0) return NO;
  uint32_t typeCount = meta->typeDefSize / layout->typeStride;
  uint32_t methodCount = meta->methodsSize / layout->methodStride;
  uint32_t fieldCount = meta->fieldsSize / layout->fieldStride;
  if (typeCount > 0 && (uint64_t)meta->typeDefOffset + meta->typeDefSize > meta->fileLength) return NO;
  if (methodCount > 0 && (uint64_t)meta->methodsOffset + meta->methodsSize > meta->fileLength) return NO;
  if (fieldCount > 0 && (uint64_t)meta->fieldsOffset + meta->fieldsSize > meta->fileLength) return NO;
  if (methodCount > 0 && typeCount == 0) return NO;

  uint32_t sampleTypes = MIN(typeCount, (uint32_t)16);
  for (uint32_t i = 0; i < sampleTypes; i++) {
    uint64_t base = (uint64_t)meta->typeDefOffset + (uint64_t)i * layout->typeStride;
    if (base > meta->fileLength || meta->fileLength - base < layout->typeStride) return NO;
    uint32_t nameIndex = 0, namespaceIndex = 0;
    int32_t fieldStart = 0, methodStart = 0;
    uint16_t typeFields = 0, typeMethods = 0;
    if (!VMIL2CPPReadU32At(meta->bytes, meta->fileLength, base + 0, &nameIndex)) return NO;
    if (!VMIL2CPPReadU32At(meta->bytes, meta->fileLength, base + 4, &namespaceIndex)) return NO;
    if (!VMIL2CPPReadI32At(meta->bytes, meta->fileLength, base + layout->typeFieldStartOffset, &fieldStart)) return NO;
    if (!VMIL2CPPReadI32At(meta->bytes, meta->fileLength, base + layout->typeMethodStartOffset, &methodStart)) return NO;
    if (!VMIL2CPPReadU16At(meta->bytes, meta->fileLength, base + layout->typeFieldCountOffset, &typeFields)) return NO;
    if (!VMIL2CPPReadU16At(meta->bytes, meta->fileLength, base + layout->typeMethodCountOffset, &typeMethods)) return NO;
    if (VMIL2CPPString(meta, nameIndex, NO).length == 0) return NO;
    if (!VMIL2CPPString(meta, namespaceIndex, YES)) return NO;
    if (typeFields > 0 && (fieldStart < 0 || (uint64_t)(uint32_t)fieldStart + typeFields > fieldCount)) return NO;
    if (typeMethods > 0 && (methodStart < 0 || (uint64_t)(uint32_t)methodStart + typeMethods > methodCount)) return NO;
  }

  uint32_t sampleMethods = MIN(methodCount, (uint32_t)16);
  for (uint32_t i = 0; i < sampleMethods; i++) {
    uint64_t base = (uint64_t)meta->methodsOffset + (uint64_t)i * layout->methodStride;
    if (base > meta->fileLength || meta->fileLength - base < layout->methodStride) return NO;
    uint32_t nameIndex = 0;
    int32_t declaringType = 0;
    uint16_t parameterCount = 0;
    if (!VMIL2CPPReadU32At(meta->bytes, meta->fileLength, base + 0, &nameIndex)) return NO;
    if (!VMIL2CPPReadI32At(meta->bytes, meta->fileLength, base + 4, &declaringType)) return NO;
    if (!VMIL2CPPReadU16At(meta->bytes, meta->fileLength, base + layout->methodParameterCountOffset, &parameterCount)) return NO;
    (void)parameterCount;
    if (VMIL2CPPString(meta, nameIndex, NO).length == 0) return NO;
    if (declaringType < 0 || (uint32_t)declaringType >= typeCount) return NO;
  }

  uint32_t sampleFields = MIN(fieldCount, (uint32_t)16);
  for (uint32_t i = 0; i < sampleFields; i++) {
    uint64_t base = (uint64_t)meta->fieldsOffset + (uint64_t)i * layout->fieldStride;
    if (base > meta->fileLength || meta->fileLength - base < layout->fieldStride) return NO;
    uint32_t nameIndex = 0;
    int32_t typeIndex = 0;
    if (!VMIL2CPPReadU32At(meta->bytes, meta->fileLength, base + 0, &nameIndex)) return NO;
    if (!VMIL2CPPReadI32At(meta->bytes, meta->fileLength, base + 4, &typeIndex)) return NO;
    if (typeIndex < 0) return NO;
    if (VMIL2CPPString(meta, nameIndex, NO).length == 0) return NO;
  }
  return YES;
}

static BOOL VMIL2CPPValidateTableBounds(uint32_t offset, int32_t size, uint64_t fileLength) {
  if (size < 0) return NO;
  if (size == 0) return offset <= fileLength;
  if (offset < kVMIL2CPPMinHeaderSize) return NO;
  return (uint64_t)offset + (uint64_t)(uint32_t)size <= fileLength;
}

static VMIL2CPPMetadata *VMIL2CPPParseMetadata(NSData *data, NSString *path, NSError **err) {
  if (!data || data.length < kVMIL2CPPMinHeaderSize) {
    if (err) *err = VMIL2CPPError(VMIL2CPPRuntimeErrorUnsupported, @"invalid metadata: file too small");
    return nil;
  }
  const uint8_t *bytes = (const uint8_t *)data.bytes;
  uint64_t length = (uint64_t)data.length;
  uint32_t sanity = 0;
  int32_t version = 0;
  if (!VMIL2CPPReadU32At(bytes, length, 0, &sanity) || !VMIL2CPPReadI32At(bytes, length, 4, &version)) {
    if (err) *err = VMIL2CPPError(VMIL2CPPRuntimeErrorUnsupported, @"invalid metadata: truncated header");
    return nil;
  }
  if (sanity != kVMIL2CPPSanity) {
    if (err) {
      *err = VMIL2CPPError(VMIL2CPPRuntimeErrorUnsupported,
                           [NSString stringWithFormat:@"invalid metadata: bad sanity 0x%08x", sanity]);
    }
    return nil;
  }
  if (version != 24 && version != 27 && version != 29 && version != 31) {
    if (err) {
      *err = VMIL2CPPError(VMIL2CPPRuntimeErrorUnsupported,
                           [NSString stringWithFormat:@"unsupported global-metadata.dat version %d (supported: 24, 27, 29, 31)", version]);
    }
    return nil;
  }

  uint32_t stringLiteralOffset = 0, stringOffset = 0, methodsOffset = 0, fieldsOffset = 0, typeDefOffset = 0;
  int32_t stringSize = 0, methodsSize = 0, fieldsSize = 0, typeDefSize = 0;
  if (!VMIL2CPPReadU32At(bytes, length, 8, &stringLiteralOffset) ||
      !VMIL2CPPReadU32At(bytes, length, 24, &stringOffset) ||
      !VMIL2CPPReadI32At(bytes, length, 28, &stringSize) ||
      !VMIL2CPPReadU32At(bytes, length, 48, &methodsOffset) ||
      !VMIL2CPPReadI32At(bytes, length, 52, &methodsSize) ||
      !VMIL2CPPReadU32At(bytes, length, 96, &fieldsOffset) ||
      !VMIL2CPPReadI32At(bytes, length, 100, &fieldsSize) ||
      !VMIL2CPPReadU32At(bytes, length, 160, &typeDefOffset) ||
      !VMIL2CPPReadI32At(bytes, length, 164, &typeDefSize)) {
    if (err) *err = VMIL2CPPError(VMIL2CPPRuntimeErrorUnsupported, @"invalid metadata: truncated header fields");
    return nil;
  }
  if (stringSize <= 0 || stringOffset < kVMIL2CPPMinHeaderSize ||
      (uint64_t)stringOffset + (uint64_t)(uint32_t)stringSize > length) {
    if (err) *err = VMIL2CPPError(VMIL2CPPRuntimeErrorUnsupported, @"invalid metadata: string table out of file bounds");
    return nil;
  }
  if (!VMIL2CPPValidateTableBounds(methodsOffset, methodsSize, length) ||
      !VMIL2CPPValidateTableBounds(fieldsOffset, fieldsSize, length) ||
      !VMIL2CPPValidateTableBounds(typeDefOffset, typeDefSize, length)) {
    if (err) *err = VMIL2CPPError(VMIL2CPPRuntimeErrorUnsupported, @"invalid metadata: metadata table out of file bounds");
    return nil;
  }

  VMIL2CPPMetadata *meta = [[VMIL2CPPMetadata alloc] init];
  meta.path = path ?: @"";
  meta.data = data;
  meta->bytes = bytes;
  meta->fileLength = length;
  meta->headerVersion = version;
  meta->stringOffset = stringOffset;
  meta->stringSize = (uint32_t)stringSize;
  meta->methodsOffset = methodsOffset;
  meta->methodsSize = (uint32_t)methodsSize;
  meta->fieldsOffset = fieldsOffset;
  meta->fieldsSize = (uint32_t)fieldsSize;
  meta->typeDefOffset = typeDefOffset;
  meta->typeDefSize = (uint32_t)typeDefSize;

  const VMIL2CPPLayout *chosen = NULL;
  if (version == 27) {
    if (VMIL2CPPValidateLayoutCandidate(meta, &kVMIL2CPPLayout27)) chosen = &kVMIL2CPPLayout27;
  } else if (version == 29) {
    if (VMIL2CPPValidateLayoutCandidate(meta, &kVMIL2CPPLayout29)) chosen = &kVMIL2CPPLayout29;
  } else if (version == 31) {
    if (VMIL2CPPValidateLayoutCandidate(meta, &kVMIL2CPPLayout31)) chosen = &kVMIL2CPPLayout31;
  } else {
    if (stringLiteralOffset == 264) {
      if (VMIL2CPPValidateLayoutCandidate(meta, &kVMIL2CPPLayout242)) chosen = &kVMIL2CPPLayout242;
    } else {
      BOOL ok240 = VMIL2CPPValidateLayoutCandidate(meta, &kVMIL2CPPLayout240);
      BOOL ok241 = VMIL2CPPValidateLayoutCandidate(meta, &kVMIL2CPPLayout241);
      if (ok240 && !ok241) {
        chosen = &kVMIL2CPPLayout240;
      } else if (ok241 && !ok240) {
        chosen = &kVMIL2CPPLayout241;
      } else if (ok240 && ok241) {
        int32_t imagesSize = 0;
        if (length >= 184) (void)VMIL2CPPReadI32At(bytes, length, 180, &imagesSize);
        if (imagesSize > 0 && (imagesSize % 40 == 0) && (imagesSize % 32 != 0)) {
          chosen = &kVMIL2CPPLayout241;
        } else if (imagesSize > 0 && (imagesSize % 32 == 0) && (imagesSize % 40 != 0)) {
          chosen = &kVMIL2CPPLayout240;
        } else if (err) {
          *err = VMIL2CPPError(VMIL2CPPRuntimeErrorUnsupported,
                               @"Unsupported: ambiguous version 24 metadata layout (24.0/24.1)");
        }
      }
    }
  }
  if (!chosen) {
    if (err && *err == nil) {
      *err = VMIL2CPPError(VMIL2CPPRuntimeErrorUnsupported,
                           [NSString stringWithFormat:@"invalid metadata: version %d layout validation failed", version]);
    }
    return nil;
  }
  meta->layout = *chosen;
  meta->typeCount = meta->typeDefSize / chosen->typeStride;
  meta->methodCount = meta->methodsSize / chosen->methodStride;
  meta->fieldCount = meta->fieldsSize / chosen->fieldStride;
  return meta;
}

static VMIL2CPPMetadata *VMIL2CPPLoadMetadata(NSError **err) {
  VMCoreAdapter *adapter = [VMCoreAdapter shared];
  NSError *pathError = nil;
  NSString *executablePath = [adapter targetExecutablePathWithError:&pathError];
  if (executablePath.length == 0) {
    if (err) {
      if (pathError.code == VMCoreAdapterErrorNotAttached) {
        *err = VMIL2CPPError(VMIL2CPPRuntimeErrorNotAttached, pathError.localizedDescription ?: @"no process attached");
      } else {
        *err = VMIL2CPPError(VMIL2CPPRuntimeErrorEngineFailure,
                             pathError.localizedDescription ?: @"failed to resolve target executable path");
      }
    }
    return nil;
  }
  NSString *bundleRoot = VMIL2CPPBundleRootFromExecutable(executablePath);
  if (bundleRoot.length == 0) {
    if (err) *err = VMIL2CPPError(VMIL2CPPRuntimeErrorUnsupported, @"Unsupported: cannot infer app bundle root from target path");
    return nil;
  }
  NSArray<NSString *> *candidates = @[
    [bundleRoot stringByAppendingPathComponent:@"Data/Managed/Metadata/global-metadata.dat"],
    [bundleRoot stringByAppendingPathComponent:@"Frameworks/UnityFramework.framework/Data/Managed/Metadata/global-metadata.dat"],
  ];
  NSFileManager *fileManager = [NSFileManager defaultManager];
  NSData *loadedData = nil;
  NSString *loadedPath = nil;
  NSString *deniedPath = nil;
  for (NSString *candidate in candidates) {
    BOOL isDirectory = NO;
    if (![fileManager fileExistsAtPath:candidate isDirectory:&isDirectory] || isDirectory) continue;
    if (![fileManager isReadableFileAtPath:candidate]) {
      if (!deniedPath) deniedPath = candidate;
      continue;
    }
    NSError *readError = nil;
    NSData *data = [NSData dataWithContentsOfFile:candidate options:NSDataReadingMappedIfSafe error:&readError];
    if (!data) {
      if (readError.code == NSFileReadNoPermissionError || readError.code == NSFileReadNoSuchFileError) {
        if (!deniedPath) deniedPath = candidate;
      }
      continue;
    }
    loadedData = data;
    loadedPath = candidate;
    break;
  }
  if (!loadedData) {
    if (err) {
      NSString *tried = [candidates componentsJoinedByString:@", "];
      if (deniedPath.length > 0) {
        *err = VMIL2CPPError(VMIL2CPPRuntimeErrorUnsupported,
                             [NSString stringWithFormat:@"Unsupported: Unity IL2CPP metadata is not readable (permission denied / sandbox): %@; requires readable app container or jailbreak; tried: %@",
                                                        deniedPath, tried]);
      } else {
        *err = VMIL2CPPError(VMIL2CPPRuntimeErrorUnsupported,
                             [NSString stringWithFormat:@"Unsupported: Unity IL2CPP metadata not found (target is not Unity IL2CPP or metadata path missing); tried: %@",
                                                        tried]);
      }
    }
    return nil;
  }
  return VMIL2CPPParseMetadata(loadedData, loadedPath, err);
}

@implementation VMIL2CPPRuntime

+ (nullable NSDictionary *)searchSymbolsWithKeyword:(NSString *)keyword
                                              kind:(nullable NSString *)kind
                                             limit:(NSUInteger)limit
                                             error:(NSError **)err {
  NSString *trimmedKeyword = VMIL2CPPTrim(keyword);
  if (trimmedKeyword.length == 0) {
    if (err) *err = VMIL2CPPError(VMIL2CPPRuntimeErrorInvalidArgument, @"keyword is required");
    return nil;
  }
  NSString *kindValue = VMIL2CPPTrim(kind).lowercaseString;
  if (kindValue.length == 0) kindValue = @"all";
  BOOL allowedKind = [kindValue isEqualToString:@"class"] || [kindValue isEqualToString:@"method"] ||
                     [kindValue isEqualToString:@"field"] || [kindValue isEqualToString:@"all"];
  if (!allowedKind) {
    if (err) {
      *err = VMIL2CPPError(VMIL2CPPRuntimeErrorInvalidArgument,
                           [NSString stringWithFormat:@"unsupported kind '%@' (expected class|method|field|all)", kind ?: @""]);
    }
    return nil;
  }
  BOOL wantClass = [kindValue isEqualToString:@"all"] || [kindValue isEqualToString:@"class"];
  BOOL wantMethod = [kindValue isEqualToString:@"all"] || [kindValue isEqualToString:@"method"];
  BOOL wantField = [kindValue isEqualToString:@"all"] || [kindValue isEqualToString:@"field"];
  NSUInteger resultLimit = limit == 0 ? kVMIL2CPPDefaultLimit : limit;
  if (resultLimit > kVMIL2CPPMaxLimit) resultLimit = kVMIL2CPPMaxLimit;

  VMIL2CPPMetadata *meta = VMIL2CPPLoadMetadata(err);
  if (!meta) return nil;

  NSMutableArray<NSDictionary *> *results = [NSMutableArray array];
  NSMutableDictionary *stats = [NSMutableDictionary dictionary];
  BOOL truncated = NO;
  BOOL stopAll = NO;
  BOOL hasMethodResults = NO;
  const char *needle = trimmedKeyword.UTF8String;
  size_t needleLength = needle ? strlen(needle) : 0;
  if (!needle || needleLength == 0) {
    if (err) *err = VMIL2CPPError(VMIL2CPPRuntimeErrorInvalidArgument, @"keyword is required");
    return nil;
  }

  if (wantClass && !stopAll) {
    NSUInteger scanned = 0;
    for (uint32_t i = 0; i < meta->typeCount && !stopAll; i++) {
      if (scanned >= kVMIL2CPPMaxScanTypeDefs) {
        VMIL2CPPBumpStat(stats, @"table_scan_limit_reached");
        truncated = YES;
        break;
      }
      scanned++;
      uint32_t nameIndex = 0, namespaceIndex = 0;
      if (!VMIL2CPPReadTypeDef(meta, i, &nameIndex, &namespaceIndex, NULL, NULL, NULL, NULL)) {
        VMIL2CPPBumpStat(stats, @"invalid_type_definitions");
        continue;
      }
      NSString *name = VMIL2CPPString(meta, nameIndex, NO);
      NSString *namespaceValue = VMIL2CPPString(meta, namespaceIndex, YES);
      if (name.length == 0 || !namespaceValue) {
        VMIL2CPPBumpStat(stats, @"unresolved_strings");
        continue;
      }
      NSString *fullName = namespaceValue.length > 0
                               ? [NSString stringWithFormat:@"%@.%@", namespaceValue, name]
                               : name;
      BOOL matched = ([name rangeOfString:trimmedKeyword options:NSCaseInsensitiveSearch].location != NSNotFound) ||
                     ([fullName rangeOfString:trimmedKeyword options:NSCaseInsensitiveSearch].location != NSNotFound);
      if (!matched) continue;
      [results addObject:@{
        @"kind" : @"class",
        @"name" : name,
        @"namespace" : namespaceValue,
        @"full_name" : fullName,
        @"type_index" : @(i),
      }];
      if (results.count >= resultLimit) {
        truncated = YES;
        stopAll = YES;
        break;
      }
    }
  }

  if (wantMethod && !stopAll) {
    NSUInteger scanned = 0;
    for (uint32_t i = 0; i < meta->methodCount && !stopAll; i++) {
      if (scanned >= kVMIL2CPPMaxScanMethods) {
        VMIL2CPPBumpStat(stats, @"table_scan_limit_reached");
        truncated = YES;
        break;
      }
      scanned++;
      uint32_t nameIndex = 0;
      int32_t declaringType = 0, returnType = 0;
      uint16_t parameterCount = 0;
      if (!VMIL2CPPReadMethodDef(meta, i, &nameIndex, &declaringType, &returnType, &parameterCount)) {
        VMIL2CPPBumpStat(stats, @"invalid_method_definitions");
        continue;
      }
      if (!VMIL2CPPContainsCaseInsensitive(meta, nameIndex, needle, needleLength)) continue;
      NSString *name = VMIL2CPPString(meta, nameIndex, NO);
      if (name.length == 0) {
        VMIL2CPPBumpStat(stats, @"unresolved_strings");
        continue;
      }
      NSString *declaringName = @"";
      if (declaringType >= 0 && (uint32_t)declaringType < meta->typeCount) {
        NSString *full = VMIL2CPPTypeFullName(meta, (uint32_t)declaringType);
        if (full.length > 0) declaringName = full;
      }
      [results addObject:@{
        @"kind" : @"method",
        @"name" : name,
        @"declaring_type" : declaringName,
        @"declaring_type_index" : @(declaringType),
        @"return_type_index" : @(returnType),
        @"parameter_count" : @(parameterCount),
        @"method_index" : @(i),
      }];
      hasMethodResults = YES;
      if (results.count >= resultLimit) {
        truncated = YES;
        stopAll = YES;
        break;
      }
    }
  }

  if (wantField && !stopAll) {
    NSUInteger scanned = 0;
    for (uint32_t i = 0; i < meta->fieldCount && !stopAll; i++) {
      if (scanned >= kVMIL2CPPMaxScanFields) {
        VMIL2CPPBumpStat(stats, @"table_scan_limit_reached");
        truncated = YES;
        break;
      }
      scanned++;
      uint32_t nameIndex = 0;
      int32_t typeIndex = 0;
      if (!VMIL2CPPReadFieldDef(meta, i, &nameIndex, &typeIndex)) {
        VMIL2CPPBumpStat(stats, @"invalid_field_definitions");
        continue;
      }
      if (!VMIL2CPPContainsCaseInsensitive(meta, nameIndex, needle, needleLength)) continue;
      NSString *name = VMIL2CPPString(meta, nameIndex, NO);
      if (name.length == 0) {
        VMIL2CPPBumpStat(stats, @"unresolved_strings");
        continue;
      }
      [results addObject:@{
        @"kind" : @"field",
        @"name" : name,
        @"type_index" : @(typeIndex),
        @"field_index" : @(i),
      }];
      if (results.count >= resultLimit) {
        truncated = YES;
        stopAll = YES;
        break;
      }
    }
  }

  NSMutableArray<NSString *> *notes = [NSMutableArray array];
  if (hasMethodResults) {
    [notes addObject:@"method signatures (return/parameter types) are not resolved in metadata-only mode; parameter_count/declaring_type are provided"];
  }
  NSMutableDictionary *out = [@{
    @"keyword" : trimmedKeyword,
    @"kind" : kindValue,
    @"metadata_version" : @(meta->headerVersion),
    @"layout" : [NSString stringWithUTF8String:meta->layout.layoutName] ?: @"",
    @"file_path" : meta.path ?: @"",
    @"supported_versions" : @[ @24, @27, @29, @31 ],
    @"limit" : @(resultLimit),
    @"count" : @(results.count),
    @"truncated" : @(truncated),
    @"results" : [results copy],
    @"type_count" : @(meta->typeCount),
    @"method_count" : @(meta->methodCount),
    @"field_count" : @(meta->fieldCount),
    @"stats" : [stats copy],
    @"signatures_available" : @NO,
  } mutableCopy];
  if (notes.count > 0) out[@"note"] = [notes componentsJoinedByString:@"; "];
  return [out copy];
}

+ (nullable NSDictionary *)inspectClassNamed:(NSString *)className
                               findInstances:(BOOL)findInstances
                               maxInstances:(NSUInteger)maxInstances
                                      error:(NSError **)err {
  NSString *wanted = VMIL2CPPTrim(className);
  if (wanted.length == 0) {
    if (err) *err = VMIL2CPPError(VMIL2CPPRuntimeErrorInvalidArgument, @"className is required");
    return nil;
  }
  NSUInteger instanceCap = maxInstances == 0 ? kVMIL2CPPDefaultMaxInstances : maxInstances;
  if (instanceCap > kVMIL2CPPMaxInstancesCap) instanceCap = kVMIL2CPPMaxInstancesCap;

  VMIL2CPPMetadata *meta = VMIL2CPPLoadMetadata(err);
  if (!meta) return nil;

  NSMutableDictionary *stats = [NSMutableDictionary dictionary];
  BOOL foundFull = NO;
  BOOL foundSimple = NO;
  NSUInteger simpleMatchCount = 0;
  NSUInteger scanned = 0;
  uint32_t selectedIndex = 0;
  int32_t selectedFieldStart = 0, selectedMethodStart = 0;
  uint16_t selectedFieldCount = 0, selectedMethodCount = 0;
  NSString *selectedName = nil;
  NSString *selectedNamespace = nil;
  BOOL scanLimitHit = NO;

  for (uint32_t i = 0; i < meta->typeCount; i++) {
    if (scanned >= kVMIL2CPPMaxScanTypeDefs) {
      VMIL2CPPBumpStat(stats, @"table_scan_limit_reached");
      scanLimitHit = YES;
      break;
    }
    scanned++;
    uint32_t nameIndex = 0, namespaceIndex = 0;
    int32_t fieldStart = 0, methodStart = 0;
    uint16_t fieldNum = 0, methodNum = 0;
    if (!VMIL2CPPReadTypeDef(meta, i, &nameIndex, &namespaceIndex, &fieldStart, &methodStart, &fieldNum, &methodNum)) {
      VMIL2CPPBumpStat(stats, @"invalid_type_definitions");
      continue;
    }
    NSString *name = VMIL2CPPString(meta, nameIndex, NO);
    NSString *namespaceValue = VMIL2CPPString(meta, namespaceIndex, YES);
    if (name.length == 0 || !namespaceValue) {
      VMIL2CPPBumpStat(stats, @"unresolved_strings");
      continue;
    }
    NSString *fullName = namespaceValue.length > 0
                             ? [NSString stringWithFormat:@"%@.%@", namespaceValue, name]
                             : name;
    if ([wanted isEqualToString:fullName]) {
      foundFull = YES;
      selectedIndex = i;
      selectedFieldStart = fieldStart;
      selectedMethodStart = methodStart;
      selectedFieldCount = fieldNum;
      selectedMethodCount = methodNum;
      selectedName = name;
      selectedNamespace = namespaceValue;
      break;
    }
    if ([wanted caseInsensitiveCompare:name] == NSOrderedSame) {
      simpleMatchCount++;
      if (!foundSimple) {
        foundSimple = YES;
        selectedIndex = i;
        selectedFieldStart = fieldStart;
        selectedMethodStart = methodStart;
        selectedFieldCount = fieldNum;
        selectedMethodCount = methodNum;
        selectedName = name;
        selectedNamespace = namespaceValue;
      }
    }
  }

  if (!foundFull && !foundSimple) {
    if (err) {
      NSString *layoutName = [NSString stringWithUTF8String:meta->layout.layoutName] ?: @"";
      NSMutableString *detail = [NSMutableString stringWithFormat:
        @"IL2CPP class '%@' not found (metadata_version=%d, layout=%@, type_definitions_scanned=%lu)",
        wanted, meta->headerVersion, layoutName, (unsigned long)scanned];
      if (scanLimitHit) [detail appendString:@"; type definition scan limit reached"];
      *err = VMIL2CPPError(VMIL2CPPRuntimeErrorNotFound, [detail copy]);
    }
    return nil;
  }

  BOOL partial = NO;
  NSMutableArray<NSString *> *notes = [NSMutableArray array];
  NSMutableArray<NSDictionary *> *fields = [NSMutableArray array];
  BOOL fieldsAvailable = NO;
  if (selectedFieldCount == 0) {
    fieldsAvailable = YES;
  } else if (selectedFieldStart < 0 ||
             (uint64_t)(uint32_t)selectedFieldStart + (uint64_t)selectedFieldCount > meta->fieldCount) {
    partial = YES;
    VMIL2CPPBumpStat(stats, @"invalid_type_definitions");
    [notes addObject:@"type field range out of metadata bounds"];
  } else {
    fieldsAvailable = YES;
    NSUInteger parseCount = MIN((NSUInteger)selectedFieldCount, kVMIL2CPPMaxFieldsPerClass);
    if ((NSUInteger)selectedFieldCount > kVMIL2CPPMaxFieldsPerClass) {
      partial = YES;
      [notes addObject:[NSString stringWithFormat:@"fields truncated to %lu", (unsigned long)kVMIL2CPPMaxFieldsPerClass]];
    }
    for (NSUInteger j = 0; j < parseCount; j++) {
      uint32_t fieldIndex = (uint32_t)selectedFieldStart + (uint32_t)j;
      uint32_t nameIndex = 0;
      int32_t typeIndex = 0;
      if (!VMIL2CPPReadFieldDef(meta, fieldIndex, &nameIndex, &typeIndex)) {
        VMIL2CPPBumpStat(stats, @"invalid_field_definitions");
        partial = YES;
        [notes addObject:@"field definitions partially unreadable"];
        continue;
      }
      NSString *fieldName = VMIL2CPPString(meta, nameIndex, NO);
      if (fieldName.length == 0) {
        VMIL2CPPBumpStat(stats, @"unresolved_strings");
        partial = YES;
        [notes addObject:@"field name strings partially unreadable"];
        continue;
      }
      [fields addObject:@{
        @"index" : @(j),
        @"name" : fieldName,
        @"type_index" : @(typeIndex),
      }];
    }
  }

  NSMutableArray<NSDictionary *> *methods = [NSMutableArray array];
  BOOL methodsAvailable = NO;
  if (selectedMethodCount == 0) {
    methodsAvailable = YES;
  } else if (selectedMethodStart < 0 ||
             (uint64_t)(uint32_t)selectedMethodStart + (uint64_t)selectedMethodCount > meta->methodCount) {
    partial = YES;
    VMIL2CPPBumpStat(stats, @"invalid_type_definitions");
    [notes addObject:@"type method range out of metadata bounds"];
  } else {
    methodsAvailable = YES;
    NSUInteger parseCount = MIN((NSUInteger)selectedMethodCount, kVMIL2CPPMaxMethodsPerClass);
    if ((NSUInteger)selectedMethodCount > kVMIL2CPPMaxMethodsPerClass) {
      partial = YES;
      [notes addObject:[NSString stringWithFormat:@"methods truncated to %lu", (unsigned long)kVMIL2CPPMaxMethodsPerClass]];
    }
    for (NSUInteger j = 0; j < parseCount; j++) {
      uint32_t methodIndex = (uint32_t)selectedMethodStart + (uint32_t)j;
      uint32_t nameIndex = 0;
      int32_t declaringType = 0, returnType = 0;
      uint16_t parameterCount = 0;
      if (!VMIL2CPPReadMethodDef(meta, methodIndex, &nameIndex, &declaringType, &returnType, &parameterCount)) {
        VMIL2CPPBumpStat(stats, @"invalid_method_definitions");
        partial = YES;
        [notes addObject:@"method definitions partially unreadable"];
        continue;
      }
      NSString *methodName = VMIL2CPPString(meta, nameIndex, NO);
      if (methodName.length == 0) {
        VMIL2CPPBumpStat(stats, @"unresolved_strings");
        partial = YES;
        [notes addObject:@"method name strings partially unreadable"];
        continue;
      }
      NSString *declaringName = @"";
      if (declaringType >= 0 && (uint32_t)declaringType < meta->typeCount) {
        NSString *full = VMIL2CPPTypeFullName(meta, (uint32_t)declaringType);
        if (full.length > 0) declaringName = full;
      }
      [methods addObject:@{
        @"index" : @(j),
        @"name" : methodName,
        @"declaring_type" : declaringName,
        @"parameter_count" : @(parameterCount),
        @"return_type_index" : @(returnType),
      }];
    }
    if (parseCount > 0) {
      partial = YES;
      [notes addObject:@"method signatures (return/parameter types) are not resolved in metadata-only mode; only name/declaring_type/parameter_count are provided"];
    }
  }
  [notes addObject:@"field offsets and resolved field type names are not available in metadata-only mode"];
  NSString *fullSelectedName = selectedNamespace.length > 0
                                   ? [NSString stringWithFormat:@"%@.%@", selectedNamespace, selectedName]
                                   : selectedName;
  BOOL ambiguous = !foundFull && simpleMatchCount > 1;
  if (ambiguous) {
    [notes addObject:[NSString stringWithFormat:@"%lu classes matched simple name; returned first (pass Namespace.Class)",
                                                (unsigned long)simpleMatchCount]];
  }

  NSMutableDictionary *out = [@{
    @"class" : fullSelectedName ?: wanted,
    @"name" : selectedName ?: @"",
    @"namespace" : selectedNamespace ?: @"",
    @"metadata_version" : @(meta->headerVersion),
    @"layout" : [NSString stringWithUTF8String:meta->layout.layoutName] ?: @"",
    @"file_path" : meta.path ?: @"",
    @"supported_versions" : @[ @24, @27, @29, @31 ],
    @"type_definition_index" : @(selectedIndex),
    @"match_mode" : foundFull ? @"full" : @"simple_name",
    @"ambiguous" : @(ambiguous),
    @"fields" : [fields copy],
    @"field_count" : @(fields.count),
    @"declared_field_count" : @(selectedFieldCount),
    @"fields_available" : @(fieldsAvailable),
    @"methods" : [methods copy],
    @"method_count" : @(methods.count),
    @"declared_method_count" : @(selectedMethodCount),
    @"methods_available" : @(methodsAvailable),
    @"offsets_available" : @NO,
    @"type_names_available" : @NO,
    @"signatures_available" : @NO,
    @"partial" : @(partial),
    @"type_definitions_scanned" : @(scanned),
    @"stats" : [stats copy],
  } mutableCopy];
  if (findInstances) {
    out[@"instances"] = @[];
    out[@"instance_count"] = @0;
    out[@"instance_scan"] = @{
      @"unsupported" : @YES,
      @"max_instances" : @(instanceCap),
      @"note" : @"findInstances requires runtime Il2CppClass mapping; metadata-only mode performs no memory scan",
    };
  }
  if (notes.count > 0) out[@"note"] = [notes componentsJoinedByString:@"; "];
  return [out copy];
}

@end
