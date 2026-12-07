#import "VMJSONRPC.h"

NSString *const VMJSONRPCErrorDomain = @"com.vanson.mod.agent.jsonrpc";

static NSError *VMJSONRPCError(VMJSONRPCErrorCode code, NSString *message) {
  return [NSError errorWithDomain:VMJSONRPCErrorDomain
                             code:code
                         userInfo:@{NSLocalizedDescriptionKey : message ?: @"json-rpc error"}];
}

@implementation VMJSONRPCRequest

- (BOOL)isNotification {
  return self.identifier == nil;
}

@end

@implementation VMJSONRPC

+ (VMJSONRPCRequest *)requestFromData:(NSData *)data error:(NSError **)err {
  if (data.length == 0) {
    if (err) *err = VMJSONRPCError(VMJSONRPCErrorParse, @"empty payload");
    return nil;
  }
  id payload = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
  if (![payload isKindOfClass:[NSDictionary class]]) {
    if (err) *err = VMJSONRPCError(VMJSONRPCErrorInvalidRequest, @"payload must be a single JSON object");
    return nil;
  }
  NSDictionary *dict = (NSDictionary *)payload;
  if (![dict[@"jsonrpc"] isEqual:@"2.0"]) {
    if (err) *err = VMJSONRPCError(VMJSONRPCErrorInvalidRequest, @"missing jsonrpc: 2.0");
    return nil;
  }
  id method = dict[@"method"];
  if (![method isKindOfClass:[NSString class]] || [(NSString *)method length] == 0) {
    if (err) *err = VMJSONRPCError(VMJSONRPCErrorInvalidRequest, @"missing method");
    return nil;
  }
  id params = dict[@"params"];
  if (params && ![params isKindOfClass:[NSDictionary class]]) {
    if (err) *err = VMJSONRPCError(VMJSONRPCErrorInvalidParams, @"params must be an object");
    return nil;
  }

  VMJSONRPCRequest *request = [[VMJSONRPCRequest alloc] init];
  request.method = (NSString *)method;
  request.params = params ?: @{};
  id identifier = dict[@"id"];
  request.identifier = (identifier == [NSNull null]) ? nil : identifier;
  return request;
}

+ (NSData *)responseWithId:(id)identifier result:(id)result {
  NSMutableDictionary *payload = [@{@"jsonrpc" : @"2.0"} mutableCopy];
  payload[@"id"] = identifier ?: [NSNull null];
  payload[@"result"] = result ?: @{};
  return [NSJSONSerialization dataWithJSONObject:payload options:0 error:NULL];
}

+ (NSData *)responseWithId:(id)identifier
                      code:(NSInteger)code
                   message:(NSString *)message
                      data:(id)data {
  NSMutableDictionary *error = [@{@"code" : @(code),
                                  @"message" : message ?: @"error"} mutableCopy];
  if (data) error[@"data"] = data;
  NSMutableDictionary *payload = [@{@"jsonrpc" : @"2.0"} mutableCopy];
  payload[@"id"] = identifier ?: [NSNull null];
  payload[@"error"] = error;
  return [NSJSONSerialization dataWithJSONObject:payload options:0 error:NULL];
}

@end
