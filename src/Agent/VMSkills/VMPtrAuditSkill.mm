#import <Foundation/Foundation.h>

#import "../VMSkillDefinition.h"
#import "../VMSkillRegistry.h"
#import "../VMToolRegistry.h"

#include <stdlib.h>

static uint64_t VMPtrParseU64(id raw) {
  if ([raw isKindOfClass:[NSNumber class]]) return [(NSNumber *)raw unsignedLongLongValue];
  if (![raw isKindOfClass:[NSString class]]) return 0;
  return strtoull([(NSString *)raw UTF8String], NULL, 0);
}

static NSString *VMPtrHex(uint64_t value) {
  return [NSString stringWithFormat:@"0x%llx", (unsigned long long)value];
}

static NSInteger VMPtrInteger(id raw) {
  if ([raw isKindOfClass:[NSNumber class]]) return [(NSNumber *)raw integerValue];
  if ([raw isKindOfClass:[NSString class]]) return [(NSString *)raw integerValue];
  return 0;
}

static uint64_t VMPtrModuleBase(NSArray *modules, NSString *name) {
  for (id item in modules) {
    if (![item isKindOfClass:[NSDictionary class]]) continue;
    NSDictionary *module = item;
    if (![module[@"name"] isEqual:name]) continue;
    return VMPtrParseU64(module[@"base"]);
  }
  return 0;
}

static NSDictionary *VMValidateChain(NSDictionary *chain, NSArray *modules, uint64_t target) {
  BOOL isStatic = [chain[@"type"] isEqual:@"static"];
  uint64_t base = 0;
  if (isStatic) {
    uint64_t moduleBase = VMPtrModuleBase(modules, chain[@"module"]);
    if (moduleBase == 0) return @{@"valid" : @NO, @"reason" : @"module_not_found", @"steps" : @[]};
    base = moduleBase + VMPtrParseU64(chain[@"base_offset"]);
  } else {
    base = VMPtrParseU64(chain[@"base_offset"]);
  }
  if (base == 0) return @{@"valid" : @NO, @"reason" : @"base_unresolved", @"steps" : @[]};

  NSMutableArray<NSDictionary *> *steps = [NSMutableArray array];
  uint64_t current = base;
  NSArray *offsets = [chain[@"offsets"] isKindOfClass:[NSArray class]] ? chain[@"offsets"] : @[];
  for (id rawOffset in offsets) {
    NSError *error = nil;
    id read = [[VMToolRegistry shared] callTool:@"read_mem"
                                          args:@{@"address" : VMPtrHex(current), @"type" : @"u64"}
                                         error:&error];
    if (![read isKindOfClass:[NSDictionary class]]) {
      return @{@"valid" : @NO, @"reason" : @"read_failed", @"steps" : steps};
    }
    uint64_t value = VMPtrParseU64(read[@"value"]);
    uint64_t pointer = value & 0xFFFFFFFFFFFFULL;
    int64_t offset = (int64_t)VMPtrInteger(rawOffset);
    uint64_t next = (uint64_t)((int64_t)pointer + offset);
    [steps addObject:@{@"address" : VMPtrHex(current),
                       @"value" : VMPtrHex(value),
                       @"offset" : VMPtrHex((uint64_t)offset),
                       @"next" : VMPtrHex(next)}];
    current = next;
  }

  BOOL valid = (current == target);
  return @{@"valid" : @(valid),
           @"resolved" : VMPtrHex(current),
           @"reason" : valid ? @"resolved_to_target" : @"resolved_mismatch",
           @"steps" : steps};
}

static NSDictionary *VMPtrAuditExecute(NSDictionary *input) {
  uint64_t target = VMPtrParseU64(input[@"address"]);
  if (target == 0) return @{@"error" : @"address is required"};
  NSInteger depth = VMPtrInteger(input[@"depth"]);
  if (depth <= 0) depth = 3;
  if (depth > 8) depth = 8;

  NSError *error = nil;
  id chainResult = [[VMToolRegistry shared] callTool:@"pointer_chain"
                                                args:@{@"address" : input[@"address"], @"depth" : @(depth)}
                                               error:&error];
  if (![chainResult isKindOfClass:[NSDictionary class]]) {
    return @{@"error" : error.localizedDescription ?: @"pointer_chain failed"};
  }
  id modulesResult = [[VMToolRegistry shared] callTool:@"list_modules" args:@{} error:&error];
  NSArray *modules = [modulesResult isKindOfClass:[NSDictionary class]] &&
                             [modulesResult[@"modules"] isKindOfClass:[NSArray class]]
                         ? modulesResult[@"modules"]
                         : @[];

  NSArray *chains = [chainResult[@"chains"] isKindOfClass:[NSArray class]] ? chainResult[@"chains"] : @[];
  NSMutableArray<NSDictionary *> *audited = [NSMutableArray array];
  NSUInteger validCount = 0;
  for (id item in chains) {
    if (![item isKindOfClass:[NSDictionary class]] || audited.count >= 3) break;
    NSMutableDictionary *merged = [item mutableCopy];
    [merged addEntriesFromDictionary:VMValidateChain(item, modules, target)];
    if ([merged[@"valid"] boolValue]) validCount += 1;
    [audited addObject:merged];
  }

  NSString *confidence = @"unknown";
  if (validCount > 0) {
    confidence = @"observed";
  } else if (audited.count > 0) {
    confidence = @"inferred";
  }

  return @{@"target" : VMPtrHex(target),
           @"depth" : @(depth),
           @"chain_count" : chainResult[@"chain_count"] ?: @0,
           @"checked" : @(audited.count),
           @"valid_count" : @(validCount),
           @"chains" : audited,
           @"confidence" : confidence,
           @"degraded" : @NO};
}

void VMRegisterPtrAuditSkill(VMSkillRegistry *registry) {
  VMSkillDefinition *skill = [[VMSkillDefinition alloc] init];
  skill.name = @"ptr_audit";
  skill.desc = @"对目标地址做指针链审计：生成候选链并逐级回读校验是否命中目标";
  skill.inputSchema = @{
    @"type" : @"object",
    @"properties" : @{
      @"address" : @{@"type" : @[ @"string", @"integer" ], @"description" : @"目标地址"},
      @"depth" : @{@"type" : @"integer", @"minimum" : @1, @"maximum" : @8, @"default" : @3},
    },
    @"required" : @[ @"address" ],
    @"additionalProperties" : @NO,
  };
  skill.budget = @{@"wpSlots" : @0, @"bvrSlots" : @0, @"timeoutMs" : @120000};
  skill.mode = @"full";
  skill.run = ^id(NSDictionary *input, VMBudget *budget) {
    return VMPtrAuditExecute(input);
  };
  skill.degrade = ^id(NSDictionary *input) {
    return @{@"degraded" : @YES, @"reason" : @"requires_jailbreak", @"skill" : @"ptr_audit"};
  };
  [registry registerSkill:skill];
}
