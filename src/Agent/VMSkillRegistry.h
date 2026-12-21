#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@class VMBudget;
@class VMSkillDefinition;

extern NSString *const VMSkillRegistryErrorDomain;

typedef NS_ENUM(NSInteger, VMSkillRegistryErrorCode) {
  VMSkillRegistryErrorUnknownSkill = 1,
  VMSkillRegistryErrorUnsupported = 2,
  VMSkillRegistryErrorRunFailed = 3,
};

/// Phase 5 · Skill 注册中心。
/// 执行模式由环境决定：probe_env.jailbroken == YES 走 run，否则走 degrade。
@interface VMSkillRegistry : NSObject

+ (instancetype)shared;

/// 注册全部内置 Skill（幂等）。
+ (void)setup;

- (void)registerSkill:(VMSkillDefinition *)skill;

/// 清单（不含 block）：name / description / input_schema / budget / mode。
- (NSArray<NSDictionary *> *)listSkills;

- (nullable id)runSkill:(NSString *)name
                  input:(nullable NSDictionary *)input
                 budget:(nullable VMBudget *)budget
                  error:(NSError **)err;

@end

NS_ASSUME_NONNULL_END
