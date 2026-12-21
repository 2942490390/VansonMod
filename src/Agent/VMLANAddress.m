#import "VMLANAddress.h"

#include <arpa/inet.h>
#include <ifaddrs.h>
#include <net/if.h>
#include <netinet/in.h>
#include <string.h>

@implementation VMLANAddress

+ (int)vm_priorityForInterfaceName:(NSString *)name {
  if ([name isEqualToString:@"en0"]) return 0;
  if ([name isEqualToString:@"pdp_ip0"]) return 1;
  return 2;
}

+ (NSArray<NSString *> *)lanIPv4Addresses {
  struct ifaddrs *interfaces = NULL;
  if (getifaddrs(&interfaces) != 0 || interfaces == NULL) return @[];

  NSMutableArray<NSDictionary *> *entries = [NSMutableArray array];
  NSUInteger order = 0;
  for (struct ifaddrs *cursor = interfaces; cursor != NULL; cursor = cursor->ifa_next) {
    if (cursor->ifa_addr == NULL) continue;
    if (cursor->ifa_addr->sa_family != AF_INET) continue;
    if (cursor->ifa_flags & IFF_LOOPBACK) continue;
    if (!(cursor->ifa_flags & IFF_UP)) continue;

    struct sockaddr_in address;
    memcpy(&address, cursor->ifa_addr, sizeof(address));
    uint32_t hostOrder = ntohl(address.sin_addr.s_addr);
    if (hostOrder == 0) continue;
    if ((hostOrder >> 24) == 127) continue;

    char buffer[INET_ADDRSTRLEN];
    memset(buffer, 0, sizeof(buffer));
    if (inet_ntop(AF_INET, &address.sin_addr, buffer, sizeof(buffer)) == NULL) continue;
    NSString *ip = [NSString stringWithUTF8String:buffer];
    if (ip.length == 0) continue;
    NSString *name = cursor->ifa_name ? [NSString stringWithUTF8String:cursor->ifa_name] : @"";
    [entries addObject:@{
      @"ip" : ip,
      @"priority" : @([self vm_priorityForInterfaceName:name ?: @""]),
      @"order" : @(order++),
    }];
  }
  freeifaddrs(interfaces);

  [entries sortUsingComparator:^NSComparisonResult(NSDictionary *lhs, NSDictionary *rhs) {
    NSInteger lp = [lhs[@"priority"] integerValue];
    NSInteger rp = [rhs[@"priority"] integerValue];
    if (lp != rp) return lp < rp ? NSOrderedAscending : NSOrderedDescending;
    NSUInteger lo = [lhs[@"order"] unsignedIntegerValue];
    NSUInteger ro = [rhs[@"order"] unsignedIntegerValue];
    if (lo == ro) return NSOrderedSame;
    return lo < ro ? NSOrderedAscending : NSOrderedDescending;
  }];

  NSMutableArray<NSString *> *result = [NSMutableArray array];
  NSMutableSet<NSString *> *seen = [NSMutableSet set];
  for (NSDictionary *entry in entries) {
    NSString *ip = entry[@"ip"];
    if (ip.length == 0 || [seen containsObject:ip]) continue;
    [seen addObject:ip];
    [result addObject:ip];
  }
  return [result copy];
}

+ (NSString *)primaryLANIPv4Address {
  return [[self lanIPv4Addresses] firstObject];
}

+ (BOOL)isLocalLANIPv4:(NSString *)host {
  if (![host isKindOfClass:[NSString class]] || host.length == 0) return NO;
  return [[self lanIPv4Addresses] containsObject:host];
}

@end
