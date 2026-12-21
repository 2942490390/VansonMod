#import "VMIntegrityAudit.h"

#include "../../core/AuditCore.hpp"
#include <dispatch/dispatch.h>
#include <string>
#include <vector>

NSString *const VMIntegrityAuditErrorDomain = @"com.vanson.mod.agent.integrityaudit";

static const NSUInteger kVMIntegrityMaxListedModules = 200;
static const NSUInteger kVMIntegrityMaxInjectedModules = 100;
static const NSUInteger kVMIntegrityMaxDiffTargets = 16;
static const NSUInteger kVMIntegrityMaxDiffEntries = 200;

static char kVMAuditQueueKey;

static dispatch_queue_t VMIntegrityQueue(void) {
  static dispatch_queue_t queue;
  static dispatch_once_t onceToken;
  dispatch_once(&onceToken, ^{
    queue = dispatch_queue_create("com.vanson.mod.agent.integrity-audit", DISPATCH_QUEUE_SERIAL);
    dispatch_queue_set_specific(queue, &kVMAuditQueueKey, (void *)1, NULL);
  });
  return queue;
}

static void VMIntegritySync(dispatch_block_t block) {
  dispatch_queue_t queue = VMIntegrityQueue();
  if (dispatch_get_specific(&kVMAuditQueueKey) != NULL) {
    block();
    return;
  }
  dispatch_sync(queue, block);
}

static NSError *VMIAError(VMIntegrityAuditErrorCode code, NSString *message) {
  return [NSError errorWithDomain:VMIntegrityAuditErrorDomain
                             code:code
                         userInfo:@{NSLocalizedDescriptionKey : message ?: @"integrity audit error"}];
}

static NSString *VMIAHexString(uint64_t value) {
  return [NSString stringWithFormat:@"0x%llx", (unsigned long long)value];
}

static NSString *VMIAHexFromBytes(const std::vector<uint8_t> &bytes) {
  NSMutableString *hex = [NSMutableString stringWithCapacity:bytes.size() * 2];
  for (uint8_t byte : bytes) {
    [hex appendFormat:@"%02X", byte];
  }
  return [hex copy];
}

@implementation VMIntegrityAudit

+ (nullable NSDictionary *)auditTask:(mach_port_t)task
                        checkTextDiff:(BOOL)checkTextDiff
                           moduleName:(nullable NSString *)moduleName
                                error:(NSError **)err {
  if (task == MACH_PORT_NULL) {
    if (err) *err = VMIAError(VMIntegrityAuditErrorNotAttached, @"no process attached");
    return nil;
  }
  NSString *wanted = [moduleName isKindOfClass:[NSString class]]
                         ? [moduleName stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]]
                         : @"";

  __block NSDictionary *result = nil;
  __block NSError *failure = nil;
  VMIntegritySync(^{
    VMCore::AuditCore &audit = VMCore::AuditCore::getInstance();
    std::vector<VMCore::AuditModuleInfo> modules = audit.classifyModules(task);
    if (modules.empty()) {
      failure = VMIAError(VMIntegrityAuditErrorEngineFailure,
                          @"failed to classify loaded modules");
      return;
    }

    // 定位目标 App 的 .app 根路径，用于区分 App 自带模块与外部注入 dylib。
    NSString *bundleRoot = nil;
    for (const auto &module : modules) {
      NSString *path = [NSString stringWithUTF8String:module.path.c_str()] ?: @"";
      NSRange appRange = [path rangeOfString:@".app/"];
      if (appRange.location != NSNotFound) {
        bundleRoot = [path substringToIndex:appRange.location + 4];
        break;
      }
      NSRange tailRange = [path rangeOfString:@".app" options:NSBackwardsSearch];
      if (tailRange.location != NSNotFound) {
        bundleRoot = [path substringToIndex:tailRange.location + 4];
        break;
      }
    }

    NSMutableArray<NSDictionary *> *listedModules = [NSMutableArray array];
    NSMutableArray<NSDictionary *> *injected = [NSMutableArray array];
    NSMutableArray<NSNumber *> *diffTargetIndices = [NSMutableArray array];
    NSMutableArray<NSString *> *skippedEncrypted = [NSMutableArray array];
    NSUInteger systemCount = 0;
    NSUInteger userCount = 0;
    NSUInteger injectedCount = 0;
    BOOL listedTruncated = NO;
    BOOL diffTargetsTruncated = NO;
    NSInteger wantedIndex = -1;
    NSDictionary *targetModuleInfo = nil;

    for (NSUInteger index = 0; index < modules.size(); index++) {
      const auto &module = modules[index];
      NSString *name = [NSString stringWithUTF8String:module.name.c_str()] ?: @"";
      NSString *path = [NSString stringWithUTF8String:module.path.c_str()] ?: @"";
      if (module.isSystem) systemCount++;
      else userCount++;

      BOOL outsideAppBundle = NO;
      if (!module.isSystem && bundleRoot.length > 0 && ![path hasPrefix:bundleRoot]) {
        outsideAppBundle = YES;
      }
      NSDictionary *info = @{
        @"name" : name,
        @"path" : path,
        @"address" : VMIAHexString(module.loadAddress),
        @"size" : @(module.size),
        @"encrypted" : @(module.isEncrypted),
        @"is_system" : @(module.isSystem),
        @"outside_app_bundle" : @(outsideAppBundle),
      };
      if (wanted.length > 0) {
        if ([name isEqualToString:wanted] || [path isEqualToString:wanted] ||
            [[path lastPathComponent] isEqualToString:wanted]) {
          wantedIndex = (NSInteger)index;
          targetModuleInfo = info;
        }
      }
      if (!module.isSystem) {
        if (listedModules.count < kVMIntegrityMaxListedModules) {
          [listedModules addObject:info];
        } else {
          listedTruncated = YES;
        }
        if (outsideAppBundle) {
          injectedCount++;
          if (injected.count < kVMIntegrityMaxInjectedModules) {
            [injected addObject:info];
          }
        }
      }
    }

    if (wanted.length > 0 && wantedIndex < 0) {
      failure = VMIAError(VMIntegrityAuditErrorNotFound,
                          [NSString stringWithFormat:@"module not found: %@", wanted]);
      return;
    }

    NSMutableDictionary *out = [@{
      @"attached" : @YES,
      @"module_count" : @((unsigned long long)modules.size()),
      @"system_module_count" : @((unsigned long long)systemCount),
      @"user_module_count" : @((unsigned long long)userCount),
      @"modules" : [listedModules copy],
      @"modules_truncated" : @(listedTruncated),
      @"injected_count" : @((unsigned long long)injectedCount),
      @"injected_modules" : [injected copy],
      @"check_text_diff" : @(checkTextDiff),
    } mutableCopy];
    if (targetModuleInfo) out[@"target_module"] = targetModuleInfo;
    if (bundleRoot.length > 0) out[@"app_bundle"] = bundleRoot;

    if (checkTextDiff) {
      if (wantedIndex >= 0) {
        if (modules[(NSUInteger)wantedIndex].isEncrypted) {
          [skippedEncrypted addObject:wanted];
        } else {
          [diffTargetIndices addObject:@(wantedIndex)];
        }
      } else {
        // 仅对非系统、非加密模块做与磁盘镜像的 __TEXT 差异审计；最多 16 个模块。
        for (NSUInteger index = 0; index < modules.size(); index++) {
          const auto &module = modules[index];
          if (module.isSystem) continue;
          if (module.isEncrypted) {
            if (skippedEncrypted.count < 50) {
              NSString *encryptedName = [NSString stringWithUTF8String:module.name.c_str()] ?: @"";
              [skippedEncrypted addObject:encryptedName];
            }
            continue;
          }
          if (diffTargetIndices.count >= kVMIntegrityMaxDiffTargets) {
            diffTargetsTruncated = YES;
            break;
          }
          [diffTargetIndices addObject:@(index)];
        }
      }

      NSMutableArray<NSString *> *diffTargets = [NSMutableArray array];
      NSMutableArray<NSDictionary *> *diffs = [NSMutableArray array];
      BOOL diffsTruncated = NO;
      for (NSNumber *targetNumber in diffTargetIndices) {
        NSUInteger index = targetNumber.unsignedIntegerValue;
        if (index >= modules.size()) continue;
        const auto &module = modules[index];
        NSString *moduleName = [NSString stringWithUTF8String:module.name.c_str()] ?: @"";
        [diffTargets addObject:moduleName];
        // 只调用 AuditCore 的只读分类/磁盘差异接口，不触碰其快照状态。
        std::vector<VMCore::TextDiffEntry> entries = audit.diffTextSegmentWithDisk(task, module);
        for (const auto &entry : entries) {
          if (diffs.count >= kVMIntegrityMaxDiffEntries) {
            diffsTruncated = YES;
            break;
          }
          NSString *entryModule = [NSString stringWithUTF8String:entry.moduleName.c_str()] ?: moduleName;
          [diffs addObject:@{
            @"module" : entryModule,
            @"offset" : VMIAHexString(entry.offset),
            @"runtime_address" : VMIAHexString(entry.runtimeAddress),
            @"original_hex" : VMIAHexFromBytes(entry.originalBytes),
            @"current_hex" : VMIAHexFromBytes(entry.currentBytes),
            @"original_size" : @(entry.originalBytes.size()),
            @"current_size" : @(entry.currentBytes.size()),
          }];
        }
        if (diffsTruncated) break;
      }
      out[@"diff_targets"] = [diffTargets copy];
      out[@"diff_targets_truncated"] = @(diffTargetsTruncated);
      out[@"diff_count"] = @(diffs.count);
      out[@"diffs"] = [diffs copy];
      out[@"diffs_truncated"] = @(diffsTruncated);
      out[@"skipped_encrypted_modules"] = [skippedEncrypted copy];
    }
    result = [out copy];
  });

  if (failure) {
    if (err) *err = failure;
    return nil;
  }
  return result;
}

@end
