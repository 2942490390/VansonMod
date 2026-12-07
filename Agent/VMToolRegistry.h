#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@class VMToolDefinition;

extern NSString *const VMToolRegistryErrorDomain;

typedef NS_ENUM(NSInteger, VMToolRegistryErrorCode) {
  VMToolRegistryErrorUnknownTool = 1,
  VMToolRegistryErrorGuardRejected = 2,
  VMToolRegistryErrorRateLimited = 3,
  VMToolRegistryErrorHandlerFailed = 4,
  VMToolRegistryErrorInvalidDefinition = 5,
};

/// 工具注册中心：注册、列举、调用。调用链固定为
/// Guard -> RateLimit -> Audit(before) -> handler -> Audit(after)。
@interface VMToolRegistry : NSObject

+ (instancetype)shared;

/// 注册 Phase 1 适配层暴露的全部工具（幂等）。
+ (void)setup;

- (void)registerTool:(VMToolDefinition *)def;

/// 工具清单（不含 handler），元素为 name / description / input_schema / annotations。
/// 默认隐藏需要越狱的限制类工具（`rva_*`）。
- (NSArray<NSDictionary *> *)listTools;

/// includeRestricted = YES 时无条件返回全部工具；NO 时按环境隐藏 `rva_*`。
- (NSArray<NSDictionary *> *)listToolsWithIncludeRestricted:(BOOL)includeRestricted;

- (nullable id)callTool:(NSString *)name
                   args:(nullable NSDictionary *)args
                  error:(NSError **)err;

@end

NS_ASSUME_NONNULL_END
