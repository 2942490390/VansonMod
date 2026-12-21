#import <Foundation/Foundation.h>

#import "../VMSkillDefinition.h"
#import "../VMSkillRegistry.h"
#import "../VMToolRegistry.h"

static NSInteger VMLocateInteger(id raw) {
  if ([raw isKindOfClass:[NSNumber class]]) return [(NSNumber *)raw integerValue];
  if ([raw isKindOfClass:[NSString class]]) return [(NSString *)raw integerValue];
  return 0;
}

static NSDictionary *VMLocateRefine(NSDictionary *item, NSString *type) {
  NSString *address = [item[@"address"] isKindOfClass:[NSString class]] ? item[@"address"] : @"";
  if (address.length == 0) return @{@"address" : @"", @"stable" : @NO, @"reason" : @"missing_address"};

  NSError *error = nil;
  NSDictionary *args = @{@"address" : address, @"type" : type ?: @"u32"};
  id first = [[VMToolRegistry shared] callTool:@"read_mem" args:args error:&error];
  [NSThread sleepForTimeInterval:0.05];
  id second = [[VMToolRegistry shared] callTool:@"read_mem" args:args error:&error];

  id firstKey = [first isKindOfClass:[NSDictionary class]] ? (first[@"hex"] ?: first[@"value"]) : nil;
  id secondKey = [second isKindOfClass:[NSDictionary class]] ? (second[@"hex"] ?: second[@"value"]) : nil;
  BOOL stable = firstKey != nil && [firstKey isEqual:secondKey];

  return @{@"address" : address,
           @"value" : item[@"value"] ?: @"",
           @"type" : item[@"type"] ?: (type ?: @"u32"),
           @"hex" : [second isKindOfClass:[NSDictionary class]] ? (second[@"hex"] ?: @"") : @"",
           @"stable" : @(stable)};
}

static NSDictionary *VMLocateTargetExecute(NSDictionary *input) {
  id value = input[@"value"];
  if (!value) return @{@"error" : @"value is required"};
  NSString *type = [input[@"type"] isKindOfClass:[NSString class]] ? input[@"type"] : @"u32";
  NSString *condition = [input[@"condition"] isKindOfClass:[NSString class]] ? input[@"condition"] : @"eq";

  NSError *error = nil;
  NSDictionary *searchArgs = @{@"value" : value, @"type" : type, @"condition" : condition};
  id search = [[VMToolRegistry shared] callTool:@"search" args:searchArgs error:&error];
  if (![search isKindOfClass:[NSDictionary class]]) {
    return @{@"error" : error.localizedDescription ?: @"search failed"};
  }

  NSInteger limit = VMLocateInteger(input[@"limit"]);
  if (limit <= 0) limit = 10;
  if (limit > 20) limit = 20;
  id page = [[VMToolRegistry shared] callTool:@"search_results" args:@{@"limit" : @(limit)} error:&error];
  if (![page isKindOfClass:[NSDictionary class]]) {
    return @{@"error" : error.localizedDescription ?: @"search_results failed"};
  }

  NSArray *items = [page[@"items"] isKindOfClass:[NSArray class]] ? page[@"items"] : @[];
  NSMutableArray<NSDictionary *> *addresses = [NSMutableArray arrayWithCapacity:items.count];
  NSUInteger stableCount = 0;
  for (id item in items) {
    if (![item isKindOfClass:[NSDictionary class]]) continue;
    NSDictionary *refined = VMLocateRefine(item, type);
    if ([refined[@"stable"] boolValue]) stableCount += 1;
    [addresses addObject:refined];
  }

  return @{@"count" : search[@"count"] ?: @0,
           @"total" : page[@"total"] ?: @0,
           @"returned" : @(addresses.count),
           @"stable_count" : @(stableCount),
           @"type" : type,
           @"condition" : condition,
           @"addresses" : addresses,
           @"degraded" : @NO};
}

static NSDictionary *VMLocateTargetDegrade(NSString *skill) {
  return @{@"degraded" : @YES, @"reason" : @"requires_jailbreak", @"skill" : skill ?: @""};
}

void VMRegisterLocateTargetSkill(VMSkillRegistry *registry) {
  VMSkillDefinition *skill = [[VMSkillDefinition alloc] init];
  skill.name = @"locate_target";
  skill.desc = @"按搜索值定位目标，返回地址列表并做双读稳定性校验";
  skill.inputSchema = @{
    @"type" : @"object",
    @"properties" : @{
      @"value" : @{@"type" : @[ @"string", @"number" ], @"description" : @"搜索值"},
      @"type" : @{@"type" : @"string", @"default" : @"u32"},
      @"condition" : @{@"type" : @"string", @"default" : @"eq"},
      @"limit" : @{@"type" : @"integer", @"minimum" : @1, @"maximum" : @20, @"default" : @10},
    },
    @"required" : @[ @"value" ],
    @"additionalProperties" : @NO,
  };
  skill.budget = @{@"wpSlots" : @0, @"bvrSlots" : @0, @"timeoutMs" : @30000};
  skill.mode = @"full";
  skill.run = ^id(NSDictionary *input, VMBudget *budget) {
    return VMLocateTargetExecute(input);
  };
  skill.degrade = ^id(NSDictionary *input) {
    return VMLocateTargetDegrade(@"locate_target");
  };
  [registry registerSkill:skill];
}
