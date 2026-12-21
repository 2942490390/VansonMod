#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Swift 类型元数据只读解析错误域。
extern NSString *const VMSwiftMetadataErrorDomain;

typedef NS_ENUM(NSInteger, VMSwiftMetadataErrorCode) {
  VMSwiftMetadataErrorNotAttached = 1,
  VMSwiftMetadataErrorInvalidArgument = 2,
  VMSwiftMetadataErrorNotFound = 3,
  VMSwiftMetadataErrorEngineFailure = 4,
  VMSwiftMetadataErrorUnsupported = 5,
};

/// 通过 VMCoreAdapter 只读解析目标进程内 Swift 类型元数据（__swift5_types / __swift5_fieldmd / __swift5_reflstr）。
/// - 复用 VMMachOImage 定位节；默认仅扫描 .app/ 作用域模块（≤32），moduleName 显式时只扫描该模块。
/// - 所有相对指针与 descriptor 均先校验 flags/kind/地址范围/可读性；非法项计入 stats.invalid_descriptors。
/// - mangled name 优先；仅当本地 swift_demangle 可用时尝试 demangle，否则保留 mangled 且 demangled=NO。
/// - 字段仅在 field descriptor 可可靠解析时返回；否则 fields=[] + partial=YES + note；不臆造字段或方法。
@interface VMSwiftMetadata : NSObject

/// 搜索 Swift nominal types（class/struct/enum），返回 `{keyword, scope, modules_scanned, modules_with_swift,
/// types_scanned, limit, count, truncated, types, stats, demangler_available, note?}`。
+ (nullable NSDictionary *)searchTypesWithKeyword:(NSString *)keyword
                                      moduleName:(nullable NSString *)moduleName
                                           limit:(NSUInteger)limit
                                           error:(NSError **)err;

/// 检视指定 Swift 类型（mangled / demangled 全名优先，simple name 作为回退）。
/// 返回字段、分类、address、fields_available/partial/note 等；未找到返回 NotFound。
+ (nullable NSDictionary *)inspectTypeNamed:(NSString *)typeName
                                 moduleName:(nullable NSString *)moduleName
                                      error:(NSError **)err;

@end

NS_ASSUME_NONNULL_END
