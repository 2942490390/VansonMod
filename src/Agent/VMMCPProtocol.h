#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// MCP 协议版本常量与协商辅助（P12）。
/// 支持三个 legacy 握手版本；默认协商版本由 VMAgentSettings.mcpProtocolVersion 提供。
extern NSString *const VMMCPProtocolVersion20241105;
extern NSString *const VMMCPProtocolVersion20250618;
extern NSString *const VMMCPProtocolVersion20251125;
extern NSString *const VMMCPDefaultProtocolVersion;

@interface VMMCPProtocol : NSObject

/// 支持列表（顺序固定：2024-11-05 / 2025-06-18 / 2025-11-25）。
+ (NSArray<NSString *> *)supportedVersions;

/// 逗号分隔的支持版本字符串，用于日志与错误消息。
+ (NSString *)supportedVersionsDescription;

/// 是否为支持列表中的版本（精确匹配，忽略首尾空白由调用方负责）。
+ (BOOL)isSupportedVersion:(nullable NSString *)version;

/// 返回 version 本身（若在支持列表内），否则回退默认版本 2024-11-05。
+ (NSString *)normalizedVersion:(nullable NSString *)version;

/// 2025-06-18 起（含 2025-11-25）在 tools/call 成功对象结果中附带 structuredContent。
+ (BOOL)versionSupportsStructuredContent:(nullable NSString *)version;

@end

NS_ASSUME_NONNULL_END
