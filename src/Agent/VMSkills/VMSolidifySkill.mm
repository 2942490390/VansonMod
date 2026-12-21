#import <Foundation/Foundation.h>

#import "../VMSkillDefinition.h"
#import "../VMSkillRegistry.h"
#import "../VMReportStore.h"

static NSDictionary *VMSolidifyPointerPayload(id chains) {
  if (![chains isKindOfClass:[NSArray class]] || [chains count] == 0) return nil;
  NSMutableArray<NSDictionary *> *entries = [NSMutableArray array];
  for (id item in chains) {
    if (![item isKindOfClass:[NSDictionary class]] || entries.count >= 5) continue;
    NSDictionary *chain = item;
    [entries addObject:@{@"module" : chain[@"module"] ?: @"",
                         @"base_offset" : chain[@"base_offset"] ?: @"",
                         @"offsets" : chain[@"offsets"] ?: @[],
                         @"type" : chain[@"type"] ?: @"unknown"}];
  }
  if (entries.count == 0) return nil;
  return @{@"type" : @"pointer_chain", @"entries" : entries};
}

static NSDictionary *VMSolidifySignaturePayload(NSDictionary *input) {
  NSString *signature = [input[@"signature"] isKindOfClass:[NSString class]] ? input[@"signature"] : nil;
  if (signature.length == 0) return nil;
  return @{@"type" : @"signature",
           @"signature" : signature,
           @"module" : input[@"module"] ?: @"",
           @"offset" : input[@"offset"] ?: @0};
}

static NSDictionary *VMSolidifyRulePayload(NSDictionary *input) {
  NSString *description = [input[@"description"] isKindOfClass:[NSString class]] ? input[@"description"] : nil;
  if (description.length == 0) return nil;
  return @{@"type" : @"rule_anchor", @"description" : description};
}

static NSDictionary *VMSolidifyExecute(NSDictionary *input) {
  NSString *kind = [input[@"kind"] isKindOfClass:[NSString class]] ? input[@"kind"] : @"rule";
  NSDictionary *payload = nil;
  if ([kind isEqual:@"pointer"]) {
    payload = VMSolidifyPointerPayload(input[@"chains"]);
  } else if ([kind isEqual:@"signature"]) {
    payload = VMSolidifySignaturePayload(input);
  } else if ([kind isEqual:@"rule"]) {
    payload = VMSolidifyRulePayload(input);
  } else {
    return @{@"error" : [NSString stringWithFormat:@"unsupported kind: %@", kind]};
  }
  if (!payload) return @{@"error" : [NSString stringWithFormat:@"invalid payload for kind: %@", kind]};

  NSError *storeError = nil;
  NSString *handle = [[VMReportStore shared] putReport:payload
                                                 type:@"solidify"
                                                  ttl:0
                                         handlePrefix:@"vm://solidify/"
                                                error:&storeError];
  if (handle.length == 0) {
    return @{@"error" : storeError.localizedDescription ?: @"failed to persist solidify payload"};
  }
  return @{@"kind" : kind,
           @"payload" : payload,
           @"handle" : handle,
           @"steps" : @[ @"校验 payload 完整性",
                          @"已写入 VMReportStore，可凭 handle 复查",
                          @"Phase 6 之后可编译为插件（引擎暂无 PluginBuilder）" ],
           @"requires" : @[],
           @"degraded" : @NO};
}

void VMRegisterSolidifySkill(VMSkillRegistry *registry) {
  VMSkillDefinition *skill = [[VMSkillDefinition alloc] init];
  skill.name = @"solidify";
  skill.desc = @"把已验证结果整理成可复用的固化方案（指针链/特征码/规则锚点描述）";
  skill.inputSchema = @{
    @"type" : @"object",
    @"properties" : @{
      @"kind" : @{@"type" : @"string", @"enum" : @[ @"pointer", @"signature", @"rule" ], @"default" : @"rule"},
      @"chains" : @{@"type" : @"array", @"description" : @"kind=pointer 时使用，ptr_audit 输出的 chains"},
      @"signature" : @{@"type" : @"string", @"description" : @"kind=signature 时使用"},
      @"module" : @{@"type" : @"string"},
      @"offset" : @{@"type" : @[ @"string", @"integer" ]},
      @"description" : @{@"type" : @"string", @"description" : @"kind=rule 时使用"},
    },
    @"required" : @[ @"kind" ],
    @"additionalProperties" : @NO,
  };
  skill.budget = @{@"wpSlots" : @0, @"bvrSlots" : @0, @"timeoutMs" : @1000};
  skill.mode = @"full";
  skill.run = ^id(NSDictionary *input, VMBudget *budget) {
    return VMSolidifyExecute(input);
  };
  skill.degrade = ^id(NSDictionary *input) {
    return @{@"degraded" : @YES, @"reason" : @"requires_jailbreak", @"skill" : @"solidify"};
  };
  [registry registerSkill:skill];
}
