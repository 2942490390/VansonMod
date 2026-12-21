#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 受控 JS 脚本执行错误域。
extern NSString *const VMJSScriptRunnerErrorDomain;

typedef NS_ENUM(NSInteger, VMJSScriptRunnerErrorCode) {
  VMJSScriptRunnerErrorInvalidArgument = 1,
  VMJSScriptRunnerErrorUnsupported = 2,
  VMJSScriptRunnerErrorTimeout = 3,
  VMJSScriptRunnerErrorNotFound = 4,
  VMJSScriptRunnerErrorAmbiguous = 5,
  VMJSScriptRunnerErrorAlreadyRunning = 6,
  VMJSScriptRunnerErrorEngineFailure = 7,
  VMJSScriptRunnerErrorStuck = 8,
};

/// 独立 JS 脚本执行器：不修改 VMScriptManager 的公开签名和线程模型。
/// - 非越狱环境在创建 JSContext 之前直接返回 Unsupported。
/// - 使用协作式取消（每次 vm.* 调用与 sleep 分段等待中检查取消标志），不调用任何私有/SPI 接口。
/// - 单次执行有最大时长与最大轮询次数上限；超时后置位取消，短暂宽限后仍未退出则进入 stuck 状态并返回 Timeout 错误。
/// - 同一时间只允许一个受控脚本任务；若旧 JS 线程在取消宽限后仍未退出，runner 进入 stuck 状态，
///   同时最多保留 1 个 orphan 线程，后续 runScript 返回 Stuck 错误，直到旧线程自行结束或重启 App。
@interface VMJSScriptRunner : NSObject

/// 同步等待脚本结束/停止/超时；成功返回 `{status, log, length, truncated, exception, duration_ms, token}`。
/// 若旧脚本线程仍卡住则返回 Stuck 错误（依赖已有脚本线程退出或重启进程恢复）。
+ (nullable NSDictionary *)runScript:(NSString *)script
                         maxDuration:(NSTimeInterval)maxDuration
                               error:(NSError **)err;

/// 请求停止当前受控脚本；无运行脚本返回 `{stopped:NO, was_running:NO}`；
/// 脚本线程处于 stuck 状态返回 `{stopped:NO, was_running:YES, stuck:YES, note:...}`。
+ (nullable NSDictionary *)stopRunningScriptWithError:(NSError **)err;

@end

NS_ASSUME_NONNULL_END
