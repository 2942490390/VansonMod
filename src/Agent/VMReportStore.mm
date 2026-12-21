#import "VMReportStore.h"

#import "../../include/VMStoragePathHelper.h"

#include <sqlite3.h>
#include <stdlib.h>

NSString *const VMReportStoreErrorDomain = @"com.vanson.mod.agent.reportstore";

static const char *kVMReportSchema =
    "CREATE TABLE IF NOT EXISTS reports ("
    "handle TEXT PRIMARY KEY,"
    "type TEXT,"
    "payload BLOB,"
    "created_at INTEGER,"
    "expires_at INTEGER);"
    "CREATE INDEX IF NOT EXISTS idx_reports_created ON reports(created_at);";

static NSString *const kVMReportHandlePrefix = @"vm://report/";
static NSString *const kVMSolidifyHandlePrefix = @"vm://solidify/";

static NSError *VMReportError(VMReportStoreErrorCode code, NSString *message) {
  return [NSError errorWithDomain:VMReportStoreErrorDomain
                             code:code
                         userInfo:@{NSLocalizedDescriptionKey : message ?: @"report store error"}];
}

/// 裸 uuid 同时尝试 report / solidify 两种前缀；带前缀则原样返回。
static NSArray<NSString *> *VMHandleCandidates(NSString *handle) {
  if (handle.length == 0) return @[];
  if ([handle hasPrefix:kVMReportHandlePrefix] || [handle hasPrefix:kVMSolidifyHandlePrefix]) {
    return @[ handle ];
  }
  return @[ [kVMReportHandlePrefix stringByAppendingString:handle],
            [kVMSolidifyHandlePrefix stringByAppendingString:handle] ];
}

static NSString *VMCursorEncode(int64_t createdAt, int64_t rowId) {
  return [NSString stringWithFormat:@"%lld:%lld", createdAt, rowId];
}

static BOOL VMCursorDecode(NSString *cursor, int64_t *createdAt, int64_t *rowId) {
  if (cursor.length == 0) return NO;
  NSArray<NSString *> *parts = [cursor componentsSeparatedByString:@":"];
  if (parts.count != 2) return NO;
  if (createdAt) *createdAt = [parts[0] longLongValue];
  if (rowId) *rowId = [parts[1] longLongValue];
  return YES;
}

@interface VMReportStore ()

- (BOOL)vm_ensureOpen:(NSError **)err;
- (BOOL)vm_insertHandle:(NSString *)handle
                   type:(NSString *)type
                   data:(NSData *)data
                    ttl:(NSTimeInterval)ttl
                  error:(NSError **)err;
- (nullable NSDictionary *)vm_fetchHandle:(NSString *)handle error:(NSError **)err;
- (NSDictionary *)vm_decodeRow:(sqlite3_stmt *)statement
                        handle:(NSString *)handle
                     createdAt:(int64_t)createdAt
                     expiresAt:(int64_t)expiresAt;
- (nullable NSArray<NSDictionary *> *)vm_fetchPage:(nullable NSString *)cursor
                                             limit:(NSInteger)limit
                                             error:(NSError **)err;
- (NSUInteger)vm_cleanupLocked;

@end

@implementation VMReportStore {
  sqlite3 *_db;
  dispatch_queue_t _dbQueue;
  NSString *_databasePath;
}

+ (instancetype)shared {
  static VMReportStore *instance;
  static dispatch_once_t onceToken;
  dispatch_once(&onceToken, ^{
    instance = [[VMReportStore alloc] init];
  });
  return instance;
}

- (instancetype)init {
  self = [super init];
  if (self) {
    _dbQueue = dispatch_queue_create("com.vanson.mod.agent.reportstore", DISPATCH_QUEUE_SERIAL);
    NSString *directory = [[VMStoragePathHelper vansonModDirectory] stringByAppendingPathComponent:@"Reports"];
    [VMStoragePathHelper ensureDirectoryAtPath:directory];
    _databasePath = [directory stringByAppendingPathComponent:@"agent-reports.sqlite"];
  }
  return self;
}

- (NSString *)databasePath {
  return _databasePath;
}

#pragma mark - 建库

- (BOOL)vm_ensureOpen:(NSError **)err {
  if (_db) return YES;
  sqlite3 *database = NULL;
  int status = sqlite3_open_v2([_databasePath UTF8String], &database,
                               SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, NULL);
  if (status != SQLITE_OK || !database) {
    if (err) {
      NSString *message = database ? [NSString stringWithUTF8String:sqlite3_errmsg(database)] : @"sqlite open failed";
      *err = VMReportError(VMReportStoreErrorOpenFailed, message ?: @"sqlite open failed");
    }
    if (database) sqlite3_close(database);
    return NO;
  }
  sqlite3_busy_timeout(database, 3000);
  char *failure = NULL;
  if (sqlite3_exec(database, kVMReportSchema, NULL, NULL, &failure) != SQLITE_OK) {
    if (err) {
      NSString *message = failure ? [NSString stringWithUTF8String:failure] : @"schema creation failed";
      *err = VMReportError(VMReportStoreErrorOpenFailed, message ?: @"schema creation failed");
    }
    if (failure) sqlite3_free(failure);
    sqlite3_close(database);
    return NO;
  }
  _db = database;
  return YES;
}

#pragma mark - 写入

- (NSString *)putReport:(NSDictionary *)payload
                   type:(NSString *)type
                    ttl:(NSTimeInterval)ttl
                  error:(NSError **)err {
  return [self putReport:payload type:type ttl:ttl handlePrefix:kVMReportHandlePrefix error:err];
}

- (NSString *)putReport:(NSDictionary *)payload
                   type:(NSString *)type
                    ttl:(NSTimeInterval)ttl
           handlePrefix:(NSString *)prefix
                  error:(NSError **)err {
  NSData *data = [NSJSONSerialization dataWithJSONObject:(payload ?: @{}) options:0 error:NULL];
  if (!data) {
    if (err) *err = VMReportError(VMReportStoreErrorQueryFailed, @"payload is not JSON serializable");
    return nil;
  }
  NSString *effectivePrefix = prefix.length > 0 ? prefix : kVMReportHandlePrefix;
  NSString *handle = [effectivePrefix stringByAppendingString:[NSUUID UUID].UUIDString.lowercaseString];
  __block BOOL stored = NO;
  __block NSError *failure = nil;
  dispatch_sync(_dbQueue, ^{
    stored = [self vm_insertHandle:handle type:type data:data ttl:ttl error:&failure];
    if (stored && arc4random_uniform(10) == 0) [self vm_cleanupLocked];
  });
  if (!stored) {
    if (err) *err = failure;
    return nil;
  }
  return handle;
}

- (BOOL)vm_insertHandle:(NSString *)handle
                   type:(NSString *)type
                   data:(NSData *)data
                    ttl:(NSTimeInterval)ttl
                  error:(NSError **)err {
  if (![self vm_ensureOpen:err]) return NO;
  const char *sql = "INSERT OR REPLACE INTO reports (handle, type, payload, created_at, expires_at) "
                    "VALUES (?1, ?2, ?3, ?4, ?5);";
  sqlite3_stmt *statement = NULL;
  if (sqlite3_prepare_v2(_db, sql, -1, &statement, NULL) != SQLITE_OK) {
    if (err) *err = VMReportError(VMReportStoreErrorQueryFailed, [NSString stringWithUTF8String:sqlite3_errmsg(_db)]);
    return NO;
  }
  int64_t now = (int64_t)[NSDate date].timeIntervalSince1970;
  int64_t expires = ttl > 0 ? now + (int64_t)ttl : 0;
  sqlite3_bind_text(statement, 1, [handle UTF8String], -1, SQLITE_TRANSIENT);
  sqlite3_bind_text(statement, 2, [(type ?: @"generic") UTF8String], -1, SQLITE_TRANSIENT);
  sqlite3_bind_blob(statement, 3, data.bytes, (int)data.length, SQLITE_TRANSIENT);
  sqlite3_bind_int64(statement, 4, now);
  sqlite3_bind_int64(statement, 5, expires);

  BOOL ok = sqlite3_step(statement) == SQLITE_DONE;
  if (!ok && err) {
    *err = VMReportError(VMReportStoreErrorQueryFailed, [NSString stringWithUTF8String:sqlite3_errmsg(_db)]);
  }
  sqlite3_finalize(statement);
  return ok;
}

#pragma mark - 读取

- (NSDictionary *)getReportWithHandle:(NSString *)handle error:(NSError **)err {
  NSArray<NSString *> *candidates = VMHandleCandidates(handle);
  if (candidates.count == 0) {
    if (err) *err = VMReportError(VMReportStoreErrorInvalidHandle, @"handle is empty");
    return nil;
  }
  __block NSDictionary *result = nil;
  __block NSError *failure = nil;
  dispatch_sync(_dbQueue, ^{
    NSError *firstError = nil;
    for (NSString *candidate in candidates) {
      NSError *attemptError = nil;
      NSDictionary *attempt = [self vm_fetchHandle:candidate error:&attemptError];
      if (attempt) {
        result = attempt;
        return;
      }
      if (!firstError) firstError = attemptError;
    }
    failure = firstError;
  });
  if (!result) {
    if (err) *err = failure;
    return nil;
  }
  return result;
}

- (NSDictionary *)vm_fetchHandle:(NSString *)handle error:(NSError **)err {
  if (![self vm_ensureOpen:err]) return nil;
  const char *sql = "SELECT type, payload, created_at, expires_at FROM reports WHERE handle = ?1;";
  sqlite3_stmt *statement = NULL;
  if (sqlite3_prepare_v2(_db, sql, -1, &statement, NULL) != SQLITE_OK) {
    if (err) *err = VMReportError(VMReportStoreErrorQueryFailed, [NSString stringWithUTF8String:sqlite3_errmsg(_db)]);
    return nil;
  }
  sqlite3_bind_text(statement, 1, [handle UTF8String], -1, SQLITE_TRANSIENT);

  NSDictionary *result = nil;
  if (sqlite3_step(statement) == SQLITE_ROW) {
    int64_t createdAt = sqlite3_column_int64(statement, 2);
    int64_t expiresAt = sqlite3_column_int64(statement, 3);
    int64_t now = (int64_t)[NSDate date].timeIntervalSince1970;
    if (expiresAt > 0 && expiresAt < now) {
      if (err) *err = VMReportError(VMReportStoreErrorExpired, @"report has expired");
      const char *deleteSQL = "DELETE FROM reports WHERE handle = ?1;";
      sqlite3_stmt *cleanup = NULL;
      if (sqlite3_prepare_v2(_db, deleteSQL, -1, &cleanup, NULL) == SQLITE_OK) {
        sqlite3_bind_text(cleanup, 1, [handle UTF8String], -1, SQLITE_TRANSIENT);
        sqlite3_step(cleanup);
      }
      sqlite3_finalize(cleanup);
    } else {
      result = [self vm_decodeRow:statement handle:handle createdAt:createdAt expiresAt:expiresAt];
    }
  } else if (err) {
    *err = VMReportError(VMReportStoreErrorNotFound, @"report not found");
  }
  sqlite3_finalize(statement);
  return result;
}

- (NSDictionary *)vm_decodeRow:(sqlite3_stmt *)statement
                        handle:(NSString *)handle
                     createdAt:(int64_t)createdAt
                     expiresAt:(int64_t)expiresAt {
  const void *bytes = sqlite3_column_blob(statement, 1);
  int length = sqlite3_column_bytes(statement, 1);
  id payload = nil;
  if (bytes && length > 0) {
    NSData *data = [NSData dataWithBytes:bytes length:(NSUInteger)length];
    payload = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
  }
  const unsigned char *typeText = sqlite3_column_text(statement, 0);
  return @{@"handle" : handle,
           @"type" : typeText ? [NSString stringWithUTF8String:(const char *)typeText] : @"generic",
           @"payload" : payload ?: @{},
           @"created_at" : @(createdAt),
           @"expires_at" : @(expiresAt)};
}

#pragma mark - 增量列举

- (NSArray<NSDictionary *> *)getReportsWithCursor:(NSString *)cursor
                                            limit:(int)limit
                                            error:(NSError **)err {
  NSInteger pageSize = limit <= 0 ? 50 : limit;
  if (pageSize > 200) pageSize = 200;
  __block NSArray<NSDictionary *> *items = nil;
  __block NSError *failure = nil;
  dispatch_sync(_dbQueue, ^{
    items = [self vm_fetchPage:cursor limit:pageSize error:&failure];
  });
  if (!items) {
    if (err) *err = failure;
    return @[];
  }
  return items;
}

- (NSArray<NSDictionary *> *)vm_fetchPage:(NSString *)cursor limit:(NSInteger)limit error:(NSError **)err {
  if (![self vm_ensureOpen:err]) return nil;
  int64_t createdAt = 0;
  int64_t rowId = 0;
  BOOL hasCursor = VMCursorDecode(cursor, &createdAt, &rowId);
  const char *sql = hasCursor
                        ? "SELECT handle, type, created_at, expires_at, length(payload), rowid FROM reports "
                          "WHERE created_at > ?1 OR (created_at = ?1 AND rowid > ?2) "
                          "ORDER BY created_at ASC, rowid ASC LIMIT ?3;"
                        : "SELECT handle, type, created_at, expires_at, length(payload), rowid FROM reports "
                          "ORDER BY created_at ASC, rowid ASC LIMIT ?1;";
  sqlite3_stmt *statement = NULL;
  if (sqlite3_prepare_v2(_db, sql, -1, &statement, NULL) != SQLITE_OK) {
    if (err) *err = VMReportError(VMReportStoreErrorQueryFailed, [NSString stringWithUTF8String:sqlite3_errmsg(_db)]);
    return nil;
  }
  if (hasCursor) {
    sqlite3_bind_int64(statement, 1, createdAt);
    sqlite3_bind_int64(statement, 2, rowId);
    sqlite3_bind_int64(statement, 3, (int64_t)limit);
  } else {
    sqlite3_bind_int64(statement, 1, (int64_t)limit);
  }

  NSMutableArray<NSDictionary *> *items = [NSMutableArray array];
  while (sqlite3_step(statement) == SQLITE_ROW) {
    const unsigned char *handleText = sqlite3_column_text(statement, 0);
    const unsigned char *typeText = sqlite3_column_text(statement, 1);
    int64_t rowCreated = sqlite3_column_int64(statement, 2);
    int64_t expiresAt = sqlite3_column_int64(statement, 3);
    int64_t size = sqlite3_column_int64(statement, 4);
    int64_t identifier = sqlite3_column_int64(statement, 5);
    [items addObject:@{@"handle" : handleText ? [NSString stringWithUTF8String:(const char *)handleText] : @"",
                       @"type" : typeText ? [NSString stringWithUTF8String:(const char *)typeText] : @"generic",
                       @"size" : @(size),
                       @"created_at" : @(rowCreated),
                       @"expires_at" : @(expiresAt),
                       @"cursor" : VMCursorEncode(rowCreated, identifier)}];
  }
  sqlite3_finalize(statement);
  return items;
}

#pragma mark - 清理

- (NSUInteger)cleanupExpiredReports {
  __block NSUInteger removed = 0;
  dispatch_sync(_dbQueue, ^{
    removed = [self vm_cleanupLocked];
  });
  return removed;
}

- (NSUInteger)vm_cleanupLocked {
  if (![self vm_ensureOpen:NULL]) return 0;
  int64_t now = (int64_t)[NSDate date].timeIntervalSince1970;
  const char *sql = "DELETE FROM reports WHERE expires_at > 0 AND expires_at < ?1;";
  sqlite3_stmt *statement = NULL;
  if (sqlite3_prepare_v2(_db, sql, -1, &statement, NULL) != SQLITE_OK) return 0;
  sqlite3_bind_int64(statement, 1, now);
  BOOL ok = sqlite3_step(statement) == SQLITE_DONE;
  sqlite3_finalize(statement);
  return ok ? (NSUInteger)sqlite3_changes(_db) : 0;
}

@end
