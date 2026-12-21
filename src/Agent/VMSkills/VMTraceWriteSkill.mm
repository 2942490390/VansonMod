#import <Foundation/Foundation.h>

#import "../VMBudget.h"
#import "../VMSkillDefinition.h"
#import "../VMSkillRegistry.h"
#import "../VMToolRegistry.h"

static NSInteger VMTraceInteger(id raw) {
  if ([raw isKindOfClass:[NSNumber class]]) return [(NSNumber *)raw integerValue];
  if ([raw isKindOfClass:[NSString class]]) return [(NSString *)raw integerValue];
  return 0;
}

static NSString *VMTraceAddressString(id raw) {
  if ([raw isKindOfClass:[NSString class]]) return raw;
  if ([raw isKindOfClass:[NSNumber class]]) {
    return [NSString stringWithFormat:@"0x%llx", [(NSNumber *)raw unsignedLongLongValue]];
  }
  return nil;
}

/// 命中归因：优先走 disasm Skill（带置信度），失败时回退到 disasm 工具。
static NSDictionary *VMTraceAnnotatePC(NSString *pc, NSString *module, VMBudget *budget) {
  NSError *error = nil;
  id skillResult = [[VMSkillRegistry shared] runSkill:@"disasm"
                                                 input:@{@"pc" : pc, @"count" : @8}
                                                budget:budget
                                                 error:&error];
  NSArray *lines = nil;
  NSString *confidence = @"unknown";
  NSString *resolvedModule = module ?: @"";

  if ([skillResult isKindOfClass:[NSDictionary class]] &&
      [skillResult[@"lines"] isKindOfClass:[NSArray class]]) {
    lines = skillResult[@"lines"];
    confidence = skillResult[@"confidence"] ?: @"unknown";
    NSString *name = skillResult[@"module"];
    if ([name isKindOfClass:[NSString class]] && name.length > 0) resolvedModule = name;
  } else {
    error = nil;
    id fallback = [[VMToolRegistry shared] callTool:@"disasm"
                                               args:@{@"address" : pc, @"count" : @8}
                                              error:&error];
    if ([fallback isKindOfClass:[NSDictionary class]]) {
      lines = [fallback[@"lines"] isKindOfClass:[NSArray class]] ? fallback[@"lines"] : @[];
      NSString *name = fallback[@"module"];
      if ([name isKindOfClass:[NSString class]] && name.length > 0) resolvedModule = name;
      confidence = lines.count > 0 ? @"inferred" : @"unknown";
    }
  }

  NSString *mnemonic = @"";
  for (NSDictionary *line in lines) {
    if ([line[@"is_pc"] boolValue]) {
      mnemonic = line[@"mnemonic"] ?: @"";
      break;
    }
  }
  return @{@"pc" : pc ?: @"",
           @"module" : resolvedModule ?: @"",
           @"mnemonic" : mnemonic,
           @"confidence" : confidence};
}

static NSArray<NSDictionary *> *VMTraceAnnotate(NSArray *hits, VMBudget *budget) {
  NSMutableArray<NSDictionary *> *annotated = [NSMutableArray array];
  NSMutableSet<NSString *> *seen = [NSMutableSet set];
  for (id item in hits) {
    if (![item isKindOfClass:[NSDictionary class]]) continue;
    NSString *pc = ((NSDictionary *)item)[@"pc"];
    if (![pc isKindOfClass:[NSString class]] || [seen containsObject:pc]) continue;
    [seen addObject:pc];
    if (annotated.count >= 3) break;
    [annotated addObject:VMTraceAnnotatePC(pc, ((NSDictionary *)item)[@"module"], budget)];
  }
  return annotated;
}

/// 下断点 + 轮询命中；不负责清理（由外层 @finally 保证）。
static NSDictionary *VMTraceCollect(NSString *address, NSString *mode, NSInteger timeoutMs, VMBudget *budget) {
  NSError *error = nil;
  id watchpoint = [[VMToolRegistry shared] callTool:@"watchpoint_set"
                                               args:@{@"address" : address, @"mode" : mode}
                                              error:&error];
  if (![watchpoint isKindOfClass:[NSDictionary class]]) {
    return @{@"error" : error.localizedDescription ?: @"watchpoint_set failed",
             @"hits" : @[],
             @"annotated" : @[],
             @"degraded" : @NO};
  }

  NSMutableArray *hits = [NSMutableArray array];
  NSInteger cursor = 0;
  NSTimeInterval deadline = [NSDate timeIntervalSinceReferenceDate] + timeoutMs / 1000.0;
  while ([NSDate timeIntervalSinceReferenceDate] < deadline && hits.count < 20) {
    id page = [[VMToolRegistry shared] callTool:@"watchpoint_hits"
                                          args:@{@"cursor" : @(cursor)}
                                         error:&error];
    if ([page isKindOfClass:[NSDictionary class]]) {
      cursor = (NSInteger)VMTraceInteger(page[@"cursor"]);
      NSArray *pageHits = [page[@"hits"] isKindOfClass:[NSArray class]] ? page[@"hits"] : @[];
      [hits addObjectsFromArray:pageHits];
    }
    if (hits.count == 0) [NSThread sleepForTimeInterval:0.2];
  }

  return @{@"address" : address,
           @"mode" : mode,
           @"slot" : watchpoint[@"slot"] ?: @0,
           @"hits" : hits,
           @"hit_count" : @(hits.count),
           @"annotated" : VMTraceAnnotate(hits, budget),
           @"timeout" : @(hits.count == 0),
           @"degraded" : @NO};
}

static NSDictionary *VMTraceWriteExecute(NSDictionary *input, VMBudget *budget) {
  NSString *address = VMTraceAddressString(input[@"address"]);
  if (address.length == 0) return @{@"error" : @"address is required"};
  NSString *mode = [input[@"mode"] isKindOfClass:[NSString class]] ? input[@"mode"] : @"w";
  NSInteger timeoutMs = VMTraceInteger(input[@"timeout_ms"]);
  if (timeoutMs <= 0) timeoutMs = 5000;
  if (timeoutMs > 15000) timeoutMs = 15000;

  NSError *slotError = nil;
  if (![budget allocateWatchSlotWithError:&slotError]) {
    return @{@"error" : slotError.localizedDescription ?: @"no watchpoint slot available",
             @"hits" : @[],
             @"annotated" : @[],
             @"degraded" : @NO,
             @"slot_released" : @NO};
  }

  NSDictionary *collected = nil;
  @try {
    collected = VMTraceCollect(address, mode, timeoutMs, budget);
  } @catch (NSException *exception) {
    collected = @{@"error" : exception.reason ?: @"trace_write failed",
                  @"hits" : @[],
                  @"annotated" : @[],
                  @"degraded" : @NO};
  } @finally {
    NSError *clearError = nil;
    [[VMToolRegistry shared] callTool:@"watchpoint_clear" args:@{@"address" : address} error:&clearError];
    [budget releaseWatchSlot];
  }

  NSMutableDictionary *result = [collected mutableCopy];
  result[@"slot_released"] = @YES;
  return result;
}

static NSDictionary *VMTraceWriteDegrade(NSDictionary *input) {
  NSString *address = VMTraceAddressString(input[@"address"]);
  if (address.length == 0) {
    return @{@"degraded" : @YES, @"reason" : @"requires_jailbreak", @"error" : @"address is required"};
  }
  NSInteger samples = VMTraceInteger(input[@"samples"]);
  if (samples <= 0) samples = 5;
  if (samples > 20) samples = 20;
  NSInteger intervalMs = VMTraceInteger(input[@"interval_ms"]);
  if (intervalMs <= 0) intervalMs = 150;
  if (intervalMs < 50) intervalMs = 50;
  if (intervalMs > 2000) intervalMs = 2000;

  NSMutableArray<NSDictionary *> *captured = [NSMutableArray array];
  NSMutableSet<NSString *> *distinct = [NSMutableSet set];
  for (NSInteger index = 0; index < samples; index++) {
    NSError *error = nil;
    id read = [[VMToolRegistry shared] callTool:@"read_mem"
                                          args:@{@"address" : address, @"type" : @"u64"}
                                         error:&error];
    if ([read isKindOfClass:[NSDictionary class]]) {
      NSString *hex = read[@"hex"] ?: @"";
      NSString *value = read[@"value"] ?: @"";
      [captured addObject:@{@"index" : @(index), @"value" : value, @"hex" : hex}];
      [distinct addObject:(hex.length ? hex : value)];
    }
    if (index + 1 < samples) [NSThread sleepForTimeInterval:intervalMs / 1000.0];
  }

  return @{@"degraded" : @YES,
           @"reason" : @"requires_jailbreak",
           @"mode" : @"snapshot_diff",
           @"address" : address,
           @"samples" : captured,
           @"sample_count" : @(samples),
           @"interval_ms" : @(intervalMs),
           @"changed" : @(distinct.count > 1),
           @"pc" : [NSNull null],
           @"callstack" : [NSNull null],
           @"note" : @"非越狱环境无法获得写入指令与调用栈，仅提供值变化采样"};
}

void VMRegisterTraceWriteSkill(VMSkillRegistry *registry) {
  VMSkillDefinition *skill = [[VMSkillDefinition alloc] init];
  skill.name = @"trace_write";
  skill.desc = @"对目标地址下写观察点，轮询命中并自动调用 disasm Skill 归因（槽位由 SlotAllocator 管理）";
  skill.inputSchema = @{
    @"type" : @"object",
    @"properties" : @{
      @"address" : @{@"type" : @[ @"string", @"integer" ], @"description" : @"被观察地址"},
      @"mode" : @{@"type" : @"string", @"default" : @"w", @"pattern" : @"^[rw]{1,2}(:[1248])?$"},
      @"timeout_ms" : @{@"type" : @"integer", @"minimum" : @500, @"maximum" : @15000, @"default" : @5000},
      @"samples" : @{@"type" : @"integer", @"minimum" : @1, @"maximum" : @20,
                     @"description" : @"仅降级模式使用：采样次数，默认 5"},
      @"interval_ms" : @{@"type" : @"integer", @"minimum" : @50, @"maximum" : @2000,
                         @"description" : @"仅降级模式使用：采样间隔，默认 150ms"},
    },
    @"required" : @[ @"address" ],
    @"additionalProperties" : @NO,
  };
  skill.budget = @{@"wpSlots" : @1, @"bvrSlots" : @0, @"timeoutMs" : @15000};
  skill.mode = @"full";
  skill.run = ^id(NSDictionary *input, VMBudget *budget) {
    return VMTraceWriteExecute(input, budget);
  };
  skill.degrade = ^id(NSDictionary *input) {
    return VMTraceWriteDegrade(input);
  };
  [registry registerSkill:skill];
}
