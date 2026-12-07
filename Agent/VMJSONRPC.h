#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

extern NSString *const VMJSONRPCErrorDomain;

/// JSON-RPC 2.0 标准错误码。
typedef NS_ENUM(NSInteger, VMJSONRPCErrorCode) {
  VMJSONRPCErrorParse = -32700,
  VMJSONRPCErrorInvalidRequest = -32600,
  VMJSONRPCErrorMethodNotFound = -32601,
  VMJSONRPCErrorInvalidParams = -32602,
  VMJSONRPCErrorInternal = -32603,
};

@interface VMJSONRPCRequest : NSObject

@property (nonatomic, strong, nullable) id identifier;
@property (nonatomic, copy) NSString *method;
@property (nonatomic, copy) NSDictionary *params;

/// 无 id 或 id 为 null 的请求视为通知，不返回响应体。
@property (nonatomic, readonly) BOOL isNotification;

@end

@interface VMJSONRPC : NSObject

+ (nullable VMJSONRPCRequest *)requestFromData:(NSData *)data error:(NSError **)err;

+ (nullable NSData *)responseWithId:(nullable id)identifier result:(id)result;

+ (nullable NSData *)responseWithId:(nullable id)identifier
                               code:(NSInteger)code
                            message:(NSString *)message
                               data:(nullable id)data;

@end

NS_ASSUME_NONNULL_END
