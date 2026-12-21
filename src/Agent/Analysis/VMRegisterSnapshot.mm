#import "VMRegisterSnapshot.h"

#include <mach/mach.h>
#include <mach/mach_types.h>
#include <mach/thread_act.h>
#include <mach/thread_status.h>
#include <string.h>

NSString *const VMRegisterSnapshotErrorDomain = @"com.vanson.mod.agent.registersnapshot";

static NSError *VMREGError(VMRegisterSnapshotErrorCode code, NSString *message) {
  return [NSError errorWithDomain:VMRegisterSnapshotErrorDomain
                             code:code
                         userInfo:@{NSLocalizedDescriptionKey : message ?: @"register snapshot error"}];
}

@implementation VMRegisterSnapshot

+ (nullable NSDictionary *)snapshotWithTask:(mach_port_t)task
                                threadIndex:(NSInteger)threadIndex
                                      error:(NSError **)err {
  if (task == MACH_PORT_NULL) {
    if (err) *err = VMREGError(VMRegisterSnapshotErrorNotAttached, @"no process attached");
    return nil;
  }
  if (threadIndex < 0) {
    if (err) *err = VMREGError(VMRegisterSnapshotErrorInvalidArgument, @"threadIndex must be >= 0");
    return nil;
  }

  thread_act_array_t threads = NULL;
  mach_msg_type_number_t threadCount = 0;
  kern_return_t kr = task_threads(task, &threads, &threadCount);
  if (kr != KERN_SUCCESS || threads == NULL) {
    if (threads != NULL && threadCount > 0) {
      for (mach_msg_type_number_t i = 0; i < threadCount; i++) {
        mach_port_deallocate(mach_task_self(), threads[i]);
      }
      vm_deallocate(mach_task_self(), (vm_address_t)threads, threadCount * sizeof(thread_act_t));
    }
    if (err) {
      *err = VMREGError(VMRegisterSnapshotErrorEngineFailure,
                        [NSString stringWithFormat:@"task_threads failed (kr=%d)", kr]);
    }
    return nil;
  }

  NSDictionary *result = nil;
  NSError *failure = nil;
  if (threadIndex < 0 || (uint64_t)threadIndex >= (uint64_t)threadCount) {
    failure = VMREGError(VMRegisterSnapshotErrorNotFound,
                         [NSString stringWithFormat:@"threadIndex %ld out of range (thread_count=%u)",
                                                    (long)threadIndex, threadCount]);
  } else {
    arm_thread_state64_t state;
    memset(&state, 0, sizeof(state));
    mach_msg_type_number_t stateCount = ARM_THREAD_STATE64_COUNT;
    kr = thread_get_state(threads[(mach_msg_type_number_t)threadIndex], ARM_THREAD_STATE64,
                          (thread_state_t)&state, &stateCount);
    if (kr != KERN_SUCCESS) {
      failure = VMREGError(VMRegisterSnapshotErrorEngineFailure,
                           [NSString stringWithFormat:@"thread_get_state failed for thread %ld (kr=%d)",
                                                      (long)threadIndex, kr]);
    } else {
      NSMutableDictionary<NSString *, NSNumber *> *registers = [NSMutableDictionary dictionaryWithCapacity:33];
      for (int i = 0; i <= 28; i++) {
        registers[[NSString stringWithFormat:@"x%d", i]] = @(state.__x[i]);
      }
      registers[@"fp"] = @(state.__fp);
      registers[@"lr"] = @(arm_thread_state64_get_lr(state));
      registers[@"sp"] = @(state.__sp);
      registers[@"pc"] = @(arm_thread_state64_get_pc(state));
      result = @{
        @"thread_index" : @(threadIndex),
        @"thread_count" : @((unsigned int)threadCount),
        @"arch" : @"arm64",
        @"registers" : [registers copy],
      };
    }
  }

  // 无论成功与否，统一释放 task_threads 返回的线程端口与数组。
  for (mach_msg_type_number_t i = 0; i < threadCount; i++) {
    mach_port_deallocate(mach_task_self(), threads[i]);
  }
  vm_deallocate(mach_task_self(), (vm_address_t)threads, threadCount * sizeof(thread_act_t));

  if (failure) {
    if (err) *err = failure;
    return nil;
  }
  return result;
}

@end
