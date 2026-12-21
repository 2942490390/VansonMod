#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Objective-C 远端运行时只读解析错误域。
extern NSString *const VMObjCRuntimeErrorDomain;

typedef NS_ENUM(NSInteger, VMObjCRuntimeErrorCode) {
  VMObjCRuntimeErrorNotAttached = 1,
  VMObjCRuntimeErrorInvalidArgument = 2,
  VMObjCRuntimeErrorNotFound = 3,
  VMObjCRuntimeErrorEngineFailure = 4,
  VMObjCRuntimeErrorUnsupported = 5,
};

/// 通过 VMCoreAdapter 只读解析目标进程内 Objective-C 运行时结构（不注入 dylib、不调用远端代码）。
/// 复用 VMMachOImage 定位 __objc_classlist 节，按类名搜索/检视类、方法、协议、ivar 与有界实例扫描。
@interface VMObjCRuntime : NSObject

/// 按关键字（大小写不敏感子串）搜索 ObjC 类。
/// moduleName 为空时仅扫描 app 作用域模块（`.app/` 路径模块，上限 32 个）；指定 moduleName 时只扫描该模块。
+ (nullable NSDictionary *)searchClassesWithKeyword:(NSString *)keyword
                                         moduleName:(nullable NSString *)moduleName
                                              limit:(NSUInteger)limit
                                              error:(NSError **)err;

/// 按类名检视类结构；findInstances=YES 时做有界可写内存扫描（分块、总量/时间上限、maxInstances 封顶）。
+ (nullable NSDictionary *)inspectClassNamed:(NSString *)className
                                  moduleName:(nullable NSString *)moduleName
                               findInstances:(BOOL)findInstances
                               maxInstances:(NSUInteger)maxInstances
                                       error:(NSError **)err;

@end

NS_ASSUME_NONNULL_END
