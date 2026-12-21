#import <Foundation/Foundation.h>
#include <mach/mach.h>

NS_ASSUME_NONNULL_BEGIN

/// ARM64 线程寄存器快照错误域。
extern NSString *const VMRegisterSnapshotErrorDomain;

typedef NS_ENUM(NSInteger, VMRegisterSnapshotErrorCode) {
  VMRegisterSnapshotErrorInvalidArgument = 1,
  VMRegisterSnapshotErrorNotAttached = 2,
  VMRegisterSnapshotErrorNotFound = 3,
  VMRegisterSnapshotErrorEngineFailure = 4,
  VMRegisterSnapshotErrorUnsupported = 5,
};

/// 只读 ARM64 线程寄存器快照（独立于 VMDebugCore，不修改引擎公开签名与线程模型）。
/// 非越狱环境由上层在调用前拦截，不应触达 task_threads/thread_get_state。
@interface VMRegisterSnapshot : NSObject

/// 返回 `{ thread_index, thread_count, arch, registers: { x0..x28, fp, lr, sp, pc } }`。
+ (nullable NSDictionary *)snapshotWithTask:(mach_port_t)task
                                threadIndex:(NSInteger)threadIndex
                                      error:(NSError **)err;

@end

NS_ASSUME_NONNULL_END
