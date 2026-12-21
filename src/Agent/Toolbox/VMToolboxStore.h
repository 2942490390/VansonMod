#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Toolbox 持久化/管理错误域。
extern NSString *const VMToolboxErrorDomain;

typedef NS_ENUM(NSInteger, VMToolboxErrorCode) {
  VMToolboxErrorInvalidArgument = 1,
  VMToolboxErrorNotAttached = 2,
  VMToolboxErrorNotFound = 3,
  VMToolboxErrorAmbiguous = 4,
  VMToolboxErrorUnsupported = 5,
  VMToolboxErrorEngineFailure = 6,
};

/// Toolbox 低层存储：聚合/读写现有 RVA、指针链、签名、脚本与地址锁数据（不新造 dylib 模型）。
/// 所有修改 VMMemoryEngine/VMLockEngine 状态的方法在主线程执行，与 UI 工具箱保持同一份数据。
@interface VMToolboxStore : NSObject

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

/// 按 match_note（大小写不敏感子串匹配脚本 note）解析当前目标 bundle 的 Toolbox 脚本。
/// 0 项返回 NotFound；多项返回 Ambiguous 并在消息中列出候选；成功返回 `{id, fileName, note, code}`。
+ (nullable NSDictionary *)loadScriptMatchingNote:(NSString *)matchNote error:(NSError **)err;

/// action: delete|update|toggle|apply|restore
/// category: lock|rva|pointer|signature|script|dylib
+ (nullable NSDictionary *)manageToolboxItemWithAction:(NSString *)action
                                              category:(NSString *)category
                                             matchNote:(nullable NSString *)matchNote
                                               newNote:(nullable NSString *)newNote
                                                 value:(nullable NSString *)value
                                            hasEnabled:(BOOL)hasEnabled
                                          enabledValue:(BOOL)enabledValue
                                                 error:(NSError **)err;

@end

NS_ASSUME_NONNULL_END
