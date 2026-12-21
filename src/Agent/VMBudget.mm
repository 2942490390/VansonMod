#import "VMBudget.h"

NSString *const VMBudgetErrorDomain = @"com.vanson.mod.agent.budget";

static NSError *VMBudgetError(NSString *message) {
  return [NSError errorWithDomain:VMBudgetErrorDomain
                             code:VMBudgetErrorExhausted
                         userInfo:@{NSLocalizedDescriptionKey : message ?: @"budget exhausted"}];
}

@implementation VMBudget

+ (instancetype)defaultBudget {
  VMBudget *budget = [[VMBudget alloc] init];
  budget.maxTurns = 30;
  budget.maxSearches = 3;
  budget.maxAttaches = 1;
  budget.wpSlotsTotal = 4;
  budget.bvrSlotsTotal = 6;
  return budget;
}

- (NSInteger)wpSlotsAvailable {
  NSInteger available = self.wpSlotsTotal - _wpSlotsUsed;
  return available > 0 ? available : 0;
}

#pragma mark - SlotAllocator

- (BOOL)canAllocateWatchSlot {
  return self.wpSlotsAvailable > 0;
}

- (BOOL)allocateWatchSlotWithError:(NSError **)err {
  if (![self canAllocateWatchSlot]) {
    if (err) {
      *err = VMBudgetError([NSString stringWithFormat:@"watchpoint slots exhausted (%ld/%ld)",
                                                       (long)_wpSlotsUsed, (long)self.wpSlotsTotal]);
    }
    return NO;
  }
  _wpSlotsUsed += 1;
  return YES;
}

- (void)releaseWatchSlot {
  if (_wpSlotsUsed > 0) _wpSlotsUsed -= 1;
}

- (BOOL)isExhausted {
  return _turnsUsed >= self.maxTurns;
}

- (BOOL)consumeTurn:(NSError **)err {
  if (_turnsUsed >= self.maxTurns) {
    if (err) *err = VMBudgetError([NSString stringWithFormat:@"turn budget exhausted (%ld)", (long)self.maxTurns]);
    return NO;
  }
  _turnsUsed += 1;
  return YES;
}

- (BOOL)consumeTool:(NSString *)toolName error:(NSError **)err {
  if ([toolName isEqualToString:@"search"]) {
    if (_searchesUsed >= self.maxSearches) {
      if (err) *err = VMBudgetError([NSString stringWithFormat:@"search budget exhausted (%ld)", (long)self.maxSearches]);
      return NO;
    }
    _searchesUsed += 1;
    return YES;
  }
  if ([toolName isEqualToString:@"attach"]) {
    if (_attachesUsed >= self.maxAttaches) {
      if (err) *err = VMBudgetError([NSString stringWithFormat:@"attach budget exhausted (%ld)", (long)self.maxAttaches]);
      return NO;
    }
    _attachesUsed += 1;
    return YES;
  }
  if ([toolName isEqualToString:@"watchpoint_set"]) {
    return [self allocateWatchSlotWithError:err];
  }
  return YES;
}

- (void)releaseTool:(NSString *)toolName {
  if ([toolName isEqualToString:@"watchpoint_clear"]) {
    [self releaseWatchSlot];
    return;
  }
  if ([toolName isEqualToString:@"detach"]) {
    _wpSlotsUsed = 0;
  }
}

- (NSDictionary *)snapshot {
  return @{@"max_turns" : @(self.maxTurns),
           @"turns_used" : @(self.turnsUsed),
           @"max_searches" : @(self.maxSearches),
           @"searches_used" : @(self.searchesUsed),
           @"max_attaches" : @(self.maxAttaches),
           @"attaches_used" : @(self.attachesUsed),
           @"wp_slots_total" : @(self.wpSlotsTotal),
           @"wp_slots_used" : @(self.wpSlotsUsed),
           @"wp_slots_available" : @(self.wpSlotsAvailable),
           @"bvr_slots_total" : @(self.bvrSlotsTotal),
           @"bvr_slots_used" : @(self.bvrSlotsUsed)};
}

@end
