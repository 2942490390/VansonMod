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
  VMToolRegistryErrorNotImplemented = 7,
  VMToolRegistryErrorUnsupported = 8,
};

/// 工具注册中心：注册、列举、调用。调用链固定为
/// Guard -> RateLimit -> Audit(before) -> handler -> Audit(after)。
@interface VMToolRegistry : NSObject

+ (instancetype)shared;

/// 注册 Phase 1 适配层暴露的全部工具（幂等）。
+ (void)setup;

- (void)registerTool:(VMToolDefinition *)def;

/// 内部工具清单（保留旧 22 工具供内置 Skill/Orchestrator），不含 handler。
/// 默认隐藏需要越狱的限制类工具（`rva_*`）。
- (NSArray<NSDictionary *> *)listTools;

/// includeRestricted = YES 时无条件返回全部内部工具；NO 时按环境隐藏 `rva_*`。
- (NSArray<NSDictionary *> *)listToolsWithIncludeRestricted:(BOOL)includeRestricted;

/// MCP 对外工具清单：仅输出 Pro 4.6.1 的 44 个规范名（按快照顺序）。
/// mcpAllowWrite=NO 时隐藏 10 个写闸门工具返回 34 个；YES 时返回 44 个。
- (NSArray<NSDictionary *> *)listMCPTools;

/// 将 MCP 外部名称（Pro 规范名 / `vm_*` 别名 / 合并旧名）解析为 Pro 规范工具名；
/// 6 个无 Pro 对应的内部旧名在此返回 nil。
- (nullable NSString *)canonicalToolNameForName:(NSString *)name;

/// MCP 工具调用：仅接受 44 Pro 规范名及其映射别名；无 Pro 对应旧名返回
/// VMToolRegistryErrorUnknownTool（MCP 层映射为 -32601/Method not found）。
/// 写闸门工具在 mcpAllowWrite=NO 时直接拒绝（不触达 handler）。
- (nullable id)callMCPTool:(NSString *)name
                       args:(nullable NSDictionary *)args
                      error:(NSError **)err;

/// 内部调用：保留旧 22 工具名/别名（含 6 个无 Pro 对应旧工具）与 Pro 规范名。
- (nullable id)callTool:(NSString *)name
                   args:(nullable NSDictionary *)args
                  error:(NSError **)err;

@end

NS_ASSUME_NONNULL_END
