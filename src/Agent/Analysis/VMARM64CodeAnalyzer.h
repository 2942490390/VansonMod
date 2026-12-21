#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// ARM64 代码分析/字符串交叉引用错误域。
extern NSString *const VMARM64CodeAnalysisErrorDomain;

typedef NS_ENUM(NSInteger, VMARM64CodeAnalysisErrorCode) {
  VMARM64CodeAnalysisErrorInvalidArgument = 1,
  VMARM64CodeAnalysisErrorNotAttached = 2,
  VMARM64CodeAnalysisErrorNotFound = 3,
  VMARM64CodeAnalysisErrorEngineFailure = 4,
  VMARM64CodeAnalysisErrorUnsupported = 5,
};

/// 基于现有反汇编/内存读取能力实现 ARM64 函数分析与字符串 xref 扫描（只读，不改引擎）。
@interface VMARM64CodeAnalyzer : NSObject

/// 分析地址所在 ARM64 函数的 prologue、调用、分支、返回与字符串 xref。
+ (nullable NSDictionary *)analyzeFunctionAtAddress:(uint64_t)address
                                    maxInstructions:(NSUInteger)maxInstructions
                                              error:(NSError **)err;

/// 在模块 `__cstring`/`__objc_methname` 中查找 needle，并扫描 `__text` 中 ADRP+ADD/LDR 交叉引用。
+ (nullable NSDictionary *)findStringXrefs:(NSString *)needle
                                 moduleName:(nullable NSString *)moduleName
                                      error:(NSError **)err;

@end

NS_ASSUME_NONNULL_END
