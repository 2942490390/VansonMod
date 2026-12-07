#import "VMAgentSettings.h"

#import "VMKeychainHelper.h"

static NSString *const kVMAgentLLMBaseURLKey = @"VMAgentLLMBaseURL";
static NSString *const kVMAgentLLMModelKey = @"VMAgentLLMModel";
static NSString *const kVMAgentLLMThinkingLevelKey = @"VMAgentLLMThinkingLevel";
static NSString *const kVMAgentMCPEnabledKey = @"VMAgentMCPEnabled";
static NSString *const kVMAgentMCPPortKey = @"VMAgentMCPPort";

static NSString *const kVMAgentLLMService = @"com.vanson.mod.agent.llm";
static NSString *const kVMAgentLLMAccount = @"api_key";
static NSString *const kVMAgentMCPService = @"com.vanson.mod.agent.mcp";
static NSString *const kVMAgentMCPAccount = @"bearer_token";

static NSString *const kVMAgentDefaultBaseURL = @"https://api.openai.com/v1";
static const int kVMAgentDefaultMCPPort = 8765;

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
  NSInteger port = [[NSUserDefaults standardUserDefaults] integerForKey:kVMAgentMCPPortKey];
  return port > 0 && port <= 65535 ? (int)port : kVMAgentDefaultMCPPort;
}

- (void)setMcpPort:(int)mcpPort {
  [[NSUserDefaults standardUserDefaults] setInteger:mcpPort forKey:kVMAgentMCPPortKey];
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
