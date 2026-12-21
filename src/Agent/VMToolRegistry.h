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
  VMToolRegistryErrorWriteDisabled = 6,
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

/// MCP 对外工具清单：名称使用 `vm_*` 别名，隐藏当前关闭的写入/断点/补丁/脚本类工具。
- (NSArray<NSDictionary *> *)listMCPTools;

/// 将 MCP 外部名称（`vm_*` 或旧名）解析为内部规范工具名；未知返回 nil。
- (nullable NSString *)canonicalToolNameForName:(NSString *)name;

/// MCP 工具调用：接受 `vm_*` 别名与旧名；写入/断点类在设置关闭时直接拒绝（不触达 handler）。
- (nullable id)callMCPTool:(NSString *)name
                       args:(nullable NSDictionary *)args
                      error:(NSError **)err;

- (nullable id)callTool:(NSString *)name
                   args:(nullable NSDictionary *)args
                  error:(NSError **)err;

@end

NS_ASSUME_NONNULL_END
