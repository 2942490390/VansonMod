#import <Foundation/Foundation.h>
#include <mach/mach.h>

NS_ASSUME_NONNULL_BEGIN

/// Phase 1 · 薄适配层错误域。
/// 现有引擎只用 BOOL / nil / 占位字符串表达失败，本层统一收敛为 NSError。
extern NSString *const VMCoreAdapterErrorDomain;

typedef NS_ENUM(NSInteger, VMCoreAdapterErrorCode) {
  VMCoreAdapterErrorNotAttached = 1,      // VMMemoryEngine.targetTask == MACH_PORT_NULL
  VMCoreAdapterErrorInvalidArgument = 2,  // 参数无法映射到引擎签名
  VMCoreAdapterErrorEngineFailure = 3,    // 引擎返回 NO / nil / -1
  VMCoreAdapterErrorTimeout = 4,          // 异步搜索或指针链超时
  VMCoreAdapterErrorUnsupported = 5,      // 现有引擎无此能力（如 ne/ge/le、hex 搜索）
  VMCoreAdapterErrorNotFound = 6,         // 目标槽位/地址不存在
};

/// 现有引擎的统一包装层：参数提取 -> 调 VMMemoryEngine / VMDebugEngine -> 格式化 NSDictionary。
/// 本类不含任何业务逻辑（不做 Slot 记账、不做摘要化、不做权限判断）。
/// 所有方法返回的字典均为 JSON 友好类型（NSString / NSNumber / NSArray / NSDictionary）。
@interface VMCoreAdapter : NSObject

+ (instancetype)shared;

#pragma mark - 内存读写

/// type 支持：i8/i16/i32/i64、u8/u16/u32/u64、f32/float、f64/double、str/string、hex[:N]（默认 16 字节）。
- (nullable NSDictionary *)readMemWithAddress:(uint64_t)addr
                                         type:(NSString *)type
                                        error:(NSError **)err;

/// 原始字节读取（CE 适配器使用）；内部经 _engineQueue 串行，失败返回 nil。
- (nullable NSData *)readRawMemoryAt:(uint64_t)addr
                              length:(NSUInteger)length
                               error:(NSError **)err;

/// value 可为 NSNumber 或 NSString；type 同 readMem（含 hex，写入走 writeRawData）。
- (nullable NSDictionary *)writeMemWithAddress:(uint64_t)addr
                                          type:(NSString *)type
                                         value:(id)value
                                         error:(NSError **)err;

/// 原始字节写入（CE 适配器使用）；内部经 _engineQueue 串行。调用方负责写入闸门。
- (nullable NSDictionary *)writeRawMemory:(NSData *)data
                                toAddress:(uint64_t)addr
                                    error:(NSError **)err;

#pragma mark - 搜索

/// condition 支持：eq / range / gt / lt / inc / dec / chg / unchanged。
/// 现有引擎语义：eq、range 可在“无结果”时新建搜索；gt/lt/inc/dec/chg/unchanged 必须已有结果集（等价 UI 的“再次搜索”）。
/// ne / ge / le 在引擎中无对应 FilterMode，返回 Unsupported。
- (nullable NSDictionary *)searchWithValue:(id)value
                                      type:(NSString *)type
                                 condition:(NSString *)cond
                                     error:(NSError **)err;

/// 返回当前结果集的前 limit 条（limit 上限 500，默认 50）。结果集由引擎落盘，逐条随机读。
- (nullable NSDictionary *)getSearchResultsWithLimit:(int)limit error:(NSError **)err;

#pragma mark - 指针链

/// 内部会调用 takeGlobalSnapshotObjC（全局快照，耗时且占内存）并在完成后 clearSnapshot。
/// depth 映射 autoSearchPointerChainObjCEx 的 maxLevels（1..8）。
- (nullable NSDictionary *)pointerChainFrom:(uint64_t)addr depth:(int)depth error:(NSError **)err;

#pragma mark - 反汇编

/// count 为总条数（1..64），内部以 countBefore:0 countAfter:count-1 调用。
- (nullable NSDictionary *)disasmAt:(uint64_t)pc count:(int)count error:(NSError **)err;

/// 反汇编模块内 RVA 起始的 N 条 ARM64 指令。
- (nullable NSDictionary *)disasmRVAWithModule:(NSString *)module
                                        offset:(uint64_t)offset
                                         count:(int)count
                                         error:(NSError **)err;

/// 读取模块内 RVA 的十六进制字节（length 1..4096）。
- (nullable NSDictionary *)readRVAWithModule:(NSString *)module
                                      offset:(uint64_t)offset
                                      length:(int)length
                                       error:(NSError **)err;

/// RVA 补丁（非越狱环境返回 Unsupported，不触达引擎写入）。
- (nullable NSDictionary *)patchRVAWithModule:(NSString *)module
                                       offset:(uint64_t)offset
                                     patchHex:(NSString *)patchHex
                                       error:(NSError **)err;

/// 地址符号化：返回 "Module + 0xOFFSET"。
- (nullable NSDictionary *)symbolicateAddress:(uint64_t)addr error:(NSError **)err;

/// 地址所属模块（module / base / offset）。
- (nullable NSDictionary *)moduleForAddress:(uint64_t)addr error:(NSError **)err;

#pragma mark - 硬件断点

/// mode 支持：w / r / rw，可带字节宽度后缀，如 "w:8"（宽度 1/2/4/8，默认 4）。
/// 引擎只有 DBGWVR（4 槽），首次调用会自动 attach 异常端口。
- (nullable NSDictionary *)setWatchpointAt:(uint64_t)addr mode:(NSString *)mode error:(NSError **)err;

/// 按地址清除观察点；地址未占用时返回 NotFound。
- (nullable NSDictionary *)clearWatchpointAt:(uint64_t)addr error:(NSError **)err;

/// 增量拉取命中：cursor 为上一次返回的 cursor（首次传 0）。
/// 单次最多返回 200 条；命中在生产侧已按“同槽同 PC 同地址 80ms”去重。
- (nullable NSDictionary *)getWatchpointHitsWithCursor:(int)cursor error:(NSError **)err;

#pragma mark - 环境与进程

/// 返回 attached / pid / jailbroken / watchpoint_available / exception_channel / wvr 槽位 / rva_allowed 等。
- (nullable NSDictionary *)probeEnvWithError:(NSError **)err;

/// 返回 dyld 全量模块（name / base / end / size）。
- (nullable NSDictionary *)listModulesWithError:(NSError **)err;

/// 系统进程列表；元素字段：pid(NSNumber) / name / path / bundle_id。
- (NSArray<NSDictionary *> *)listProcessesWithError:(NSError **)err;

/// 附加进程：会先拆掉旧的观察点会话，再 attachToPid:。
- (nullable NSDictionary *)attachProcessWithPID:(pid_t)pid error:(NSError **)err;

/// 分离：拆观察点 + 清空 targetTask/targetPid。引擎无独立 detach，task port 由下次 attach 时释放。
- (nullable NSDictionary *)detachProcessWithError:(NSError **)err;

#pragma mark - 脚本执行

/// JavaScriptCore 脚本执行（同步桥接）；非越狱环境返回 Unsupported。
- (nullable NSDictionary *)executeScript:(NSString *)script error:(NSError **)err;

@end

NS_ASSUME_NONNULL_END
