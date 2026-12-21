#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

extern NSString *const VMAgentConfigExporterErrorDomain;

typedef NS_ENUM(NSInteger, VMAgentConfigFormat) {
  VMAgentConfigFormatCursor = 0,
  VMAgentConfigFormatCodeBuddy,
  VMAgentConfigFormatWorkBuddy,
  VMAgentConfigFormatCodex,
  VMAgentConfigFormatAntigravity,
  VMAgentConfigFormatDshGo,
  VMAgentConfigFormatOpenMinis,
};

/// 多 Agent MCP 配置片段导出器：纯字符串生成，不写日志、不落盘。
/// 配置文本可包含 Bearer Token，仅用于写入剪贴板。
@interface VMAgentConfigExporter : NSObject

+ (NSArray<NSNumber *> *)allFormats;
+ (NSString *)displayNameForFormat:(VMAgentConfigFormat)format;

/// 各客户端配置路径提示（用于 UI 展示）。
+ (NSString *)configPathHintForFormat:(VMAgentConfigFormat)format;

/// 格式相关补充提示（如 Codex 的 Token 注入提示）。
+ (NSString *)extraNoteForFormat:(VMAgentConfigFormat)format;

/// 端点 URL：http://127.0.0.1:<port>/mcp；端口非法返回 nil。
+ (nullable NSString *)endpointURLStringForPort:(int)port;

/// 127.0.0.1 可见性 / USB 转发 / LAN 模式提示。
+ (NSString *)loopbackVisibilityHintForPort:(int)port;

/// 按当前端口与 Keychain Token 生成配置文本；token 为空或端口非法返回 nil。
+ (nullable NSString *)configStringForFormat:(VMAgentConfigFormat)format
                                        port:(int)port
                                       token:(nullable NSString *)token
                                       error:(NSError **)err;

@end

NS_ASSUME_NONNULL_END
