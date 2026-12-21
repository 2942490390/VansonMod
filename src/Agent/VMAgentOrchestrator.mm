#import "VMAgentOrchestrator.h"

#import "VMBudget.h"
#import "VMElicitation.h"
#import "VMReportStore.h"
#import "VMToolRegistry.h"

NSString *const VMAgentOrchestratorErrorDomain = @"com.vanson.mod.agent.orchestrator";

static const NSTimeInterval kVMLLMTimeout = 90.0;
static const NSTimeInterval kVMApprovalTimeout = 120.0;
static const NSUInteger kVMResultSummaryThreshold = 4096;
static const NSUInteger kVMResultSampleCount = 3;
static const NSUInteger kVMErrorBodyCap = 240;

static NSString *const kVMAgentSystemPrompt =
    @"你是 VansonMod 的 iOS 运行时诊断助手。"
    @"你只能通过提供的工具访问目标进程；所有结论必须有工具证据支撑。"
    @"无法确认时明确写 unknown，不要臆造地址、模块名或数值。"
    @"搜索类工具受预算限制；写内存/观察点/附加/分离属于危险操作，会由用户人工确认。"
    @"每轮最多调用工具完成一个子目标，然后根据结果继续或给出结论。";

static NSError *VMAgentError(VMAgentOrchestratorErrorCode code, NSString *message) {
  return [NSError errorWithDomain:VMAgentOrchestratorErrorDomain
                             code:code
                         userInfo:@{NSLocalizedDescriptionKey : message ?: @"agent error"}];
}

#pragma mark - Private interface

@interface VMAgentOrchestrator ()

- (void)vm_setRunning:(BOOL)running;
- (BOOL)vm_isConfigValid:(NSDictionary *)config;

- (void)vm_runLoopWithGoal:(NSString *)goal
                    config:(NSDictionary *)config
                    result:(NSDictionary **)outResult
                     error:(NSError **)outError;

- (NSArray<NSDictionary *> *)vm_initialMessages:(NSString *)goal;

- (nullable NSDictionary *)vm_nextAssistantMessage:(NSArray *)messages
                                            config:(NSDictionary *)config
                                             error:(NSError **)err;

- (BOOL)vm_executeToolCalls:(NSArray *)toolCalls
                   messages:(NSMutableArray *)messages
                     budget:(VMBudget *)budget
                      error:(NSError **)err;

- (BOOL)vm_executeSingleToolCall:(NSDictionary *)call
                        messages:(NSMutableArray *)messages
                          budget:(VMBudget *)budget
                           error:(NSError **)err;

- (BOOL)vm_waitForApprovalOfTool:(NSString *)toolName args:(NSDictionary *)args;

- (NSDictionary *)vm_argumentsForCall:(NSDictionary *)call;

- (NSString *)vm_contentForToolResult:(id)result error:(NSError *)error;

- (id)vm_summarizeResult:(id)result;

- (NSString *)vm_jsonString:(id)object;

- (NSDictionary *)vm_assistantPayload:(NSDictionary *)message;

- (NSDictionary *)vm_toolMessage:(NSString *)content callId:(NSString *)callId;

- (void)vm_requestChatWithMessages:(NSArray *)messages
                            config:(NSDictionary *)config
                        completion:(void (^)(NSDictionary * _Nullable message,
                                             NSError * _Nullable error))completion;

- (nullable NSURLRequest *)vm_buildRequestWithMessages:(NSArray *)messages
                                                config:(NSDictionary *)config
                                                 error:(NSError **)err;

- (NSArray<NSDictionary *> *)vm_openAITools;

- (nullable NSDictionary *)vm_messageFromResponse:(NSURLResponse *)response
                                             data:(NSData *)data
                                            error:(NSError **)err;

- (void)vm_emitEvent:(NSDictionary *)event;
- (BOOL)vm_isCancelled;
- (NSString *)vm_briefSummary:(id)value;
- (void)vm_clearCurrentTask:(NSURLSessionDataTask *)task;

@end

#pragma mark - VMAgentOrchestrator

@implementation VMAgentOrchestrator {
  BOOL _runningFlag;
  BOOL _cancelRequested;
  NSLock *_stateLock;
  dispatch_queue_t _agentQueue;
  NSURLSession *_session;
  NSURLSessionDataTask *_currentTask;
}

+ (instancetype)shared {
  static VMAgentOrchestrator *instance;
  static dispatch_once_t onceToken;
  dispatch_once(&onceToken, ^{
    instance = [[VMAgentOrchestrator alloc] init];
  });
  return instance;
}

- (instancetype)init {
  self = [super init];
  if (self) {
    _stateLock = [[NSLock alloc] init];
    _agentQueue = dispatch_queue_create("vm.agent", DISPATCH_QUEUE_SERIAL);
    NSURLSessionConfiguration *configuration = [NSURLSessionConfiguration ephemeralSessionConfiguration];
    configuration.timeoutIntervalForRequest = kVMLLMTimeout;
    configuration.timeoutIntervalForResource = kVMLLMTimeout + 30.0;
    configuration.HTTPMaximumConnectionsPerHost = 1;
    _session = [NSURLSession sessionWithConfiguration:configuration];
  }
  return self;
}

- (BOOL)isRunning {
  [_stateLock lock];
  BOOL running = _runningFlag;
  [_stateLock unlock];
  return running;
}

- (void)vm_setRunning:(BOOL)running {
  [_stateLock lock];
  _runningFlag = running;
  [_stateLock unlock];
}

- (void)runWithGoal:(NSString *)goal
          llmConfig:(NSDictionary *)config
         completion:(VMAgentCompletion)completion {
  VMAgentCompletion done = completion;
  if (!done) {
    done = ^(NSDictionary *result, NSError *error) {
    };
  }
  if (goal.length == 0) {
    done(nil, VMAgentError(VMAgentOrchestratorErrorInvalidConfig, @"goal is empty"));
    return;
  }
  if (![self vm_isConfigValid:config]) {
    done(nil, VMAgentError(VMAgentOrchestratorErrorInvalidConfig,
                           @"llmConfig requires non-empty base_url, model and api_key"));
    return;
  }
  [_stateLock lock];
  if (_runningFlag) {
    [_stateLock unlock];
    done(nil, VMAgentError(VMAgentOrchestratorErrorBusy, @"an agent run is already in progress"));
    return;
  }
  _runningFlag = YES;
  _cancelRequested = NO;
  [_stateLock unlock];

  dispatch_async(_agentQueue, ^{
    @autoreleasepool {
      NSDictionary *result = nil;
      NSError *error = nil;
      [self vm_runLoopWithGoal:goal config:config result:&result error:&error];
      if (error) {
        [self vm_emitEvent:@{@"type" : @"error", @"message" : error.localizedDescription ?: @""}];
      }
      [self vm_setRunning:NO];
      done(result, error);
    }
  });
}

- (void)cancel {
  [_stateLock lock];
  _cancelRequested = YES;
  NSURLSessionDataTask *task = _currentTask;
  [_stateLock unlock];
  [task cancel];
}

- (BOOL)vm_isCancelled {
  [_stateLock lock];
  BOOL cancelled = _cancelRequested;
  [_stateLock unlock];
  return cancelled;
}

- (void)vm_emitEvent:(NSDictionary *)event {
  VMAgentEventHandler handler = self.eventHandler;
  if (handler) handler(event);
}

- (BOOL)vm_isConfigValid:(NSDictionary *)config {
  for (NSString *key in @[ @"base_url", @"model", @"api_key" ]) {
    id value = config[key];
    if (![value isKindOfClass:[NSString class]] || [(NSString *)value length] == 0) return NO;
  }
  return YES;
}

#pragma mark - 主循环

- (void)vm_runLoopWithGoal:(NSString *)goal
                    config:(NSDictionary *)config
                    result:(NSDictionary **)outResult
                     error:(NSError **)outError {
  VMBudget *budget = [VMBudget defaultBudget];
  NSMutableArray *messages = [NSMutableArray arrayWithArray:[self vm_initialMessages:goal]];

  while (YES) {
    if ([self vm_isCancelled]) {
      if (outError) *outError = VMAgentError(VMAgentOrchestratorErrorCancelled, @"cancelled by user");
      return;
    }
    if (![budget consumeTurn:outError]) return;
    NSDictionary *message = [self vm_nextAssistantMessage:messages config:config error:outError];
    if (!message) return;
    [messages addObject:[self vm_assistantPayload:message]];

    NSArray *toolCalls = message[@"tool_calls"];
    if (![toolCalls isKindOfClass:[NSArray class]] || toolCalls.count == 0) {
      NSString *answer = message[@"content"] ?: @"";
      [self vm_emitEvent:@{@"type" : @"final", @"answer" : answer}];
      if (outResult) {
        *outResult = @{@"answer" : answer,
                       @"turns" : @(budget.turnsUsed),
                       @"budget" : [budget snapshot]};
      }
      return;
    }
    if (![self vm_executeToolCalls:toolCalls messages:messages budget:budget error:outError]) return;
  }
}

- (NSArray<NSDictionary *> *)vm_initialMessages:(NSString *)goal {
  return @[ @{@"role" : @"system", @"content" : kVMAgentSystemPrompt},
            @{@"role" : @"user", @"content" : goal} ];
}

- (NSDictionary *)vm_nextAssistantMessage:(NSArray *)messages
                                   config:(NSDictionary *)config
                                    error:(NSError **)err {
  __block NSDictionary *assistant = nil;
  __block NSError *failure = nil;
  dispatch_semaphore_t semaphore = dispatch_semaphore_create(0);
  [self vm_requestChatWithMessages:messages
                            config:config
                        completion:^(NSDictionary *message, NSError *error) {
                          assistant = message;
                          failure = error;
                          dispatch_semaphore_signal(semaphore);
                        }];

  dispatch_time_t deadline = dispatch_time(DISPATCH_TIME_NOW, (int64_t)((kVMLLMTimeout + 10.0) * NSEC_PER_SEC));
  if (dispatch_semaphore_wait(semaphore, deadline) != 0) {
    if (err) *err = VMAgentError(VMAgentOrchestratorErrorTimeout, @"LLM request timed out");
    return nil;
  }
  if (failure) {
    if ([self vm_isCancelled]) {
      if (err) *err = VMAgentError(VMAgentOrchestratorErrorCancelled, @"cancelled by user");
      return nil;
    }
    if (err) *err = failure;
    return nil;
  }
  return assistant;
}

#pragma mark - 工具执行

- (BOOL)vm_executeToolCalls:(NSArray *)toolCalls
                   messages:(NSMutableArray *)messages
                     budget:(VMBudget *)budget
                      error:(NSError **)err {
  for (id item in toolCalls) {
    if (![item isKindOfClass:[NSDictionary class]]) continue;
    if ([self vm_isCancelled]) {
      if (err) *err = VMAgentError(VMAgentOrchestratorErrorCancelled, @"cancelled by user");
      return NO;
    }
    if (![self vm_executeSingleToolCall:(NSDictionary *)item messages:messages budget:budget error:err]) {
      return NO;
    }
  }
  return YES;
}

- (BOOL)vm_executeSingleToolCall:(NSDictionary *)call
                        messages:(NSMutableArray *)messages
                          budget:(VMBudget *)budget
                           error:(NSError **)err {
  NSDictionary *function = call[@"function"];
  NSString *name = [function isKindOfClass:[NSDictionary class]] ? function[@"name"] : nil;
  if (![name isKindOfClass:[NSString class]] || name.length == 0) {
    if (err) *err = VMAgentError(VMAgentOrchestratorErrorLLMFailed, @"tool_call without a function name");
    return NO;
  }
  NSString *callId = call[@"id"];
  if (![callId isKindOfClass:[NSString class]]) callId = @"";
  NSDictionary *arguments = [self vm_argumentsForCall:call];
  [self vm_emitEvent:@{@"type" : @"tool_call", @"tool" : name, @"arguments" : arguments}];

  if ([[VMElicitation shared] isDangerousTool:name] && ![self vm_waitForApprovalOfTool:name args:arguments]) {
    [self vm_emitEvent:@{@"type" : @"tool_result",
                         @"tool" : name,
                         @"summary" : @"denied by user",
                         @"is_error" : @YES}];
    [messages addObject:[self vm_toolMessage:@"user denied the operation" callId:callId]];
    return YES;
  }
  if (![budget consumeTool:name error:err]) return NO;

  NSError *toolError = nil;
  id result = [[VMToolRegistry shared] callTool:name args:arguments error:&toolError];
  if (!toolError) [budget releaseTool:name];

  NSString *handle = [result isKindOfClass:[NSDictionary class]] ? ((NSDictionary *)result)[@"handle"] : nil;
  [self vm_emitEvent:@{@"type" : @"tool_result",
                       @"tool" : name,
                       @"summary" : toolError ? (toolError.localizedDescription ?: @"error")
                                              : [self vm_briefSummary:result],
                       @"handle" : [handle isKindOfClass:[NSString class]] ? handle : @"",
                       @"is_error" : @(toolError != nil)}];
  [messages addObject:[self vm_toolMessage:[self vm_contentForToolResult:result error:toolError]
                                    callId:callId]];
  return YES;
}

- (NSString *)vm_briefSummary:(id)value {
  if (!value) return @"null";
  if ([value isKindOfClass:[NSDictionary class]]) {
    NSDictionary *dict = (NSDictionary *)value;
    if ([dict[@"truncated"] boolValue]) {
      return [NSString stringWithFormat:@"truncated count=%@ handle=%@",
                                        dict[@"count"] ?: @0, dict[@"handle"] ?: @""];
    }
    NSArray *keys = [dict.allKeys sortedArrayUsingSelector:@selector(compare:)];
    return [NSString stringWithFormat:@"dict(%lu){%@}",
                                      (unsigned long)dict.count,
                                      [keys componentsJoinedByString:@","]];
  }
  if ([value isKindOfClass:[NSArray class]]) {
    return [NSString stringWithFormat:@"array(%lu)", (unsigned long)[(NSArray *)value count]];
  }
  NSString *text = [value description] ?: @"";
  return text.length > 200 ? [text substringToIndex:200] : text;
}

- (BOOL)vm_waitForApprovalOfTool:(NSString *)toolName args:(NSDictionary *)args {
  __block BOOL approved = NO;
  dispatch_semaphore_t semaphore = dispatch_semaphore_create(0);
  [[VMElicitation shared] requestApprovalForTool:toolName
                                            args:args
                                      completion:^(BOOL granted) {
                                        approved = granted;
                                        dispatch_semaphore_signal(semaphore);
                                      }];
  dispatch_time_t deadline = dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kVMApprovalTimeout * NSEC_PER_SEC));
  if (dispatch_semaphore_wait(semaphore, deadline) != 0) return NO;
  return approved;
}

- (NSDictionary *)vm_argumentsForCall:(NSDictionary *)call {
  NSDictionary *function = call[@"function"];
  id raw = [function isKindOfClass:[NSDictionary class]] ? function[@"arguments"] : nil;
  if ([raw isKindOfClass:[NSDictionary class]]) return raw;
  if (![raw isKindOfClass:[NSString class]] || [(NSString *)raw length] == 0) return @{};
  NSData *data = [(NSString *)raw dataUsingEncoding:NSUTF8StringEncoding];
  id parsed = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
  return [parsed isKindOfClass:[NSDictionary class]] ? parsed : @{};
}

- (NSString *)vm_contentForToolResult:(id)result error:(NSError *)error {
  if (error) {
    return [self vm_jsonString:@{@"error" : error.localizedDescription ?: @"tool failed",
                                 @"code" : @(error.code)}];
  }
  return [self vm_jsonString:[self vm_summarizeResult:result]];
}

- (NSString *)vm_jsonString:(id)object {
  id payload = object ?: @{};
  if (![NSJSONSerialization isValidJSONObject:payload]) return @"{}";
  NSData *data = [NSJSONSerialization dataWithJSONObject:payload options:0 error:NULL];
  if (!data) return @"{}";
  return [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] ?: @"{}";
}

- (id)vm_summarizeResult:(id)result {
  id payload = result ?: @{};
  if (![NSJSONSerialization isValidJSONObject:payload]) {
    return @{@"truncated" : @NO, @"text" : [payload description] ?: @""};
  }
  NSData *json = [NSJSONSerialization dataWithJSONObject:payload options:0 error:NULL];
  if (json && json.length <= kVMResultSummaryThreshold) return payload;

  NSArray *items = nil;
  if ([payload isKindOfClass:[NSDictionary class]]) {
    id candidate = ((NSDictionary *)payload)[@"items"];
    if ([candidate isKindOfClass:[NSArray class]]) items = candidate;
  }
  if (!items && [payload isKindOfClass:[NSArray class]]) items = payload;
  NSUInteger count = items.count;
  NSArray *sample = count > 0 ? [items subarrayWithRange:NSMakeRange(0, MIN(kVMResultSampleCount, count))] : @[];

  NSDictionary *stored = [payload isKindOfClass:[NSDictionary class]] ? payload : @{@"items" : payload};
  NSError *storeError = nil;
  NSString *handle = [[VMReportStore shared] putReport:stored type:@"agent_result" ttl:3600 error:&storeError];
  if (handle.length == 0) return payload;  // 落盘失败时不截断，避免丢数据

  return @{@"truncated" : @YES,
           @"count" : @(count),
           @"sample" : sample,
           @"handle" : handle,
           @"note" : @"use handle to fetch full result"};
}

#pragma mark - 消息构造

- (NSDictionary *)vm_assistantPayload:(NSDictionary *)message {
  NSMutableDictionary *payload = [@{@"role" : @"assistant"} mutableCopy];
  id content = message[@"content"];
  payload[@"content"] = ([content isKindOfClass:[NSString class]] && [content length] > 0) ? content : [NSNull null];
  id toolCalls = message[@"tool_calls"];
  if ([toolCalls isKindOfClass:[NSArray class]]) payload[@"tool_calls"] = toolCalls;
  return payload;
}

- (NSDictionary *)vm_toolMessage:(NSString *)content callId:(NSString *)callId {
  return @{@"role" : @"tool", @"tool_call_id" : callId ?: @"", @"content" : content ?: @"{}"};
}

#pragma mark - LLM 调用

- (void)vm_requestChatWithMessages:(NSArray *)messages
                            config:(NSDictionary *)config
                        completion:(void (^)(NSDictionary * _Nullable, NSError * _Nullable))completion {
  NSError *buildError = nil;
  NSURLRequest *request = [self vm_buildRequestWithMessages:messages config:config error:&buildError];
  if (!request) {
    completion(nil, buildError);
    return;
  }
  __block NSURLSessionDataTask *task = nil;
  task = [_session dataTaskWithRequest:request
                     completionHandler:^(NSData *data, NSURLResponse *response, NSError *transportError) {
    [self vm_clearCurrentTask:task];
    if (transportError) {
      completion(nil, VMAgentError(VMAgentOrchestratorErrorLLMFailed,
                                   transportError.localizedDescription ?: @"LLM transport failed"));
      return;
    }
    NSError *parseError = nil;
    NSDictionary *message = [self vm_messageFromResponse:response data:data error:&parseError];
    completion(message, parseError);
  }];
  [_stateLock lock];
  _currentTask = task;
  [_stateLock unlock];
  [task resume];
}

- (void)vm_clearCurrentTask:(NSURLSessionDataTask *)task {
  [_stateLock lock];
  if (_currentTask == task) _currentTask = nil;
  [_stateLock unlock];
}

- (NSURLRequest *)vm_buildRequestWithMessages:(NSArray *)messages
                                       config:(NSDictionary *)config
                                        error:(NSError **)err {
  NSString *baseURL = [config[@"base_url"] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
  while ([baseURL hasSuffix:@"/"]) baseURL = [baseURL substringToIndex:baseURL.length - 1];
  NSString *urlString = [baseURL hasSuffix:@"/chat/completions"]
                            ? baseURL
                            : [baseURL stringByAppendingString:@"/chat/completions"];
  NSURL *url = [NSURL URLWithString:urlString];
  if (!url) {
    if (err) *err = VMAgentError(VMAgentOrchestratorErrorInvalidConfig, @"base_url is not a valid URL");
    return nil;
  }

  NSMutableDictionary *payload = [@{@"model" : config[@"model"],
                                    @"messages" : messages,
                                    @"stream" : @NO} mutableCopy];
  NSArray<NSDictionary *> *tools = [self vm_openAITools];
  if (tools.count > 0) {
    payload[@"tools"] = tools;
    payload[@"tool_choice"] = @"auto";
  }
  NSData *body = [NSJSONSerialization dataWithJSONObject:payload options:0 error:NULL];
  if (!body) {
    if (err) *err = VMAgentError(VMAgentOrchestratorErrorInvalidConfig, @"failed to serialize chat payload");
    return nil;
  }

  NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url];
  request.HTTPMethod = @"POST";
  request.timeoutInterval = kVMLLMTimeout;
  [request setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
  [request setValue:[NSString stringWithFormat:@"Bearer %@", config[@"api_key"]]
      forHTTPHeaderField:@"Authorization"];
  request.HTTPBody = body;
  return request;
}

- (NSArray<NSDictionary *> *)vm_openAITools {
  NSArray<NSDictionary *> *tools = [[VMToolRegistry shared] listTools];
  NSMutableArray<NSDictionary *> *out = [NSMutableArray arrayWithCapacity:tools.count];
  for (NSDictionary *tool in tools) {
    [out addObject:@{@"type" : @"function",
                     @"function" : @{@"name" : tool[@"name"] ?: @"",
                                     @"description" : tool[@"description"] ?: @"",
                                     @"parameters" : tool[@"input_schema"] ?: @{}}}];
  }
  return out;
}

- (NSDictionary *)vm_messageFromResponse:(NSURLResponse *)response
                                    data:(NSData *)data
                                   error:(NSError **)err {
  NSInteger status = 0;
  if ([response isKindOfClass:[NSHTTPURLResponse class]]) {
    status = ((NSHTTPURLResponse *)response).statusCode;
  }
  if (status != 200) {
    NSString *body = data.length ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : @"";
    if (body.length > kVMErrorBodyCap) body = [[body substringToIndex:kVMErrorBodyCap] stringByAppendingString:@"…"];
    if (err) {
      *err = VMAgentError(VMAgentOrchestratorErrorLLMFailed,
                          [NSString stringWithFormat:@"HTTP %ld: %@", (long)status, body ?: @""]);
    }
    return nil;
  }
  id json = data.length ? [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL] : nil;
  if (![json isKindOfClass:[NSDictionary class]]) {
    if (err) *err = VMAgentError(VMAgentOrchestratorErrorLLMFailed, @"LLM response is not a JSON object");
    return nil;
  }
  NSDictionary *payload = json;
  if (payload[@"error"]) {
    if (err) *err = VMAgentError(VMAgentOrchestratorErrorLLMFailed,
                                 [NSString stringWithFormat:@"LLM error: %@", payload[@"error"]]);
    return nil;
  }
  NSArray *choices = payload[@"choices"];
  NSDictionary *choice = [choices isKindOfClass:[NSArray class]] ? choices.firstObject : nil;
  NSDictionary *message = [choice isKindOfClass:[NSDictionary class]] ? choice[@"message"] : nil;
  if (![message isKindOfClass:[NSDictionary class]]) {
    if (err) *err = VMAgentError(VMAgentOrchestratorErrorLLMFailed, @"LLM response has no message");
    return nil;
  }
  return message;
}

@end
