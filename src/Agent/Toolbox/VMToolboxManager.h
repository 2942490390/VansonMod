#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Toolbox 工具管理层：供 VMCoreAdapter / VMToolRegistry 调用的统一入口。
/// 具体持久化与现有模型/管理器复用由 VMToolboxStore 完成。
@interface VMToolboxManager : NSObject

+ (nullable NSDictionary *)listToolboxItemsWithCategory:(nullable NSString *)category
                                                   query:(nullable NSString *)query
                                                   error:(NSError **)err;

+ (nullable NSDictionary *)saveRVAPatchWithModule:(NSString *)moduleName
                                           offset:(uint64_t)offset
                                         patchHex:(NSString *)patchHex
                                      originalHex:(nullable NSString *)originalHex
                                             note:(NSString *)note
                                         applyNow:(BOOL)applyNow
                                            error:(NSError **)err;

+ (nullable NSDictionary *)savePointerChainWithModule:(NSString *)moduleName
                                          baseOffsetHex:(NSString *)baseOffsetHex
                                               offsets:(NSArray *)offsets
                                              dataType:(nullable NSString *)dataType
                                                  note:(NSString *)note
                                             lockValue:(nullable NSString *)lockValue
                                                 error:(NSError **)err;

+ (nullable NSDictionary *)saveSignaturePatchWithSignature:(NSString *)signature
                                                      note:(NSString *)note
                                                moduleName:(nullable NSString *)moduleName
                                                    offset:(NSInteger)offset
                                                  dataType:(nullable NSString *)dataType
                                                     error:(NSError **)err;

+ (nullable NSDictionary *)saveScriptWithCode:(NSString *)code
                                         note:(NSString *)note
                                        error:(NSError **)err;

+ (nullable NSDictionary *)loadScriptMatchingNote:(NSString *)matchNote error:(NSError **)err;

+ (nullable NSDictionary *)manageToolboxItemWithAction:(NSString *)action
                                              category:(NSString *)category
                                             matchNote:(nullable NSString *)matchNote
                                               newNote:(nullable NSString *)newNote
                                                 value:(nullable NSString *)value
                                                enabled:(nullable NSNumber *)enabled
                                                 error:(NSError **)err;

@end

NS_ASSUME_NONNULL_END
