#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

typedef void (^VMDesktopLogObserver)(NSString *line);

/// 桌面通道实时通信日志中心：线程安全环形缓冲，统一 `[CE]` / `[MCP]` 前缀。
/// 仅用于 UI 实时展示；禁止写入 Token、Authorization 等敏感信息。
@interface VMDesktopLog : NSObject

+ (instancetype)shared;

/// channel 为 "CE" 或 "MCP"；自动追加时间戳与 `[channel]` 前缀。
- (void)logChannel:(NSString *)channel format:(NSString *)format, ... NS_FORMAT_FUNCTION(2, 3);

/// 当前全部日志文本（每行以 \n 结尾）。
- (NSString *)snapshotText;

/// 清空日志。
- (void)clear;

/// UI 观察者回调（主队列调用）；同一时间仅保留一个观察者。
@property (nonatomic, copy, nullable) VMDesktopLogObserver observer;

@end

NS_ASSUME_NONNULL_END
