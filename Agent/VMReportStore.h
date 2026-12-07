#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

extern NSString *const VMReportStoreErrorDomain;

typedef NS_ENUM(NSInteger, VMReportStoreErrorCode) {
  VMReportStoreErrorOpenFailed = 1,
  VMReportStoreErrorQueryFailed = 2,
  VMReportStoreErrorNotFound = 3,
  VMReportStoreErrorExpired = 4,
  VMReportStoreErrorInvalidHandle = 5,
};

/// Phase 7 · 大结果句柄仓库（SQLite）。
/// handle 形如 `vm://report/<uuid>`；getReport 同时接受裸 uuid。
@interface VMReportStore : NSObject

+ (instancetype)shared;

@property (nonatomic, copy, readonly) NSString *databasePath;

/// 落盘并返回 `vm://report/<uuid>`；ttl <= 0 表示不过期。
- (nullable NSString *)putReport:(NSDictionary *)payload
                            type:(NSString *)type
                             ttl:(NSTimeInterval)ttl
                           error:(NSError **)err;

/// 指定 handle 前缀（如 `vm://solidify/`）。prefix 为空时回落为 `vm://report/`。
- (nullable NSString *)putReport:(NSDictionary *)payload
                            type:(NSString *)type
                             ttl:(NSTimeInterval)ttl
                    handlePrefix:(nullable NSString *)prefix
                           error:(NSError **)err;

- (nullable NSDictionary *)getReportWithHandle:(NSString *)handle error:(NSError **)err;

/// 增量列举（只返回摘要，不含 payload）。cursor 传上次最后一项的 cursor；首次传 nil。
- (NSArray<NSDictionary *> *)getReportsWithCursor:(nullable NSString *)cursor
                                            limit:(int)limit
                                            error:(NSError **)err;

@discardableResult
- (NSUInteger)cleanupExpiredReports;

@end

NS_ASSUME_NONNULL_END
