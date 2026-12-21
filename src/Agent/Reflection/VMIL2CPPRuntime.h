#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Unity IL2CPP global-metadata.dat 只读解析错误域。
extern NSString *const VMIL2CPPRuntimeErrorDomain;

typedef NS_ENUM(NSInteger, VMIL2CPPRuntimeErrorCode) {
  VMIL2CPPRuntimeErrorNotAttached = 1,
  VMIL2CPPRuntimeErrorInvalidArgument = 2,
  VMIL2CPPRuntimeErrorNotFound = 3,
  VMIL2CPPRuntimeErrorUnsupported = 4,
  VMIL2CPPRuntimeErrorEngineFailure = 5,
};

/// 只读解析目标 App bundle 内 Unity IL2CPP global-metadata.dat（metadata-only，无内存扫描、无写入）。
/// - 版本白名单：整数 header version {24, 27, 29, 31}（24 自动识别 24.0/24.1/24.2+ 子布局）。
/// - 未附加返回 NotAttached；metadata 缺失/权限拒绝/版本不支持/损坏 → 明确 Unsupported 错误。
/// - 字段偏移与字段/方法签名类型名不伪造，输出 offsets_available=NO / type_names_available=NO。
/// - inspect 的 findInstances=true 返回降级对象（instances=[] + unsupported=YES + note），不做内存扫描。
@interface VMIL2CPPRuntime : NSObject

/// 搜索 class/method/field 符号；返回 `{keyword, kind, metadata_version, layout, file_path, supported_versions,
/// count, limit, truncated, results, stats, signatures_available, type_count, method_count, field_count, note?}`。
+ (nullable NSDictionary *)searchSymbolsWithKeyword:(NSString *)keyword
                                              kind:(nullable NSString *)kind
                                             limit:(NSUInteger)limit
                                             error:(NSError **)err;

/// 检视 IL2CPP 类（Namespace.Class 全名优先，simple name 回退）；未找到返回 NotFound。
/// findInstances=true 时仅返回降级说明，不执行任何内存扫描。
+ (nullable NSDictionary *)inspectClassNamed:(NSString *)className
                               findInstances:(BOOL)findInstances
                               maxInstances:(NSUInteger)maxInstances
                                      error:(NSError **)err;

@end

NS_ASSUME_NONNULL_END
