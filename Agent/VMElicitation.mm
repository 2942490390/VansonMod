#import "VMElicitation.h"

#import <UIKit/UIKit.h>

#import "VMToolRegistry.h"

static const NSUInteger kVMElicitationMessageCap = 300;

@implementation VMElicitation

+ (instancetype)shared {
  static VMElicitation *instance;
  static dispatch_once_t onceToken;
  dispatch_once(&onceToken, ^{
    instance = [[VMElicitation alloc] init];
  });
  return instance;
}

- (BOOL)isDangerousTool:(NSString *)toolName {
  if (toolName.length == 0) return NO;
  [VMToolRegistry setup];
  for (NSDictionary *tool in [[VMToolRegistry shared] listTools]) {
    if (![tool[@"name"] isEqualToString:toolName]) continue;
    NSDictionary *annotations = tool[@"annotations"];
    return [annotations[@"destructive"] boolValue];
  }
  return NO;
}

- (void)requestApprovalForTool:(NSString *)toolName
                          args:(NSDictionary *)args
                    completion:(VMElicitationHandler)completion {
  VMElicitationHandler handler = [completion copy];
  dispatch_async(dispatch_get_main_queue(), ^{
    UIViewController *host = [self vm_topViewController];
    if (!host || host.view.window == nil) {
      handler(NO);
      return;
    }
    UIAlertController *alert =
        [UIAlertController alertControllerWithTitle:@"Agent 危险操作"
                                            message:[self vm_messageForTool:toolName args:args]
                                     preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"拒绝"
                                              style:UIAlertActionStyleCancel
                                            handler:^(__unused UIAlertAction *action) {
                                              handler(NO);
                                            }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"允许一次"
                                              style:UIAlertActionStyleDestructive
                                            handler:^(__unused UIAlertAction *action) {
                                              handler(YES);
                                            }]];
    [host presentViewController:alert animated:YES completion:nil];
  });
}

- (NSString *)vm_messageForTool:(NSString *)toolName args:(NSDictionary *)args {
  NSData *json = [NSJSONSerialization dataWithJSONObject:(args ?: @{}) options:0 error:NULL];
  NSString *arguments = json ? [[NSString alloc] initWithData:json encoding:NSUTF8StringEncoding] : @"{}";
  if (arguments.length > kVMElicitationMessageCap) {
    arguments = [[arguments substringToIndex:kVMElicitationMessageCap] stringByAppendingString:@"…"];
  }
  return [NSString stringWithFormat:@"工具：%@\n参数：%@\n\n确认允许本次操作？", toolName ?: @"", arguments];
}

- (UIViewController *)vm_topViewController {
  UIWindow *keyWindow = nil;
  for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
    if (![scene isKindOfClass:[UIWindowScene class]]) continue;
    for (UIWindow *window in ((UIWindowScene *)scene).windows) {
      if (window.isKeyWindow) {
        keyWindow = window;
        break;
      }
    }
    if (keyWindow) break;
  }
  UIViewController *controller = keyWindow.rootViewController;
  while (controller.presentedViewController) {
    controller = controller.presentedViewController;
  }
  if ([controller isKindOfClass:[UINavigationController class]]) {
    controller = ((UINavigationController *)controller).visibleViewController ?: controller;
  } else if ([controller isKindOfClass:[UITabBarController class]]) {
    controller = ((UITabBarController *)controller).selectedViewController ?: controller;
  }
  return controller;
}

@end
