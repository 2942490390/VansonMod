#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Phase 8 · Agent 配置数据模型。
/// 非敏感项存 NSUserDefaults；api_key 与 MCP Bearer Token 只存 Keychain。
@interface VMAgentSettings : NSObject

+ (instancetype)sharedSettings;

@property (nonatomic, copy) NSString *llmBaseURL;       // 默认 https://api.openai.com/v1
@property (nonatomic, copy) NSString *llmModel;         // 默认空（需用户填写）
@property (nonatomic, copy) NSString *llmThinkingLevel; // 仅存储，Phase 8 不发送
@property (nonatomic, assign) BOOL mcpEnabled;          // 默认 NO
@property (nonatomic, assign) int mcpPort;              // 默认 52737（旧值 8765 一次性迁移）
@property (nonatomic, assign) BOOL mcpAllowWrite;       // 允许 MCP 写入与断点，默认 NO
@property (nonatomic, copy) NSString *mcpProtocolVersion; // 默认 2024-11-05（客户端未传 protocolVersion 时的协商默认值）

@property (nonatomic, assign) BOOL ceEnabled;           // 默认 NO
@property (nonatomic, assign) int cePort;               // 默认 52736
@property (nonatomic, assign) BOOL ceAllowRemoteWrite;  // 默认 NO
@property (nonatomic, assign) BOOL ceLoopbackOnly;      // 默认 YES（固定仅回环，UI 不允许关闭）
@property (nonatomic, assign) BOOL mcpLoopbackOnly;     // 默认 YES（固定仅回环，UI 不允许关闭）
@property (nonatomic, assign) BOOL mcpBearerAuthEnabled;// 默认 YES（强制 Bearer 鉴权，UI 不允许关闭）

@property (nonatomic, copy, readonly, nullable) NSString *apiKey;
- (BOOL)setApiKey:(nullable NSString *)key error:(NSError **)err;

@property (nonatomic, copy, readonly, nullable) NSString *mcpBearerToken;
- (void)regenerateMCPToken;

@end

NS_ASSUME_NONNULL_END
