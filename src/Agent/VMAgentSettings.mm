#import "VMAgentSettings.h"

#import "VMKeychainHelper.h"
#import "VMMCPProtocol.h"

static NSString *const kVMAgentLLMBaseURLKey = @"VMAgentLLMBaseURL";
static NSString *const kVMAgentLLMModelKey = @"VMAgentLLMModel";
static NSString *const kVMAgentLLMThinkingLevelKey = @"VMAgentLLMThinkingLevel";
static NSString *const kVMAgentMCPEnabledKey = @"VMAgentMCPEnabled";
static NSString *const kVMAgentMCPPortKey = @"VMAgentMCPPort";
static NSString *const kVMAgentMCPPortMigratedKey = @"VMAgentMCPPortMigrated52737";
static NSString *const kVMAgentMCPAllowWriteKey = @"VMAgentMCPAllowWrite";
static NSString *const kVMAgentMCPProtocolVersionKey = @"VMAgentMCPProtocolVersion";
static NSString *const kVMAgentCEEnabledKey = @"VMAgentCEEnabled";
static NSString *const kVMAgentCEPortKey = @"VMAgentCEPort";
static NSString *const kVMAgentCEAllowRemoteWriteKey = @"VMAgentCEAllowRemoteWrite";
static NSString *const kVMAgentCELoopbackOnlyKey = @"VMAgentCELoopbackOnly";
static NSString *const kVMAgentMCPLoopbackOnlyKey = @"VMAgentMCPLoopbackOnly";
static NSString *const kVMAgentMCPBearerAuthEnabledKey = @"VMAgentMCPBearerAuthEnabled";

static NSString *const kVMAgentLLMService = @"com.vanson.mod.agent.llm";
static NSString *const kVMAgentLLMAccount = @"api_key";
static NSString *const kVMAgentMCPService = @"com.vanson.mod.agent.mcp";
static NSString *const kVMAgentMCPAccount = @"bearer_token";

static NSString *const kVMAgentDefaultBaseURL = @"https://api.openai.com/v1";
static const int kVMAgentDefaultMCPPort = 52737;
static const int kVMAgentLegacyMCPPort = 8765;
static const int kVMAgentDefaultCEPort = 52736;

@implementation VMAgentSettings

+ (instancetype)sharedSettings {
  static VMAgentSettings *instance;
  static dispatch_once_t onceToken;
  dispatch_once(&onceToken, ^{
    instance = [[VMAgentSettings alloc] init];
  });
  return instance;
}

- (instancetype)init {
  self = [super init];
  if (self) {
    [self vm_ensureMCPToken];
  }
  return self;
}

#pragma mark - LLM 配置

- (NSString *)llmBaseURL {
  NSString *value = [[NSUserDefaults standardUserDefaults] stringForKey:kVMAgentLLMBaseURLKey];
  return value.length > 0 ? value : kVMAgentDefaultBaseURL;
}

- (void)setLlmBaseURL:(NSString *)llmBaseURL {
  [[NSUserDefaults standardUserDefaults] setObject:(llmBaseURL ?: @"") forKey:kVMAgentLLMBaseURLKey];
}

- (NSString *)llmModel {
  return [[NSUserDefaults standardUserDefaults] stringForKey:kVMAgentLLMModelKey] ?: @"";
}

- (void)setLlmModel:(NSString *)llmModel {
  [[NSUserDefaults standardUserDefaults] setObject:(llmModel ?: @"") forKey:kVMAgentLLMModelKey];
}

- (NSString *)llmThinkingLevel {
  return [[NSUserDefaults standardUserDefaults] stringForKey:kVMAgentLLMThinkingLevelKey] ?: @"";
}

- (void)setLlmThinkingLevel:(NSString *)llmThinkingLevel {
  [[NSUserDefaults standardUserDefaults] setObject:(llmThinkingLevel ?: @"")
                                            forKey:kVMAgentLLMThinkingLevelKey];
}

#pragma mark - MCP 配置

- (BOOL)mcpEnabled {
  return [[NSUserDefaults standardUserDefaults] boolForKey:kVMAgentMCPEnabledKey];
}

- (void)setMcpEnabled:(BOOL)mcpEnabled {
  [[NSUserDefaults standardUserDefaults] setBool:mcpEnabled forKey:kVMAgentMCPEnabledKey];
}

- (int)mcpPort {
  NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
  NSInteger port = [defaults integerForKey:kVMAgentMCPPortKey];
  // 一次性迁移：旧默认端口 8765 -> 52737；用户手动改过的非 8765 端口保留。
  if (![defaults boolForKey:kVMAgentMCPPortMigratedKey]) {
    if (port == kVMAgentLegacyMCPPort) {
      port = kVMAgentDefaultMCPPort;
      [defaults setInteger:port forKey:kVMAgentMCPPortKey];
    }
    [defaults setBool:YES forKey:kVMAgentMCPPortMigratedKey];
  }
  return port > 0 && port <= 65535 ? (int)port : kVMAgentDefaultMCPPort;
}

- (void)setMcpPort:(int)mcpPort {
  NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
  [defaults setInteger:mcpPort forKey:kVMAgentMCPPortKey];
  [defaults setBool:YES forKey:kVMAgentMCPPortMigratedKey];
}

- (BOOL)mcpAllowWrite {
  return [[NSUserDefaults standardUserDefaults] boolForKey:kVMAgentMCPAllowWriteKey];
}

- (void)setMcpAllowWrite:(BOOL)mcpAllowWrite {
  [[NSUserDefaults standardUserDefaults] setBool:mcpAllowWrite forKey:kVMAgentMCPAllowWriteKey];
}

/// 默认协议版本仅用于客户端未传 protocolVersion 时的默认协商与 UI/日志展示；非法值回退默认。
- (NSString *)mcpProtocolVersion {
  NSString *value = [[NSUserDefaults standardUserDefaults] stringForKey:kVMAgentMCPProtocolVersionKey];
  return [VMMCPProtocol normalizedVersion:value];
}

- (void)setMcpProtocolVersion:(NSString *)mcpProtocolVersion {
  NSString *normalized = [VMMCPProtocol normalizedVersion:mcpProtocolVersion];
  [[NSUserDefaults standardUserDefaults] setObject:normalized
                                            forKey:kVMAgentMCPProtocolVersionKey];
}

#pragma mark - CE 配置

- (BOOL)ceEnabled {
  return [[NSUserDefaults standardUserDefaults] boolForKey:kVMAgentCEEnabledKey];
}

- (void)setCeEnabled:(BOOL)ceEnabled {
  [[NSUserDefaults standardUserDefaults] setBool:ceEnabled forKey:kVMAgentCEEnabledKey];
}

- (int)cePort {
  NSInteger port = [[NSUserDefaults standardUserDefaults] integerForKey:kVMAgentCEPortKey];
  return port > 0 && port <= 65535 ? (int)port : kVMAgentDefaultCEPort;
}

- (void)setCePort:(int)cePort {
  [[NSUserDefaults standardUserDefaults] setInteger:cePort forKey:kVMAgentCEPortKey];
}

- (BOOL)ceAllowRemoteWrite {
  return [[NSUserDefaults standardUserDefaults] boolForKey:kVMAgentCEAllowRemoteWriteKey];
}

- (void)setCeAllowRemoteWrite:(BOOL)ceAllowRemoteWrite {
  [[NSUserDefaults standardUserDefaults] setBool:ceAllowRemoteWrite
                                          forKey:kVMAgentCEAllowRemoteWriteKey];
}

/// 默认 YES：未持久化该键时返回 YES；显式写入 NO 也仍由服务端固定回环/强制鉴权兜底。
- (BOOL)vm_boolDefaultingToYESForKey:(NSString *)key {
  NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
  if ([defaults objectForKey:key] == nil) return YES;
  return [defaults boolForKey:key];
}

- (BOOL)ceLoopbackOnly {
  return [self vm_boolDefaultingToYESForKey:kVMAgentCELoopbackOnlyKey];
}

- (void)setCeLoopbackOnly:(BOOL)ceLoopbackOnly {
  [[NSUserDefaults standardUserDefaults] setBool:ceLoopbackOnly forKey:kVMAgentCELoopbackOnlyKey];
}

- (BOOL)mcpLoopbackOnly {
  return [self vm_boolDefaultingToYESForKey:kVMAgentMCPLoopbackOnlyKey];
}

- (void)setMcpLoopbackOnly:(BOOL)mcpLoopbackOnly {
  [[NSUserDefaults standardUserDefaults] setBool:mcpLoopbackOnly forKey:kVMAgentMCPLoopbackOnlyKey];
}

- (BOOL)mcpBearerAuthEnabled {
  return [self vm_boolDefaultingToYESForKey:kVMAgentMCPBearerAuthEnabledKey];
}

- (void)setMcpBearerAuthEnabled:(BOOL)mcpBearerAuthEnabled {
  [[NSUserDefaults standardUserDefaults] setBool:mcpBearerAuthEnabled
                                          forKey:kVMAgentMCPBearerAuthEnabledKey];
}

#pragma mark - 敏感字段（Keychain）

- (NSString *)apiKey {
  return [VMKeychainHelper stringForKey:kVMAgentLLMAccount service:kVMAgentLLMService error:NULL];
}

- (BOOL)setApiKey:(NSString *)key error:(NSError **)err {
  return [VMKeychainHelper setString:(key ?: @"")
                              forKey:kVMAgentLLMAccount
                             service:kVMAgentLLMService
                               error:err];
}

- (NSString *)mcpBearerToken {
  return [VMKeychainHelper stringForKey:kVMAgentMCPAccount service:kVMAgentMCPService error:NULL];
}

- (void)regenerateMCPToken {
  NSString *token = [NSUUID UUID].UUIDString;
  NSError *error = nil;
  if (![VMKeychainHelper setString:token forKey:kVMAgentMCPAccount service:kVMAgentMCPService error:&error]) {
    NSLog(@"[VMAgentSettings] regenerate MCP token failed: %@", error.localizedDescription);
  }
}

- (void)vm_ensureMCPToken {
  if (self.mcpBearerToken.length == 0) {
    [self regenerateMCPToken];
  }
}

@end
