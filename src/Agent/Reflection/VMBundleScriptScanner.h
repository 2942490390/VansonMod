#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 目标 App bundle 内嵌脚本扫描错误域。
extern NSString *const VMBundleScriptScannerErrorDomain;

typedef NS_ENUM(NSInteger, VMBundleScriptScannerErrorCode) {
  VMBundleScriptScannerErrorNotAttached = 1,
  VMBundleScriptScannerErrorInvalidArgument = 2,
  VMBundleScriptScannerErrorNotFound = 3,
  VMBundleScriptScannerErrorAccessDenied = 4,
  VMBundleScriptScannerErrorEngineFailure = 5,
};

/// 只读扫描目标 App bundle 中的 Lua/JS/JSON/plist/.vmsc 等文本脚本。
/// 扫描过程有递归深度、目录/文件数、单文件大小、总读取字节数与返回数量上限。
@interface VMBundleScriptScanner : NSObject

/// 返回 `{bundle_path, executable_path, keyword, extensions, limit, scanned_files,
/// scanned_directories, scanned_bytes, count, truncated, matches, note?}`。
/// 未附加返回 NotAttached；无权限读取目标 bundle 返回 AccessDenied 明确错误。
+ (nullable NSDictionary *)searchBundleScriptsWithKeyword:(NSString *)keyword
                                                extension:(nullable NSString *)extension
                                                    limit:(NSUInteger)limit
                                                    error:(NSError **)err;

@end

NS_ASSUME_NONNULL_END
