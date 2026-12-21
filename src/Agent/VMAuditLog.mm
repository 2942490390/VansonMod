#import "VMAuditLog.h"

#import "../../include/VMStoragePathHelper.h"

static const unsigned long long kVMAuditMaxBytes = 10ull * 1024ull * 1024ull;
static const NSInteger kVMAuditMaxBackups = 5;
static NSString *const kVMAuditSkillKey = @"vm.audit.skill";

static NSString *VMISO8601Now(void) {
  static NSISO8601DateFormatter *formatter;
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    formatter = [[NSISO8601DateFormatter alloc] init];
  });
  return [formatter stringFromDate:[NSDate date]];
}

static NSString *VMTruncateText(NSString *text, NSUInteger cap) {
  if (text.length <= cap) return text;
  return [text substringToIndex:cap];
}

static NSString *VMAuditSummary(id value) {
  if (!value || value == [NSNull null]) return @"null";
  if ([value isKindOfClass:[NSDictionary class]]) {
    NSDictionary *dict = (NSDictionary *)value;
    NSArray *keys = [dict.allKeys sortedArrayUsingSelector:@selector(compare:)];
    return VMTruncateText([NSString stringWithFormat:@"dict(%lu){%@}",
                                                     (unsigned long)dict.count,
                                                     [keys componentsJoinedByString:@","]],
                          512);
  }
  if ([value isKindOfClass:[NSArray class]]) {
    return [NSString stringWithFormat:@"array(%lu)", (unsigned long)[(NSArray *)value count]];
  }
  return VMTruncateText([value description] ?: @"", 512);
}

@implementation VMAuditLog {
  NSLock *_lock;
}

+ (instancetype)shared {
  static VMAuditLog *instance;
  static dispatch_once_t onceToken;
  dispatch_once(&onceToken, ^{
    instance = [[VMAuditLog alloc] init];
  });
  return instance;
}

- (instancetype)init {
  self = [super init];
  if (self) {
    _lock = [[NSLock alloc] init];
  }
  return self;
}

+ (void)setCurrentSkill:(NSString *)skillName {
  NSMutableDictionary *store = [NSThread currentThread].threadDictionary;
  if (skillName.length > 0) {
    store[kVMAuditSkillKey] = [skillName copy];
  } else {
    [store removeObjectForKey:kVMAuditSkillKey];
  }
}

+ (NSString *)currentSkill {
  return [NSThread currentThread].threadDictionary[kVMAuditSkillKey];
}

#pragma mark - 路径与轮转

- (NSString *)currentLogPath {
  NSString *directory = [[VMStoragePathHelper vansonModDirectory] stringByAppendingPathComponent:@"Logs"];
  [VMStoragePathHelper ensureDirectoryAtPath:directory];
  NSDateFormatter *formatter = [[NSDateFormatter alloc] init];
  formatter.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
  formatter.dateFormat = @"yyyy-MM-dd";
  NSString *name = [NSString stringWithFormat:@"agent-audit-%@.jsonl",
                                              [formatter stringFromDate:[NSDate date]]];
  return [directory stringByAppendingPathComponent:name];
}

- (void)vm_rotateIfNeededLocked:(NSString *)path {
  NSDictionary *attributes = [[NSFileManager defaultManager] attributesOfItemAtPath:path error:NULL];
  if ([attributes fileSize] <= kVMAuditMaxBytes) return;

  NSFileManager *manager = [NSFileManager defaultManager];
  NSString *oldest = [NSString stringWithFormat:@"%@.%ld.jsonl", [path stringByDeletingPathExtension],
                                                (long)kVMAuditMaxBackups];
  [manager removeItemAtPath:oldest error:NULL];
  for (NSInteger index = kVMAuditMaxBackups - 1; index >= 1; index--) {
    NSString *source = [NSString stringWithFormat:@"%@.%ld.jsonl", [path stringByDeletingPathExtension], (long)index];
    NSString *target = [NSString stringWithFormat:@"%@.%ld.jsonl", [path stringByDeletingPathExtension], (long)(index + 1)];
    if ([manager fileExistsAtPath:source]) [manager moveItemAtPath:source toPath:target error:NULL];
  }
  NSString *first = [NSString stringWithFormat:@"%@.1.jsonl", [path stringByDeletingPathExtension]];
  [manager moveItemAtPath:path toPath:first error:NULL];
}

#pragma mark - 写入

- (void)appendEvent:(NSDictionary *)event {
  if (![NSJSONSerialization isValidJSONObject:event]) return;
  NSData *json = [NSJSONSerialization dataWithJSONObject:event options:0 error:NULL];
  if (!json) return;
  NSMutableData *line = [json mutableCopy];
  const char newline = '\n';
  [line appendBytes:&newline length:1];

  NSString *path = [self currentLogPath];
  [_lock lock];
  [self vm_rotateIfNeededLocked:path];
  NSFileManager *manager = [NSFileManager defaultManager];
  if (![manager fileExistsAtPath:path]) {
    [manager createFileAtPath:path contents:nil attributes:nil];
  }
  @try {
    NSFileHandle *handle = [NSFileHandle fileHandleForWritingAtPath:path];
    [handle seekToEndOfFile];
    [handle writeData:line];
    [handle closeFile];
  } @catch (NSException *exception) {
  }
  [_lock unlock];
}

- (void)appendToolCall:(NSString *)tool args:(NSDictionary *)args {
  NSMutableDictionary *event = [@{@"ts" : VMISO8601Now(),
                                  @"event" : @"call",
                                  @"tool" : tool ?: @""} mutableCopy];
  NSString *skill = [VMAuditLog currentSkill];
  if (skill.length > 0) event[@"skill_name"] = skill;
  if (args) {
    if ([NSJSONSerialization isValidJSONObject:args]) {
      event[@"args"] = args;
    } else {
      event[@"args_summary"] = VMAuditSummary(args);
    }
  }
  [self appendEvent:event];
}

- (void)appendToolResult:(NSString *)tool
                      ok:(BOOL)ok
              durationMs:(double)durationMs
                 summary:(NSString *)summary
            reportHandle:(NSString *)reportHandle
                   error:(NSError *)error {
  NSMutableDictionary *event = [@{@"ts" : VMISO8601Now(),
                                  @"event" : @"result",
                                  @"tool" : tool ?: @"",
                                  @"ok" : @(ok),
                                  @"duration_ms" : @(durationMs),
                                  @"result" : summary ?: @"null"} mutableCopy];
  NSString *skill = [VMAuditLog currentSkill];
  if (skill.length > 0) event[@"skill_name"] = skill;
  if (reportHandle.length > 0) event[@"report_handle"] = reportHandle;
  if (error) {
    event[@"error"] = error.localizedDescription ?: @"";
    event[@"error_code"] = @(error.code);
    event[@"error_domain"] = error.domain ?: @"";
  }
  [self appendEvent:event];
}

@end
