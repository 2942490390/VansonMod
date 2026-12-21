#import "VMToolboxStore.h"

#import "../VMCoreAdapter.h"
#import "../../../include/VMMemoryEngine.h"
#import "../../../include/VMLockEngine.h"
#import "../../../include/VMLockManager.h"
#import "../../../include/VMSignatureModel.h"
#import "../../../include/VMRVAPatch.h"
#import "../../../include/VMDataSession.h"
#import "../../../include/VMStoragePathHelper.h"
#import "../../utils/models/VMScriptModel.h"
#import "../../utils/managers/LockCore.hpp"

#include <dispatch/dispatch.h>
#include <errno.h>
#include <limits.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <algorithm>
#include <string>
#include <vector>

NSString *const VMToolboxErrorDomain = @"com.vanson.mod.agent.toolbox";

static const NSUInteger kVMToolboxMaxScriptScan = 2000;

#pragma mark - Helpers

static NSError *VMTBError(VMToolboxErrorCode code, NSString *message) {
  return [NSError errorWithDomain:VMToolboxErrorDomain
                             code:code
                         userInfo:@{NSLocalizedDescriptionKey : message ?: @"toolbox error"}];
}

static NSString *VMTBTrim(id raw) {
  if (![raw isKindOfClass:[NSString class]]) return @"";
  return [(NSString *)raw stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
}

static NSString *VMTBHexU64(uint64_t value) {
  return [NSString stringWithFormat:@"0x%llx", (unsigned long long)value];
}

static NSString *VMTBTypeNameFromCode(int code) {
  switch (code) {
    case VMDataTypeInt8: return @"I8";
    case VMDataTypeInt16: return @"I16";
    case VMDataTypeInt32: return @"I32";
    case VMDataTypeInt64: return @"I64";
    case VMDataTypeUInt8: return @"U8";
    case VMDataTypeUInt16: return @"U16";
    case VMDataTypeUInt32: return @"U32";
    case VMDataTypeUInt64: return @"U64";
    case VMDataTypeFloat: return @"F32";
    case VMDataTypeDouble: return @"F64";
    case VMDataTypeString: return @"String";
    default: return @"I32";
  }
}

static BOOL VMTBParseDataType(id raw, int *typeOut, NSString **canonicalOut, NSError **err) {
  NSString *name = raw == nil ? @"I32" : [VMTBTrim(raw) uppercaseString];
  if (name.length == 0) name = @"I32";
  static NSDictionary<NSString *, NSNumber *> *types;
  static dispatch_once_t onceToken;
  dispatch_once(&onceToken, ^{
    types = @{
      @"I8" : @(VMDataTypeInt8), @"I16" : @(VMDataTypeInt16),
      @"I32" : @(VMDataTypeInt32), @"I64" : @(VMDataTypeInt64),
      @"U8" : @(VMDataTypeUInt8), @"U16" : @(VMDataTypeUInt16),
      @"U32" : @(VMDataTypeUInt32), @"U64" : @(VMDataTypeUInt64),
      @"F32" : @(VMDataTypeFloat), @"F64" : @(VMDataTypeDouble),
      @"FLOAT" : @(VMDataTypeFloat), @"DOUBLE" : @(VMDataTypeDouble),
    };
  });
  NSNumber *value = types[name];
  if (!value) {
    if (err) {
      *err = VMTBError(VMToolboxErrorInvalidArgument,
                       [NSString stringWithFormat:@"unsupported dataType: %@", raw ?: @"(null)"]);
    }
    return NO;
  }
  if (typeOut) *typeOut = value.intValue;
  if (canonicalOut) *canonicalOut = VMTBTypeNameFromCode(value.intValue);
  return YES;
}

static BOOL VMTBParseHex64(NSString *raw, uint64_t *out) {
  NSString *text = VMTBTrim(raw);
  if (text.length == 0) return NO;
  if ([text hasPrefix:@"0x"] || [text hasPrefix:@"0X"]) text = [text substringFromIndex:2];
  if (text.length == 0) return NO;
  NSCharacterSet *nonHex = [[NSCharacterSet characterSetWithCharactersInString:@"0123456789abcdefABCDEF"] invertedSet];
  if ([text rangeOfCharacterFromSet:nonHex].location != NSNotFound) return NO;
  const char *cstr = text.UTF8String;
  char *end = NULL;
  unsigned long long value = strtoull(cstr, &end, 16);
  if (end == cstr || (end && *end != '\0')) return NO;
  if (out) *out = (uint64_t)value;
  return YES;
}

static BOOL VMTBParseOffsetValue(id raw, int64_t *out) {
  if ([raw isKindOfClass:[NSNumber class]]) {
    if (out) *out = [(NSNumber *)raw longLongValue];
    return YES;
  }
  if (![raw isKindOfClass:[NSString class]]) return NO;
  NSString *text = VMTBTrim(raw);
  if (text.length == 0) return NO;
  BOOL negative = NO;
  if ([text hasPrefix:@"+"]) {
    text = [text substringFromIndex:1];
  } else if ([text hasPrefix:@"-"]) {
    negative = YES;
    text = [text substringFromIndex:1];
  }
  if (text.length == 0) return NO;
  int base = 10;
  if ([text hasPrefix:@"0x"] || [text hasPrefix:@"0X"]) {
    base = 16;
    text = [text substringFromIndex:2];
  } else if ([text rangeOfCharacterFromSet:[NSCharacterSet characterSetWithCharactersInString:@"abcdefABCDEF"]].location != NSNotFound) {
    base = 16;
  }
  if (text.length == 0) return NO;
  const char *cstr = text.UTF8String;
  char *end = NULL;
  errno = 0;
  unsigned long long magnitude = strtoull(cstr, &end, base);
  if (errno == ERANGE || end == cstr || (end && *end != '\0')) return NO;
  if (magnitude > (uint64_t)INT64_MAX) return NO;
  if (out) *out = negative ? -(int64_t)magnitude : (int64_t)magnitude;
  return YES;
}

static BOOL VMTBValidateHexString(NSString *raw) {
  NSString *text = VMTBTrim(raw);
  if (text.length == 0) return NO;
  if ([text hasPrefix:@"0x"] || [text hasPrefix:@"0X"]) text = [text substringFromIndex:2];
  NSMutableString *clean = [NSMutableString stringWithCapacity:text.length];
  for (NSUInteger i = 0; i < text.length; i++) {
    unichar c = [text characterAtIndex:i];
    if (c == ' ' || c == '\t' || c == '\n' || c == '\r') continue;
    [clean appendString:[NSString stringWithCharacters:&c length:1]];
  }
  if (clean.length == 0 || (clean.length % 2) != 0) return NO;
  NSCharacterSet *nonHex = [[NSCharacterSet characterSetWithCharactersInString:@"0123456789abcdefABCDEF"] invertedSet];
  return [clean rangeOfCharacterFromSet:nonHex].location == NSNotFound;
}

static void VMTBRunOnMain(dispatch_block_t block) {
  if ([NSThread isMainThread]) {
    block();
    return;
  }
  dispatch_sync(dispatch_get_main_queue(), block);
}

static BOOL VMTBRequireCurrentBundle(NSString **bidOut, NSError **err) {
  VMMemoryEngine *engine = [VMMemoryEngine shared];
  if (engine.targetTask == MACH_PORT_NULL) {
    if (err) *err = VMTBError(VMToolboxErrorNotAttached, @"no process attached");
    return NO;
  }
  NSString *bid = engine.currentBundleID ?: @"";
  if (bid.length == 0) {
    if (err) *err = VMTBError(VMToolboxErrorNotAttached, @"no current target bundleID");
    return NO;
  }
  if (bidOut) *bidOut = bid;
  return YES;
}

static NSString *VMTBScriptRootDirectory(void) {
  // 与工具箱 UI（Documents/VansonMod/Script/<bundleID>/*.vmsc）保持完全一致。
  NSString *doc = [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES) firstObject];
  if (doc.length == 0) doc = [VMStoragePathHelper documentsDirectory];
  return [doc stringByAppendingPathComponent:@"VansonMod/Script"];
}

static NSString *VMTBScriptDirectoryForBundle(NSString *bid, BOOL create) {
  NSString *dir = [VMTBScriptRootDirectory() stringByAppendingPathComponent:bid ?: @""];
  if (create) {
    [[NSFileManager defaultManager] createDirectoryAtPath:dir
                              withIntermediateDirectories:YES
                                               attributes:nil
                                                    error:nil];
  }
  return dir;
}

static NSArray<VMScriptModel *> *VMTBReadScriptModelsFromFile(NSString *path, NSString *fileName, NSString *bid) {
  NSData *data = [NSData dataWithContentsOfFile:path];
  if (!data || data.length == 0) return @[];
  NSMutableArray<VMScriptModel *> *models = [NSMutableArray array];
  VMDataSession *session = [VMDataSession fromJSONData:data];
  if (session && session.dataItems.count > 0) {
    for (id item in session.dataItems) {
      if ([item isKindOfClass:[VMScriptModel class]]) {
        VMScriptModel *model = (VMScriptModel *)item;
        model.fileName = fileName;
        if (model.bundleID.length == 0) model.bundleID = bid;
        if (!model.note) model.note = @"";
        [models addObject:model];
      }
    }
    if (models.count > 0) return [models copy];
  }
  id json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
  if ([json isKindOfClass:[NSDictionary class]]) {
    VMScriptModel *model = [VMScriptModel fromDictionary:(NSDictionary *)json];
    if (model) {
      model.fileName = fileName;
      if (model.bundleID.length == 0) model.bundleID = bid;
      if (!model.note) model.note = @"";
      [models addObject:model];
    }
  }
  return [models copy];
}

static NSArray<NSDictionary *> *VMTBScriptEntriesForBundle(NSString *bid) {
  NSString *dir = VMTBScriptDirectoryForBundle(bid, NO);
  NSArray<NSString *> *files = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:dir error:nil];
  if (files.count == 0) return @[];
  NSMutableArray<NSString *> *scriptFiles = [NSMutableArray array];
  for (NSString *fileName in files) {
    if ([fileName.lowercaseString hasSuffix:@".vmsc"]) [scriptFiles addObject:fileName];
  }
  [scriptFiles sortUsingSelector:@selector(compare:)];
  NSMutableArray<NSDictionary *> *entries = [NSMutableArray array];
  for (NSString *fileName in scriptFiles) {
    if (entries.count >= kVMToolboxMaxScriptScan) break;
    NSString *path = [dir stringByAppendingPathComponent:fileName];
    NSArray<VMScriptModel *> *models = VMTBReadScriptModelsFromFile(path, fileName, bid);
    for (VMScriptModel *model in models) {
      [entries addObject:@{
        @"category" : @"script",
        @"id" : fileName ?: @"",
        @"fileName" : fileName ?: @"",
        @"note" : model.note ?: @"",
        @"author" : model.author ?: @"",
        @"desc" : model.desc ?: @"",
        @"code_length" : @(model.scriptContent.length),
      }];
    }
  }
  return [entries copy];
}

static BOOL VMTBWriteScriptSession(NSArray<VMScriptModel *> *models, NSString *bid, NSString *path, NSError **err) {
  if (models.count == 0) {
    if (err) *err = VMTBError(VMToolboxErrorInvalidArgument, @"no script models to write");
    return NO;
  }
  VMDataSession *session = [VMDataSession sessionWithData:models bundleID:bid dataType:@"script"];
  NSData *data = [session toJSONData];
  if (!data || ![data writeToFile:path atomically:YES]) {
    if (err) *err = VMTBError(VMToolboxErrorEngineFailure, @"failed to write script file");
    return NO;
  }
  return YES;
}

static NSDictionary *VMTBLockEntry(NSDictionary *item) {
  uint64_t address = [item[@"addr"] unsignedLongLongValue];
  NSString *hex = VMTBHexU64(address);
  int type = [item[@"type"] intValue];
  return @{
    @"category" : @"lock",
    @"id" : hex,
    @"address" : hex,
    @"value" : [item[@"val"] isKindOfClass:[NSString class]] ? item[@"val"] : ([item[@"val"] description] ?: @""),
    @"dataType" : VMTBTypeNameFromCode(type),
    @"note" : [item[@"note"] isKindOfClass:[NSString class]] ? item[@"note"] : @"",
    @"enabled" : @([item[@"enabled"] boolValue]),
  };
}

static NSDictionary *VMTBRVAEntry(VMRVAPatch *patch) {
  NSString *fileName = patch.fileName ?: @"";
  NSString *offsetHex = VMTBHexU64(patch.offset);
  NSString *identifier = fileName.length > 0
                             ? fileName
                             : [NSString stringWithFormat:@"%@:%@", patch.moduleName ?: @"", offsetHex];
  return @{
    @"category" : @"rva",
    @"id" : identifier,
    @"moduleName" : patch.moduleName ?: @"",
    @"offset" : @(patch.offset),
    @"offsetHex" : offsetHex,
    @"patchHex" : patch.patchHex ?: @"",
    @"originalHex" : patch.originalHex ?: @"",
    @"note" : patch.note ?: @"",
    @"enabled" : @(patch.isOn),
    @"is_on" : @(patch.isOn),
    @"fileName" : fileName,
  };
}

static NSDictionary *VMTBPointerEntry(const VMCore::PointerChain &pc) {
  NSMutableArray<NSNumber *> *offsets = [NSMutableArray arrayWithCapacity:pc.offsets.size()];
  for (int64_t offset : pc.offsets) [offsets addObject:@(offset)];
  NSString *uid = [NSString stringWithUTF8String:pc.uniqueId.c_str()] ?: @"";
  return @{
    @"category" : @"pointer",
    @"id" : uid,
    @"uniqueId" : uid,
    @"moduleName" : [NSString stringWithUTF8String:pc.moduleName.c_str()] ?: @"",
    @"baseOffset" : VMTBHexU64(pc.baseOffset),
    @"offsets" : [offsets copy],
    @"dataType" : VMTBTypeNameFromCode((int)pc.lockType),
    @"note" : [NSString stringWithUTF8String:pc.note.c_str()] ?: @"",
    @"lockValue" : [NSString stringWithUTF8String:pc.lockValue.c_str()] ?: @"",
    @"enabled" : @(pc.lockEnabled),
    @"lockEnabled" : @(pc.lockEnabled),
    @"fileName" : [NSString stringWithUTF8String:pc.fileName.c_str()] ?: @"",
  };
}

static NSDictionary *VMTBSignatureEntry(const VMCore::PointerChain &pc) {
  NSString *uid = [NSString stringWithUTF8String:pc.uniqueId.c_str()] ?: @"";
  return @{
    @"category" : @"signature",
    @"id" : uid,
    @"uniqueId" : uid,
    @"signature" : [NSString stringWithUTF8String:pc.signature.c_str()] ?: @"",
    @"moduleName" : [NSString stringWithUTF8String:pc.moduleName.c_str()] ?: @"",
    @"offset" : @(pc.baseOffset),
    @"dataType" : VMTBTypeNameFromCode((int)pc.lockType),
    @"note" : [NSString stringWithUTF8String:pc.note.c_str()] ?: @"",
    @"enabled" : @(pc.lockEnabled),
    @"lockEnabled" : @(pc.lockEnabled),
    @"fileName" : [NSString stringWithUTF8String:pc.fileName.c_str()] ?: @"",
  };
}

static NSString *VMTBEntrySearchText(NSDictionary *entry) {
  NSMutableArray<NSString *> *parts = [NSMutableArray array];
  for (NSString *key in @[ @"id", @"note", @"moduleName", @"fileName", @"signature", @"address",
                           @"uniqueId", @"desc", @"value", @"dataType", @"lockValue", @"category" ]) {
    id value = entry[key];
    if ([value isKindOfClass:[NSString class]] && [(NSString *)value length] > 0) {
      [parts addObject:(NSString *)value];
    }
  }
  id offsets = entry[@"offsets"];
  if ([offsets isKindOfClass:[NSArray class]]) {
    for (id off in (NSArray *)offsets) [parts addObject:[off description] ?: @""];
  }
  return [[parts componentsJoinedByString:@" "] lowercaseString];
}

static BOOL VMTBEntryMatchesQuery(NSDictionary *entry, NSString *queryLower) {
  if (queryLower.length == 0) return YES;
  return [VMTBEntrySearchText(entry) rangeOfString:queryLower].location != NSNotFound;
}

static BOOL VMTBLoadChainsForBundle(NSString *bid, std::vector<VMCore::PointerChain> *out) {
  const char *cbid = bid.UTF8String ?: "";
  VMCore::LockCore::shared().load(cbid);
  std::vector<VMCore::PointerChain> items = VMCore::LockCore::shared().getLocks(cbid);
  if (out) *out = items;
  return YES;
}

static BOOL VMTBFindChain(NSString *bid, NSString *uniqueId, VMCore::PointerChain *out) {
  if (uniqueId.length == 0) return NO;
  std::vector<VMCore::PointerChain> items;
  VMTBLoadChainsForBundle(bid, &items);
  std::string wanted = uniqueId.UTF8String ?: "";
  for (const auto &pc : items) {
    if (pc.uniqueId == wanted) {
      if (out) *out = pc;
      return YES;
    }
  }
  return NO;
}

static void VMTBSetChainNoteAndValue(VMCore::PointerChain *pc, NSString *newNote, NSString *value, BOOL isSignature) {
  if (newNote.length > 0) pc->note = newNote.UTF8String ?: "";
  if (value != nil) {
    if (isSignature) pc->signature = value.UTF8String ?: "";
    else pc->lockValue = value.UTF8String ?: "";
  }
}

static NSString *VMTBRVARootRawDirectory(void) {
  NSString *doc = [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES) firstObject];
  if (doc.length == 0) doc = [VMStoragePathHelper documentsDirectory];
  return [doc stringByAppendingPathComponent:@"VansonMod/RVA"];
}

static void VMTBRemoveRVAFileIfNeeded(NSString *bid, VMRVAPatch *patch) {
  NSString *fileName = patch.fileName ?: @"";
  if (fileName.length == 0 || bid.length == 0) return;
  NSFileManager *fm = [NSFileManager defaultManager];
  NSString *helperDir = [VMStoragePathHelper pathForSubdirectory:@"RVA" bundleID:bid create:NO];
  NSString *rawDir = [VMTBRVARootRawDirectory() stringByAppendingPathComponent:bid];
  for (NSString *dir in @[ helperDir ?: @"", rawDir ?: @"" ]) {
    if (dir.length == 0) continue;
    NSString *path = [dir stringByAppendingPathComponent:fileName];
    if ([fm fileExistsAtPath:path]) [fm removeItemAtPath:path error:nil];
    NSArray *remaining = [fm contentsOfDirectoryAtPath:dir error:nil];
    NSArray *valid = [remaining filteredArrayUsingPredicate:[NSPredicate predicateWithFormat:@"self ENDSWITH '.vmrva'"]];
    if (remaining && valid.count == 0) [fm removeItemAtPath:dir error:nil];
  }
}

static BOOL VMTBIsJailbroken(void) {
  return [[VMMemoryEngine shared] isDeviceJailbroken];
}

#pragma mark - Store implementation

@implementation VMToolboxStore

+ (nullable NSDictionary *)listToolboxItemsWithCategory:(nullable NSString *)category
                                                   query:(nullable NSString *)query
                                                   error:(NSError **)err {
  NSString *cat = VMTBTrim(category).lowercaseString;
  if (cat.length == 0) cat = @"all";
  NSSet<NSString *> *allowed = [NSSet setWithArray:@[ @"all", @"lock", @"rva", @"pointer",
                                                      @"signature", @"script", @"dylib" ]];
  if (![allowed containsObject:cat]) {
    if (err) {
      *err = VMTBError(VMToolboxErrorInvalidArgument,
                       [NSString stringWithFormat:@"unsupported category '%@'", category ?: @""]);
    }
    return nil;
  }
  NSString *queryLower = VMTBTrim(query).lowercaseString;

  __block NSDictionary *result = nil;
  __block NSError *failure = nil;
  VMTBRunOnMain(^{
    VMMemoryEngine *engine = [VMMemoryEngine shared];
    NSString *bid = engine.currentBundleID ?: @"";
    BOOL attached = engine.targetTask != MACH_PORT_NULL && bid.length > 0;
    BOOL wantAll = [cat isEqualToString:@"all"];
    NSMutableArray<NSDictionary *> *items = [NSMutableArray array];
    NSMutableArray<NSString *> *notes = [NSMutableArray array];

    if (!attached) {
      [notes addObject:@"target not attached; bundle-scoped toolbox items unavailable"];
    } else {
      if (wantAll || [cat isEqualToString:@"lock"]) {
        for (NSDictionary *item in [engine.lockedItems copy]) {
          if (![item isKindOfClass:[NSDictionary class]]) continue;
          [items addObject:VMTBLockEntry(item)];
        }
      }
      if (wantAll || [cat isEqualToString:@"rva"]) {
        for (VMRVAPatch *patch in [engine.rvaPatches copy]) {
          if (![patch isKindOfClass:[VMRVAPatch class]]) continue;
          if (patch.bundleID.length > 0 && ![patch.bundleID isEqualToString:bid]) continue;
          [items addObject:VMTBRVAEntry(patch)];
        }
      }
      if (wantAll || [cat isEqualToString:@"pointer"] || [cat isEqualToString:@"signature"]) {
        std::vector<VMCore::PointerChain> chains;
        VMTBLoadChainsForBundle(bid, &chains);
        for (const auto &pc : chains) {
          if (pc.isSignatureMode) {
            if (wantAll || [cat isEqualToString:@"signature"]) {
              [items addObject:VMTBSignatureEntry(pc)];
            }
          } else if (wantAll || [cat isEqualToString:@"pointer"]) {
            [items addObject:VMTBPointerEntry(pc)];
          }
        }
      }
      if (wantAll || [cat isEqualToString:@"script"]) {
        [items addObjectsFromArray:VMTBScriptEntriesForBundle(bid)];
      }
    }
    if ([cat isEqualToString:@"dylib"]) {
      [notes addObject:@"dylib toolbox persistence is not supported; no items"];
    }

    NSMutableArray<NSDictionary *> *filtered = [NSMutableArray array];
    for (NSDictionary *entry in items) {
      if (VMTBEntryMatchesQuery(entry, queryLower)) [filtered addObject:entry];
    }
    NSMutableDictionary *out = [@{
      @"category" : cat,
      @"count" : @(filtered.count),
      @"items" : [filtered copy],
    } mutableCopy];
    if (queryLower.length > 0) out[@"query"] = queryLower;
    if (notes.count > 0) out[@"note"] = [notes componentsJoinedByString:@"; "];
    result = [out copy];
  });
  if (failure) {
    if (err) *err = failure;
    return nil;
  }
  return result;
}

+ (nullable NSDictionary *)saveRVAPatchWithModule:(NSString *)moduleName
                                           offset:(uint64_t)offset
                                         patchHex:(NSString *)patchHex
                                      originalHex:(nullable NSString *)originalHex
                                             note:(NSString *)note
                                         applyNow:(BOOL)applyNow
                                            error:(NSError **)err {
  NSString *trimmedModule = VMTBTrim(moduleName);
  NSString *trimmedPatch = VMTBTrim(patchHex);
  NSString *trimmedNote = VMTBTrim(note);
  NSString *trimmedOriginal = VMTBTrim(originalHex);
  if (trimmedModule.length == 0) {
    if (err) *err = VMTBError(VMToolboxErrorInvalidArgument, @"moduleName is required");
    return nil;
  }
  if (trimmedPatch.length == 0 || !VMTBValidateHexString(trimmedPatch)) {
    if (err) *err = VMTBError(VMToolboxErrorInvalidArgument, @"patchHex must be a non-empty even-length hex string");
    return nil;
  }
  if (trimmedOriginal.length > 0 && !VMTBValidateHexString(trimmedOriginal)) {
    if (err) *err = VMTBError(VMToolboxErrorInvalidArgument, @"originalHex must be a valid hex string");
    return nil;
  }
  if (trimmedNote.length == 0) {
    if (err) *err = VMTBError(VMToolboxErrorInvalidArgument, @"note is required");
    return nil;
  }

  __block NSDictionary *result = nil;
  __block NSError *failure = nil;
  VMTBRunOnMain(^{
    // 未附加/无当前 bundleID 的保存优先返回 NotAttached；已附加后再按环境判定 applyNow。
    NSString *bid = nil;
    if (!VMTBRequireCurrentBundle(&bid, &failure)) return;
    if (applyNow && !VMTBIsJailbroken()) {
      failure = VMTBError(VMToolboxErrorUnsupported,
                          @"applyNow is unavailable in current environment (requires jailbreak)");
      return;
    }

    BOOL applied = NO;
    if (applyNow) {
      NSError *applyError = nil;
      NSDictionary *applyResult = [[VMCoreAdapter shared] patchRVAWithModule:trimmedModule
                                                                      offset:offset
                                                                    patchHex:trimmedPatch
                                                                       error:&applyError];
      if (!applyResult) {
        failure = applyError ?: VMTBError(VMToolboxErrorEngineFailure, @"RVA patch apply failed");
        return;
      }
      applied = YES;
    }

    VMMemoryEngine *engine = [VMMemoryEngine shared];
    VMRVAPatch *patch = [[VMRVAPatch alloc] init];
    patch.moduleName = trimmedModule;
    patch.offset = offset;
    patch.patchHex = trimmedPatch;
    patch.originalHex = trimmedOriginal ?: @"";
    patch.note = trimmedNote;
    patch.isOn = applied;
    patch.author = @"VansonMod MCP";
    patch.createdAt = [[NSDate date] timeIntervalSince1970];
    patch.bundleID = bid;
    patch.appName = engine.currentProcessName ?: @"";
    patch.appVersion = @"";
    if (!engine.rvaPatches) engine.rvaPatches = [NSMutableArray array];
    [engine.rvaPatches addObject:patch];
    [engine saveRVAPatches];
    BOOL persisted = patch.fileName.length > 0;
    NSString *fileName = patch.fileName ?: @"";

    result = @{
      @"category" : @"rva",
      @"id" : fileName.length > 0 ? fileName : [NSString stringWithFormat:@"%@:%@", trimmedModule, VMTBHexU64(offset)],
      @"module" : trimmedModule,
      @"offset" : VMTBHexU64(offset),
      @"patch_hex" : trimmedPatch,
      @"original_hex" : patch.originalHex ?: @"",
      @"note" : trimmedNote,
      @"apply_now" : @(applyNow),
      @"applied" : @(applied),
      @"saved" : @YES,
      @"persisted" : @(persisted),
      @"fileName" : fileName,
      @"toolbox_count" : @(engine.rvaPatches.count),
    };
  });
  if (failure) {
    if (err) *err = failure;
    return nil;
  }
  return result;
}

+ (nullable NSDictionary *)savePointerChainWithModule:(NSString *)moduleName
                                          baseOffsetHex:(NSString *)baseOffsetHex
                                               offsets:(NSArray *)offsets
                                              dataType:(nullable NSString *)dataType
                                                  note:(NSString *)note
                                             lockValue:(nullable NSString *)lockValue
                                                 error:(NSError **)err {
  NSString *trimmedModule = VMTBTrim(moduleName);
  NSString *trimmedNote = VMTBTrim(note);
  if (trimmedModule.length == 0) {
    if (err) *err = VMTBError(VMToolboxErrorInvalidArgument, @"moduleName is required");
    return nil;
  }
  if (trimmedNote.length == 0) {
    if (err) *err = VMTBError(VMToolboxErrorInvalidArgument, @"note is required");
    return nil;
  }
  uint64_t baseOffset = 0;
  if (!VMTBParseHex64(baseOffsetHex, &baseOffset)) {
    if (err) *err = VMTBError(VMToolboxErrorInvalidArgument, @"baseOffset must be a hex offset");
    return nil;
  }
  if (![offsets isKindOfClass:[NSArray class]] || offsets.count == 0) {
    if (err) *err = VMTBError(VMToolboxErrorInvalidArgument, @"offsets must be a non-empty array");
    return nil;
  }
  std::vector<int64_t> parsedOffsets;
  for (id raw in offsets) {
    int64_t value = 0;
    if (!VMTBParseOffsetValue(raw, &value)) {
      if (err) *err = VMTBError(VMToolboxErrorInvalidArgument, @"offsets must contain hex/decimal integers");
      return nil;
    }
    parsedOffsets.push_back(value);
  }
  int lockType = VMDataTypeInt32;
  NSString *typeName = @"I32";
  NSError *typeError = nil;
  if (!VMTBParseDataType(dataType, &lockType, &typeName, &typeError)) {
    if (err) *err = typeError;
    return nil;
  }
  NSString *cleanLockValue = lockValue == nil ? @"" : (VMTBTrim(lockValue).length > 0 ? VMTBTrim(lockValue) : @"");

  __block NSDictionary *result = nil;
  __block NSError *failure = nil;
  VMTBRunOnMain(^{
    NSString *bid = nil;
    if (!VMTBRequireCurrentBundle(&bid, &failure)) return;
    VMMemoryEngine *engine = [VMMemoryEngine shared];

    VMCore::LockCore::shared().load(bid.UTF8String ?: "");
    VMCore::PointerChain pc{};
    pc.uniqueId = [[[NSUUID UUID] UUIDString] UTF8String] ?: "";
    pc.moduleName = trimmedModule.UTF8String ?: "";
    pc.baseOffset = baseOffset;
    pc.offsets = parsedOffsets;
    pc.lastKnownValue = 0;
    pc.note = trimmedNote.UTF8String ?: "";
    pc.createdAt = [[NSDate date] timeIntervalSince1970];
    pc.sortOrder = 0;
    pc.chainType = VMCore::PointerChainType::Static;
    pc.heapBaseAddress = 0;
    pc.uiMode = VMCore::PointerUIMode::Input;
    pc.uiMin = 0.0f;
    pc.uiMax = 100.0f;
    pc.type = "card";
    pc.lockValue = cleanLockValue.UTF8String ?: "";
    pc.lockEnabled = false;
    pc.lockType = (uint32_t)lockType;
    pc.author = "VansonMod MCP";
    pc.isImported = false;
    NSString *processName = engine.currentProcessName ?: @"";
    pc.bundleID = bid.UTF8String ?: "";
    pc.appName = [processName UTF8String] ?: "";
    pc.appVersion = "";
    pc.isSignatureMode = false;
    pc.signature = "";
    pc.fileName = "";
    pc.cachedRuntimeAddress = 0;
    pc.isScanning = false;
    VMCore::LockCore::shared().addLock(bid.UTF8String ?: "", pc);

    VMCore::PointerChain saved{};
    BOOL found = VMTBFindChain(bid, [NSString stringWithUTF8String:pc.uniqueId.c_str()] ?: @"", &saved);
    if (!found) saved = pc;
    [engine reloadLockedPointers];

    NSMutableDictionary *out = [VMTBPointerEntry(saved) mutableCopy];
    out[@"saved"] = @YES;
    out[@"persisted"] = @(found);
    out[@"dataType"] = typeName;
    result = [out copy];
  });
  if (failure) {
    if (err) *err = failure;
    return nil;
  }
  return result;
}

+ (nullable NSDictionary *)saveSignaturePatchWithSignature:(NSString *)signature
                                                      note:(NSString *)note
                                                moduleName:(nullable NSString *)moduleName
                                                    offset:(NSInteger)offset
                                                  dataType:(nullable NSString *)dataType
                                                     error:(NSError **)err {
  NSString *trimmedSignature = VMTBTrim(signature);
  NSString *trimmedNote = VMTBTrim(note);
  NSString *trimmedModule = VMTBTrim(moduleName);
  if (trimmedSignature.length == 0) {
    if (err) *err = VMTBError(VMToolboxErrorInvalidArgument, @"signature is required");
    return nil;
  }
  if (trimmedNote.length == 0) {
    if (err) *err = VMTBError(VMToolboxErrorInvalidArgument, @"note is required");
    return nil;
  }
  int lockType = VMDataTypeInt32;
  NSString *typeName = @"I32";
  NSError *typeError = nil;
  if (!VMTBParseDataType(dataType, &lockType, &typeName, &typeError)) {
    if (err) *err = typeError;
    return nil;
  }

  __block NSDictionary *result = nil;
  __block NSError *failure = nil;
  VMTBRunOnMain(^{
    NSString *bid = nil;
    if (!VMTBRequireCurrentBundle(&bid, &failure)) return;
    VMMemoryEngine *engine = [VMMemoryEngine shared];

    VMCore::LockCore::shared().load(bid.UTF8String ?: "");
    VMCore::PointerChain pc{};
    pc.uniqueId = [[[NSUUID UUID] UUIDString] UTF8String] ?: "";
    pc.moduleName = trimmedModule.UTF8String ?: "";
    pc.baseOffset = (uint64_t)offset;
    pc.note = trimmedNote.UTF8String ?: "";
    pc.createdAt = [[NSDate date] timeIntervalSince1970];
    pc.sortOrder = 0;
    pc.chainType = VMCore::PointerChainType::Static;
    pc.heapBaseAddress = 0;
    pc.uiMode = VMCore::PointerUIMode::Input;
    pc.uiMin = 0.0f;
    pc.uiMax = 100.0f;
    pc.type = "card";
    pc.lockValue = "";
    pc.lockEnabled = false;
    pc.lockType = (uint32_t)lockType;
    pc.author = "VansonMod MCP";
    pc.isImported = false;
    NSString *processName = engine.currentProcessName ?: @"";
    pc.bundleID = bid.UTF8String ?: "";
    pc.appName = [processName UTF8String] ?: "";
    pc.appVersion = "";
    pc.isSignatureMode = true;
    pc.signature = trimmedSignature.UTF8String ?: "";
    pc.fileName = "";
    pc.cachedRuntimeAddress = 0;
    pc.isScanning = false;
    VMCore::LockCore::shared().addLock(bid.UTF8String ?: "", pc);

    VMCore::PointerChain saved{};
    BOOL found = VMTBFindChain(bid, [NSString stringWithUTF8String:pc.uniqueId.c_str()] ?: @"", &saved);
    if (!found) saved = pc;

    NSMutableDictionary *out = [VMTBSignatureEntry(saved) mutableCopy];
    out[@"saved"] = @YES;
    out[@"persisted"] = @(found);
    out[@"dataType"] = typeName;
    result = [out copy];
  });
  if (failure) {
    if (err) *err = failure;
    return nil;
  }
  return result;
}

+ (nullable NSDictionary *)saveScriptWithCode:(NSString *)code
                                         note:(NSString *)note
                                        error:(NSError **)err {
  NSString *trimmedNote = VMTBTrim(note);
  if (![code isKindOfClass:[NSString class]] || code.length == 0) {
    if (err) *err = VMTBError(VMToolboxErrorInvalidArgument, @"code is required");
    return nil;
  }
  if (trimmedNote.length == 0) {
    if (err) *err = VMTBError(VMToolboxErrorInvalidArgument, @"note is required");
    return nil;
  }

  __block NSDictionary *result = nil;
  __block NSError *failure = nil;
  VMTBRunOnMain(^{
    NSString *bid = nil;
    if (!VMTBRequireCurrentBundle(&bid, &failure)) return;
    VMMemoryEngine *engine = [VMMemoryEngine shared];
    NSString *dir = VMTBScriptDirectoryForBundle(bid, YES);
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *fileName = [NSString stringWithFormat:@"%@-script.vmsc", bid];
    NSUInteger counter = 1;
    while ([fm fileExistsAtPath:[dir stringByAppendingPathComponent:fileName]]) {
      fileName = [NSString stringWithFormat:@"%@-script-%lu.vmsc", bid, (unsigned long)counter++];
    }
    VMScriptModel *model = [[VMScriptModel alloc] init];
    model.fileName = fileName;
    model.bundleID = bid;
    model.appName = engine.currentProcessName ?: @"";
    model.scriptContent = code;
    model.note = trimmedNote;
    model.desc = @"VansonMod Script";
    model.author = @"VansonMod MCP";
    model.isImported = NO;
    model.createdAt = [[NSDate date] timeIntervalSince1970];
    NSString *path = [dir stringByAppendingPathComponent:fileName];
    if (!VMTBWriteScriptSession(@[ model ], bid, path, &failure)) return;

    result = @{
      @"category" : @"script",
      @"id" : fileName,
      @"fileName" : fileName,
      @"note" : trimmedNote,
      @"author" : model.author ?: @"",
      @"code_length" : @(code.length),
      @"saved" : @YES,
      @"persisted" : @([fm fileExistsAtPath:path]),
    };
  });
  if (failure) {
    if (err) *err = failure;
    return nil;
  }
  return result;
}

+ (nullable NSDictionary *)loadScriptMatchingNote:(NSString *)matchNote error:(NSError **)err {
  NSString *trimMatch = VMTBTrim(matchNote);
  if (trimMatch.length == 0) {
    if (err) *err = VMTBError(VMToolboxErrorInvalidArgument, @"match_note is required");
    return nil;
  }
  __block NSDictionary *result = nil;
  __block NSError *failure = nil;
  VMTBRunOnMain(^{
    NSString *bid = nil;
    if (!VMTBRequireCurrentBundle(&bid, &failure)) return;
    NSString *dir = VMTBScriptDirectoryForBundle(bid, NO);
    NSArray<NSString *> *files = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:dir error:nil];
    NSMutableArray<NSString *> *scriptFiles = [NSMutableArray array];
    for (NSString *fileName in files) {
      if ([fileName.lowercaseString hasSuffix:@".vmsc"]) [scriptFiles addObject:fileName];
    }
    [scriptFiles sortUsingSelector:@selector(compare:)];
    NSMutableArray<NSDictionary *> *candidates = [NSMutableArray array];
    NSUInteger scannedModels = 0;
    for (NSString *fileName in scriptFiles) {
      if (scannedModels >= kVMToolboxMaxScriptScan) break;
      NSString *path = [dir stringByAppendingPathComponent:fileName];
      NSArray<VMScriptModel *> *models = VMTBReadScriptModelsFromFile(path, fileName, bid);
      for (VMScriptModel *model in models) {
        scannedModels++;
        if (scannedModels > kVMToolboxMaxScriptScan) break;
        NSString *note = model.note ?: @"";
        if ([note rangeOfString:trimMatch options:NSCaseInsensitiveSearch].location == NSNotFound) continue;
        [candidates addObject:@{
          @"id" : fileName ?: @"",
          @"fileName" : fileName ?: @"",
          @"note" : note,
          @"code" : model.scriptContent ?: @"",
        }];
      }
    }
    if (candidates.count == 0) {
      failure = VMTBError(VMToolboxErrorNotFound,
                          [NSString stringWithFormat:@"script not found for match_note '%@'", trimMatch]);
      return;
    }
    if (candidates.count > 1) {
      NSMutableArray<NSString *> *descriptions = [NSMutableArray array];
      NSUInteger limit = MIN((NSUInteger)8, candidates.count);
      for (NSUInteger i = 0; i < limit; i++) {
        NSDictionary *candidate = candidates[i];
        [descriptions addObject:[NSString stringWithFormat:@"%@ [%@]",
                                                           candidate[@"id"] ?: @"?",
                                                           candidate[@"note"] ?: @""]];
      }
      failure = VMTBError(VMToolboxErrorAmbiguous,
                          [NSString stringWithFormat:@"ambiguous script match: %lu candidates (%@%@); pass a more specific match_note",
                                                     (unsigned long)candidates.count,
                                                     [descriptions componentsJoinedByString:@", "],
                                                     candidates.count > limit ? @", ..." : @""]);
      return;
    }
    result = [candidates.firstObject copy];
  });
  if (failure) {
    if (err) *err = failure;
    return nil;
  }
  return result;
}

#pragma mark - manage_toolbox_item

+ (nullable NSDictionary *)manageToolboxItemWithAction:(NSString *)action
                                              category:(NSString *)category
                                             matchNote:(nullable NSString *)matchNote
                                               newNote:(nullable NSString *)newNote
                                                 value:(nullable NSString *)value
                                            hasEnabled:(BOOL)hasEnabled
                                          enabledValue:(BOOL)enabledValue
                                                 error:(NSError **)err {
  NSString *act = VMTBTrim(action).lowercaseString;
  NSString *cat = VMTBTrim(category).lowercaseString;
  NSSet<NSString *> *allowedActions = [NSSet setWithArray:@[ @"delete", @"update", @"toggle", @"apply", @"restore" ]];
  NSSet<NSString *> *allowedCategories = [NSSet setWithArray:@[ @"lock", @"rva", @"pointer", @"signature", @"script", @"dylib" ]];
  if (![allowedActions containsObject:act]) {
    if (err) *err = VMTBError(VMToolboxErrorInvalidArgument, [NSString stringWithFormat:@"unsupported action '%@'", action ?: @""]);
    return nil;
  }
  if (![allowedCategories containsObject:cat]) {
    if (err) *err = VMTBError(VMToolboxErrorInvalidArgument, [NSString stringWithFormat:@"unsupported category '%@'", category ?: @""]);
    return nil;
  }
  NSString *trimMatch = VMTBTrim(matchNote);
  NSString *trimNewNote = newNote == nil ? nil : VMTBTrim(newNote);
  NSString *trimMatchLower = trimMatch.lowercaseString;

  __block NSDictionary *result = nil;
  __block NSError *failure = nil;
  VMTBRunOnMain(^{
    VMMemoryEngine *engine = [VMMemoryEngine shared];
    NSString *bid = nil;
    if (!VMTBRequireCurrentBundle(&bid, &failure)) return;
    if ([cat isEqualToString:@"dylib"]) {
      failure = VMTBError(VMToolboxErrorUnsupported,
                          @"Unsupported: dylib toolbox items are not supported");
      return;
    }

    // 收集该 category 的候选（entry + ref），按 match_note 做大小写不敏感子串匹配。
    NSMutableArray<NSDictionary *> *candidates = [NSMutableArray array];
    if ([cat isEqualToString:@"lock"]) {
      for (NSDictionary *item in [engine.lockedItems copy]) {
        if (![item isKindOfClass:[NSDictionary class]]) continue;
        NSDictionary *entry = VMTBLockEntry(item);
        [candidates addObject:@{@"entry" : entry, @"address" : @([item[@"addr"] unsignedLongLongValue])}];
      }
    } else if ([cat isEqualToString:@"rva"]) {
      for (VMRVAPatch *patch in [engine.rvaPatches copy]) {
        if (![patch isKindOfClass:[VMRVAPatch class]]) continue;
        if (patch.bundleID.length > 0 && ![patch.bundleID isEqualToString:bid]) continue;
        [candidates addObject:@{@"entry" : VMTBRVAEntry(patch), @"patch" : patch}];
      }
    } else if ([cat isEqualToString:@"pointer"] || [cat isEqualToString:@"signature"]) {
      std::vector<VMCore::PointerChain> chains;
      VMTBLoadChainsForBundle(bid, &chains);
      BOOL wantSignature = [cat isEqualToString:@"signature"];
      for (const auto &pc : chains) {
        if (pc.isSignatureMode != wantSignature) continue;
        NSDictionary *entry = wantSignature ? VMTBSignatureEntry(pc) : VMTBPointerEntry(pc);
        [candidates addObject:@{@"entry" : entry, @"uniqueId" : entry[@"id"] ?: @""}];
      }
    } else if ([cat isEqualToString:@"script"]) {
      NSString *dir = VMTBScriptDirectoryForBundle(bid, NO);
      NSArray<NSString *> *files = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:dir error:nil];
      NSArray<NSString *> *scriptFiles = [files filteredArrayUsingPredicate:[NSPredicate predicateWithFormat:@"self ENDSWITH '.vmsc'"]];
      for (NSString *fileName in [scriptFiles sortedArrayUsingSelector:@selector(compare:)]) {
        if (candidates.count >= kVMToolboxMaxScriptScan) break;
        NSString *path = [dir stringByAppendingPathComponent:fileName];
        NSArray<VMScriptModel *> *models = VMTBReadScriptModelsFromFile(path, fileName, bid);
        for (NSUInteger index = 0; index < models.count; index++) {
          VMScriptModel *model = models[index];
          NSDictionary *entry = @{
            @"category" : @"script",
            @"id" : fileName ?: @"",
            @"fileName" : fileName ?: @"",
            @"note" : model.note ?: @"",
            @"author" : model.author ?: @"",
            @"desc" : model.desc ?: @"",
            @"code_length" : @(model.scriptContent.length),
          };
          [candidates addObject:@{@"entry" : entry, @"fileName" : fileName ?: @"", @"index" : @(index)}];
        }
      }
    }

    NSArray<NSDictionary *> *matched = candidates;
    if (trimMatchLower.length > 0) {
      NSMutableArray<NSDictionary *> *filtered = [NSMutableArray array];
      for (NSDictionary *candidate in candidates) {
        if ([VMTBEntrySearchText(candidate[@"entry"]) rangeOfString:trimMatchLower].location != NSNotFound) {
          [filtered addObject:candidate];
        }
      }
      matched = [filtered copy];
    }
    if (matched.count == 0) {
      failure = VMTBError(VMToolboxErrorNotFound,
                          [NSString stringWithFormat:@"toolbox item not found (category=%@, match_note=%@)",
                                                     cat, trimMatch.length ? trimMatch : @"(empty)"]);
      return;
    }
    if (matched.count > 1) {
      NSMutableArray<NSString *> *descriptions = [NSMutableArray array];
      NSUInteger limit = MIN((NSUInteger)8, matched.count);
      for (NSUInteger i = 0; i < limit; i++) {
        NSDictionary *entry = matched[i][@"entry"];
        [descriptions addObject:[NSString stringWithFormat:@"%@ [%@]", entry[@"id"] ?: @"?", entry[@"note"] ?: @""]];
      }
      failure = VMTBError(VMToolboxErrorAmbiguous,
                          [NSString stringWithFormat:@"ambiguous toolbox match: %lu candidates (%@%@); pass a more specific match_note",
                                                     (unsigned long)matched.count,
                                                     [descriptions componentsJoinedByString:@", "],
                                                     matched.count > limit ? @", ..." : @""]);
      return;
    }
    NSDictionary *candidate = matched.firstObject;
    NSDictionary *entry = candidate[@"entry"] ?: @{};

    // dylib 已在上方拒绝；script 不支持 toggle/apply/restore。
    if ([cat isEqualToString:@"script"] && ![act isEqualToString:@"delete"] && ![act isEqualToString:@"update"]) {
      failure = VMTBError(VMToolboxErrorUnsupported,
                          [NSString stringWithFormat:@"Unsupported: action '%@' is not supported for script items", act]);
      return;
    }
    if ([cat isEqualToString:@"signature"] && ([act isEqualToString:@"apply"] || [act isEqualToString:@"restore"])) {
      failure = VMTBError(VMToolboxErrorUnsupported,
                          [NSString stringWithFormat:@"Unsupported: action '%@' is not supported for signature items", act]);
      return;
    }

    BOOL needsJailbreak = [act isEqualToString:@"apply"] || [act isEqualToString:@"restore"];
    if (needsJailbreak && !VMTBIsJailbroken()) {
      failure = VMTBError(VMToolboxErrorUnsupported,
                          [NSString stringWithFormat:@"Unsupported: action '%@' on %@ requires jailbreak in current environment", act, cat]);
      return;
    }

    if ([cat isEqualToString:@"lock"]) {
      uint64_t address = [candidate[@"address"] unsignedLongLongValue];
      NSMutableDictionary *item = nil;
      for (id obj in engine.lockedItems) {
        if ([obj isKindOfClass:[NSDictionary class]] && [obj[@"addr"] unsignedLongLongValue] == address) {
          item = [obj isKindOfClass:[NSMutableDictionary class]] ? obj : [obj mutableCopy];
          if (![obj isKindOfClass:[NSMutableDictionary class]]) {
            NSUInteger idx = [engine.lockedItems indexOfObjectIdenticalTo:obj];
            if (idx != NSNotFound) engine.lockedItems[idx] = item;
          }
          break;
        }
      }
      if (!item) {
        failure = VMTBError(VMToolboxErrorNotFound, @"lock item disappeared");
        return;
      }
      if ([act isEqualToString:@"delete"]) {
        [[VMLockEngine shared] removeAddressLock:address];
        result = @{@"ok" : @YES, @"action" : act, @"category" : cat, @"deleted" : @YES, @"item" : entry};
        return;
      }
      if ([act isEqualToString:@"update"]) {
        if (trimNewNote == nil && value == nil) {
          failure = VMTBError(VMToolboxErrorInvalidArgument, @"update requires new_note or value");
          return;
        }
        if (trimNewNote != nil) item[@"note"] = trimNewNote;
        if (value != nil) {
          BOOL enabled = [item[@"enabled"] boolValue];
          if (enabled && !VMTBIsJailbroken()) {
            failure = VMTBError(VMToolboxErrorUnsupported,
                                @"Unsupported: updating an enabled lock value requires jailbreak");
            return;
          }
          item[@"val"] = value;
          if (enabled) {
            [[VMLockEngine shared] updateAddressLock:address value:value];
          }
        }
        result = @{@"ok" : @YES, @"action" : act, @"category" : cat, @"item" : VMTBLockEntry(item)};
        return;
      }
      BOOL currentEnabled = [item[@"enabled"] boolValue];
      BOOL targetEnabled = hasEnabled ? enabledValue : !currentEnabled;
      if ([act isEqualToString:@"toggle"] || [act isEqualToString:@"apply"] || [act isEqualToString:@"restore"]) {
        if ([act isEqualToString:@"restore"] && needsJailbreak) targetEnabled = NO;
        if ([act isEqualToString:@"apply"]) targetEnabled = YES;
        if (targetEnabled && !VMTBIsJailbroken()) {
          failure = VMTBError(VMToolboxErrorUnsupported,
                              @"Unsupported: enabling a lock writes target memory and requires jailbreak");
          return;
        }
        [[VMLockEngine shared] setAddressLock:address enabled:targetEnabled];
        BOOL isApplied = [act isEqualToString:@"apply"];
        BOOL isRestored = [act isEqualToString:@"restore"];
        NSMutableDictionary *out = [@{@"ok" : @YES, @"action" : act, @"category" : cat,
                                      @"enabled" : @(targetEnabled), @"item" : VMTBLockEntry(item)} mutableCopy];
        out[@"applied"] = @(isApplied);
        out[@"restored"] = @(isRestored);
        result = [out copy];
        return;
      }
    }

    if ([cat isEqualToString:@"rva"]) {
      VMRVAPatch *patch = candidate[@"patch"];
      if (!patch) {
        failure = VMTBError(VMToolboxErrorNotFound, @"rva item disappeared");
        return;
      }
      if ([act isEqualToString:@"delete"]) {
        VMTBRemoveRVAFileIfNeeded(bid, patch);
        [engine.rvaPatches removeObject:patch];
        [engine saveRVAPatches];
        result = @{@"ok" : @YES, @"action" : act, @"category" : cat, @"deleted" : @YES, @"item" : entry};
        return;
      }
      if ([act isEqualToString:@"update"]) {
        if (trimNewNote == nil && value == nil) {
          failure = VMTBError(VMToolboxErrorInvalidArgument, @"update requires new_note or value");
          return;
        }
        if (trimNewNote != nil) patch.note = trimNewNote;
        if (value != nil) {
          if (!VMTBValidateHexString(value)) {
            failure = VMTBError(VMToolboxErrorInvalidArgument, @"value for rva update must be a valid hex string");
            return;
          }
          patch.patchHex = VMTBTrim(value);
        }
        [engine saveRVAPatches];
        result = @{@"ok" : @YES, @"action" : act, @"category" : cat, @"item" : VMTBRVAEntry(patch)};
        return;
      }
      if ([act isEqualToString:@"toggle"]) {
        BOOL target = hasEnabled ? enabledValue : !patch.isOn;
        patch.isOn = target;
        [engine saveRVAPatches];
        result = @{@"ok" : @YES, @"action" : act, @"category" : cat,
                   @"enabled" : @(target),
                   @"hint" : @"toggle updates the persisted enabled flag only; use apply/restore for live memory writes",
                   @"item" : VMTBRVAEntry(patch)};
        return;
      }
      // apply / restore（已在顶部完成越狱条件检查）
      NSString *targetHex = nil;
      BOOL targetOn = NO;
      if ([act isEqualToString:@"apply"]) {
        if (!VMTBValidateHexString(patch.patchHex)) {
          failure = VMTBError(VMToolboxErrorInvalidArgument, @"rva item has invalid patchHex");
          return;
        }
        targetHex = VMTBTrim(patch.patchHex);
        targetOn = YES;
      } else {
        if (!VMTBValidateHexString(patch.originalHex)) {
          failure = VMTBError(VMToolboxErrorInvalidArgument, @"rva item has no valid originalHex to restore");
          return;
        }
        targetHex = VMTBTrim(patch.originalHex);
        targetOn = NO;
      }
      NSError *patchError = nil;
      NSDictionary *patchResult = [[VMCoreAdapter shared] patchRVAWithModule:patch.moduleName ?: @""
                                                                      offset:patch.offset
                                                                    patchHex:targetHex
                                                                       error:&patchError];
      if (!patchResult) {
        failure = patchError ?: VMTBError(VMToolboxErrorEngineFailure, @"RVA patch operation failed");
        return;
      }
      patch.isOn = targetOn;
      [engine saveRVAPatches];
      NSMutableDictionary *out = [@{@"ok" : @YES, @"action" : act, @"category" : cat,
                                    @"enabled" : @(targetOn), @"item" : VMTBRVAEntry(patch)} mutableCopy];
      out[@"applied"] = @(targetOn);
      out[@"restored"] = @(!targetOn);
      out[@"patch_result"] = patchResult;
      result = [out copy];
      return;
    }

    if ([cat isEqualToString:@"pointer"] || [cat isEqualToString:@"signature"]) {
      BOOL isSignature = [cat isEqualToString:@"signature"];
      NSString *uid = candidate[@"uniqueId"] ?: @"";
      if ([act isEqualToString:@"delete"]) {
        VMCore::LockCore::shared().load(bid.UTF8String ?: "");
        VMCore::LockCore::shared().removeLock(bid.UTF8String ?: "", uid.UTF8String ?: "");
        if (!isSignature) [engine reloadLockedPointers];
        result = @{@"ok" : @YES, @"action" : act, @"category" : cat, @"deleted" : @YES, @"item" : entry};
        return;
      }
      VMCore::PointerChain pc{};
      if (!VMTBFindChain(bid, uid, &pc)) {
        failure = VMTBError(VMToolboxErrorNotFound, [NSString stringWithFormat:@"%@ item disappeared", cat]);
        return;
      }
      if ([act isEqualToString:@"update"]) {
        if (trimNewNote == nil && value == nil) {
          failure = VMTBError(VMToolboxErrorInvalidArgument, @"update requires new_note or value");
          return;
        }
        if (isSignature && value != nil && VMTBTrim(value).length == 0) {
          failure = VMTBError(VMToolboxErrorInvalidArgument, @"signature value must be non-empty");
          return;
        }
        if (!isSignature && value != nil && pc.lockEnabled && !VMTBIsJailbroken()) {
          failure = VMTBError(VMToolboxErrorUnsupported,
                              @"Unsupported: updating an enabled pointer lock value requires jailbreak");
          return;
        }
        VMTBSetChainNoteAndValue(&pc, trimNewNote, value, isSignature);
        VMCore::LockCore::shared().addLock(bid.UTF8String ?: "", pc);
        if (!isSignature) [engine reloadLockedPointers];
        NSDictionary *updated = isSignature ? VMTBSignatureEntry(pc) : VMTBPointerEntry(pc);
        result = @{@"ok" : @YES, @"action" : act, @"category" : cat, @"item" : updated};
        return;
      }
      if ([act isEqualToString:@"toggle"] || [act isEqualToString:@"apply"] || [act isEqualToString:@"restore"]) {
        BOOL currentEnabled = pc.lockEnabled;
        BOOL target = hasEnabled ? enabledValue : !currentEnabled;
        if ([act isEqualToString:@"apply"]) target = YES;
        if ([act isEqualToString:@"restore"]) target = NO;
        if (!isSignature && target && !VMTBIsJailbroken()) {
          failure = VMTBError(VMToolboxErrorUnsupported,
                              @"Unsupported: enabling a pointer lock writes target memory and requires jailbreak");
          return;
        }
        pc.lockEnabled = target;
        VMCore::LockCore::shared().addLock(bid.UTF8String ?: "", pc);
        if (!isSignature) {
          [engine reloadLockedPointers];
          [[VMLockEngine shared] setPointerLock:uid enabled:target];
        }
        NSDictionary *updated = isSignature ? VMTBSignatureEntry(pc) : VMTBPointerEntry(pc);
        BOOL isApplied = [act isEqualToString:@"apply"];
        BOOL isRestored = [act isEqualToString:@"restore"];
        NSMutableDictionary *out = [@{@"ok" : @YES, @"action" : act, @"category" : cat,
                                      @"enabled" : @(target), @"item" : updated} mutableCopy];
        out[@"applied"] = @(isApplied);
        out[@"restored"] = @(isRestored);
        if (isSignature) out[@"hint"] = @"signature toggle updates persisted lockEnabled metadata only";
        result = [out copy];
        return;
      }
    }

    if ([cat isEqualToString:@"script"]) {
      NSString *fileName = candidate[@"fileName"] ?: @"";
      NSUInteger modelIndex = [candidate[@"index"] unsignedIntegerValue];
      NSString *dir = VMTBScriptDirectoryForBundle(bid, NO);
      NSString *path = [dir stringByAppendingPathComponent:fileName];
      NSArray<VMScriptModel *> *models = VMTBReadScriptModelsFromFile(path, fileName, bid);
      if (models.count == 0 || modelIndex >= models.count) {
        failure = VMTBError(VMToolboxErrorNotFound, @"script item disappeared");
        return;
      }
      if ([act isEqualToString:@"delete"]) {
        [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
        NSArray *remaining = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:dir error:nil];
        if (remaining && remaining.count == 0) [[NSFileManager defaultManager] removeItemAtPath:dir error:nil];
        result = @{@"ok" : @YES, @"action" : act, @"category" : cat, @"deleted" : @YES, @"item" : entry};
        return;
      }
      if ([act isEqualToString:@"update"]) {
        if (trimNewNote == nil && value == nil) {
          failure = VMTBError(VMToolboxErrorInvalidArgument, @"update requires new_note or value");
          return;
        }
        VMScriptModel *model = models[modelIndex];
        if (trimNewNote != nil) model.note = trimNewNote;
        if (value != nil) model.scriptContent = value;
        model.fileName = fileName;
        model.bundleID = bid;
        NSMutableArray<VMScriptModel *> *updatedModels = [models mutableCopy];
        updatedModels[modelIndex] = model;
        NSError *writeErr = nil;
        if (!VMTBWriteScriptSession([updatedModels copy], bid, path, &writeErr)) {
          failure = writeErr ?: VMTBError(VMToolboxErrorEngineFailure, @"failed to update script");
          return;
        }
        NSDictionary *updatedEntry = @{
          @"category" : @"script",
          @"id" : fileName,
          @"fileName" : fileName,
          @"note" : model.note ?: @"",
          @"author" : model.author ?: @"",
          @"desc" : model.desc ?: @"",
          @"code_length" : @(model.scriptContent.length),
        };
        result = @{@"ok" : @YES, @"action" : act, @"category" : cat, @"item" : updatedEntry};
        return;
      }
    }

    failure = VMTBError(VMToolboxErrorUnsupported,
                        [NSString stringWithFormat:@"Unsupported: action '%@' is not supported for category '%@'", act, cat]);
  });

  if (failure) {
    if (err) *err = failure;
    return nil;
  }
  return result;
}

@end
