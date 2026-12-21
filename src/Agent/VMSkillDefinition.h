#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@class VMBudget;

/// Skill 执行块：返回 JSON 友好字典；失败时约定返回 @{@"error": @"..."}。
typedef id _Nullable (^VMSkillRunBlock)(NSDictionary *input, VMBudget *budget);

/// 非越狱降级块：契约同上，但不接收 budget（不得占用调试资源）。
typedef id _Nullable (^VMSkillDegradeBlock)(NSDictionary *input);

/// Phase 5 · Skill 统一契约。
@interface VMSkillDefinition : NSObject

@property (nonatomic, copy) NSString *name;
@property (nonatomic, copy) NSString *desc;
@property (nonatomic, copy) NSDictionary *inputSchema;
/// 预留：wpSlots / bvrSlots / timeoutMs（Phase 6 由 SlotAllocator 强制执行）。
@property (nonatomic, copy) NSDictionary *budget;
/// 原生能力标记：full / degraded。实际执行模式由 VMSkillRegistry 按环境决定。
@property (nonatomic, copy) NSString *mode;
@property (nonatomic, copy, nullable) VMSkillRunBlock run;
@property (nonatomic, copy, nullable) VMSkillDegradeBlock degrade;

@end

NS_ASSUME_NONNULL_END
