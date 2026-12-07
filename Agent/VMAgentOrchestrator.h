#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

extern NSString *const VMAgentOrchestratorErrorDomain;

typedef NS_ENUM(NSInteger, VMAgentOrchestratorErrorCode) {
  VMAgentOrchestratorErrorBusy = 1,
  VMAgentOrchestratorErrorInvalidConfig = 2,
  VMAgentOrchestratorErrorLLMFailed = 3,
  VMAgentOrchestratorErrorTimeout = 4,
  VMAgentOrchestratorErrorCancelled = 5,
};

typedef void (^VMAgentCompletion)(NSDictionary * _Nullable result, NSError * _Nullable error);

/// 过程事件：turn / assistant / tool_call / tool_result / final / error（在 vm.agent 队列回调）。
typedef void (^VMAgentEventHandler)(NSDictionary *event);

/// Phase 4 · 内置 Agent 主循环（OpenAI 兼容 /chat/completions，stream:false）。
/// 运行在私有串行队列 `vm.agent`；所有工具调用只经 VMToolRegistry（Guard/RateLimit/Audit 生效）。
/// llmConfig 需要 base_url / model / api_key；api_key 由调用方从 Keychain 取出后传入。
@interface VMAgentOrchestrator : NSObject

+ (instancetype)shared;

/// completion 在 `vm.agent` 队列回调，调用方需自行切主线程。
- (void)runWithGoal:(NSString *)goal
          llmConfig:(NSDictionary *)config
         completion:(VMAgentCompletion)completion;

@property (nonatomic, readonly, getter=isRunning) BOOL running;

/// 过程事件回调，用于 UI 展示工具调用链；调用方自行切主线程。
@property (nonatomic, copy, nullable) VMAgentEventHandler eventHandler;

/// 请求停止：置取消标记并中断当前 LLM 请求；执行中的工具链会在下一个检查点退出。
- (void)cancel;

@end

NS_ASSUME_NONNULL_END
