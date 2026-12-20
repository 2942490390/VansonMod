#import "VMCESHandleTable.h"

#import "VMCESProtocol.h"

#include <string.h>

static const uint32_t kVMCEHandleMax = 4096;

@interface VMCESHandleEntry : NSObject
@property (nonatomic, assign) uint32_t type;
@property (nonatomic, assign) uint32_t refCount;
@property (nonatomic, strong) id payload;
@end

@implementation VMCESHandleEntry
@end

@implementation VMCESHandleTable {
  NSLock *_lock;
  NSMutableArray *_slots;
}

+ (instancetype)shared {
  static VMCESHandleTable *instance;
  static dispatch_once_t onceToken;
  dispatch_once(&onceToken, ^{
    instance = [[VMCESHandleTable alloc] init];
  });
  return instance;
}

- (instancetype)init {
  self = [super init];
  if (self) {
    _lock = [[NSLock alloc] init];
    _slots = [NSMutableArray array];
    [_slots addObject:[NSNull null]];
  }
  return self;
}

- (uint32_t)addHandleWithType:(uint32_t)type payload:(id)payload {
  if (!payload) return 0;
  [_lock lock];
  uint32_t assigned = 0;
  for (NSUInteger index = 1; index < _slots.count; index++) {
    if (_slots[index] == [NSNull null]) {
      VMCESHandleEntry *entry = [[VMCESHandleEntry alloc] init];
      entry.type = type;
      entry.refCount = 1;
      entry.payload = payload;
      _slots[index] = entry;
      assigned = (uint32_t)index;
      break;
    }
  }
  if (assigned == 0 && _slots.count < kVMCEHandleMax) {
    VMCESHandleEntry *entry = [[VMCESHandleEntry alloc] init];
    entry.type = type;
    entry.refCount = 1;
    entry.payload = payload;
    assigned = (uint32_t)_slots.count;
    [_slots addObject:entry];
  }
  [_lock unlock];
  return assigned;
}

- (nullable id)payloadForHandle:(uint32_t)handle expectedType:(uint32_t)type {
  if (handle == 0) return nil;
  [_lock lock];
  id payload = nil;
  if (handle < _slots.count) {
    id slot = _slots[handle];
    if (slot != [NSNull null]) {
      VMCESHandleEntry *entry = (VMCESHandleEntry *)slot;
      if (entry.type == type) payload = entry.payload;
    }
  }
  [_lock unlock];
  return payload;
}

- (uint32_t)typeForHandle:(uint32_t)handle {
  if (handle == 0) return vmces_htEmpty;
  [_lock lock];
  uint32_t type = vmces_htEmpty;
  if (handle < _slots.count) {
    id slot = _slots[handle];
    if (slot != [NSNull null]) {
      type = ((VMCESHandleEntry *)slot).type;
    }
  }
  [_lock unlock];
  return type;
}

- (uint32_t)findHandleWithType:(uint32_t)type
                      matching:(BOOL (^)(id payload))matcher {
  if (!matcher) return 0;
  [_lock lock];
  uint32_t found = 0;
  for (NSUInteger index = 1; index < _slots.count; index++) {
    id slot = _slots[index];
    if (slot == [NSNull null]) continue;
    VMCESHandleEntry *entry = (VMCESHandleEntry *)slot;
    if (entry.type != type) continue;
    if (matcher(entry.payload)) {
      entry.refCount++;
      found = (uint32_t)index;
      break;
    }
  }
  [_lock unlock];
  return found;
}

- (BOOL)retainHandle:(uint32_t)handle {
  if (handle == 0) return NO;
  [_lock lock];
  BOOL ok = NO;
  if (handle < _slots.count) {
    id slot = _slots[handle];
    if (slot != [NSNull null]) {
      ((VMCESHandleEntry *)slot).refCount++;
      ok = YES;
    }
  }
  [_lock unlock];
  return ok;
}

- (void)closeHandle:(uint32_t)handle {
  if (handle == 0) return;
  [_lock lock];
  if (handle < _slots.count) {
    id slot = _slots[handle];
    if (slot != [NSNull null]) {
      VMCESHandleEntry *entry = (VMCESHandleEntry *)slot;
      if (entry.refCount > 1) {
        entry.refCount--;
      } else {
        entry.payload = nil;
        _slots[handle] = [NSNull null];
      }
    }
  }
  [_lock unlock];
}

- (void)reset {
  [_lock lock];
  [_slots removeAllObjects];
  [_slots addObject:[NSNull null]];
  [_lock unlock];
}

- (NSUInteger)activeCount {
  [_lock lock];
  NSUInteger count = 0;
  for (NSUInteger index = 1; index < _slots.count; index++) {
    if (_slots[index] != [NSNull null]) count++;
  }
  [_lock unlock];
  return count;
}

@end
