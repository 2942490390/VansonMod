#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Unreal Engine GObjects/FNamePool 只读解析错误域。
extern NSString *const VMUERuntimeErrorDomain;

typedef NS_ENUM(NSInteger, VMUERuntimeErrorCode) {
  VMUERuntimeErrorNotAttached = 1,
  VMUERuntimeErrorInvalidArgument = 2,
  VMUERuntimeErrorNotFound = 3,
  VMUERuntimeErrorUnsupported = 4,
  VMUERuntimeErrorEngineFailure = 5,
};

/// 只读解析目标进程内 Unreal Engine GObjects 反射表（不依赖越狱、不写内存、不引入三方依赖）。
/// - 先用 VMFrameworkDetector 判定 Unreal；非 UE 目标直接 Unsupported，不进行任何 GObjects 探测/内存读取。
/// - GObjects/FUObjectArray 与 FNamePool 采用“特征发现 + 严格结构校验”；校验失败/多布局歧义 → 明确 Unsupported。
/// - 绝不 deref 未校验指针；对象/类 vtable 必须在已加载模块镜像范围内；FNameEntry 需可打印且长度/边界合法。
/// - UE 4/5 布局随版本差异大；无法可靠匹配时明确返回 Unsupported，不强行解析。
@interface VMUERuntime : NSObject

/// 搜索 GObjects 对象（keyword 必填；classFilter 可选；limit 默认 50 上限 200）。
+ (nullable NSDictionary *)searchObjectsWithKeyword:(NSString *)keyword
                                        classFilter:(nullable NSString *)classFilter
                                              limit:(NSUInteger)limit
                                              error:(NSError **)err;

/// 检视 UClass（className 必填；findInstances=true 时基于已校验 GObjects 做有界枚举，失败降级）。
+ (nullable NSDictionary *)inspectClassNamed:(NSString *)className
                               findInstances:(BOOL)findInstances
                               maxInstances:(NSUInteger)maxInstances
                                      error:(NSError **)err;

@end

NS_ASSUME_NONNULL_END
