#import <Foundation/Foundation.h>

#import "../VMSkillDefinition.h"
#import "../VMSkillRegistry.h"
#import "../VMToolRegistry.h"

static NSDictionary *VMProbeEnvExecute(void) {
  NSError *error = nil;
  id environment = [[VMToolRegistry shared] callTool:@"probe_env" args:@{} error:&error];
  if (![environment isKindOfClass:[NSDictionary class]]) {
    return @{@"error" : error.localizedDescription ?: @"probe_env failed"};
  }
  NSMutableDictionary *result = [environment mutableCopy];
  BOOL jailbroken = [environment[@"jailbroken"] boolValue];
  BOOL watchpoint = [environment[@"watchpoint_available"] boolValue];
  result[@"environment"] = jailbroken ? @"jailbroken" : @"non_jailbroken";
  result[@"half_jailbreak"] = [NSNull null];
  result[@"breakpoint_capability"] = watchpoint ? @"dbgwvr" : @"snapshot_diff_only";
  result[@"probe_notes"] = @[
    @"half_jailbreak 现有探测无法区分，返回 null 表示 unknown",
    @"exception_channel 在未 attach 时为 unverified",
  ];
  return result;
}

static NSDictionary *VMProbeEnvDegrade(void) {
  NSMutableDictionary *result = [VMProbeEnvExecute() mutableCopy];
  result[@"degraded"] = @YES;
  result[@"degrade_reason"] = @"non_jailbreak_environment";
  return result;
}

void VMRegisterProbeEnvSkill(VMSkillRegistry *registry) {
  VMSkillDefinition *skill = [[VMSkillDefinition alloc] init];
  skill.name = @"probe_env";
  skill.desc = @"探测运行环境：越狱状态、观察点能力、槽位与搜索范围";
  skill.inputSchema = @{@"type" : @"object", @"properties" : @{}, @"additionalProperties" : @NO};
  skill.budget = @{@"wpSlots" : @0, @"bvrSlots" : @0, @"timeoutMs" : @5000};
  skill.mode = @"full";
  skill.run = ^id(NSDictionary *input, VMBudget *budget) {
    return VMProbeEnvExecute();
  };
  skill.degrade = ^id(NSDictionary *input) {
    return VMProbeEnvDegrade();
  };
  [registry registerSkill:skill];
}
