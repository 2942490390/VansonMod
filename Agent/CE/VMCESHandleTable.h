#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 线程安全句柄表：对应 CEServer porthelp.mm 的 handle list，但增加锁与引用计数。
/// handle 0 保留为无效值，句柄从 1 开始分配；`closeHandle:` 递减引用计数，归零后回收槽位。
@interface VMCESHandleTable : NSObject

+ (instancetype)shared;

/// 登记一个句柄，初始引用计数为 1；payload 为任意 NSObject 载荷。失败返回 0。
- (uint32_t)addHandleWithType:(uint32_t)type payload:(id)payload;

/// 按句柄与期望类型取载荷（不增加引用计数）。类型不匹配或句柄无效返回 nil。
- (nullable id)payloadForHandle:(uint32_t)handle expectedType:(uint32_t)type;

/// 仅取句柄类型；无效返回 0（htEmpty）。
- (uint32_t)typeForHandle:(uint32_t)handle;

/// 查找指定类型且满足 matcher 的句柄；找到则增加一次引用计数并返回 handle，否则返回 0。
- (uint32_t)findHandleWithType:(uint32_t)type
                      matching:(BOOL (^)(id payload))matcher;

/// 增加一次引用计数；句柄无效返回 NO。
- (BOOL)retainHandle:(uint32_t)handle;

/// 释放一次引用计数；归零后移除并回收槽位。无效句柄安全忽略。
- (void)closeHandle:(uint32_t)handle;

/// 清空全部句柄（服务停止时使用）。
- (void)reset;

/// 当前活跃句柄数量（诊断用）。
- (NSUInteger)activeCount;

@end

NS_ASSUME_NONNULL_END
