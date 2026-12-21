#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Phase 3 · 进程内 MCP Streamable HTTP 传输（BSD socket 自实现，零三方依赖）。
/// 默认仅绑定 127.0.0.1；VMAgentSettings.mcpLoopbackOnly=NO 时绑定 0.0.0.0（LAN），Origin 仅允许回环与本机 LAN IP。
/// Bearer 鉴权默认开启（实时 Keychain + 常量时间比较）；mcpBearerAuthEnabled=NO 时跳过 Authorization，Origin 校验仍保留。
/// 仅支持 POST /mcp；按 Accept 返回单 JSON 或 text/event-stream SSE；
/// 协议版本支持 2024-11-05 / 2025-06-18 / 2025-11-25（客户端未传 protocolVersion 时使用设置默认值，
/// 显式请求任一支持版本均回显；未知版本返回 -32602 并列出支持版本）。
@interface VMMCPServer : NSObject

+ (instancetype)shared;

/// 启动服务。token 为空时拒绝启动；端口被占用时由 lastError 给出原因。
- (void)startWithPort:(int)port token:(NSString *)token;

- (void)stop;

@property (nonatomic, readonly, getter=isRunning) BOOL running;
@property (nonatomic, readonly) int port;
@property (nonatomic, copy, readonly, nullable) NSString *lastError;
@property (nonatomic, readonly) uint64_t requestCount;

@end

NS_ASSUME_NONNULL_END
