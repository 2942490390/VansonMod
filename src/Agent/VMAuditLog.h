#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Phase 7 · JSONL 审计（带轮转）。所有 tools/call 与 Skill 调用共用同一写入器。
@interface VMAuditLog : NSObject

+ (instancetype)shared;

@property (nonatomic, copy, readonly) NSString *currentLogPath;

- (void)appendEvent:(NSDictionary *)event;

- (void)appendToolCall:(NSString *)tool args:(nullable NSDictionary *)args;

- (void)appendToolResult:(NSString *)tool
                      ok:(BOOL)ok
              durationMs:(double)durationMs
                 summary:(nullable NSString *)summary
            reportHandle:(nullable NSString *)reportHandle
                   error:(nullable NSError *)error;

/// 记录当前线程正在执行的 Skill 名（供审计写入 skill_name 字段）。
+ (void)setCurrentSkill:(nullable NSString *)skillName;
+ (nullable NSString *)currentSkill;

@end

NS_ASSUME_NONNULL_END
