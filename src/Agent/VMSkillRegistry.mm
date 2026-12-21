#import "VMSkillRegistry.h"

#import "VMBudget.h"
#import "VMAuditLog.h"
#import "VMSkillDefinition.h"
#import "VMToolRegistry.h"

NSString *const VMSkillRegistryErrorDomain = @"com.vanson.mod.agent.skillregistry";

extern void VMRegisterProbeEnvSkill(VMSkillRegistry *registry);
extern void VMRegisterLocateTargetSkill(VMSkillRegistry *registry);
extern void VMRegisterTraceWriteSkill(VMSkillRegistry *registry);
extern void VMRegisterDisasmSkill(VMSkillRegistry *registry);
extern void VMRegisterPtrAuditSkill(VMSkillRegistry *registry);
extern void VMRegisterVerifySkill(VMSkillRegistry *registry);
extern void VMRegisterSolidifySkill(VMSkillRegistry *registry);

static NSError *VMSkillError(VMSkillRegistryErrorCode code, NSString *message) {
  return [NSError errorWithDomain:VMSkillRegistryErrorDomain
                             code:code
                         userInfo:@{NSLocalizedDescriptionKey : message ?: @"skill error"}];
}

@interface VMSkillRegistry ()

- (nullable VMSkillDefinition *)vm_skillNamed:(NSString *)name;
- (BOOL)vm_isFullMode;
- (BOOL)vm_skillRunsWithoutJailbreak:(VMSkillDefinition *)skill;
- (nullable id)vm_invokeSkill:(VMSkillDefinition *)skill
                         full:(BOOL)full
                      payload:(NSDictionary *)payload
                       budget:(nullable VMBudget *)budget
                        error:(NSError **)err;

@end

@implementation VMSkillRegistry {
  NSMutableDictionary<NSString *, VMSkillDefinition *> *_skills;
  NSLock *_lock;
  BOOL _environmentKnown;
  BOOL _jailbroken;
}

+ (instancetype)shared {
  static VMSkillRegistry *instance;
  static dispatch_once_t onceToken;
  dispatch_once(&onceToken, ^{
    instance = [[VMSkillRegistry alloc] init];
  });
  return instance;
}

+ (void)setup {
  static dispatch_once_t onceToken;
  dispatch_once(&onceToken, ^{
    VMSkillRegistry *registry = [VMSkillRegistry shared];
    VMRegisterProbeEnvSkill(registry);
    VMRegisterLocateTargetSkill(registry);
    VMRegisterTraceWriteSkill(registry);
    VMRegisterDisasmSkill(registry);
    VMRegisterPtrAuditSkill(registry);
    VMRegisterVerifySkill(registry);
    VMRegisterSolidifySkill(registry);
  });
}

- (instancetype)init {
  self = [super init];
  if (self) {
    _skills = [NSMutableDictionary dictionary];
    _lock = [[NSLock alloc] init];
  }
  return self;
}

- (void)registerSkill:(VMSkillDefinition *)skill {
  if (skill.name.length == 0) return;
  [_lock lock];
  _skills[skill.name] = skill;
  [_lock unlock];
}

- (NSArray<NSDictionary *> *)listSkills {
  [VMSkillRegistry setup];
  NSDictionary<NSString *, VMSkillDefinition *> *snapshot;
  [_lock lock];
  snapshot = [_skills copy];
  [_lock unlock];

  NSArray<NSString *> *names = [snapshot.allKeys sortedArrayUsingSelector:@selector(compare:)];
  NSMutableArray<NSDictionary *> *items = [NSMutableArray arrayWithCapacity:names.count];
  for (NSString *name in names) {
    VMSkillDefinition *skill = snapshot[name];
    [items addObject:@{@"name" : skill.name,
                       @"description" : skill.desc ?: @"",
                       @"input_schema" : skill.inputSchema ?: @{},
                       @"budget" : skill.budget ?: @{},
                       @"mode" : skill.mode ?: @"full"}];
  }
  return items;
}

- (id)runSkill:(NSString *)name
         input:(NSDictionary *)input
        budget:(VMBudget *)budget
         error:(NSError **)err {
  [VMSkillRegistry setup];
  if (name.length == 0) {
    if (err) *err = VMSkillError(VMSkillRegistryErrorUnknownSkill, @"skill name is empty");
    return nil;
  }
  VMSkillDefinition *skill = [self vm_skillNamed:name];
  if (!skill) {
    if (err) {
      *err = VMSkillError(VMSkillRegistryErrorUnknownSkill,
                          [NSString stringWithFormat:@"skill '%@' is not registered", name]);
    }
    return nil;
  }

  NSDictionary *payload = input ?: @{};
  BOOL full = [self vm_isFullMode] || [self vm_skillRunsWithoutJailbreak:skill];
  NSString *previousSkill = [VMAuditLog currentSkill];
  [VMAuditLog setCurrentSkill:skill.name];
  id result = nil;
  @try {
    result = [self vm_invokeSkill:skill full:full payload:payload budget:budget error:err];
  } @finally {
    [VMAuditLog setCurrentSkill:previousSkill];
  }
  return result;
}

- (id)vm_invokeSkill:(VMSkillDefinition *)skill
                full:(BOOL)full
             payload:(NSDictionary *)payload
              budget:(VMBudget *)budget
               error:(NSError **)err {
  if (full) {
    if (!skill.run) {
      if (err) *err = VMSkillError(VMSkillRegistryErrorUnsupported,
                                   [NSString stringWithFormat:@"skill '%@' has no run block", skill.name]);
      return nil;
    }
    id result = skill.run(payload, budget ?: [VMBudget defaultBudget]);
    if (!result && err) {
      *err = VMSkillError(VMSkillRegistryErrorRunFailed,
                          [NSString stringWithFormat:@"skill '%@' returned no result", skill.name]);
    }
    return result;
  }
  if (!skill.degrade) {
    if (err) *err = VMSkillError(VMSkillRegistryErrorUnsupported,
                                 [NSString stringWithFormat:@"skill '%@' has no degrade block", skill.name]);
    return nil;
  }
  id result = skill.degrade(payload);
  if (!result && err) {
    *err = VMSkillError(VMSkillRegistryErrorRunFailed,
                        [NSString stringWithFormat:@"skill '%@' returned no result", skill.name]);
  }
  return result;
}

- (VMSkillDefinition *)vm_skillNamed:(NSString *)name {
  [_lock lock];
  VMSkillDefinition *skill = _skills[name];
  [_lock unlock];
  return skill;
}

/// 纯读取/聚合类技能不要求越狱环境。
- (BOOL)vm_skillRunsWithoutJailbreak:(VMSkillDefinition *)skill {
  return [skill.name isEqualToString:@"locate_target"] || [skill.name isEqualToString:@"verify"];
}

- (BOOL)vm_isFullMode {
  [_lock lock];
  BOOL known = _environmentKnown;
  BOOL jailbroken = _jailbroken;
  [_lock unlock];
  if (known) return jailbroken;

  [VMToolRegistry setup];
  NSError *error = nil;
  id environment = [[VMToolRegistry shared] callTool:@"probe_env" args:@{} error:&error];
  BOOL detected = [environment isKindOfClass:[NSDictionary class]] ? [environment[@"jailbroken"] boolValue] : NO;

  [_lock lock];
  _environmentKnown = YES;
  _jailbroken = detected;
  [_lock unlock];
  return detected;
}

@end
