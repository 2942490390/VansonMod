#import <Foundation/Foundation.h>

#import "../VMSkillDefinition.h"
#import "../VMSkillRegistry.h"

static NSInteger VMVerifyRank(NSString *confidence) {
  if ([confidence isEqual:@"observed"]) return 2;
  if ([confidence isEqual:@"inferred"]) return 1;
  return 0;
}

static NSString *VMVerifyName(NSInteger rank) {
  if (rank >= 2) return @"observed";
  if (rank == 1) return @"inferred";
  return @"unknown";
}

static void VMVerifyAdd(NSMutableArray<NSDictionary *> *evidence,
                        NSInteger *weakest,
                        NSString *source,
                        NSString *confidence,
                        NSDictionary *detail) {
  NSString *name = [confidence isKindOfClass:[NSString class]] ? confidence : @"unknown";
  *weakest = MIN(*weakest, VMVerifyRank(name));
  [evidence addObject:@{@"source" : source ?: @"unknown",
                        @"confidence" : name,
                        @"detail" : detail ?: @{}}];
}

static void VMVerifyAddTrace(NSMutableArray<NSDictionary *> *evidence,
                             NSInteger *weakest,
                             NSDictionary *trace) {
  NSInteger hitCount = [trace[@"hit_count"] integerValue];
  NSInteger annotatedCount = [(NSArray *)trace[@"annotated"] count];
  BOOL degraded = [trace[@"degraded"] boolValue];
  BOOL changed = [trace[@"changed"] boolValue];

  NSString *confidence = @"unknown";
  if (degraded) {
    confidence = changed ? @"inferred" : @"unknown";
  } else if (hitCount > 0 && annotatedCount > 0) {
    confidence = @"observed";
  } else if (hitCount > 0) {
    confidence = @"inferred";
  }
  VMVerifyAdd(evidence, weakest, @"trace_write", confidence,
              @{@"hit_count" : @(hitCount),
                @"annotated_count" : @(annotatedCount),
                @"degraded" : @(degraded)});
}

static void VMVerifyAddDisasm(NSMutableArray<NSDictionary *> *evidence,
                              NSInteger *weakest,
                              NSDictionary *disasm) {
  NSInteger lineCount = [(NSArray *)disasm[@"lines"] count];
  VMVerifyAdd(evidence, weakest, @"disasm", disasm[@"confidence"],
              @{@"module" : disasm[@"module"] ?: @"",
                @"address" : disasm[@"address"] ?: @"",
                @"line_count" : @(lineCount)});
}

static void VMVerifyAddPtrAudit(NSMutableArray<NSDictionary *> *evidence,
                                NSInteger *weakest,
                                NSDictionary *audit) {
  VMVerifyAdd(evidence, weakest, @"ptr_audit", audit[@"confidence"],
              @{@"valid_count" : audit[@"valid_count"] ?: @0,
                @"checked" : audit[@"checked"] ?: @0});
}

static NSString *VMVerifyAction(NSString *confidence) {
  if ([confidence isEqual:@"observed"]) {
    return @"可进入 solidify 固化；固化前复核命中指令与指针链有效性";
  }
  if ([confidence isEqual:@"inferred"]) {
    return @"建议补做一次 trace_write 或 ptr_audit，再决定是否固化";
  }
  return @"证据不足，禁止固化；重新定位或跟踪后重试";
}

static NSDictionary *VMVerifyExecute(NSDictionary *input) {
  NSMutableArray<NSDictionary *> *evidence = [NSMutableArray array];
  NSInteger weakest = 2;

  if ([input[@"trace_write"] isKindOfClass:[NSDictionary class]]) {
    VMVerifyAddTrace(evidence, &weakest, input[@"trace_write"]);
  }
  if ([input[@"disasm"] isKindOfClass:[NSDictionary class]]) {
    VMVerifyAddDisasm(evidence, &weakest, input[@"disasm"]);
  }
  if ([input[@"ptr_audit"] isKindOfClass:[NSDictionary class]]) {
    VMVerifyAddPtrAudit(evidence, &weakest, input[@"ptr_audit"]);
  }
  if ([input[@"evidence"] isKindOfClass:[NSArray class]]) {
    for (id item in input[@"evidence"]) {
      if (![item isKindOfClass:[NSDictionary class]]) continue;
      NSDictionary *entry = item;
      NSString *source = [entry[@"source"] isKindOfClass:[NSString class]] ? entry[@"source"] : @"unknown";
      VMVerifyAdd(evidence, &weakest, source, entry[@"confidence"], entry[@"detail"]);
    }
  }

  NSString *overall = evidence.count > 0 ? VMVerifyName(weakest) : @"unknown";
  NSString *conclusion = evidence.count > 0
                             ? [NSString stringWithFormat:@"基于 %lu 条证据，整体置信度 %@",
                                                          (unsigned long)evidence.count, overall]
                             : @"缺少可验证证据，结论按 unknown 输出";

  return @{@"confidence" : overall,
           @"evidence" : evidence,
           @"evidence_count" : @(evidence.count),
           @"conclusion" : conclusion,
           @"recommended_action" : VMVerifyAction(overall),
           @"degraded" : @NO};
}

void VMRegisterVerifySkill(VMSkillRegistry *registry) {
  VMSkillDefinition *skill = [[VMSkillDefinition alloc] init];
  skill.name = @"verify";
  skill.desc = @"汇总 trace_write / disasm / ptr_audit 结果，按最弱证据给出置信度与建议动作";
  skill.inputSchema = @{
    @"type" : @"object",
    @"properties" : @{
      @"trace_write" : @{@"type" : @"object", @"description" : @"trace_write Skill 的返回值"},
      @"disasm" : @{@"type" : @"object", @"description" : @"disasm Skill 的返回值"},
      @"ptr_audit" : @{@"type" : @"object", @"description" : @"ptr_audit Skill 的返回值"},
      @"evidence" : @{@"type" : @"array",
                      @"description" : @"额外证据，元素为 {source, confidence, detail}"},
    },
    @"additionalProperties" : @NO,
  };
  skill.budget = @{@"wpSlots" : @0, @"bvrSlots" : @0, @"timeoutMs" : @1000};
  skill.mode = @"full";
  skill.run = ^id(NSDictionary *input, VMBudget *budget) {
    return VMVerifyExecute(input);
  };
  skill.degrade = ^id(NSDictionary *input) {
    return @{@"degraded" : @YES, @"reason" : @"requires_jailbreak", @"skill" : @"verify"};
  };
  [registry registerSkill:skill];
}
