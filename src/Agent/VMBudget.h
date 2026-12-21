#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

extern NSString *const VMBudgetErrorDomain;

typedef NS_ENUM(NSInteger, VMBudgetErrorCode) {
  VMBudgetErrorExhausted = 1,
};

/// 单次 Agent 运行的资源预算。所有计数在 Agent 自己的串行队列内读写。
@interface VMBudget : NSObject

@property (nonatomic, assign) NSInteger maxTurns;      // 默认 30
@property (nonatomic, assign) NSInteger maxSearches;   // 默认 3
@property (nonatomic, assign) NSInteger maxAttaches;   // 默认 1
@property (nonatomic, assign) NSInteger wpSlotsTotal;  // 默认 4（引擎 DBGWVR 实槽位）
@property (nonatomic, assign) NSInteger bvrSlotsTotal; // 默认 6（预留；引擎无 DBGBVR，暂不强制）

@property (nonatomic, readonly) NSInteger turnsUsed;
@property (nonatomic, readonly) NSInteger searchesUsed;
@property (nonatomic, readonly) NSInteger attachesUsed;
@property (nonatomic, readonly) NSInteger wpSlotsUsed;
@property (nonatomic, readonly) NSInteger bvrSlotsUsed;

@property (nonatomic, readonly) NSInteger wpSlotsAvailable;
@property (nonatomic, readonly, getter=isExhausted) BOOL exhausted;

+ (instancetype)defaultBudget;

/// 每轮 LLM 调用前扣减一次；超限返回 NO 并给出 VMBudgetErrorExhausted。
- (BOOL)consumeTurn:(NSError **)err;

/// 工具调用前按类型扣减：search / attach / watchpoint_set（后者走 SlotAllocator）。
- (BOOL)consumeTool:(NSString *)toolName error:(NSError **)err;

/// 释放类工具调用后回收：watchpoint_clear 释放一个槽位，detach 清空全部。
- (void)releaseTool:(NSString *)toolName;

#pragma mark - SlotAllocator（DBGWVR）

- (BOOL)canAllocateWatchSlot;

/// 申请一个写观察点槽位；超限返回 VMBudgetErrorExhausted。
- (BOOL)allocateWatchSlotWithError:(NSError **)err;

- (void)releaseWatchSlot;

- (NSDictionary *)snapshot;

@end

NS_ASSUME_NONNULL_END
