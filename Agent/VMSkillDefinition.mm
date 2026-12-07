#import "VMSkillDefinition.h"

@implementation VMSkillDefinition

- (NSString *)description {
  return [NSString stringWithFormat:@"<VMSkillDefinition %@ mode=%@>", self.name, self.mode];
}

@end
