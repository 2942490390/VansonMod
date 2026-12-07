#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

typedef void (^VMElicitationHandler)(BOOL approved);

/// 危险操作人工确认（UIAlertController 封装）。
/// 是否危险由 VMToolRegistry 的工具注解 `destructive` 决定，不在此处硬编码白名单。
@interface VMElicitation : NSObject

+ (instancetype)shared;

- (BOOL)isDangerousTool:(NSString *)toolName;

/// 主线程弹窗；无可用宿主控制器或界面不可见时按“拒绝”回调。
- (void)requestApprovalForTool:(NSString *)toolName
                          args:(nullable NSDictionary *)args
                    completion:(VMElicitationHandler)completion;

@end

NS_ASSUME_NONNULL_END
