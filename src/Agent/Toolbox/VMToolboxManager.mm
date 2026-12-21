#import "VMToolboxManager.h"

#import "VMToolboxStore.h"

@implementation VMToolboxManager

+ (nullable NSDictionary *)listToolboxItemsWithCategory:(nullable NSString *)category
                                                   query:(nullable NSString *)query
                                                   error:(NSError **)err {
  return [VMToolboxStore listToolboxItemsWithCategory:category query:query error:err];
}

+ (nullable NSDictionary *)saveRVAPatchWithModule:(NSString *)moduleName
                                           offset:(uint64_t)offset
                                         patchHex:(NSString *)patchHex
                                      originalHex:(nullable NSString *)originalHex
                                             note:(NSString *)note
                                         applyNow:(BOOL)applyNow
                                            error:(NSError **)err {
  return [VMToolboxStore saveRVAPatchWithModule:moduleName
                                         offset:offset
                                       patchHex:patchHex
                                    originalHex:originalHex
                                           note:note
                                       applyNow:applyNow
                                          error:err];
}

+ (nullable NSDictionary *)savePointerChainWithModule:(NSString *)moduleName
                                          baseOffsetHex:(NSString *)baseOffsetHex
                                               offsets:(NSArray *)offsets
                                              dataType:(nullable NSString *)dataType
                                                  note:(NSString *)note
                                             lockValue:(nullable NSString *)lockValue
                                                 error:(NSError **)err {
  return [VMToolboxStore savePointerChainWithModule:moduleName
                                        baseOffsetHex:baseOffsetHex
                                             offsets:offsets
                                            dataType:dataType
                                                note:note
                                           lockValue:lockValue
                                               error:err];
}

+ (nullable NSDictionary *)saveSignaturePatchWithSignature:(NSString *)signature
                                                      note:(NSString *)note
                                                moduleName:(nullable NSString *)moduleName
                                                    offset:(NSInteger)offset
                                                  dataType:(nullable NSString *)dataType
                                                     error:(NSError **)err {
  return [VMToolboxStore saveSignaturePatchWithSignature:signature
                                                    note:note
                                              moduleName:moduleName
                                                  offset:offset
                                                dataType:dataType
                                                   error:err];
}

+ (nullable NSDictionary *)saveScriptWithCode:(NSString *)code
                                         note:(NSString *)note
                                        error:(NSError **)err {
  return [VMToolboxStore saveScriptWithCode:code note:note error:err];
}

+ (nullable NSDictionary *)loadScriptMatchingNote:(NSString *)matchNote error:(NSError **)err {
  return [VMToolboxStore loadScriptMatchingNote:matchNote error:err];
}

+ (nullable NSDictionary *)manageToolboxItemWithAction:(NSString *)action
                                              category:(NSString *)category
                                             matchNote:(nullable NSString *)matchNote
                                               newNote:(nullable NSString *)newNote
                                                 value:(nullable NSString *)value
                                                enabled:(nullable NSNumber *)enabled
                                                 error:(NSError **)err {
  return [VMToolboxStore manageToolboxItemWithAction:action
                                            category:category
                                           matchNote:matchNote
                                             newNote:newNote
                                               value:value
                                          hasEnabled:(enabled != nil)
                                        enabledValue:(enabled != nil ? enabled.boolValue : NO)
                                               error:err];
}

@end
