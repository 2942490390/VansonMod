#import "VMDesktopLog.h"

static const NSUInteger kVMDesktopLogMaxLines = 800;

@implementation VMDesktopLog {
  NSLock *_lock;
  NSMutableArray<NSString *> *_lines;
  NSDateFormatter *_formatter;
}

+ (instancetype)shared {
  static VMDesktopLog *instance;
  static dispatch_once_t onceToken;
  dispatch_once(&onceToken, ^{
    instance = [[VMDesktopLog alloc] init];
  });
  return instance;
}

- (instancetype)init {
  self = [super init];
  if (self) {
    _lock = [[NSLock alloc] init];
    _lines = [NSMutableArray arrayWithCapacity:kVMDesktopLogMaxLines];
    _formatter = [[NSDateFormatter alloc] init];
    _formatter.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
    _formatter.dateFormat = @"HH:mm:ss.SSS";
  }
  return self;
}

- (void)logChannel:(NSString *)channel format:(NSString *)format, ... {
  if (format.length == 0) return;
  va_list args;
  va_start(args, format);
  NSString *message = [[NSString alloc] initWithFormat:format arguments:args];
  va_end(args);

  NSString *prefix = [NSString stringWithFormat:@"[%@]", channel.length ? channel : @"LOG"];
  NSString *line = nil;
  @synchronized(_formatter) {
    NSString *stamp = [_formatter stringFromDate:[NSDate date]];
    line = [NSString stringWithFormat:@"%@ %@ %@", stamp, prefix, message ?: @""];
  }
  if (line.length == 0) return;

  [_lock lock];
  [_lines addObject:line];
  while (_lines.count > kVMDesktopLogMaxLines) {
    [_lines removeObjectAtIndex:0];
  }
  VMDesktopLogObserver observer = self.observer;
  [_lock unlock];

  if (observer) {
    dispatch_async(dispatch_get_main_queue(), ^{
      observer(line);
    });
  }
}

- (NSString *)snapshotText {
  [_lock lock];
  NSString *text = _lines.count ? [[_lines componentsJoinedByString:@"\n"] stringByAppendingString:@"\n"] : @"";
  [_lock unlock];
  return text;
}

- (void)clear {
  [_lock lock];
  [_lines removeAllObjects];
  [_lock unlock];
}

@end
