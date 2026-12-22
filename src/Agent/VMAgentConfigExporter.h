#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

extern NSString *const VMAgentConfigExporterErrorDomain;

/// 最终 7 种导出格式：Cursor / CodeBuddy / WorkBuddy / Codex / Antigravity / Claude / OpenMinis。
typedef NS_ENUM(NSInteger, VMAgentConfigFormat) {
  VMAgentConfigFormatCursor = 0,
  VMAgentConfigFormatCodeBuddy,
  VMAgentConfigFormatWorkBuddy,
  VMAgentConfigFormatCodex,
  VMAgentConfigFormatAntigravity,
  VMAgentConfigFormatClaude,
  VMAgentConfigFormatOpenMinis,
};

/// 多 Agent MCP 配置片段导出器：纯字符串生成，不写日志、不落盘、不读取 Keychain。
/// 配置文本可包含 Bearer Token，仅用于写入剪贴板；bearerEnabled=NO 时不生成 headers/Authorization。
@interface VMAgentConfigExporter : NSObject

+ (NSArray<NSNumber *> *)allFormats;
+ (NSString *)displayNameForFormat:(VMAgentConfigFormat)format;

/// 各客户端配置路径提示（用于 UI 展示）。
+ (NSString *)configPathHintForFormat:(VMAgentConfigFormat)format;

/// 格式相关补充提示（默认按 Bearer 开启生成）。
+ (NSString *)extraNoteForFormat:(VMAgentConfigFormat)format;

/// Bearer 关闭时追加“当前已关闭鉴权，配置不含 Authorization 头”。
+ (NSString *)extraNoteForFormat:(VMAgentConfigFormat)format bearerAuthEnabled:(BOOL)bearerAuthEnabled;

/// 回环端点 URL：http://127.0.0.1:<port>/mcp；端口非法返回 nil。
+ (nullable NSString *)endpointURLStringForPort:(int)port;

/// 按绑定模式生成端点 URL：loopbackOnly=NO 时优先主 LAN IP，无有效 LAN IP 时回退回环地址。
+ (nullable NSString *)endpointURLStringForPort:(int)port
                                   loopbackOnly:(BOOL)loopbackOnly
                                     lanAddress:(nullable NSString *)lanAddress;

/// 旧签名提示（仅回环 + Bearer 开启）。
+ (NSString *)loopbackVisibilityHintForPort:(int)port;

/// 端点可见性 / USB 转发 / LAN 模式提示（UI 单一来源，按当前 LAN/Bearer 状态生成）。
+ (NSString *)loopbackVisibilityHintForPort:(int)port
                               loopbackOnly:(BOOL)loopbackOnly
                          bearerAuthEnabled:(BOOL)bearerAuthEnabled
                                 lanAddress:(nullable NSString *)lanAddress;

/// 旧签名（Bearer 开启 + 仅回环）；token 为空或端口非法返回 nil。
+ (nullable NSString *)configStringForFormat:(VMAgentConfigFormat)format
                                        port:(int)port
                                       token:(nullable NSString *)token
                                       error:(NSError **)err;

/// 按当前端口、Bearer 开关与绑定模式生成配置文本。
/// - bearerEnabled=NO：不读取/不使用 token，配置本体不含 headers/Authorization；说明由 UI 提示追加。
/// - bearerEnabled=YES 且 token 为空：返回错误，不输出半截文本。
/// - loopbackOnly=NO：配置 URL 优先主 LAN IP；无 LAN IP 时回退回环地址。
+ (nullable NSString *)configStringForFormat:(VMAgentConfigFormat)format
                                        port:(int)port
                                       token:(nullable NSString *)token
                               bearerEnabled:(BOOL)bearerEnabled
                                loopbackOnly:(BOOL)loopbackOnly
                                  lanAddress:(nullable NSString *)lanAddress
                                       error:(NSError **)err;

@end

NS_ASSUME_NONNULL_END
