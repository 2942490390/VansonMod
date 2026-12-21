#import "VMMCPProtocol.h"

NSString *const VMMCPProtocolVersion20241105 = @"2024-11-05";
NSString *const VMMCPProtocolVersion20250618 = @"2025-06-18";
NSString *const VMMCPProtocolVersion20251125 = @"2025-11-25";
NSString *const VMMCPDefaultProtocolVersion = @"2024-11-05";

@implementation VMMCPProtocol

+ (NSArray<NSString *> *)supportedVersions {
  return @[
    VMMCPProtocolVersion20241105,
    VMMCPProtocolVersion20250618,
    VMMCPProtocolVersion20251125,
  ];
}

+ (NSString *)supportedVersionsDescription {
  return [[self supportedVersions] componentsJoinedByString:@", "];
}

+ (BOOL)isSupportedVersion:(NSString *)version {
  if (![version isKindOfClass:[NSString class]] || version.length == 0) return NO;
  return [[self supportedVersions] containsObject:version];
}

+ (NSString *)normalizedVersion:(NSString *)version {
  if ([self isSupportedVersion:version]) return version;
  return VMMCPDefaultProtocolVersion;
}

+ (BOOL)versionSupportsStructuredContent:(NSString *)version {
  if (![version isKindOfClass:[NSString class]]) return NO;
  return [version isEqualToString:VMMCPProtocolVersion20250618] ||
         [version isEqualToString:VMMCPProtocolVersion20251125];
}

@end
