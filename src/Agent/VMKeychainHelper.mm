#import "VMKeychainHelper.h"

#import <Security/Security.h>

NSString *const VMKeychainErrorDomain = @"com.vanson.mod.agent.keychain";

static NSError *VMKeychainError(VMKeychainErrorCode code, NSString *message) {
  return [NSError errorWithDomain:VMKeychainErrorDomain
                             code:code
                         userInfo:@{NSLocalizedDescriptionKey : message ?: @"keychain error"}];
}

@implementation VMKeychainHelper

+ (NSMutableDictionary<id, id> *)vm_baseQueryForKey:(NSString *)key service:(NSString *)service {
  return [@{
    (__bridge id)kSecClass : (__bridge id)kSecClassGenericPassword,
    (__bridge id)kSecAttrService : service ?: @"",
    (__bridge id)kSecAttrAccount : key ?: @"",
  } mutableCopy];
}

+ (NSString *)stringForKey:(NSString *)key service:(NSString *)service error:(NSError **)err {
  NSMutableDictionary<id, id> *query = [self vm_baseQueryForKey:key service:service];
  query[(__bridge id)kSecReturnData] = @YES;
  query[(__bridge id)kSecMatchLimit] = (__bridge id)kSecMatchLimitOne;

  CFTypeRef result = NULL;
  OSStatus status = SecItemCopyMatching((__bridge CFDictionaryRef)query, &result);
  if (status == errSecItemNotFound) return nil;
  if (status != errSecSuccess || result == NULL) {
    if (err) {
      *err = VMKeychainError(VMKeychainErrorQueryFailed,
                             [NSString stringWithFormat:@"SecItemCopyMatching failed (%d)", (int)status]);
    }
    if (result) CFRelease(result);
    return nil;
  }
  NSData *data = (__bridge_transfer NSData *)result;
  return [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
}

+ (BOOL)setString:(NSString *)value forKey:(NSString *)key service:(NSString *)service error:(NSError **)err {
  if (value.length == 0) return [self deleteItemWithKey:key service:service error:err];
  [self deleteItemWithKey:key service:service error:NULL];

  NSMutableDictionary<id, id> *query = [self vm_baseQueryForKey:key service:service];
  query[(__bridge id)kSecValueData] = [value dataUsingEncoding:NSUTF8StringEncoding];
  query[(__bridge id)kSecAttrAccessible] = (__bridge id)kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly;

  OSStatus status = SecItemAdd((__bridge CFDictionaryRef)query, NULL);
  if (status != errSecSuccess) {
    if (err) {
      *err = VMKeychainError(VMKeychainErrorWriteFailed,
                             [NSString stringWithFormat:@"SecItemAdd failed (%d)", (int)status]);
    }
    return NO;
  }
  return YES;
}

+ (BOOL)deleteItemWithKey:(NSString *)key service:(NSString *)service error:(NSError **)err {
  NSMutableDictionary<id, id> *query = [self vm_baseQueryForKey:key service:service];
  OSStatus status = SecItemDelete((__bridge CFDictionaryRef)query);
  if (status == errSecSuccess || status == errSecItemNotFound) return YES;
  if (err) {
    *err = VMKeychainError(VMKeychainErrorDeleteFailed,
                           [NSString stringWithFormat:@"SecItemDelete failed (%d)", (int)status]);
  }
  return NO;
}

@end
