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
  VMCoreAdapterErrorStuck = 7,            // 受控脚本线程在取消宽限后仍未退出（stuck，需等旧线程结束或重启 App）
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

/// 精确搜索（Pro search_memory_exact）：refine=YES 时在现有结果集上筛选，NO 时强制新建搜索。
- (nullable NSDictionary *)searchExactWithValue:(NSString *)value
                                            type:(NSString *)type
                                          refine:(BOOL)refine
                                           error:(NSError **)err;

/// 返回当前结果集的前 limit 条（limit 上限 500，默认 50）。结果集由引擎落盘，逐条随机读。
- (nullable NSDictionary *)getSearchResultsWithLimit:(int)limit error:(NSError **)err;

/// 分页读取当前结果集（支持 offset 与可选 dataType 展示；limit 上限 500）。
- (nullable NSDictionary *)getSearchResultsWithOffset:(NSUInteger)offset
                                               limit:(NSUInteger)limit
                                            dataType:(nullable NSString *)typeName
                                               error:(NSError **)err;

/// 清空当前搜索结果会话（等价引擎 clearSession + 清 fast fuzzy 快照）。
- (nullable NSDictionary *)clearSearchWithError:(NSError **)err;

/// 在现有结果集附近搜索匹配值（range 为字节范围）。
- (nullable NSDictionary *)searchNearbyWithValue:(NSString *)value
                                            type:(NSString *)type
                                           range:(uint64_t)range
                                           error:(NSError **)err;

/// 模糊搜索（action: init / changed / unchanged / increased / decreased）。
- (nullable NSDictionary *)fuzzySearchWithAction:(NSString *)action
                                            type:(NSString *)type
                                           error:(NSError **)err;

/// 特征码扫描（pattern 支持 ?? 通配符；module 为空时全局扫描；offset 为结果相对偏移）。
- (nullable NSDictionary *)searchSignatureWithPattern:(NSString *)pattern
                                                module:(nullable NSString *)moduleName
                                                offset:(NSUInteger)offset
                                              dataType:(nullable NSString *)typeName
                                                 error:(NSError **)err;

#pragma mark - 指针链

/// 内部会调用 takeGlobalSnapshotObjC（全局快照，耗时且占内存）并在完成后 clearSnapshot。
/// depth 映射 autoSearchPointerChainObjCEx 的 maxLevels（1..8）。
- (nullable NSDictionary *)pointerChainFrom:(uint64_t)addr depth:(int)depth error:(NSError **)err;

/// 扩展指针链搜索（Pro search_pointer_chains）：支持 maxDepth/maxOffset/maxResults/moduleName 锚定。
- (nullable NSDictionary *)searchPointerChainsWithTargetAddress:(uint64_t)target
                                                        maxDepth:(int)maxDepth
                                                       maxOffset:(uint32_t)maxOffset
                                                      maxResults:(NSUInteger)maxResults
                                                      moduleName:(nullable NSString *)moduleName
                                                           error:(NSError **)err;

/// 解析并读取指针链最终值（moduleName/baseAddress + offsets；dataType 默认 I32）。
- (nullable NSDictionary *)resolvePointerChainWithModule:(nullable NSString *)moduleName
                                             baseAddress:(nullable NSString *)baseAddress
                                                 offsets:(NSArray *)offsets
                                                dataType:(nullable NSString *)typeName
                                                   error:(NSError **)err;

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

/// 保存 RVA 补丁元数据到 Toolbox（VMRVAPatch + saveRVAPatches），可选立即应用。
/// 非越狱/巨魔环境：applyNow=YES 返回 Unsupported 且不触达 mach_vm_protect；applyNow=NO 仍允许保存元数据。
- (nullable NSDictionary *)saveRVAPatchWithModule:(NSString *)moduleName
                                           offset:(uint64_t)offset
                                         patchHex:(NSString *)patchHex
                                      originalHex:(nullable NSString *)originalHex
                                             note:(NSString *)note
                                         applyNow:(BOOL)applyNow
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

/// 按硬件槽位清除观察点（0..maxSlots-1；槽位未占用时返回 NotFound）。
- (nullable NSDictionary *)clearWatchpointAtSlot:(NSInteger)slot error:(NSError **)err;

/// 增量拉取命中：cursor 为上一次返回的 cursor（首次传 0）。
/// 单次最多返回 200 条；命中在生产侧已按“同槽同 PC 同地址 80ms”去重。
- (nullable NSDictionary *)getWatchpointHitsWithCursor:(int)cursor error:(NSError **)err;

/// 清除全部数据观察点（不改变目标进程内存）。
- (nullable NSDictionary *)clearAllWatchpointsWithError:(NSError **)err;

#pragma mark - 环境与进程

/// 返回 attached / pid / jailbroken / watchpoint_available / exception_channel / wvr 槽位 / rva_allowed 等。
- (nullable NSDictionary *)probeEnvWithError:(NSError **)err;

/// Pro get_process_context：当前附加目标、主模块基址、搜索命中数、锁数量等。
- (nullable NSDictionary *)processContextWithError:(NSError **)err;

/// 按模块名解析基址（NSNumber uint64）；未附加或找不到返回 nil/NotFound。
- (nullable NSNumber *)moduleBaseAddressForModule:(NSString *)moduleName error:(NSError **)err;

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

#pragma mark - 锁定

/// 通过现有 VMLockEngine 锁定地址为常量值（不改引擎；主线程执行 UIApplication 相关逻辑）。
- (nullable NSDictionary *)lockMemoryValueAt:(uint64_t)address
                                       value:(NSString *)value
                                        type:(NSString *)type
                                        note:(nullable NSString *)note
                                       error:(NSError **)err;

#pragma mark - P11 第二批：代码分析 / 寄存器 / 完整性 / 框架检测

/// ARM64 汇编（独立编码器，不改引擎）。
- (nullable NSDictionary *)assembleARM64:(NSString *)asmSource error:(NSError **)err;

/// 分析 ARM64 函数 prologue / calls / branches / string xrefs。
- (nullable NSDictionary *)analyzeARM64FunctionAtAddress:(uint64_t)address
                                         maxInstructions:(NSUInteger)maxInstructions
                                                   error:(NSError **)err;

/// 在模块内查找字符串并扫描 ADRP+ADD/LDR 交叉引用。
- (nullable NSDictionary *)findStringXrefs:(NSString *)needle
                                 moduleName:(nullable NSString *)moduleName
                                      error:(NSError **)err;

/// 扫描模块函数入口（优先 LC_FUNCTION_STARTS，缺失时 prologue 回退）。
- (nullable NSDictionary *)scanFunctionsInModule:(nullable NSString *)moduleName
                                        maxCount:(NSUInteger)maxCount
                                           error:(NSError **)err;

/// 读取指定线程的 ARM64 寄存器快照（越狱环境；调用前由上层做非越狱拦截）。
- (nullable NSDictionary *)readRegisterSnapshotForThread:(NSInteger)threadIndex
                                                   error:(NSError **)err;

/// 只读进程完整性审计（禁止调用 AuditCore snapshot/restore）。
- (nullable NSDictionary *)auditProcessIntegrityWithTextDiff:(BOOL)checkTextDiff
                                                   moduleName:(nullable NSString *)moduleName
                                                        error:(NSError **)err;

/// 运行时框架指纹检测（排除系统 JavaScriptCore 误报）。
- (nullable NSDictionary *)detectFrameworksWithError:(NSError **)err;

#pragma mark - P11 Toolbox 6

/// 聚合当前目标 App 的 Toolbox 项（category: all/lock/rva/pointer/signature/script/dylib）。
- (nullable NSDictionary *)listToolboxItemsWithCategory:(nullable NSString *)category
                                                   query:(nullable NSString *)query
                                                   error:(NSError **)err;

/// 保存指针链到 Toolbox（仅元数据持久化，不写目标内存）。
- (nullable NSDictionary *)savePointerChainWithModule:(NSString *)moduleName
                                         baseOffsetHex:(NSString *)baseOffsetHex
                                              offsets:(NSArray *)offsets
                                             dataType:(nullable NSString *)dataType
                                                 note:(NSString *)note
                                            lockValue:(nullable NSString *)lockValue
                                                error:(NSError **)err;

/// 保存 AOB 签名到 Toolbox（仅模型/文件持久化）。
- (nullable NSDictionary *)saveSignaturePatchWithSignature:(NSString *)signature
                                                      note:(NSString *)note
                                                moduleName:(nullable NSString *)moduleName
                                                    offset:(NSInteger)offset
                                                  dataType:(nullable NSString *)dataType
                                                     error:(NSError **)err;

/// 保存 .vmsc 脚本到 Toolbox（与 UI 相同的 Documents/VansonMod/Script 目录与 JSON 格式）。
- (nullable NSDictionary *)saveScriptWithCode:(NSString *)code
                                         note:(NSString *)note
                                        error:(NSError **)err;

/// 管理 Toolbox 项：action=delete|update|toggle|apply|restore；enabled 仅在 toggle 时使用（nil 表示翻转）。
- (nullable NSDictionary *)manageToolboxItemWithAction:(NSString *)action
                                              category:(NSString *)category
                                             matchNote:(nullable NSString *)matchNote
                                               newNote:(nullable NSString *)newNote
                                                 value:(nullable NSString *)value
                                               enabled:(nullable NSNumber *)enabled
                                                 error:(NSError **)err;

#pragma mark - P11 批次 4：bundle 脚本 / ObjC 运行时 / 受控脚本执行

/// 目标进程可执行文件路径（proc_pidpath）；未附加返回 NotAttached。
- (nullable NSString *)targetExecutablePathWithError:(NSError **)err;

/// 当前附加目标 task port（只读；未附加返回 MACH_PORT_NULL）。
- (mach_port_t)targetTaskPort;

/// 扫描目标 App bundle 内嵌文本脚本（只读、有界：深度/文件数/单文件大小/总读取量/返回数量）。
- (nullable NSDictionary *)searchBundleScriptsWithKeyword:(NSString *)keyword
                                                extension:(nullable NSString *)extension
                                                    limit:(NSUInteger)limit
                                                    error:(NSError **)err;

/// 远端 Objective-C 类搜索（只读解析 __objc_classlist；moduleName 为空时扫描 app 作用域模块）。
- (nullable NSDictionary *)objcSearchClassesWithKeyword:(NSString *)keyword
                                             moduleName:(nullable NSString *)moduleName
                                                  limit:(NSUInteger)limit
                                                  error:(NSError **)err;

/// 远端 Objective-C 类检视（方法/协议/ivar；findInstances=YES 时有界扫描可写内存中的实例）。
- (nullable NSDictionary *)objcInspectClassNamed:(NSString *)className
                                      moduleName:(nullable NSString *)moduleName
                                   findInstances:(BOOL)findInstances
                                   maxInstances:(NSUInteger)maxInstances
                                           error:(NSError **)err;

/// 受控执行 JS 脚本（code 为空时按 match_note 解析 Toolbox 脚本；非越狱 Unsupported；协作式取消 + 最长 30s 上限）。
- (nullable NSDictionary *)runScriptWithCode:(nullable NSString *)code
                                   matchNote:(nullable NSString *)matchNote
                                       error:(NSError **)err;

/// 请求停止当前受控脚本（非越狱 Unsupported；越狱无运行脚本返回 stopped=NO / was_running=NO）。
- (nullable NSDictionary *)stopRunningScriptWithError:(NSError **)err;

#pragma mark - P11 批次 5：Swift 类型元数据

/// 搜索 Swift nominal types（__swift5_types；默认 .app/ 作用域 ≤32 模块，非法 descriptor 跳过并计数）。
- (nullable NSDictionary *)swiftSearchTypesWithKeyword:(NSString *)keyword
                                            moduleName:(nullable NSString *)moduleName
                                                 limit:(NSUInteger)limit
                                                 error:(NSError **)err;

/// 检视 Swift 类型（字段来自 __swift5_fieldmd/__swift5_reflstr；无法可靠解析时 fields=[] + partial + note）。
- (nullable NSDictionary *)swiftInspectTypeNamed:(NSString *)typeName
                                      moduleName:(nullable NSString *)moduleName
                                           error:(NSError **)err;

#pragma mark - P11 批次 6：IL2CPP metadata

/// 搜索 Unity IL2CPP global-metadata.dat 中 class/method/field 符号（只读、metadata-only）。
- (nullable NSDictionary *)il2cppSearchSymbolsWithKeyword:(NSString *)keyword
                                                     kind:(nullable NSString *)kind
                                                    limit:(NSUInteger)limit
                                                    error:(NSError **)err;

/// 检视 IL2CPP 类；findInstances=YES 时返回降级对象（instances=[] + unsupported=YES + note），不做内存扫描。
- (nullable NSDictionary *)il2cppInspectClassNamed:(NSString *)className
                                     findInstances:(BOOL)findInstances
                                     maxInstances:(NSUInteger)maxInstances
                                            error:(NSError **)err;

#pragma mark - P11 批次 7：UE GObjects

/// 搜索 Unreal Engine GObjects 对象（非 UE 目标直接 Unsupported，不进行 GObjects 探测）。
- (nullable NSDictionary *)ueSearchObjectsWithKeyword:(NSString *)keyword
                                          classFilter:(nullable NSString *)classFilter
                                                limit:(NSUInteger)limit
                                                error:(NSError **)err;

/// 检视 UE UClass（属性/函数不可校验时 partial+空数组+note；findInstances 基于已校验 GObjects 有界枚举）。
- (nullable NSDictionary *)ueInspectClassNamed:(NSString *)className
                                 findInstances:(BOOL)findInstances
                                 maxInstances:(NSUInteger)maxInstances
                                        error:(NSError **)err;

@end

NS_ASSUME_NONNULL_END
