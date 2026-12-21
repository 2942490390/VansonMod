#import <Foundation/Foundation.h>

#import "VMCESProtocol.h"

NS_ASSUME_NONNULL_BEGIN

@class VMCESHandleTable;

/// 进程句柄载荷：记录 pid，供同一进程重复 OpenProcess 复用与读写前校验。
@interface VMCESProcessHandle : NSObject
@property (nonatomic, assign, readonly) int32_t pid;
- (instancetype)initWithPID:(int32_t)pid;
@end

/// 进程快照条目。
@interface VMCESProcessEntry : NSObject
@property (nonatomic, assign) int32_t pid;
@property (nonatomic, copy) NSString *name;
@end

/// 进程/线程快照：内部带锁的迭代器（PROCESS32FIRST 重置，PROCESS32NEXT 推进）。
@interface VMCESProcessSnapshot : NSObject
- (instancetype)initWithEntries:(NSArray<VMCESProcessEntry *> *)entries;
- (void)resetIterator;
- (nullable VMCESProcessEntry *)nextEntry;
@end

/// 模块快照条目。
@interface VMCESModuleEntry : NSObject
@property (nonatomic, assign) uint64_t baseAddress;
@property (nonatomic, assign) uint32_t moduleSize;
@property (nonatomic, assign) uint32_t fileOffset;
@property (nonatomic, assign) int32_t part;
@property (nonatomic, copy) NSString *name;
@end

/// 模块快照：内部带锁的迭代器（MODULE32FIRST 重置，MODULE32NEXT 推进）。
@interface VMCESModuleSnapshot : NSObject
- (instancetype)initWithEntries:(NSArray<VMCESModuleEntry *> *)entries;
- (void)resetIterator;
- (nullable VMCESModuleEntry *)nextEntry;
@end

/// 内存区域（已映射为 CEServer 的 Windows protection/type 常量）。
@interface VMCESRegionItem : NSObject
@property (nonatomic, assign) uint64_t baseAddress;
@property (nonatomic, assign) uint64_t size;
@property (nonatomic, assign) uint32_t protection;
@property (nonatomic, assign) uint32_t type;
@end

/// CEServer 协议层到 VansonMod 引擎的适配器。
/// 所有引擎调用经 VMCoreAdapter（串行队列），句柄映射由线程安全句柄表维护。
/// 全局目标进程与 MCP 共享是现有引擎架构限制：切换目标会重置搜索会话。
@interface VMCEServerAdapter : NSObject

+ (instancetype)shared;

@property (nonatomic, readonly, strong) VMCESHandleTable *handles;

- (uint32_t)openProcessWithPID:(int32_t)pid;
- (uint32_t)createProcessSnapshot;
- (uint32_t)createModuleSnapshotForPID:(uint32_t)pid firstOnly:(BOOL)firstOnly;
- (uint32_t)createThreadSnapshot;

- (BOOL)isProcessHandle:(uint32_t)handle;
- (int32_t)pidForProcessHandle:(uint32_t)handle;

- (nullable NSData *)readMemoryForHandle:(uint32_t)handle
                                 address:(uint64_t)address
                                    size:(uint32_t)size
                                   error:(NSError **)err;

/// 返回实际写入字节数；失败返回 0。调用方负责 allowRemoteWrite 闸门。
- (int32_t)writeMemoryForHandle:(uint32_t)handle
                        address:(uint64_t)address
                           data:(NSData *)data
                          error:(NSError **)err;

- (BOOL)changeMemoryProtectionForHandle:(uint32_t)handle
                                address:(uint64_t)address
                                   size:(uint32_t)size
                      windowsProtection:(uint32_t)protection
                          oldProtection:(uint32_t *)oldProtection
                                  error:(NSError **)err;

- (nullable VMCESRegionItem *)queryRegionForHandle:(uint32_t)handle
                                           address:(uint64_t)address;
- (NSArray<VMCESRegionItem *> *)regionsForHandle:(uint32_t)handle flags:(uint8_t)flags;

/// 地址所属模块路径（用于 CMD_GETREGIONINFO 的 maps 行）；找不到返回空串。
- (NSString *)modulePathForAddress:(uint64_t)address;

- (BOOL)isJailbroken;

@end

NS_ASSUME_NONNULL_END
