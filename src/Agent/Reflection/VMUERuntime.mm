#import "VMUERuntime.h"

#import "../VMCoreAdapter.h"
#import "../Analysis/VMFrameworkDetector.h"
#import "../Analysis/VMMachOImage.h"

#include <stdint.h>
#include <stdlib.h>
#include <string.h>

NSString *const VMUERuntimeErrorDomain = @"com.vanson.mod.agent.ueruntime";

static const NSUInteger kVMUEDefaultLimit = 50;
static const NSUInteger kVMUEMaxLimit = 200;
static const NSUInteger kVMUEDefaultMaxInstances = 20;
static const NSUInteger kVMUEMaxInstancesCap = 100;
static const uint32_t kVMUEMaxChunks = 512;
static const uint32_t kVMUEMaxElementsCap = 2000000;
static const uint32_t kVMUEMaxFNameBlockIndex = 8192;
static const uint32_t kVMUEMaxFNameComparisonIndex = 0x1FFFFFFF;
static const uint32_t kVMUEMaxFNameLength = 1023;
static const NSUInteger kVMUEMaxFNameReadBytes = 512;
static const NSUInteger kVMUEScanChunkBytes = 256u * 1024u;
static const uint64_t kVMUEMaxSectionScanBytes = 16ULL * 1024ULL * 1024ULL;
static const uint64_t kVMUEMaxTotalScanBytes = 32ULL * 1024ULL * 1024ULL;
static const NSTimeInterval kVMUEMaxDiscoverySeconds = 3.0;
static const NSTimeInterval kVMUEMaxEnumerationSeconds = 3.0;
static const NSTimeInterval kVMUEMaxInstanceSeconds = 2.0;
static const NSUInteger kVMUEMaxGOptionsValidations = 64;
static const NSUInteger kVMUEMaxNamePoolCandidates = 256;
static const NSUInteger kVMUEMaxSampleObjects = 16;
static const NSUInteger kVMUEMaxSampleItems = 64;
static const NSUInteger kVMUEScanObjectSlice = 512;
static const NSUInteger kVMUEMaxScanObjects = 200000;
static const NSUInteger kVMUEMaxInstanceScanObjects = 200000;
static const uint64_t kVMUEMaxEnumerationBytes = 64ULL * 1024ULL * 1024ULL;
static const NSUInteger kVMUEMaxProperties = 128;
static const NSUInteger kVMUEMaxFunctions = 128;

/// 候选布局 profile：仅作为“特征发现 + 严格校验”的候选参数；校验不通过即 Unsupported，不强行解析。
typedef struct {
  const char *name;
  uint32_t fnameStride;
  uint32_t fnameWideMask;
  uint32_t fnameLenShift;
  uint32_t chunkItems;
  uint32_t itemSize;
  uint32_t itemInternalIndexOffset;
  uint32_t objectInternalIndexOffset;
  uint32_t objectClassOffset;
  uint32_t objectNameOffset;
  uint32_t structChildrenOffset;
  uint32_t structChildPropertiesOffset;
  uint32_t fieldNextOffset;
} VMUEProfile;

static const VMUEProfile kVMUEProfileFNameStride2 = {
  "UE4/5-arm64-fname2", 2, 0x0001, 6, 65536, 24, 8, 12, 16, 24, 56, 64, 40
};
static const VMUEProfile kVMUEProfileFNameStride1 = {
  "UE4/5-arm64-fname1", 1, 0x0001, 6, 65536, 24, 8, 12, 16, 24, 56, 64, 40
};
static const VMUEProfile *const kVMUEProfileList[2] = {
  &kVMUEProfileFNameStride2,
  &kVMUEProfileFNameStride1,
};

typedef struct {
  uint64_t objectsPtr;
  uint32_t maxElements;
  uint32_t numElements;
  uint32_t maxChunks;
  uint32_t numChunks;
} VMUEGObjectsStruct;

@interface VMUEDiscovery : NSObject
@property (nonatomic, assign) const VMUEProfile *profile;
@property (nonatomic, copy) NSString *profileName;
@property (nonatomic, assign) uint64_t gobjectsAddress;
@property (nonatomic, assign) uint32_t maxElements;
@property (nonatomic, assign) uint32_t numElements;
@property (nonatomic, assign) uint32_t maxChunks;
@property (nonatomic, assign) uint32_t numChunks;
@property (nonatomic, strong) NSData *chunkPointersData;
@property (nonatomic, assign) uint64_t namePoolBlocksAddress;
@property (nonatomic, strong) NSArray<NSDictionary *> *moduleRanges;
@property (nonatomic, strong) NSMutableDictionary *probeStats;
@end

@implementation VMUEDiscovery
@end

typedef void (^VMUEObjectVisitor)(uint64_t objectAddress,
                                  uint64_t classAddress,
                                  uint32_t objectIndex,
                                  NSString *objectName,
                                  NSString *className,
                                  BOOL *stop);

#pragma mark - Helpers

static NSError *VMUEError(VMUERuntimeErrorCode code, NSString *message) {
  return [NSError errorWithDomain:VMUERuntimeErrorDomain
                             code:code
                         userInfo:@{NSLocalizedDescriptionKey : message ?: @"ue runtime error"}];
}

static NSString *VMUETrim(id raw) {
  if (![raw isKindOfClass:[NSString class]]) return @"";
  return [(NSString *)raw stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
}

static NSString *VMUEHex(uint64_t value) {
  return [NSString stringWithFormat:@"0x%llx", (unsigned long long)value];
}

static void VMUEBumpStat(NSMutableDictionary *stats, NSString *key) {
  NSNumber *current = stats[key];
  stats[key] = @((current ? current.unsignedLongLongValue : 0) + 1);
}

static NSString *VMUEProbeSummary(NSDictionary *stats) {
  NSArray<NSString *> *keys = [stats.allKeys sortedArrayUsingSelector:@selector(compare:)];
  NSMutableArray<NSString *> *parts = [NSMutableArray arrayWithCapacity:keys.count];
  for (NSString *key in keys) {
    [parts addObject:[NSString stringWithFormat:@"%@=%@", key, stats[key]]];
  }
  return parts.count > 0 ? [parts componentsJoinedByString:@","] : @"none";
}

static BOOL VMUEIsCanonical(uint64_t address) {
  return address >= 0x10000ULL && address < 0x0000800000000000ULL;
}

static BOOL VMUEParseHexString(id raw, uint64_t *out) {
  if (![raw isKindOfClass:[NSString class]]) return NO;
  NSString *text = [(NSString *)raw stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
  if (text.length == 0) return NO;
  const char *cstr = text.UTF8String;
  if (!cstr) return NO;
  char *end = NULL;
  unsigned long long value = strtoull(cstr, &end, 0);
  if (end == cstr || (end && *end != '\0')) return NO;
  if (out) *out = (uint64_t)value;
  return YES;
}

static NSData *VMUEReadData(VMCoreAdapter *adapter, uint64_t address, NSUInteger length) {
  if (!adapter || length == 0 || !VMUEIsCanonical(address)) return nil;
  if (address > UINT64_MAX - (uint64_t)length) return nil;
  return [adapter readRawMemoryAt:address length:length error:NULL];
}

static BOOL VMUEInModuleRanges(uint64_t address, NSArray<NSDictionary *> *ranges) {
  if (!VMUEIsCanonical(address)) return NO;
  for (NSDictionary *range in ranges) {
    uint64_t base = [range[@"base"] unsignedLongLongValue];
    uint64_t end = [range[@"end"] unsignedLongLongValue];
    if (address >= base && address < end) return YES;
  }
  return NO;
}

static NSArray<NSDictionary *> *VMUEModuleRangesFromModules(NSArray<NSDictionary *> *modules) {
  NSMutableArray<NSDictionary *> *ranges = [NSMutableArray array];
  for (NSDictionary *module in modules) {
    uint64_t base = 0, end = 0;
    if (!VMUEParseHexString(module[@"base"], &base) || !VMUEParseHexString(module[@"end"], &end)) continue;
    if (!VMUEIsCanonical(base) || end <= base) continue;
    [ranges addObject:@{@"base" : @(base), @"end" : @(end)}];
  }
  return [ranges copy];
}

#pragma mark - Framework gate & modules

static NSDictionary *VMUERequireUnrealTarget(NSError **err) {
  NSError *frameworkError = nil;
  NSDictionary *result = [VMFrameworkDetector detectWithError:&frameworkError];
  if (!result) {
    if (err) {
      if (frameworkError.code == VMFrameworkDetectorErrorNotAttached) {
        *err = VMUEError(VMUERuntimeErrorNotAttached, frameworkError.localizedDescription ?: @"no process attached");
      } else {
        *err = VMUEError(VMUERuntimeErrorEngineFailure,
                         frameworkError.localizedDescription ?: @"framework detection failed");
      }
    }
    return nil;
  }
  NSArray<NSDictionary *> *frameworks = [result[@"frameworks"] isKindOfClass:[NSArray class]] ? result[@"frameworks"] : @[];
  NSDictionary *unrealEntry = nil;
  for (NSDictionary *entry in frameworks) {
    if ([entry[@"id"] isEqualToString:@"unreal_engine"]) {
      unrealEntry = entry;
      break;
    }
  }
  BOOL detected = unrealEntry != nil && [unrealEntry[@"detected"] boolValue];
  if (!detected) {
    if (err) {
      NSArray *detectedIDs = [result[@"detected_ids"] isKindOfClass:[NSArray class]] ? result[@"detected_ids"] : @[];
      NSString *ids = detectedIDs.count > 0 ? [detectedIDs componentsJoinedByString:@","] : @"none";
      *err = VMUEError(VMUERuntimeErrorUnsupported,
                       [NSString stringWithFormat:@"Unsupported: Unreal Engine target not detected (detected_ids=[%@]); GObjects probing skipped", ids]);
    }
    return nil;
  }
  NSMutableArray<NSString *> *evidence = [NSMutableArray array];
  NSArray *rawEvidence = [unrealEntry[@"evidence"] isKindOfClass:[NSArray class]] ? unrealEntry[@"evidence"] : @[];
  for (id item in rawEvidence) {
    if ([item isKindOfClass:[NSString class]] && [(NSString *)item length] > 0) [evidence addObject:item];
  }
  if (evidence.count == 0) {
    if (err) {
      *err = VMUEError(VMUERuntimeErrorUnsupported,
                       @"Unsupported: Unreal Engine detected but no usable UE module evidence; GObjects probing skipped");
    }
    return nil;
  }
  return @{@"evidence" : [evidence copy]};
}

static NSArray<NSDictionary *> *VMUELoadModules(NSError **err) {
  NSError *listError = nil;
  NSDictionary *snapshot = [[VMCoreAdapter shared] listModulesWithError:&listError];
  if (!snapshot) {
    if (err) {
      if (listError.code == VMCoreAdapterErrorNotAttached) {
        *err = VMUEError(VMUERuntimeErrorNotAttached, listError.localizedDescription ?: @"no process attached");
      } else {
        *err = VMUEError(VMUERuntimeErrorEngineFailure, listError.localizedDescription ?: @"failed to list modules");
      }
    }
    return nil;
  }
  return [snapshot[@"modules"] isKindOfClass:[NSArray class]] ? snapshot[@"modules"] : @[];
}

static NSArray<NSDictionary *> *VMUECollectDataSections(NSArray<NSDictionary *> *modules,
                                                        NSArray<NSString *> *evidenceNames,
                                                        NSMutableDictionary *stats) {
  NSMutableArray<NSDictionary *> *sections = [NSMutableArray array];
  NSMutableSet<NSString *> *seen = [NSMutableSet set];
  uint64_t totalBudget = 0;
  for (NSString *evidenceName in evidenceNames) {
    if ([seen containsObject:evidenceName]) continue;
    [seen addObject:evidenceName];
    NSString *matchedName = nil;
    for (NSDictionary *module in modules) {
      NSString *name = [module[@"name"] isKindOfClass:[NSString class]] ? module[@"name"] : @"";
      NSString *path = [module[@"path"] isKindOfClass:[NSString class]] ? module[@"path"] : @"";
      if ([name isEqualToString:evidenceName] ||
          [[path lastPathComponent] isEqualToString:evidenceName] ||
          [name rangeOfString:evidenceName].location != NSNotFound) {
        matchedName = name.length > 0 ? name : evidenceName;
        break;
      }
    }
    if (matchedName.length == 0) {
      VMUEBumpStat(stats, @"ue_module_not_found");
      continue;
    }
    NSError *imageError = nil;
    VMMachOImage *image = [VMMachOImage imageForModuleName:matchedName error:&imageError];
    if (!image) {
      VMUEBumpStat(stats, @"ue_image_parse_failures");
      continue;
    }
    for (NSDictionary *section in image.sections) {
      if (totalBudget >= kVMUEMaxTotalScanBytes) break;
      NSString *segname = [section[@"segname"] isKindOfClass:[NSString class]] ? section[@"segname"] : @"";
      if (!([segname isEqualToString:@"__DATA"] ||
            [segname isEqualToString:@"__DATA_CONST"] ||
            [segname isEqualToString:@"__DATA_DIRTY"])) {
        continue;
      }
      uint64_t address = [section[@"address"] unsignedLongLongValue];
      uint64_t size = [section[@"size"] unsignedLongLongValue];
      if (size < 32 || address < 0x10000ULL) continue;
      uint64_t capped = MIN(size, kVMUEMaxSectionScanBytes);
      if (capped > kVMUEMaxTotalScanBytes - totalBudget) capped = kVMUEMaxTotalScanBytes - totalBudget;
      if (capped < 32) continue;
      [sections addObject:@{
        @"address" : @(address),
        @"size" : @(capped),
        @"module" : image.moduleName ?: matchedName,
      }];
      totalBudget += capped;
    }
  }
  if (sections.count == 0) VMUEBumpStat(stats, @"no_ue_data_sections");
  return [sections copy];
}

#pragma mark - GObjects prefilter / validation

static BOOL VMUEPrefilterGOptionsStruct(const uint8_t *window, uint32_t chunkItems, VMUEGObjectsStruct *out) {
  if (!window) return NO;
  uint64_t objectsPtr = 0, preallocated = 0;
  uint32_t maxElements = 0, numElements = 0, maxChunks = 0, numChunks = 0;
  memcpy(&objectsPtr, window + 0, 8);
  memcpy(&preallocated, window + 8, 8);
  memcpy(&maxElements, window + 16, 4);
  memcpy(&numElements, window + 20, 4);
  memcpy(&maxChunks, window + 24, 4);
  memcpy(&numChunks, window + 28, 4);
  if (preallocated != 0) return NO;
  if (!VMUEIsCanonical(objectsPtr) || (objectsPtr & 7ULL) != 0) return NO;
  if (maxElements == 0 || maxElements > kVMUEMaxElementsCap) return NO;
  if (numElements == 0 || numElements > maxElements) return NO;
  if (maxChunks == 0 || maxChunks > kVMUEMaxChunks) return NO;
  if (numChunks == 0 || numChunks > maxChunks) return NO;
  if ((uint64_t)maxElements > (uint64_t)maxChunks * (uint64_t)chunkItems) return NO;
  uint64_t neededChunks = ((uint64_t)numElements + (uint64_t)chunkItems - 1ULL) / (uint64_t)chunkItems;
  if (neededChunks > (uint64_t)numChunks) return NO;
  if (out) {
    out->objectsPtr = objectsPtr;
    out->maxElements = maxElements;
    out->numElements = numElements;
    out->maxChunks = maxChunks;
    out->numChunks = numChunks;
  }
  return YES;
}

static NSDictionary *VMUEValidateGOptionsCandidate(VMCoreAdapter *adapter,
                                                   uint64_t structAddr,
                                                   const VMUEGObjectsStruct *info,
                                                   const VMUEProfile *profile,
                                                   NSArray<NSDictionary *> *ranges,
                                                   NSMutableDictionary *stats) {
  NSUInteger chunksBytes = (NSUInteger)info->numChunks * 8u;
  NSData *chunkPointersData = VMUEReadData(adapter, info->objectsPtr, chunksBytes);
  if (!chunkPointersData || chunkPointersData.length != chunksBytes) {
    VMUEBumpStat(stats, @"chunk_pointer_read_failures");
    return nil;
  }
  const uint8_t *cp = (const uint8_t *)chunkPointersData.bytes;
  for (uint32_t ci = 0; ci < info->numChunks; ci++) {
    uint64_t chunkPtr = 0;
    memcpy(&chunkPtr, cp + (NSUInteger)ci * 8, 8);
    if (!VMUEIsCanonical(chunkPtr) || (chunkPtr & 7ULL) != 0) {
      VMUEBumpStat(stats, @"invalid_chunk_pointers");
      return nil;
    }
    NSData *probe = VMUEReadData(adapter, chunkPtr, 8);
    if (!probe || probe.length != 8) {
      VMUEBumpStat(stats, @"unreadable_chunks");
      return nil;
    }
  }

  NSMutableArray<NSDictionary *> *sampled = [NSMutableArray array];
  NSUInteger sampledItems = 0;
  for (uint32_t ci = 0; ci < info->numChunks && sampled.count < kVMUEMaxSampleObjects && sampledItems < kVMUEMaxSampleItems; ci++) {
    uint64_t chunkPtr = 0;
    memcpy(&chunkPtr, cp + (NSUInteger)ci * 8, 8);
    uint64_t startGlobal = (uint64_t)ci * (uint64_t)profile->chunkItems;
    if (startGlobal >= (uint64_t)info->numElements) break;
    uint64_t itemsInChunk = MIN((uint64_t)profile->chunkItems, (uint64_t)info->numElements - startGlobal);
    NSUInteger take = (NSUInteger)MIN(itemsInChunk, (uint64_t)(kVMUEMaxSampleItems - sampledItems));
    if (take == 0) break;
    NSUInteger itemsBytes = take * profile->itemSize;
    NSData *itemsData = VMUEReadData(adapter, chunkPtr, itemsBytes);
    if (!itemsData || itemsData.length != itemsBytes) {
      VMUEBumpStat(stats, @"chunk_item_read_failures");
      return nil;
    }
    const uint8_t *ib = (const uint8_t *)itemsData.bytes;
    for (NSUInteger j = 0; j < take; j++) {
      sampledItems++;
      const uint8_t *item = ib + j * profile->itemSize;
      uint64_t objectPtr = 0;
      int32_t itemInternalIndex = 0;
      memcpy(&objectPtr, item + 0, 8);
      memcpy(&itemInternalIndex, item + profile->itemInternalIndexOffset, 4);
      if (objectPtr == 0) continue;
      uint64_t globalIndex = startGlobal + (uint64_t)j;
      if ((uint64_t)(uint32_t)itemInternalIndex != globalIndex) {
        VMUEBumpStat(stats, @"invalid_item_internal_index");
        return nil;
      }
      if (!VMUEIsCanonical(objectPtr) || (objectPtr & 7ULL) != 0) {
        VMUEBumpStat(stats, @"invalid_object_pointers");
        return nil;
      }
      NSData *objectData = VMUEReadData(adapter, objectPtr, 40);
      if (!objectData || objectData.length != 40) {
        VMUEBumpStat(stats, @"unreadable_objects");
        return nil;
      }
      const uint8_t *ob = (const uint8_t *)objectData.bytes;
      uint64_t vtable = 0;
      memcpy(&vtable, ob + 0, 8);
      if (!VMUEInModuleRanges(vtable, ranges)) {
        VMUEBumpStat(stats, @"invalid_object_vtables");
        return nil;
      }
      int32_t objectInternalIndex = 0;
      memcpy(&objectInternalIndex, ob + profile->objectInternalIndexOffset, 4);
      if ((uint64_t)(uint32_t)objectInternalIndex != globalIndex) {
        VMUEBumpStat(stats, @"invalid_object_internal_index");
        return nil;
      }
      uint64_t classPtr = 0;
      memcpy(&classPtr, ob + profile->objectClassOffset, 8);
      if (!VMUEIsCanonical(classPtr) || (classPtr & 7ULL) != 0 || classPtr == objectPtr) {
        VMUEBumpStat(stats, @"invalid_class_pointers");
        return nil;
      }
      NSData *classData = VMUEReadData(adapter, classPtr, 40);
      if (!classData || classData.length != 40) {
        VMUEBumpStat(stats, @"unreadable_classes");
        return nil;
      }
      const uint8_t *cb = (const uint8_t *)classData.bytes;
      uint64_t classVtable = 0;
      memcpy(&classVtable, cb + 0, 8);
      if (!VMUEInModuleRanges(classVtable, ranges)) {
        VMUEBumpStat(stats, @"invalid_class_vtables");
        return nil;
      }
      int32_t classInternalIndex = 0;
      memcpy(&classInternalIndex, cb + profile->objectInternalIndexOffset, 4);
      if (classInternalIndex < 0 || (uint64_t)(uint32_t)classInternalIndex >= (uint64_t)info->numElements) {
        VMUEBumpStat(stats, @"invalid_class_internal_index");
        return nil;
      }
      uint32_t objectFName = 0, classFName = 0;
      int32_t objectNumber = 0, classNumber = 0;
      memcpy(&objectFName, ob + profile->objectNameOffset, 4);
      memcpy(&objectNumber, ob + profile->objectNameOffset + 4, 4);
      memcpy(&classFName, cb + profile->objectNameOffset, 4);
      memcpy(&classNumber, cb + profile->objectNameOffset + 4, 4);
      if (objectFName > kVMUEMaxFNameComparisonIndex || classFName > kVMUEMaxFNameComparisonIndex ||
          objectNumber < 0 || objectNumber > 0xFFFF || classNumber < 0 || classNumber > 0xFFFF) {
        VMUEBumpStat(stats, @"invalid_fname_refs");
        return nil;
      }
      [sampled addObject:@{
        @"object" : @(objectPtr),
        @"class" : @(classPtr),
        @"index" : @(globalIndex),
        @"object_fname" : @(objectFName),
        @"class_fname" : @(classFName),
      }];
      if (sampled.count >= kVMUEMaxSampleObjects) break;
    }
  }
  if (sampled.count == 0) {
    VMUEBumpStat(stats, @"no_valid_sampled_objects");
    return nil;
  }
  return @{
    @"struct_addr" : @(structAddr),
    @"objects_ptr" : @(info->objectsPtr),
    @"max_elements" : @(info->maxElements),
    @"num_elements" : @(info->numElements),
    @"max_chunks" : @(info->maxChunks),
    @"num_chunks" : @(info->numChunks),
    @"chunk_pointers" : chunkPointersData,
    @"sampled" : [sampled copy],
    @"score" : @(sampled.count),
  };
}

#pragma mark - FName pool validation

static NSString *VMUEReadFNameAt(VMCoreAdapter *adapter,
                                 uint64_t blocksAddress,
                                 uint32_t comparisonIndex,
                                 const VMUEProfile *profile) {
  if (!VMUEIsCanonical(blocksAddress) || comparisonIndex > kVMUEMaxFNameComparisonIndex) return nil;
  uint32_t blockIndex = comparisonIndex >> 16;
  uint32_t offset = comparisonIndex & 0xFFFFu;
  if (blockIndex >= kVMUEMaxFNameBlockIndex) return nil;
  uint64_t blockSlot = blocksAddress + (uint64_t)blockIndex * 8ULL;
  if (blockSlot < blocksAddress) return nil;
  NSData *blockPtrData = VMUEReadData(adapter, blockSlot, 8);
  if (!blockPtrData || blockPtrData.length != 8) return nil;
  uint64_t blockPtr = 0;
  memcpy(&blockPtr, blockPtrData.bytes, 8);
  if (!VMUEIsCanonical(blockPtr)) return nil;
  uint64_t delta = (uint64_t)offset * (uint64_t)profile->fnameStride;
  if (blockPtr > UINT64_MAX - delta) return nil;
  uint64_t entryAddress = blockPtr + delta;
  if (!VMUEIsCanonical(entryAddress)) return nil;

  const NSUInteger capacities[6] = { kVMUEMaxFNameReadBytes, 256, 128, 64, 32, 16 };
  for (NSUInteger ci = 0; ci < 6; ci++) {
    NSUInteger capacity = capacities[ci];
    NSData *entryData = VMUEReadData(adapter, entryAddress, capacity);
    if (!entryData || entryData.length != capacity) continue;
    const uint8_t *bytes = (const uint8_t *)entryData.bytes;
    uint16_t header = 0;
    memcpy(&header, bytes, 2);
    BOOL wide = (header & profile->fnameWideMask) != 0;
    uint32_t length = (uint32_t)((header >> profile->fnameLenShift) & 0x3FFu);
    if (length == 0 || length > kVMUEMaxFNameLength) return nil;
    NSUInteger required = 2 + (NSUInteger)length * (wide ? 2 : 1);
    if (required > capacity) return nil;
    const uint8_t *text = bytes + 2;
    if (wide) {
      for (uint32_t i = 0; i < length; i++) {
        uint16_t ch = 0;
        memcpy(&ch, text + (NSUInteger)i * 2, 2);
        if (ch < 0x20 || ch == 0x7f) return nil;
      }
      NSString *string = [[NSString alloc] initWithBytes:text
                                                 length:(NSUInteger)length * 2
                                               encoding:NSUTF16LittleEndianStringEncoding];
      return string.length > 0 ? string : nil;
    }
    for (uint32_t i = 0; i < length; i++) {
      uint8_t ch = text[i];
      if (ch < 0x20 || ch == 0x7f) return nil;
    }
    NSString *string = [[NSString alloc] initWithBytes:text
                                               length:(NSUInteger)length
                                             encoding:NSUTF8StringEncoding];
    return string.length > 0 ? string : nil;
  }
  return nil;
}

static NSString *VMUEResolveFNameFromObjectHeader(VMCoreAdapter *adapter,
                                                  NSData *objectHeader,
                                                  const VMUEProfile *profile,
                                                  uint64_t blocksAddress,
                                                  NSMutableDictionary *cache,
                                                  NSMutableDictionary *stats) {
  if (!objectHeader || objectHeader.length < (NSUInteger)(profile->objectNameOffset + 8)) return nil;
  const uint8_t *bytes = (const uint8_t *)objectHeader.bytes;
  uint32_t comparisonIndex = 0;
  int32_t number = 0;
  memcpy(&comparisonIndex, bytes + profile->objectNameOffset, 4);
  memcpy(&number, bytes + profile->objectNameOffset + 4, 4);
  if (comparisonIndex > kVMUEMaxFNameComparisonIndex || number < 0 || number > 0xFFFF) {
    VMUEBumpStat(stats, @"invalid_fname_refs");
    return nil;
  }
  NSNumber *key = @(comparisonIndex);
  id cached = cache[key];
  if (cached) {
    if ([cached isKindOfClass:[NSNull class]]) return nil;
    return (NSString *)cached;
  }
  NSString *name = VMUEReadFNameAt(adapter, blocksAddress, comparisonIndex, profile);
  if (name.length == 0) {
    cache[key] = [NSNull null];
    VMUEBumpStat(stats, @"unresolved_fname_strings");
    return nil;
  }
  cache[key] = name;
  return name;
}

static NSDictionary *VMUEValidateNamePoolWithProfile(VMCoreAdapter *adapter,
                                                     uint64_t blocksAddr,
                                                     NSArray<NSDictionary *> *sampled,
                                                     const VMUEProfile *profile) {
  if (!VMUEIsCanonical(blocksAddr) || (blocksAddr & 7ULL) != 0) return nil;
  if (sampled.count == 0) return nil;
  NSMutableArray<NSString *> *names = [NSMutableArray array];
  for (NSDictionary *sample in sampled) {
    uint32_t objectFName = [sample[@"object_fname"] unsignedIntValue];
    uint32_t classFName = [sample[@"class_fname"] unsignedIntValue];
    NSString *objectName = VMUEReadFNameAt(adapter, blocksAddr, objectFName, profile);
    if (objectName.length == 0) return nil;
    NSString *className = VMUEReadFNameAt(adapter, blocksAddr, classFName, profile);
    if (className.length == 0) return nil;
    [names addObject:objectName];
    [names addObject:className];
  }
  return @{
    @"blocks_addr" : @(blocksAddr),
    @"profile_name" : [NSString stringWithUTF8String:profile->name] ?: @"",
    @"profile" : [NSValue valueWithPointer:profile],
    @"score" : @(sampled.count),
    @"resolved_names" : [names copy],
  };
}

static NSArray<NSDictionary *> *VMUEFindNamePools(VMCoreAdapter *adapter,
                                                   NSArray<NSDictionary *> *sections,
                                                   NSDictionary *gopts,
                                                   NSMutableDictionary *stats,
                                                   NSDate *startDate) {
  NSMutableArray<NSDictionary *> *results = [NSMutableArray array];
  NSArray<NSDictionary *> *sampled = gopts[@"sampled"];
  if (sampled.count == 0) return @[];
  NSDictionary *firstSample = sampled.firstObject;
  uint32_t firstIndex = firstSample ? [firstSample[@"object_fname"] unsignedIntValue] : 0;
  NSUInteger attempts = 0;
  uint64_t totalRead = 0;
  BOOL stopAll = NO;

  for (NSDictionary *section in sections) {
    if (stopAll) break;
    uint64_t sectionAddr = [section[@"address"] unsignedLongLongValue];
    uint64_t sectionSize = [section[@"size"] unsignedLongLongValue];
    uint64_t offset = 0;
    while (offset + 8 <= sectionSize && !stopAll) {
      if (attempts >= kVMUEMaxNamePoolCandidates ||
          totalRead >= kVMUEMaxTotalScanBytes ||
          [[NSDate date] timeIntervalSinceDate:startDate] >= kVMUEMaxDiscoverySeconds) {
        stopAll = YES;
        break;
      }
      NSUInteger readLen = (NSUInteger)MIN((uint64_t)kVMUEScanChunkBytes, sectionSize - offset);
      if (readLen < 8) break;
      NSData *chunk = VMUEReadData(adapter, sectionAddr + offset, readLen);
      if (!chunk || chunk.length != readLen) {
        VMUEBumpStat(stats, @"data_section_read_failures");
        offset += readLen;
        continue;
      }
      totalRead += chunk.length;
      const uint8_t *bytes = (const uint8_t *)chunk.bytes;
      for (NSUInteger i = 0; i + 8 <= chunk.length && !stopAll; i += 8) {
        if (attempts >= kVMUEMaxNamePoolCandidates ||
            [[NSDate date] timeIntervalSinceDate:startDate] >= kVMUEMaxDiscoverySeconds) {
          stopAll = YES;
          break;
        }
        uint64_t block0 = 0;
        memcpy(&block0, bytes + i, 8);
        if (!VMUEIsCanonical(block0) || (block0 & 7ULL) != 0) continue;
        attempts++;
        uint64_t blocksAddr = sectionAddr + offset + (uint64_t)i;
        for (NSUInteger pi = 0; pi < 2; pi++) {
          const VMUEProfile *profile = kVMUEProfileList[pi];
          NSString *quick = VMUEReadFNameAt(adapter, blocksAddr, firstIndex, profile);
          if (quick.length == 0) continue;
          NSDictionary *valid = VMUEValidateNamePoolWithProfile(adapter, blocksAddr, sampled, profile);
          if (!valid) continue;
          [results addObject:valid];
          VMUEBumpStat(stats, @"valid_name_pool_candidates");
          if (results.count >= 4) {
            stopAll = YES;
            break;
          }
        }
      }
      offset += readLen;
    }
  }
  return [results copy];
}

#pragma mark - Discovery

static NSArray<NSDictionary *> *VMUEScanGOptionsCandidates(VMCoreAdapter *adapter,
                                                            NSArray<NSDictionary *> *sections,
                                                            const VMUEProfile *profile,
                                                            NSArray<NSDictionary *> *ranges,
                                                            NSMutableDictionary *stats,
                                                            NSDate *startDate) {
  NSMutableArray<NSDictionary *> *results = [NSMutableArray array];
  NSUInteger validations = 0;
  uint64_t totalRead = 0;
  BOOL stopAll = NO;
  for (NSDictionary *section in sections) {
    if (stopAll) break;
    uint64_t sectionAddr = [section[@"address"] unsignedLongLongValue];
    uint64_t sectionSize = [section[@"size"] unsignedLongLongValue];
    uint64_t offset = 0;
    while (offset + 32 <= sectionSize && !stopAll) {
      if (validations >= kVMUEMaxGOptionsValidations ||
          totalRead >= kVMUEMaxTotalScanBytes ||
          [[NSDate date] timeIntervalSinceDate:startDate] >= kVMUEMaxDiscoverySeconds) {
        stopAll = YES;
        VMUEBumpStat(stats, @"discovery_budget_reached");
        break;
      }
      uint64_t remaining = sectionSize - offset;
      NSUInteger readLen = (NSUInteger)MIN((uint64_t)kVMUEScanChunkBytes + 32ULL, remaining);
      if (readLen < 32) break;
      NSData *chunk = VMUEReadData(adapter, sectionAddr + offset, readLen);
      if (!chunk || chunk.length != readLen) {
        VMUEBumpStat(stats, @"data_section_read_failures");
        offset += MIN((uint64_t)kVMUEScanChunkBytes, remaining);
        continue;
      }
      totalRead += chunk.length;
      const uint8_t *bytes = (const uint8_t *)chunk.bytes;
      for (NSUInteger i = 0; i + 32 <= chunk.length && i < kVMUEScanChunkBytes; i += 8) {
        if (validations >= kVMUEMaxGOptionsValidations ||
            [[NSDate date] timeIntervalSinceDate:startDate] >= kVMUEMaxDiscoverySeconds) {
          stopAll = YES;
          VMUEBumpStat(stats, @"discovery_budget_reached");
          break;
        }
        VMUEGObjectsStruct info;
        if (!VMUEPrefilterGOptionsStruct(bytes + i, profile->chunkItems, &info)) continue;
        validations++;
        uint64_t candidateAddr = sectionAddr + offset + (uint64_t)i;
        NSDictionary *validated = VMUEValidateGOptionsCandidate(adapter, candidateAddr, &info, profile, ranges, stats);
        if (validated) {
          [results addObject:validated];
          VMUEBumpStat(stats, @"valid_gobjects_candidates");
        } else {
          VMUEBumpStat(stats, @"rejected_gobjects_candidates");
        }
      }
      if (remaining <= kVMUEScanChunkBytes) break;
      offset += kVMUEScanChunkBytes;
    }
  }
  return [results copy];
}

static VMUEDiscovery *VMUEDiscover(NSError **err) {
  NSMutableDictionary *stats = [NSMutableDictionary dictionary];
  NSDate *startDate = [NSDate date];
  NSDictionary *target = VMUERequireUnrealTarget(err);
  if (!target) return nil;

  NSArray<NSString *> *evidence = target[@"evidence"];
  NSArray<NSDictionary *> *modules = VMUELoadModules(err);
  if (!modules) return nil;
  NSArray<NSDictionary *> *ranges = VMUEModuleRangesFromModules(modules);
  if (ranges.count == 0) {
    if (err) *err = VMUEError(VMUERuntimeErrorUnsupported, @"Unsupported: no readable loaded module ranges for UE validation");
    return nil;
  }
  NSArray<NSDictionary *> *sections = VMUECollectDataSections(modules, evidence, stats);
  if (sections.count == 0) {
    if (err) {
      *err = VMUEError(VMUERuntimeErrorUnsupported,
                       [NSString stringWithFormat:@"Unsupported: Unreal Engine data sections unavailable for GObjects discovery; probe_stats=%@",
                                                  VMUEProbeSummary(stats)]);
    }
    return nil;
  }
  NSArray<NSDictionary *> *goptsList = VMUEScanGOptionsCandidates([VMCoreAdapter shared], sections, &kVMUEProfileFNameStride2, ranges, stats, startDate);
  if (goptsList.count == 0) {
    if (err) {
      *err = VMUEError(VMUERuntimeErrorUnsupported,
                       [NSString stringWithFormat:@"Unsupported: Unreal Engine GObjects layout validation failed; probe_stats=%@",
                                                  VMUEProbeSummary(stats)]);
    }
    return nil;
  }

  NSMutableArray<NSDictionary *> *combos = [NSMutableArray array];
  NSUInteger goptsLimit = MIN((NSUInteger)4, goptsList.count);
  for (NSUInteger gi = 0; gi < goptsLimit; gi++) {
    if ([[NSDate date] timeIntervalSinceDate:startDate] >= kVMUEMaxDiscoverySeconds) break;
    NSDictionary *gopts = goptsList[gi];
    NSArray<NSDictionary *> *pools = VMUEFindNamePools([VMCoreAdapter shared], sections, gopts, stats, startDate);
    for (NSDictionary *pool in pools) {
      [combos addObject:@{
        @"gopts" : gopts,
        @"pool" : pool,
        @"score" : gopts[@"score"] ?: @0,
      }];
    }
  }
  if (combos.count == 0) {
    if (err) {
      *err = VMUEError(VMUERuntimeErrorUnsupported,
                       [NSString stringWithFormat:@"Unsupported: Unreal Engine GObjects/FNamePool layout validation failed; probe_stats=%@",
                                                  VMUEProbeSummary(stats)]);
    }
    return nil;
  }
  NSInteger maxScore = -1;
  for (NSDictionary *combo in combos) {
    NSInteger score = [combo[@"score"] integerValue];
    if (score > maxScore) maxScore = score;
  }
  NSMutableArray<NSDictionary *> *top = [NSMutableArray array];
  for (NSDictionary *combo in combos) {
    if ([combo[@"score"] integerValue] == maxScore) [top addObject:combo];
  }
  if (top.count != 1) {
    if (err) {
      *err = VMUEError(VMUERuntimeErrorUnsupported,
                       [NSString stringWithFormat:@"Unsupported: ambiguous UE layout (%lu candidates with score %ld); probe_stats=%@",
                                                  (unsigned long)top.count, (long)maxScore, VMUEProbeSummary(stats)]);
    }
    return nil;
  }
  NSDictionary *chosen = top.firstObject;
  NSDictionary *gopts = chosen[@"gopts"];
  NSDictionary *pool = chosen[@"pool"];
  const VMUEProfile *profile = (const VMUEProfile *)[pool[@"profile"] pointerValue];
  if (!profile) {
    if (err) *err = VMUEError(VMUERuntimeErrorEngineFailure, @"internal error: missing UE layout profile");
    return nil;
  }
  VMUEDiscovery *disc = [[VMUEDiscovery alloc] init];
  disc.profile = profile;
  disc.profileName = [NSString stringWithUTF8String:profile->name] ?: @"";
  disc.gobjectsAddress = [gopts[@"struct_addr"] unsignedLongLongValue];
  disc.maxElements = [gopts[@"max_elements"] unsignedIntValue];
  disc.numElements = [gopts[@"num_elements"] unsignedIntValue];
  disc.maxChunks = [gopts[@"max_chunks"] unsignedIntValue];
  disc.numChunks = [gopts[@"num_chunks"] unsignedIntValue];
  disc.chunkPointersData = gopts[@"chunk_pointers"];
  disc.namePoolBlocksAddress = [pool[@"blocks_addr"] unsignedLongLongValue];
  disc.moduleRanges = ranges;
  disc.probeStats = stats;
  return disc;
}

#pragma mark - Bounded enumeration

static NSDictionary *VMUEEnumerateObjects(VMCoreAdapter *adapter,
                                          VMUEDiscovery *disc,
                                          NSUInteger maxObjects,
                                          NSTimeInterval timeLimit,
                                          uint64_t maxBytes,
                                          VMUEObjectVisitor visitor,
                                          NSMutableDictionary *stats) {
  NSDate *startDate = [NSDate date];
  uint64_t scannedBytes = 0;
  NSUInteger scannedObjects = 0;
  BOOL scanLimited = NO;
  BOOL stopped = NO;
  BOOL failed = NO;
  NSString *failure = @"";
  NSMutableDictionary *cache = [NSMutableDictionary dictionary];
  const VMUEProfile *profile = disc.profile;
  const uint8_t *cp = (const uint8_t *)disc.chunkPointersData.bytes;
  for (uint32_t ci = 0; ci < disc.numChunks && !stopped && !scanLimited && !failed; ci++) {
    uint64_t chunkPtr = 0;
    memcpy(&chunkPtr, cp + (NSUInteger)ci * 8, 8);
    uint64_t startGlobal = (uint64_t)ci * (uint64_t)profile->chunkItems;
    if (startGlobal >= (uint64_t)disc.numElements) break;
    uint64_t itemsInChunk = MIN((uint64_t)profile->chunkItems, (uint64_t)disc.numElements - startGlobal);
    for (uint64_t jStart = 0; jStart < itemsInChunk && !stopped && !scanLimited && !failed; jStart += kVMUEScanObjectSlice) {
      if (scannedObjects >= maxObjects || scannedBytes >= maxBytes ||
          [[NSDate date] timeIntervalSinceDate:startDate] >= timeLimit) {
        scanLimited = YES;
        break;
      }
      NSUInteger sliceCount = (NSUInteger)MIN((uint64_t)kVMUEScanObjectSlice, itemsInChunk - jStart);
      NSUInteger sliceBytes = sliceCount * profile->itemSize;
      NSData *itemsData = VMUEReadData(adapter, chunkPtr + jStart * (uint64_t)profile->itemSize, sliceBytes);
      if (!itemsData || itemsData.length != sliceBytes) {
        failed = YES;
        failure = @"GObjects chunk item read failed";
        VMUEBumpStat(stats, @"enumeration_chunk_read_failures");
        break;
      }
      scannedBytes += itemsData.length;
      const uint8_t *ib = (const uint8_t *)itemsData.bytes;
      for (NSUInteger k = 0; k < sliceCount; k++) {
        if (scannedObjects >= maxObjects || scannedBytes >= maxBytes ||
            (k % 64 == 0 && [[NSDate date] timeIntervalSinceDate:startDate] >= timeLimit)) {
          scanLimited = YES;
          break;
        }
        const uint8_t *item = ib + k * profile->itemSize;
        uint64_t objectPtr = 0;
        int32_t itemInternalIndex = 0;
        memcpy(&objectPtr, item + 0, 8);
        memcpy(&itemInternalIndex, item + profile->itemInternalIndexOffset, 4);
        if (objectPtr == 0) continue;
        scannedObjects++;
        uint64_t globalIndex = startGlobal + jStart + (uint64_t)k;
        if ((uint64_t)(uint32_t)itemInternalIndex != globalIndex) {
          VMUEBumpStat(stats, @"invalid_object_items");
          continue;
        }
        if (!VMUEIsCanonical(objectPtr) || (objectPtr & 7ULL) != 0) {
          VMUEBumpStat(stats, @"invalid_object_pointers");
          continue;
        }
        NSData *objectData = VMUEReadData(adapter, objectPtr, 40);
        if (!objectData || objectData.length != 40) {
          VMUEBumpStat(stats, @"unreadable_objects");
          continue;
        }
        const uint8_t *ob = (const uint8_t *)objectData.bytes;
        uint64_t vtable = 0;
        memcpy(&vtable, ob + 0, 8);
        if (!VMUEInModuleRanges(vtable, disc.moduleRanges)) {
          VMUEBumpStat(stats, @"invalid_object_vtables");
          continue;
        }
        int32_t objectInternalIndex = 0;
        memcpy(&objectInternalIndex, ob + profile->objectInternalIndexOffset, 4);
        if ((uint64_t)(uint32_t)objectInternalIndex != globalIndex) {
          VMUEBumpStat(stats, @"invalid_object_internal_index");
          continue;
        }
        uint64_t classPtr = 0;
        memcpy(&classPtr, ob + profile->objectClassOffset, 8);
        if (!VMUEIsCanonical(classPtr) || (classPtr & 7ULL) != 0 || classPtr == objectPtr) {
          VMUEBumpStat(stats, @"invalid_class_pointers");
          continue;
        }
        NSData *classData = VMUEReadData(adapter, classPtr, 40);
        if (!classData || classData.length != 40) {
          VMUEBumpStat(stats, @"unreadable_classes");
          continue;
        }
        uint64_t classVtable = 0;
        memcpy(&classVtable, classData.bytes, 8);
        if (!VMUEInModuleRanges(classVtable, disc.moduleRanges)) {
          VMUEBumpStat(stats, @"invalid_class_vtables");
          continue;
        }
        NSString *objectName = VMUEResolveFNameFromObjectHeader(adapter, objectData, profile, disc.namePoolBlocksAddress, cache, stats);
        if (objectName.length == 0) continue;
        NSString *className = VMUEResolveFNameFromObjectHeader(adapter, classData, profile, disc.namePoolBlocksAddress, cache, stats);
        if (className.length == 0) continue;
        scannedBytes += 80;
        BOOL stop = NO;
        if (visitor) {
          visitor(objectPtr, classPtr, (uint32_t)globalIndex, objectName, className, &stop);
        }
        if (stop) {
          stopped = YES;
          break;
        }
      }
    }
  }
  return @{
    @"ok" : @(!failed),
    @"error" : failure ?: @"",
    @"scan_limited" : @(scanLimited),
    @"stopped" : @(stopped),
    @"scanned_objects" : @(scannedObjects),
    @"scanned_bytes" : @((unsigned long long)scannedBytes),
  };
}

#pragma mark - UStruct chain inspection

static NSDictionary *VMUEScanFieldChain(VMCoreAdapter *adapter,
                                        uint64_t headAddress,
                                        NSString *expectedClassToken,
                                        NSUInteger maxCount,
                                        VMUEDiscovery *disc,
                                        NSMutableDictionary *nameCache,
                                        NSMutableDictionary *stats,
                                        NSString **failureOut) {
  if (headAddress == 0) return @{@"items" : @[], @"truncated" : @NO};
  if (!VMUEIsCanonical(headAddress) || (headAddress & 7ULL) != 0) {
    if (failureOut) *failureOut = @"field chain head pointer invalid";
    return nil;
  }
  NSMutableArray<NSDictionary *> *items = [NSMutableArray array];
  NSMutableSet<NSNumber *> *seen = [NSMutableSet set];
  uint64_t cursor = headAddress;
  NSUInteger readLength = MAX((NSUInteger)40, (NSUInteger)disc.profile->fieldNextOffset + 8);
  while (cursor != 0) {
    if (items.count >= maxCount) return @{@"items" : [items copy], @"truncated" : @YES};
    if (!VMUEIsCanonical(cursor) || (cursor & 7ULL) != 0) {
      if (failureOut) *failureOut = @"field pointer out of range";
      return nil;
    }
    NSNumber *key = @(cursor);
    if ([seen containsObject:key]) {
      if (failureOut) *failureOut = @"field chain cycle detected";
      return nil;
    }
    [seen addObject:key];
    NSData *fieldData = VMUEReadData(adapter, cursor, readLength);
    if (!fieldData || fieldData.length != readLength) {
      if (failureOut) *failureOut = @"field object unreadable";
      return nil;
    }
    const uint8_t *fb = (const uint8_t *)fieldData.bytes;
    uint64_t vtable = 0;
    memcpy(&vtable, fb + 0, 8);
    if (!VMUEInModuleRanges(vtable, disc.moduleRanges)) {
      if (failureOut) *failureOut = @"field vtable outside loaded module range";
      return nil;
    }
    uint64_t classPtr = 0;
    memcpy(&classPtr, fb + disc.profile->objectClassOffset, 8);
    if (!VMUEIsCanonical(classPtr) || (classPtr & 7ULL) != 0 || classPtr == cursor) {
      if (failureOut) *failureOut = @"field class pointer invalid";
      return nil;
    }
    NSData *classData = VMUEReadData(adapter, classPtr, 40);
    if (!classData || classData.length != 40) {
      if (failureOut) *failureOut = @"field class unreadable";
      return nil;
    }
    uint64_t classVtable = 0;
    memcpy(&classVtable, classData.bytes, 8);
    if (!VMUEInModuleRanges(classVtable, disc.moduleRanges)) {
      if (failureOut) *failureOut = @"field class vtable outside loaded module range";
      return nil;
    }
    NSString *fieldName = VMUEResolveFNameFromObjectHeader(adapter, fieldData, disc.profile, disc.namePoolBlocksAddress, nameCache, stats);
    if (fieldName.length == 0) {
      if (failureOut) *failureOut = @"field name unresolved";
      return nil;
    }
    NSString *fieldClassName = VMUEResolveFNameFromObjectHeader(adapter, classData, disc.profile, disc.namePoolBlocksAddress, nameCache, stats);
    if (fieldClassName.length == 0) {
      if (failureOut) *failureOut = @"field class name unresolved";
      return nil;
    }
    if (expectedClassToken.length > 0 &&
        [fieldClassName rangeOfString:expectedClassToken options:NSCaseInsensitiveSearch].location == NSNotFound) {
      if (failureOut) *failureOut = [NSString stringWithFormat:@"unexpected field class '%@'", fieldClassName];
      return nil;
    }
    [items addObject:@{
      @"index" : @(items.count),
      @"name" : fieldName,
      @"class_name" : fieldClassName,
    }];
    uint64_t next = 0;
    memcpy(&next, fb + disc.profile->fieldNextOffset, 8);
    if (next != 0 && (!VMUEIsCanonical(next) || (next & 7ULL) != 0)) {
      if (failureOut) *failureOut = @"field next pointer invalid";
      return nil;
    }
    cursor = next;
  }
  return @{@"items" : [items copy], @"truncated" : @NO};
}

static NSDictionary *VMUEInspectStructChains(VMCoreAdapter *adapter,
                                             uint64_t classAddr,
                                             VMUEDiscovery *disc,
                                             NSMutableDictionary *nameCache,
                                             NSMutableDictionary *stats) {
  const VMUEProfile *profile = disc.profile;
  NSUInteger requiredLength = MAX((NSUInteger)profile->structChildrenOffset + 8,
                                  (NSUInteger)profile->structChildPropertiesOffset + 8);
  NSData *classData = VMUEReadData(adapter, classAddr, requiredLength);
  const char *profileName = profile->name;
  if (!classData || classData.length != requiredLength) {
    return @{
      @"properties" : @[],
      @"functions" : @[],
      @"properties_available" : @NO,
      @"functions_available" : @NO,
      @"failed" : @YES,
      @"note" : @"UStruct layout validation failed: class object unreadable",
      @"profile" : [NSString stringWithUTF8String:profileName] ?: @"",
    };
  }
  uint64_t children = 0, childProperties = 0;
  memcpy(&children, (const uint8_t *)classData.bytes + profile->structChildrenOffset, 8);
  memcpy(&childProperties, (const uint8_t *)classData.bytes + profile->structChildPropertiesOffset, 8);
  if (children == 0 && childProperties == 0) {
    return @{
      @"properties" : @[],
      @"functions" : @[],
      @"properties_available" : @NO,
      @"functions_available" : @NO,
      @"failed" : @YES,
      @"note" : @"UStruct layout validation failed: Children and ChildProperties are both null",
      @"profile" : [NSString stringWithUTF8String:profileName] ?: @"",
    };
  }
  NSString *functionFailure = nil;
  NSDictionary *functions = VMUEScanFieldChain(adapter, children, @"Function", kVMUEMaxFunctions, disc, nameCache, stats, &functionFailure);
  if (!functions) {
    return @{
      @"properties" : @[],
      @"functions" : @[],
      @"properties_available" : @NO,
      @"functions_available" : @NO,
      @"failed" : @YES,
      @"note" : [NSString stringWithFormat:@"UStruct function layout validation failed: %@", functionFailure ?: @"unknown"],
      @"profile" : [NSString stringWithUTF8String:profileName] ?: @"",
    };
  }
  NSString *propertyFailure = nil;
  NSDictionary *properties = VMUEScanFieldChain(adapter, childProperties, @"Property", kVMUEMaxProperties, disc, nameCache, stats, &propertyFailure);
  if (!properties) {
    return @{
      @"properties" : @[],
      @"functions" : @[],
      @"properties_available" : @NO,
      @"functions_available" : @NO,
      @"failed" : @YES,
      @"note" : [NSString stringWithFormat:@"UStruct property layout validation failed: %@", propertyFailure ?: @"unknown"],
      @"profile" : [NSString stringWithUTF8String:profileName] ?: @"",
    };
  }
  return @{
    @"properties" : properties[@"items"] ?: @[],
    @"functions" : functions[@"items"] ?: @[],
    @"properties_truncated" : properties[@"truncated"] ?: @NO,
    @"functions_truncated" : functions[@"truncated"] ?: @NO,
    @"properties_available" : @YES,
    @"functions_available" : @YES,
    @"failed" : @NO,
    @"profile" : [NSString stringWithUTF8String:profileName] ?: @"",
  };
}

#pragma mark - Public API

@implementation VMUERuntime

+ (nullable NSDictionary *)searchObjectsWithKeyword:(NSString *)keyword
                                        classFilter:(nullable NSString *)classFilter
                                              limit:(NSUInteger)limit
                                              error:(NSError **)err {
  NSString *trimmedKeyword = VMUETrim(keyword);
  if (trimmedKeyword.length == 0) {
    if (err) *err = VMUEError(VMUERuntimeErrorInvalidArgument, @"keyword is required");
    return nil;
  }
  NSString *trimmedFilter = VMUETrim(classFilter);
  NSUInteger resultLimit = limit == 0 ? kVMUEDefaultLimit : limit;
  if (resultLimit > kVMUEMaxLimit) resultLimit = kVMUEMaxLimit;

  VMUEDiscovery *disc = VMUEDiscover(err);
  if (!disc) return nil;
  NSMutableDictionary *stats = [disc.probeStats mutableCopy] ?: [NSMutableDictionary dictionary];
  NSMutableArray<NSDictionary *> *objects = [NSMutableArray array];
  __block BOOL truncated = NO;
  NSDictionary *enumInfo = VMUEEnumerateObjects([VMCoreAdapter shared], disc,
                                                kVMUEMaxScanObjects,
                                                kVMUEMaxEnumerationSeconds,
                                                kVMUEMaxEnumerationBytes,
                                                ^(uint64_t objectAddress, uint64_t classAddress, uint32_t objectIndex,
                                                  NSString *objectName, NSString *className, BOOL *stop) {
    BOOL keywordMatch = ([objectName rangeOfString:trimmedKeyword options:NSCaseInsensitiveSearch].location != NSNotFound) ||
                        ([className rangeOfString:trimmedKeyword options:NSCaseInsensitiveSearch].location != NSNotFound);
    if (!keywordMatch) return;
    if (trimmedFilter.length > 0 &&
        [className rangeOfString:trimmedFilter options:NSCaseInsensitiveSearch].location == NSNotFound) {
      return;
    }
    [objects addObject:@{
      @"object_address" : VMUEHex(objectAddress),
      @"class_address" : VMUEHex(classAddress),
      @"index" : @(objectIndex),
      @"name" : objectName,
      @"class_name" : className,
    }];
    if (objects.count >= resultLimit) {
      truncated = YES;
      *stop = YES;
    }
  }, stats);
  if (![enumInfo[@"ok"] boolValue]) {
    if (err) {
      *err = VMUEError(VMUERuntimeErrorUnsupported,
                       [NSString stringWithFormat:@"Unsupported: UE GObjects enumeration failed: %@; probe_stats=%@",
                                                  enumInfo[@"error"] ?: @"unknown error", VMUEProbeSummary(stats)]);
    }
    return nil;
  }
  if ([enumInfo[@"scan_limited"] boolValue]) truncated = YES;
  stats[@"enumerated_objects"] = enumInfo[@"scanned_objects"] ?: @0;
  stats[@"enumerated_bytes"] = enumInfo[@"scanned_bytes"] ?: @0;

  NSDictionary *validation = @{
    @"engine_profile" : disc.profileName,
    @"gobjects_address" : VMUEHex(disc.gobjectsAddress),
    @"name_pool_blocks_address" : VMUEHex(disc.namePoolBlocksAddress),
    @"object_count" : @(disc.numElements),
    @"chunk_count" : @(disc.numChunks),
    @"probe_stats" : [disc.probeStats copy],
  };
  NSMutableDictionary *out = [@{
    @"keyword" : trimmedKeyword,
    @"class_filter" : trimmedFilter ?: @"",
    @"engine_layout" : disc.profileName ?: @"",
    @"object_count" : @(disc.numElements),
    @"chunk_count" : @(disc.numChunks),
    @"limit" : @(resultLimit),
    @"count" : @(objects.count),
    @"truncated" : @(truncated),
    @"objects" : [objects copy],
    @"validation" : validation,
    @"stats" : [stats copy],
    @"layout_policy" : @"UE4/5 object layouts vary by version/config; only strictly validated GObjects/FNamePool profiles are accepted; unsupported layouts return Unsupported",
  } mutableCopy];
  if (truncated) out[@"note"] = @"result limit or enumeration budget reached; results may be incomplete";
  return [out copy];
}

+ (nullable NSDictionary *)inspectClassNamed:(NSString *)className
                               findInstances:(BOOL)findInstances
                               maxInstances:(NSUInteger)maxInstances
                                      error:(NSError **)err {
  NSString *wanted = VMUETrim(className);
  if (wanted.length == 0) {
    if (err) *err = VMUEError(VMUERuntimeErrorInvalidArgument, @"className is required");
    return nil;
  }
  NSUInteger instanceCap = maxInstances == 0 ? kVMUEDefaultMaxInstances : maxInstances;
  if (instanceCap > kVMUEMaxInstancesCap) instanceCap = kVMUEMaxInstancesCap;

  VMUEDiscovery *disc = VMUEDiscover(err);
  if (!disc) return nil;
  NSMutableDictionary *stats = [disc.probeStats mutableCopy] ?: [NSMutableDictionary dictionary];

  NSString *simpleComponent = wanted;
  NSRange dotRange = [wanted rangeOfString:@"." options:NSBackwardsSearch];
  NSRange slashRange = [wanted rangeOfString:@"/" options:NSBackwardsSearch];
  NSUInteger cut = 0;
  BOOL hasCut = NO;
  if (dotRange.location != NSNotFound) {
    cut = dotRange.location + 1;
    hasCut = YES;
  }
  if (slashRange.location != NSNotFound && slashRange.location + 1 > cut) {
    cut = slashRange.location + 1;
    hasCut = YES;
  }
  if (hasCut && cut < wanted.length) simpleComponent = [wanted substringFromIndex:cut];

  __block NSDictionary *fullMatch = nil;
  __block NSDictionary *firstSimple = nil;
  __block NSUInteger simpleMatchCount = 0;
  NSDictionary *enumInfo = VMUEEnumerateObjects([VMCoreAdapter shared], disc,
                                                kVMUEMaxScanObjects,
                                                kVMUEMaxEnumerationSeconds,
                                                kVMUEMaxEnumerationBytes,
                                                ^(uint64_t objectAddress, uint64_t classAddress, uint32_t objectIndex,
                                                  NSString *objectName, NSString *classNameValue, BOOL *stop) {
    (void)classAddress;
    if (![classNameValue isEqualToString:@"Class"]) return;
    BOOL exact = [wanted isEqualToString:objectName];
    BOOL simple = NO;
    if (!exact) {
      if ([wanted caseInsensitiveCompare:objectName] == NSOrderedSame) simple = YES;
      else if (simpleComponent.length > 0 &&
               [simpleComponent caseInsensitiveCompare:objectName] == NSOrderedSame) simple = YES;
    }
    if (!exact && !simple) return;
    NSDictionary *match = @{
      @"name" : objectName,
      @"address" : @(objectAddress),
      @"index" : @(objectIndex),
      @"match_mode" : exact ? @"full" : @"simple_name",
    };
    if (exact) {
      if (!fullMatch) fullMatch = match;
    } else {
      simpleMatchCount++;
      if (!firstSimple) firstSimple = match;
    }
    NSUInteger totalMatches = (fullMatch ? 1u : 0u) + simpleMatchCount;
    if (totalMatches >= 2) *stop = YES;
  }, stats);
  if (![enumInfo[@"ok"] boolValue]) {
    if (err) {
      *err = VMUEError(VMUERuntimeErrorUnsupported,
                       [NSString stringWithFormat:@"Unsupported: UE GObjects enumeration failed during class lookup: %@; probe_stats=%@",
                                                  enumInfo[@"error"] ?: @"unknown error", VMUEProbeSummary(stats)]);
    }
    return nil;
  }
  NSDictionary *selected = fullMatch ?: firstSimple;
  if (!selected) {
    if (err) {
      NSMutableString *detail = [NSMutableString stringWithFormat:
        @"UE class '%@' not found (engine_profile=%@, scanned_objects=%@)",
        wanted, disc.profileName ?: @"", enumInfo[@"scanned_objects"] ?: @0];
      if ([enumInfo[@"scan_limited"] boolValue]) [detail appendString:@"; object scan limit reached"];
      *err = VMUEError(VMUERuntimeErrorNotFound, [detail copy]);
    }
    return nil;
  }
  (void)fullMatch;
  uint64_t classAddress = [selected[@"address"] unsignedLongLongValue];
  BOOL ambiguous = ((fullMatch ? 1u : 0u) + simpleMatchCount) > 1;
  BOOL partial = NO;
  NSMutableArray<NSString *> *notes = [NSMutableArray array];
  if (ambiguous) {
    [notes addObject:[NSString stringWithFormat:@"multiple UClass matches for '%@'; returned first", wanted]];
  }
  if ([enumInfo[@"scan_limited"] boolValue]) {
    partial = YES;
    [notes addObject:@"class lookup enumeration hit scan budget; results may be incomplete"];
  }

  NSMutableDictionary *nameCache = [NSMutableDictionary dictionary];
  NSDictionary *layout = VMUEInspectStructChains([VMCoreAdapter shared], classAddress, disc, nameCache, stats);
  BOOL layoutFailed = [layout[@"failed"] boolValue];
  NSArray<NSDictionary *> *properties = layout[@"properties"] ?: @[];
  NSArray<NSDictionary *> *functions = layout[@"functions"] ?: @[];
  BOOL propertiesAvailable = [layout[@"properties_available"] boolValue];
  BOOL functionsAvailable = [layout[@"functions_available"] boolValue];
  if (layoutFailed) {
    partial = YES;
    NSString *layoutNote = layout[@"note"];
    if (layoutNote.length > 0) [notes addObject:layoutNote];
  } else {
    if ([layout[@"properties_truncated"] boolValue] || [layout[@"functions_truncated"] boolValue]) {
      partial = YES;
      [notes addObject:@"properties/functions truncated to safety limit"];
    }
    [notes addObject:@"property offsets are not exposed by the validated UStruct layout profile"];
  }

  NSMutableDictionary *out = [@{
    @"class" : selected[@"name"] ?: wanted,
    @"class_address" : VMUEHex(classAddress),
    @"object_index" : selected[@"index"] ?: @0,
    @"engine_layout" : disc.profileName ?: @"",
    @"object_count" : @(disc.numElements),
    @"chunk_count" : @(disc.numChunks),
    @"match_mode" : selected[@"match_mode"] ?: @"full",
    @"ambiguous" : @(ambiguous),
    @"properties" : properties,
    @"property_count" : @(properties.count),
    @"properties_available" : @(propertiesAvailable),
    @"functions" : functions,
    @"function_count" : @(functions.count),
    @"functions_available" : @(functionsAvailable),
    @"offsets_available" : @NO,
    @"partial" : @(partial),
    @"validation" : @{
      @"engine_profile" : disc.profileName ?: @"",
      @"gobjects_address" : VMUEHex(disc.gobjectsAddress),
      @"name_pool_blocks_address" : VMUEHex(disc.namePoolBlocksAddress),
      @"object_count" : @(disc.numElements),
      @"chunk_count" : @(disc.numChunks),
      @"probe_stats" : [disc.probeStats copy],
    },
    @"stats" : [stats copy],
    @"layout_policy" : @"UE4/5 object layouts vary by version/config; only strictly validated GObjects/FNamePool profiles are accepted; unsupported layouts return Unsupported",
  } mutableCopy];

  if (findInstances) {
    NSMutableArray<NSString *> *instances = [NSMutableArray array];
    __block BOOL hitLimit = NO;
    NSDictionary *instanceInfo = VMUEEnumerateObjects([VMCoreAdapter shared], disc,
                                                      kVMUEMaxInstanceScanObjects,
                                                      kVMUEMaxInstanceSeconds,
                                                      kVMUEMaxEnumerationBytes,
                                                      ^(uint64_t objectAddress, uint64_t objectClassAddress, uint32_t objectIndex,
                                                        NSString *objectName, NSString *classNameValue, BOOL *stop) {
      (void)objectIndex;
      (void)objectName;
      (void)classNameValue;
      if (objectClassAddress != classAddress) return;
      [instances addObject:VMUEHex(objectAddress)];
      if (instances.count >= instanceCap) {
        hitLimit = YES;
        *stop = YES;
      }
    }, stats);
    if (![instanceInfo[@"ok"] boolValue]) {
      out[@"instances"] = @[];
      out[@"instance_count"] = @0;
      out[@"instance_scan"] = @{
        @"unsupported" : @YES,
        @"max_instances" : @(instanceCap),
        @"note" : [NSString stringWithFormat:@"UE GObjects instance enumeration failed: %@",
                                              instanceInfo[@"error"] ?: @"unknown error"],
      };
      partial = YES;
      [notes addObject:@"instance scan degraded to unsupported (no memory scan performed)"];
    } else {
      BOOL scanLimited = [instanceInfo[@"scan_limited"] boolValue];
      BOOL truncated = hitLimit || scanLimited;
      out[@"instances"] = [instances copy];
      out[@"instance_count"] = @(instances.count);
      out[@"instance_scan"] = @{
        @"unsupported" : @NO,
        @"max_instances" : @(instanceCap),
        @"scanned_objects" : instanceInfo[@"scanned_objects"] ?: @0,
        @"scanned_bytes" : instanceInfo[@"scanned_bytes"] ?: @0,
        @"truncated" : @(truncated),
        @"scan_limited" : @(scanLimited),
      };
      if (truncated) {
        partial = YES;
        [notes addObject:@"instance scan reached max_instances or scan budget; results may be incomplete"];
      }
    }
    out[@"partial"] = @(partial);
  }
  if (notes.count > 0) out[@"note"] = [notes componentsJoinedByString:@"; "];
  return [out copy];
}

@end
