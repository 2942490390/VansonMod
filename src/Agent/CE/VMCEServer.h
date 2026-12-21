#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// CE 调试服务：固定绑定 127.0.0.1:52736，实现 CEServer v6 协议（TCP）。
/// 仅监听本机回环；写操作受 VMAgentSettings.ceAllowRemoteWrite 协议层闸门控制。
/// 与 VMMCPServer 独立启停、各自网络线程，共享同一 VMCoreAdapter/内存引擎。
@interface VMCEServer : NSObject

+ (instancetype)shared;

/// 启动服务。port 无效/绑定失败时设置 lastError 并写日志；已在运行时忽略。
- (void)startWithPort:(int)port;

- (void)stop;

@property (nonatomic, readonly, getter=isRunning) BOOL running;
@property (nonatomic, readonly) int port;
@property (nonatomic, copy, readonly, nullable) NSString *lastError;
@property (nonatomic, readonly) uint64_t requestCount;

@end

NS_ASSUME_NONNULL_END
