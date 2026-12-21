#import "VMBundleScriptScanner.h"

#import "../VMCoreAdapter.h"

#include <stdint.h>

NSString *const VMBundleScriptScannerErrorDomain = @"com.vanson.mod.agent.bundlescanner";

/// 扫描边界常量：避免对超大 App bundle 无界遍历/读取。
static const NSUInteger kVMBSMaxDepth = 8;
static const NSUInteger kVMBSMaxDirectories = 1000;
static const NSUInteger kVMBSMaxFilesVisited = 5000;
static const NSUInteger kVMBSMaxFileBytes = 1u * 1024u * 1024u;
static const uint64_t kVMBSMaxTotalBytes = 32ULL * 1024ULL * 1024ULL;
static const NSUInteger kVMBSDefaultLimit = 50;
static const NSUInteger kVMBSMaxLimit = 200;
static const NSUInteger kVMBSMaxMatchesPerFile = 100;
static const NSUInteger kVMBSMaxSnippetLength = 200;

static NSError *VMBSError(VMBundleScriptScannerErrorCode code, NSString *message) {
  return [NSError errorWithDomain:VMBundleScriptScannerErrorDomain
                             code:code
                         userInfo:@{NSLocalizedDescriptionKey : message ?: @"bundle scanner error"}];
}

static NSString *VMBSTrim(id raw) {
  if (![raw isKindOfClass:[NSString class]]) return @"";
  return [(NSString *)raw stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
}

static NSSet<NSString *> *VMBSExtensionsFromArgument(NSString *argument, NSError **err) {
  NSSet<NSString *> *defaults = [NSSet setWithArray:@[ @"lua", @"js", @"json", @"plist", @"vmsc" ]];
  NSString *text = VMBSTrim(argument);
  if (text.length == 0) return defaults;
  NSCharacterSet *separators = [NSCharacterSet characterSetWithCharactersInString:@",; \t\r\n"];
  NSArray<NSString *> *parts = [text componentsSeparatedByCharactersInSet:separators];
  NSMutableSet<NSString *> *result = [NSMutableSet set];
  for (NSString *part in parts) {
    NSString *item = [part lowercaseString];
    while ([item hasPrefix:@"."]) item = [item substringFromIndex:1];
    if (item.length == 0) continue;
    [result addObject:item];
  }
  if (result.count == 0) {
    if (err) *err = VMBSError(VMBundleScriptScannerErrorInvalidArgument, @"extension filter is invalid");
    return nil;
  }
  return [result copy];
}

static NSString *VMBSBundleRootFromExecutable(NSString *executablePath, NSMutableArray<NSString *> *notes) {
  if (executablePath.length == 0) return nil;
  NSRange appRange = [executablePath rangeOfString:@".app/" options:NSCaseInsensitiveSearch];
  if (appRange.location != NSNotFound) {
    return [executablePath substringToIndex:appRange.location + 4];
  }
  NSRange appexRange = [executablePath rangeOfString:@".appex/" options:NSCaseInsensitiveSearch];
  if (appexRange.location != NSNotFound) {
    [notes addObject:@"bundle root inferred from .appex path"];
    return [executablePath substringToIndex:appexRange.location + 6];
  }
  [notes addObject:@"bundle root inferred from executable directory (.app suffix not found)"];
  return [executablePath stringByDeletingLastPathComponent];
}

static NSString *VMBSSnippetFromText(NSString *text, NSRange matchRange) {
  NSUInteger contextBefore = 80;
  NSUInteger contextAfter = 120;
  NSUInteger start = matchRange.location > contextBefore ? matchRange.location - contextBefore : 0;
  NSUInteger end = MIN(text.length, matchRange.location + matchRange.length + contextAfter);
  if (end <= start) return @"";
  NSString *fragment = [text substringWithRange:NSMakeRange(start, end - start)];
  NSArray<NSString *> *tokens = [fragment componentsSeparatedByCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
  NSMutableArray<NSString *> *kept = [NSMutableArray array];
  for (NSString *token in tokens) {
    if (token.length > 0) [kept addObject:token];
  }
  NSString *snippet = [kept componentsJoinedByString:@" "];
  if (snippet.length > kVMBSMaxSnippetLength) {
    snippet = [[snippet substringToIndex:kVMBSMaxSnippetLength] stringByAppendingString:@"..."];
  }
  return snippet;
}

@implementation VMBundleScriptScanner

+ (nullable NSDictionary *)searchBundleScriptsWithKeyword:(NSString *)keyword
                                                extension:(nullable NSString *)extension
                                                    limit:(NSUInteger)limit
                                                    error:(NSError **)err {
  NSString *trimmedKeyword = VMBSTrim(keyword);
  if (trimmedKeyword.length == 0) {
    if (err) *err = VMBSError(VMBundleScriptScannerErrorInvalidArgument, @"keyword is required");
    return nil;
  }
  NSError *extensionError = nil;
  NSSet<NSString *> *extensions = VMBSExtensionsFromArgument(extension, &extensionError);
  if (!extensions) {
    if (err) *err = extensionError;
    return nil;
  }
  NSUInteger resultLimit = limit == 0 ? kVMBSDefaultLimit : limit;
  if (resultLimit > kVMBSMaxLimit) resultLimit = kVMBSMaxLimit;

  VMCoreAdapter *adapter = [VMCoreAdapter shared];
  NSError *pathError = nil;
  NSString *executablePath = [adapter targetExecutablePathWithError:&pathError];
  if (executablePath.length == 0) {
    if (err) {
      *err = VMBSError(VMBundleScriptScannerErrorNotAttached,
                       pathError.localizedDescription ?: @"no process attached");
    }
    return nil;
  }

  NSMutableArray<NSString *> *notes = [NSMutableArray array];
  NSString *bundleRoot = VMBSBundleRootFromExecutable(executablePath, notes);
  NSFileManager *fileManager = [NSFileManager defaultManager];
  BOOL isDirectory = NO;
  BOOL exists = bundleRoot.length > 0 && [fileManager fileExistsAtPath:bundleRoot isDirectory:&isDirectory];
  if (!exists || !isDirectory) {
    if (err) {
      *err = VMBSError(VMBundleScriptScannerErrorNotFound,
                       [NSString stringWithFormat:@"app bundle not found at %@", bundleRoot ?: @"(unknown)"]);
    }
    return nil;
  }

  NSMutableArray<NSDictionary *> *matches = [NSMutableArray array];
  NSMutableArray<NSDictionary *> *stack = [NSMutableArray array];
  [stack addObject:@{@"path" : bundleRoot, @"depth" : @0}];

  NSUInteger directoriesVisited = 0;
  NSUInteger filesVisited = 0;
  NSUInteger skippedLarge = 0;
  NSUInteger skippedUnreadable = 0;
  NSUInteger skippedBinary = 0;
  NSUInteger failedDirectories = 0;
  uint64_t scannedBytes = 0;
  BOOL truncated = NO;
  BOOL depthLimited = NO;
  BOOL directoryBudgetHit = NO;
  BOOL fileBudgetHit = NO;
  BOOL byteBudgetHit = NO;
  BOOL stopAll = NO;

  while (stack.count > 0 && !stopAll) {
    NSDictionary *entry = [stack lastObject];
    [stack removeLastObject];
    NSString *directory = entry[@"path"];
    NSUInteger depth = [entry[@"depth"] unsignedIntegerValue];
    if (directoriesVisited >= kVMBSMaxDirectories) {
      directoryBudgetHit = YES;
      truncated = YES;
      break;
    }
    directoriesVisited++;

    NSError *listError = nil;
    NSArray<NSString *> *contents = [fileManager contentsOfDirectoryAtPath:directory error:&listError];
    if (!contents) {
      if (directoriesVisited == 1) {
        if (err) {
          *err = VMBSError(VMBundleScriptScannerErrorAccessDenied,
                           [NSString stringWithFormat:@"cannot read app bundle %@: %@",
                                                      bundleRoot,
                                                      listError.localizedDescription ?: @"permission denied"]);
        }
        return nil;
      }
      failedDirectories++;
      continue;
    }
    NSArray<NSString *> *sorted = [contents sortedArrayUsingSelector:@selector(compare:)];
    for (NSString *item in sorted) {
      if (stopAll) break;
      NSString *path = [directory stringByAppendingPathComponent:item];
      NSDictionary *attributes = [fileManager attributesOfItemAtPath:path error:NULL];
      NSString *fileType = attributes[NSFileType];
      if ([fileType isEqualToString:NSFileTypeSymbolicLink]) continue;
      if ([fileType isEqualToString:NSFileTypeDirectory]) {
        if (depth >= kVMBSMaxDepth) {
          depthLimited = YES;
          truncated = YES;
          continue;
        }
        [stack addObject:@{@"path" : path, @"depth" : @(depth + 1)}];
        continue;
      }
      if (![fileType isEqualToString:NSFileTypeRegular]) continue;

      filesVisited++;
      if (filesVisited > kVMBSMaxFilesVisited) {
        fileBudgetHit = YES;
        truncated = YES;
        break;
      }
      NSString *ext = path.pathExtension.lowercaseString;
      if (ext.length == 0 || ![extensions containsObject:ext]) continue;

      uint64_t fileSize = [attributes[NSFileSize] unsignedLongLongValue];
      if (fileSize == 0 || fileSize > kVMBSMaxFileBytes) {
        skippedLarge++;
        continue;
      }
      if (scannedBytes + fileSize > kVMBSMaxTotalBytes) {
        byteBudgetHit = YES;
        truncated = YES;
        stopAll = YES;
        break;
      }

      NSError *readError = nil;
      NSData *data = [NSData dataWithContentsOfFile:path options:0 error:&readError];
      if (!data) {
        skippedUnreadable++;
        continue;
      }
      scannedBytes += data.length;
      NSString *text = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
      if (!text) {
        skippedBinary++;
        continue;
      }

      NSRange searchRange = NSMakeRange(0, text.length);
      NSUInteger matchCount = 0;
      BOOL countCapped = NO;
      NSRange firstMatch = NSMakeRange(NSNotFound, 0);
      while (searchRange.length > 0) {
        NSRange found = [text rangeOfString:trimmedKeyword options:NSCaseInsensitiveSearch range:searchRange];
        if (found.location == NSNotFound) break;
        if (matchCount == 0) firstMatch = found;
        matchCount++;
        if (matchCount >= kVMBSMaxMatchesPerFile) {
          countCapped = YES;
          break;
        }
        NSUInteger nextLocation = found.location + MAX(found.length, (NSUInteger)1);
        if (nextLocation >= text.length) break;
        searchRange = NSMakeRange(nextLocation, text.length - nextLocation);
      }
      if (matchCount == 0) continue;

      NSString *relativePath = path;
      if ([path hasPrefix:bundleRoot]) {
        relativePath = [path substringFromIndex:bundleRoot.length];
        while ([relativePath hasPrefix:@"/"]) relativePath = [relativePath substringFromIndex:1];
      }
      [matches addObject:@{
        @"path" : path,
        @"relative_path" : relativePath,
        @"name" : path.lastPathComponent ?: item,
        @"extension" : ext,
        @"size" : @((unsigned long long)data.length),
        @"match_count" : @(matchCount),
        @"matches_capped" : @(countCapped),
        @"snippet" : VMBSSnippetFromText(text, firstMatch),
      }];
      if (matches.count >= resultLimit) {
        truncated = YES;
        stopAll = YES;
        break;
      }
    }
  }

  if (skippedLarge > 0) [notes addObject:[NSString stringWithFormat:@"%lu files skipped (empty or larger than %lu bytes)", (unsigned long)skippedLarge, (unsigned long)kVMBSMaxFileBytes]];
  if (skippedUnreadable > 0) [notes addObject:[NSString stringWithFormat:@"%lu files unreadable", (unsigned long)skippedUnreadable]];
  if (skippedBinary > 0) [notes addObject:[NSString stringWithFormat:@"%lu files skipped (non-UTF-8/binary)", (unsigned long)skippedBinary]];
  if (failedDirectories > 0) [notes addObject:[NSString stringWithFormat:@"%lu subdirectories unreadable", (unsigned long)failedDirectories]];
  if (depthLimited) [notes addObject:[NSString stringWithFormat:@"recursion depth limited to %lu", (unsigned long)kVMBSMaxDepth]];
  if (directoryBudgetHit) [notes addObject:[NSString stringWithFormat:@"directory limit reached (%lu)", (unsigned long)kVMBSMaxDirectories]];
  if (fileBudgetHit) [notes addObject:[NSString stringWithFormat:@"file visit limit reached (%lu)", (unsigned long)kVMBSMaxFilesVisited]];
  if (byteBudgetHit) [notes addObject:[NSString stringWithFormat:@"total read budget reached (%llu bytes)", (unsigned long long)kVMBSMaxTotalBytes]];

  NSMutableDictionary *out = [@{
    @"bundle_path" : bundleRoot ?: @"",
    @"executable_path" : executablePath ?: @"",
    @"keyword" : trimmedKeyword,
    @"extensions" : [extensions.allObjects sortedArrayUsingSelector:@selector(compare:)],
    @"limit" : @(resultLimit),
    @"scanned_directories" : @(directoriesVisited),
    @"scanned_files" : @(filesVisited),
    @"scanned_bytes" : @((unsigned long long)scannedBytes),
    @"count" : @(matches.count),
    @"truncated" : @(truncated),
    @"matches" : [matches copy],
  } mutableCopy];
  if (notes.count > 0) out[@"note"] = [notes componentsJoinedByString:@"; "];
  return [out copy];
}

@end
