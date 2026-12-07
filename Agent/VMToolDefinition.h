#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 参数守卫：返回 NO 时调用被拒绝，可通过 err 给出原因。
typedef BOOL (^VMToolGuard)(NSDictionary *args, NSError **err);

/// 工具实现：成功返回 JSON 友好对象，失败返回 nil 并通过 err 给出原因。
typedef id _Nullable (^VMToolHandler)(NSDictionary *args, NSError **err);

/// 工具定义（Phase 2 契约，不依赖 MCP）。
@interface VMToolDefinition : NSObject

@property (nonatomic, copy) NSString *name;
@property (nonatomic, copy) NSString *desc;
@property (nonatomic, copy) NSDictionary *inputSchema;
@property (nonatomic, copy) NSDictionary *annotations;
@property (nonatomic, copy, nullable) VMToolGuard guard;
@property (nonatomic, copy, nullable) VMToolHandler handler;

@end

NS_ASSUME_NONNULL_END
