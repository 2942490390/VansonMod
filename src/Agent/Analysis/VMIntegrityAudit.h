#import <Foundation/Foundation.h>
#include <mach/mach.h>

NS_ASSUME_NONNULL_BEGIN

/// 进程完整性只读审计错误域。
extern NSString *const VMIntegrityAuditErrorDomain;

typedef NS_ENUM(NSInteger, VMIntegrityAuditErrorCode) {
  VMIntegrityAuditErrorNotAttached = 1,
  VMIntegrityAuditErrorEngineFailure = 2,
  VMIntegrityAuditErrorNotFound = 3,
  VMIntegrityAuditErrorInvalidArgument = 4,
};

/// 只读进程完整性审计：复用现有 AuditCore 的只读分类/差异接口，不触碰其快照状态，
/// 避免污染 UI 审计会话；所有 AuditCore 调用串行化到本模块独立队列。
@interface VMIntegrityAudit : NSObject

+ (nullable NSDictionary *)auditTask:(mach_port_t)task
                        checkTextDiff:(BOOL)checkTextDiff
                           moduleName:(nullable NSString *)moduleName
                                error:(NSError **)err;

@end

NS_ASSUME_NONNULL_END
