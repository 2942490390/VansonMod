#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 本机 LAN IPv4 地址枚举（getifaddrs，零三方依赖）。
/// 仅返回 AF_INET、IFF_UP、非回环、非 0.0.0.0 地址；接口优先级 en0 > pdp_ip0 > 其他，按系统返回顺序稳定排序并去重。
/// 失败或无可用地址时返回空数组，不抛异常。
@interface VMLANAddress : NSObject

/// 按优先级排序的全部 LAN IPv4 地址。
+ (NSArray<NSString *> *)lanIPv4Addresses;

/// 主 LAN IP（lanIPv4Addresses 首个）；无可用地址返回 nil。
+ (nullable NSString *)primaryLANIPv4Address;

/// host 是否精确等于本机当前 LAN IPv4（不做网段判断；用于 MCP LAN 模式 Origin 校验）。
+ (BOOL)isLocalLANIPv4:(nullable NSString *)host;

@end

NS_ASSUME_NONNULL_END
