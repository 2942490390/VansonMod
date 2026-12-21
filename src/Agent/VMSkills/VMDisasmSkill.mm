#import <Foundation/Foundation.h>

#import "../VMSkillDefinition.h"
#import "../VMSkillRegistry.h"
#import "../VMToolRegistry.h"

#include <stdlib.h>

static NSInteger VMDisasmInteger(id raw) {
  if ([raw isKindOfClass:[NSNumber class]]) return [(NSNumber *)raw integerValue];
  if ([raw isKindOfClass:[NSString class]]) return [(NSString *)raw integerValue];
  return 0;
}

static uint64_t VMDisasmAddress(id raw) {
  if ([raw isKindOfClass:[NSNumber class]]) return [(NSNumber *)raw unsignedLongLongValue];
  if (![raw isKindOfClass:[NSString class]]) return 0;
  return strtoull([(NSString *)raw UTF8String], NULL, 0);
}

static NSString *VMDisasmModuleName(NSArray *modules, uint64_t address) {
  for (id item in modules) {
    if (![item isKindOfClass:[NSDictionary class]]) continue;
    NSDictionary *module = item;
    const char *baseText = [module[@"base"] UTF8String];
    const char *endText = [module[@"end"] UTF8String];
    uint64_t base = baseText ? strtoull(baseText, NULL, 0) : 0;
    uint64_t end = endText ? strtoull(endText, NULL, 0) : 0;
    if (base != 0 && address >= base && address < end) return module[@"name"] ?: @"";
  }
  return @"";
}

static NSString *VMDisasmTarget(NSDictionary *input) {
  id value = input[@"address"];
  if (![value isKindOfClass:[NSString class]] && ![value isKindOfClass:[NSNumber class]]) value = input[@"pc"];
  if (![value isKindOfClass:[NSString class]] && ![value isKindOfClass:[NSNumber class]]) {
    id hit = input[@"hit"];
    if ([hit isKindOfClass:[NSDictionary class]]) value = ((NSDictionary *)hit)[@"pc"];
  }
  if ([value isKindOfClass:[NSNumber class]]) {
    return [NSString stringWithFormat:@"0x%llx", [(NSNumber *)value unsignedLongLongValue]];
  }
  return [value isKindOfClass:[NSString class]] ? value : nil;
}

static NSDictionary *VMDisasmExecute(NSDictionary *input) {
  NSString *target = VMDisasmTarget(input);
  uint64_t address = VMDisasmAddress(target);
  if (address == 0) return @{@"error" : @"address or pc is required"};
  NSInteger count = VMDisasmInteger(input[@"count"]);
  if (count <= 0) count = 8;
  if (count > 64) count = 64;

  NSError *error = nil;
  id disasm = [[VMToolRegistry shared] callTool:@"disasm"
                                           args:@{@"address" : target, @"count" : @(count)}
                                          error:&error];
  if (![disasm isKindOfClass:[NSDictionary class]]) {
    return @{@"error" : error.localizedDescription ?: @"disasm failed"};
  }
  id modulesResult = [[VMToolRegistry shared] callTool:@"list_modules" args:@{} error:&error];
  NSArray *modules = [modulesResult isKindOfClass:[NSDictionary class]] &&
                             [modulesResult[@"modules"] isKindOfClass:[NSArray class]]
                         ? modulesResult[@"modules"]
                         : @[];

  NSArray *lines = [disasm[@"lines"] isKindOfClass:[NSArray class]] ? disasm[@"lines"] : @[];
  NSString *module = [disasm[@"module"] isKindOfClass:[NSString class]] ? disasm[@"module"] : @"";
  if (module.length == 0) module = VMDisasmModuleName(modules, address);

  BOOL allResolved = lines.count > 0;
  for (id line in lines) {
    if (![line isKindOfClass:[NSDictionary class]]) continue;
    NSString *mnemonic = line[@"mnemonic"] ?: @"";
    if ([mnemonic containsString:@"???"]) allResolved = NO;
  }
  NSString *confidence = @"unknown";
  if (module.length > 0 && allResolved) {
    confidence = @"observed";
  } else if (module.length > 0) {
    confidence = @"inferred";
  }

  return @{@"address" : target ?: @"",
           @"count" : @(lines.count),
           @"module" : module,
           @"module_offset" : disasm[@"module_offset"] ?: @"",
           @"lines" : lines,
           @"confidence" : confidence,
           @"evidence" : @[ @{@"source" : @"disasm", @"line_count" : @(lines.count)},
                            @{@"source" : @"list_modules", @"module_count" : @(modules.count)} ],
           @"degraded" : @NO};
}

void VMRegisterDisasmSkill(VMSkillRegistry *registry) {
  VMSkillDefinition *skill = [[VMSkillDefinition alloc] init];
  skill.name = @"disasm";
  skill.desc = @"反汇编指定地址或命中 PC，并结合模块列表标注归属与置信度";
  skill.inputSchema = @{
    @"type" : @"object",
    @"properties" : @{
      @"address" : @{@"type" : @[ @"string", @"integer" ], @"description" : @"起始地址"},
      @"pc" : @{@"type" : @[ @"string", @"integer" ], @"description" : @"命中 PC（address 缺省时使用）"},
      @"count" : @{@"type" : @"integer", @"minimum" : @1, @"maximum" : @64, @"default" : @8},
    },
    @"additionalProperties" : @NO,
  };
  skill.budget = @{@"wpSlots" : @0, @"bvrSlots" : @0, @"timeoutMs" : @8000};
  skill.mode = @"full";
  skill.run = ^id(NSDictionary *input, VMBudget *budget) {
    return VMDisasmExecute(input);
  };
  skill.degrade = ^id(NSDictionary *input) {
    return @{@"degraded" : @YES, @"reason" : @"requires_jailbreak", @"skill" : @"disasm"};
  };
  [registry registerSkill:skill];
}
