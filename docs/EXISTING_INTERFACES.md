# EXISTING_INTERFACES.md · VansonMod 现有接口清单（Phase 0 草稿）

> 状态：**DRAFT v0.1 — 待用户核对**
> 生成方式：全部条目来自对 `./VansonMod` 源码的实际检索与阅读，签名后标注 `文件:行号`。
> 未在此文件中出现的类/方法/头文件，一律视为**不存在**，后续 Adapter 不得引用。
> 本文档只做事实记录，不含任何代码改动。

标注约定：

| 标记 | 含义 |
|---|---|
| ✅ | 已在代码中确认存在，签名与文中一致 |
| ⚠️ | 存在，但语义/线程模型/失败行为与《完整架构与落地方案》假设不同 |
| ❌ | 在 `./VansonMod` 全仓库检索不到，属方案假设，落地时必须新建或放弃 |

---

## 0. 结论摘要（先读这 8 条）

1. ❌ **本仓库没有任何 MCP / JSON-RPC / HTTP Server 代码**。`VansonMod Pro` 宣称的 44 项 MCP 工具与 VMinion 均不在此仓库（应为闭源 Pro 分支）。Phase 2/3 不是"补齐"，而是**从零新建**。
2. ✅ 内存引擎真实类名是 `VMMemoryEngine`，头文件在 `include/VMMemoryEngine.h`；**不存在**方案附录 B 描述的 `Core/VMMemoryEngine.mm`、`Core/VMPointerMap.mm`、`Core/VMWatchpoint.mm`、`Core/VMDisasm.mm`、`Core/VMRVA.mm`、`Core/VMPluginBuilder.mm`。
3. ❌ **全仓库无 `NSError **` 风格接口**。方案骨架中的 `[VMMemoryEngine readAddress:addr type:type err:err]` 是臆造签名；真实签名是 `- (NSString *)readAddress:(uint64_t)address type:(VMDataType)type`，失败返回占位字符串（`"(Null)"` / `"? ?"`）。
4. ⚠️ 硬件断点**只有数据观察点 DBGWVR（4 槽）**，没有 DBGBVR 代码断点；没有 `pc_filter` / `lr_filter`；没有 cursor 增量拉取；`VMWatchHit.stackTrace` 与寄存器快照**恒为空**。
5. ⚠️ 反汇编是**自研手写 ARM64 解码器** `disasmOne()`（非 Capstone）；函数级边界靠扫 prologue/epilogue（非 `LC_FUNCTION_STARTS`）。仓库零第三方依赖。
6. ⚠️ 进程管理只有 `attachToPid:`；**没有 detach API**、**没有 kill 封装**（UI 里直接 `kill(pid, SIGKILL)`）。
7. ⚠️ 搜索/筛选是**异步 completion（主队列回调）**，内部已自行 `dispatch_async` 到 global queue；Adapter 必须做"异步 → 同步"桥接，且不得再套一层引擎队列（会与铁律"禁止 HTTP 线程直接调引擎"冲突，见 §13）。
8. ⚠️ 构建是 Theos `Makefile` **显式文件清单**（`Makefile:12`）。新增 `Agent/*.mm` 必须往 `VansonMod_FILES` 追加，这是唯一无法避免的"现有文件改动"（非引擎代码，需你确认，见 §14-Q2）。

---

## 1. 仓库结构与构建事实

### 1.1 目录

```
VansonMod/
├── include/            12 个对外头文件（VMMemoryEngine.h 等）
├── src/
│   ├── core/           引擎与生命周期（VMAppDelegate、VMDebugEngine/Core、SystemCore、AuditCore…）
│   ├── memory/         VMMemoryEngine.mm + core/（MemoryCore.cpp 为 C++ 搜索引擎）
│   ├── ui/             main / memory / pointer / patch / common
│   └── utils/          helpers / managers / models
├── docs/               现有 UI 盘点文档（本文档放于此）
├── tests/              截图基线、扫描/字符串单测
└── Makefile            显式源码清单
```

文件统计：`.h` 59 / `.hpp` 33 / `.mm` 66 / `.cpp` 23 / `.m` 0。

### 1.2 构建

| 事实 | 位置 |
|---|---|
| 源码清单逐文件枚举，新增文件必须登记 | `Makefile:12`（`VansonMod_FILES`） |
| 链接框架：UIKit / CoreGraphics / AVFoundation / MobileCoreServices / UniformTypeIdentifiers / LinkPresentation / JavaScriptCore | `Makefile:96` |
| C++ 标准 `-std=c++17` | `Makefile:101` |
| 无 CocoaPods / Carthage / SPM，无 `.a` / `.framework` 三方产物 | 全仓库检索 |
| 无 GCDWebServer / CocoaHTTPServer / Capstone / Keystone / SQLite / libyaml 痕迹 | 全仓库检索 |
| 权限：`task_for_pid-allow`、`platform-application`、`no-sandbox`、`no-container`、`get-task-allow` | `VansonMod.entitlements` |

> 结论：Phase 3 的 HTTP 传输层**必须新增依赖**（或自写 BSD socket server）。方案两份文档分别写了 `GCDAsyncSocket`（提示词文档 Step 3.1）与 `GCDWebServer`（架构文档 §5.3），互相矛盾，需你定夺。

---

## 2. 类清单（方案名 → 真实名）

| 方案中的名字 | 真实类 | 头文件 | 实现 | 角色 |
|---|---|---|---|---|
| `VMMemoryEngine` | ✅ `VMMemoryEngine` | `include/VMMemoryEngine.h` | `src/memory/VMMemoryEngine.mm` | 内存读写/搜索/指针/模块/会话（ObjC 门面） |
| `MemoryCore`（未在方案出现） | ✅ `VMCore::MemoryCore` | `src/memory/core/MemoryCore.hpp` | `src/memory/core/MemoryCore.cpp` | C++ 搜索引擎（结果落盘、扫描算法） |
| `VMWatchpoint` ❌ | ✅ `VMDebugEngine` | `src/core/VMDebugEngine.h` | `src/core/VMDebugEngine.mm` | 观察点 + 跨进程反汇编（ObjC 门面） |
| — | ✅ `VMDebug::DebugCore` | `src/core/VMDebugCore.hpp` | `src/core/VMDebugCore.cpp` | Mach 异常端口 + DEBUG_STATE64 寄存器操作 |
| `VMDisasm` ❌ | ✅ `VMDebugEngine` 的 `disassembleAt/FunctionAt` | 同上 | 同上（`disasmOne` 在 `VMDebugEngine.mm:59`） | 反汇编（自研解码器） |
| `VMRVA` ❌ | ⚠️ `VMScriptManager.patchRVA:` + `PatchCore` | `src/utils/managers/VMScriptManager.h` / `PatchCore.hpp` | 同名 `.mm` | RVA 补丁（无独立 VM RVA 引擎类） |
| `VMPointerMap` ❌ | ⚠️ `VMMemoryEngine` 指针方法 + `VMPointerChain` + `VMPointerManager` | `include/VMPointerChain.h` / `VMPointerManager.h` | 同名 `.mm` | 指针链扫描/存档 |
| `VMPluginBuilder` ❌ | ❌ 无 | — | — | 插件合成能力不存在 |
| — | ✅ `VMLockEngine` | `include/VMLockEngine.h` | `src/utils/managers/VMLockEngine.mm` | 高频冻结（lock） |
| — | ✅ `VMScriptManager` | `src/utils/managers/VMScriptManager.h` | 同名 `.mm` | JavaScriptCore 脚本运行时（现有"准工具层"） |
| — | ✅ `SystemCore` | `src/core/SystemCore.hpp` | `src/core/SystemCore.cpp` | 进程列表/模块/越狱检测 |
| — | ✅ `AuditCore` | `src/core/AuditCore.hpp` | `src/core/AuditCore.cpp` | `__TEXT` 差分/还原（不是操作审计） |
| — | ❌ 无 MCP / JSONRPC / HTTTServer / ToolRegistry / Agent | — | — | 全部需新建 |

---

## 3. 内存读写接口（✅ 准确签名）

### 3.1 连接与上下文

```objc
// include/VMMemoryEngine.h
+ (instancetype)shared;                                        // :165
- (BOOL)attachToPid:(pid_t)pid;                               // :166  实现 src/memory/VMMemoryEngine.mm:333

@property (nonatomic, assign) pid_t targetPid;                // :131
@property (nonatomic, assign) mach_port_t targetTask;         // :132
@property (nonatomic, copy) NSString *currentProcessName;     // :157
@property (nonatomic, copy) NSString *currentBundleID;        // :158
@property (nonatomic, assign) uint64_t mainModuleAddress;     // :159
```

实现事实（`VMMemoryEngine.mm:333-391`）：
- `task_for_pid(mach_task_self(), pid, &_targetTask)` 失败 → `targetTask = MACH_PORT_NULL`，返回 `NO`（**不抛错误、无错误码**）。
- 成功后自动 `clearSession` / `clearAllSnapshots` / `clearMemoryTimeline` / `clearManualWriteUndo` / `clearAllValueSnapshots`，清空 `lockedItems`、`rvaPatches`、模块缓存，并读取 `Info.plist` 得 `currentBundleID`。

❌ **没有 `detach` 方法**。全仓库唯一的 `detach` 是 `VMDebugEngine - (void)detach`（`VMDebugEngine.h:47`，仅拆异常端口，不释放 task port）。方案 Phase 1 的 `detachProcessWithError:` 无对应实现。

### 3.2 读

```objc
- (NSString *)readAddress:(uint64_t)address type:(VMDataType)type;                    // :339  实现 :1270
- (NSString *)readStringAtAddress:(uint64_t)address
                        encoding:(VMStringEncoding)encoding
                        maxBytes:(NSUInteger)maxBytes;                                // :340  实现 :1322
- (NSData *)readRawMemory:(uint64_t)address length:(size_t)len;                       // :355  实现 :1452
- (BOOL)readFromSnapshot:(uint64_t)address buffer:(void *)buffer size:(size_t)size;   // :351  实现 :1310
- (NSData *)readMemory:(uint64_t)address size:(NSUInteger)size;                       // :377  实现 :3112 ⚠️见下
```

语义与陷阱：

| 项 | 事实 |
|---|---|
| `readAddress:type:` 失败 | 地址越界返回 `"(Null)"`；`mach_vm_read_overwrite` 失败返回 `"? ?"`（`:1271-1282`）。**调用方必须自行判定这两个哨兵值** |
| 浮点格式 | `Float` → `%.4f`；`Double` → `%g`（`:1301-1304`），精度会丢失 |
| `String` 类型 | 走 `readStringAtAddress:encoding:UTF8 maxBytes:256`（`:1274-1275`），最长 256 字节 |
| `readRawMemory:length:` | 推荐的数据源；失败返回 `nil`，内部走 `MemoryCore::readMemory`（`:1452-1463`） |
| `readMemory:size:` | ⚠️ **疑似实现缺陷**：`mach_vm_read_overwrite(task, addr, size, (mach_vm_address_t)addr, &bytesRead)` 把"远端地址"同时当作"本地落地地址"（`:3121`），基本必然失败；全仓库**无任何调用方**。**禁止作为 Adapter 数据源** |

### 3.3 写

```objc
- (BOOL)writeAddress:(uint64_t)address value:(NSString *)value type:(VMDataType)type;   // :352  实现 :1376
- (BOOL)writeRawData:(NSData *)data toAddress:(uint64_t)address;                        // :356  实现 :1316
- (BOOL)writeStringAtAddress:(uint64_t)address value:(NSString *)value
                    encoding:(VMStringEncoding)encoding;                                // :343  实现 :1354
- (BOOL)writeStringAtAddress:(uint64_t)address value:(NSString *)value
                    encoding:(VMStringEncoding)encoding
                byteCapacity:(NSUInteger)byteCapacity;                                  // :346  实现 :1360
```

陷阱（Adapter 必须处理）：

| 项 | 事实 | 位置 |
|---|---|---|
| `UInt64` 解析 | `strtoull([value UTF8String], NULL, 10)` —— **十进制**，传 `"0x100"` 会得到 `0` | `:1431` |
| `String` 写入 | `writeAddress:...type:VMDataTypeString` 只写 `strlen` 字节，**不写 NUL 终止符**；带容量/编码的语义要走 `writeStringAtAddress:...byteCapacity:` | `:1389-1392` |
| 失败表达 | 仅 `BOOL`，无原因 | 全接口 |
| 副作用 | 若该地址存在 lock 项，会顺带更新 `lockedItems[@"val"]`（`:1379-1384`），即"写内存"会改冻结值 | `:1379` |

### 3.4 数据结构与枚举（供 Schema 映射）

```objc
typedef enum : NSUInteger {           // include/VMMemoryEngine.h:13-25
  VMDataTypeInt8 = 0, VMDataTypeInt16 = 1, VMDataTypeInt32 = 2, VMDataTypeInt64 = 3,
  VMDataTypeUInt8 = 4, VMDataTypeUInt16 = 5, VMDataTypeUInt32 = 6, VMDataTypeUInt64 = 7,
  VMDataTypeFloat = 8, VMDataTypeDouble = 9, VMDataTypeString = 10
} VMDataType;

typedef NS_ENUM(NSUInteger, VMStringEncoding) {   // :27-31
  VMStringEncodingUTF8 = 0, VMStringEncodingUTF16LE = 1, VMStringEncodingUTF16BE = 2
};

typedef enum : NSUInteger {           // :41-46
  VMSearchModeExact, VMSearchModeFuzzy, VMSearchModeGroup, VMSearchModeBetween
} VMSearchMode;

typedef enum : NSUInteger {           // :56-64
  VMFuzzyLess, VMFuzzyGreater, VMFuzzyBetween,
  VMFuzzyIncreasedBy, VMFuzzyDecreasedBy, VMFuzzyChanged, VMFuzzyUnchanged
} VMFuzzyType;

typedef enum : NSUInteger {           // :66-74
  VMFilterModeLess = 0, VMFilterModeGreater = 1, VMFilterModeBetween = 2,
  VMFilterModeIncreased = 3, VMFilterModeDecreased = 4,
  VMFilterModeChanged = 5, VMFilterModeUnchanged = 6
} VMFilterMode;
```

结果项：

```objc
@interface VMScanResultItem : NSObject        // :76-83
@property uint64_t address;
@property VMDataType type;
@property NSString *valueStr;
@property NSNumber *prevValue;
@property NSUInteger originalSize;
@property VMStringEncoding stringEncoding;
@end

@interface VMModuleInfo : NSObject            // :85-90
@property NSString *name; @property NSString *path;
@property uint64_t loadAddress; @property uint32_t size;
@end

@interface VMModuleMatch : NSObject           // :92-96
@property NSString *moduleName; @property uint64_t baseAddr; @property uint64_t offset;
@end
```

---

## 4. 搜索接口（⚠️ 异步）

```objc
- (void)scanMemoryWithMode:(VMSearchMode)mode
                    valStr:(NSString *)valStr
                  dataType:(VMDataType)type
                 fuzzyType:(VMFuzzyType)fuzzyType
              isNextSearch:(BOOL)isNext
                completion:(void (^)(NSUInteger count, NSString *msg))comp;   // :174-179
- (void)scanMemoryWithMode:(VMSearchMode)mode
                    valStr:(NSString *)valStr
              coreDataType:(uint8_t)coreType
                 fuzzyType:(VMFuzzyType)fuzzyType
              isNextSearch:(BOOL)isNext
                completion:(void (^)(NSUInteger count, NSString *msg))comp;   // :181-186

- (void)scanNearbyWithTarget:(NSString *)targetVal
                    dataType:(VMDataType)type
                       range:(uint64_t)range
                  completion:(void (^)(NSUInteger count, NSString *msg))comp; // :188-191

- (void)filterResultsWithMode:(VMFilterMode)mode
                         val1:(NSString *)v1
                         val2:(NSString *)v2
                         type:(VMDataType)type
                   completion:(void (^)(NSUInteger count, NSString *msg))comp; // :193-197

- (VMScanResultItem *)getResultItemAtIndex:(NSUInteger)index dataType:(VMDataType)type;  // :202-203
- (void)removeResultAtIndex:(NSUInteger)index;                                           // :204
- (void)clearSession;                                                                    // :206
```

| 事实 | 位置 |
|---|---|
| 内部 `dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_HIGH, 0), ^{...})`，完成回调再回主队列 | `:1007-1049`、`:1093-1150` |
| `targetTask == MACH_PORT_NULL` 时**同步**回调 `count=0` | `:987-991` |
| 结果不驻留内存，落盘到 `resultFilePath`，`getResultItemAtIndex:` 每次 `MemoryCore::getResults(index, 1)` 单条随机读 | `:1040`、`:1151-1157` |
| `resultCount` / `resultFilePath` 是 `VMMemoryEngine` 属性（非返回值） | `:134-135` |
| 搜索范围与上限：`searchRangeStart` / `searchRangeEnd` / `resultLimit` / `floatTolerance` / `groupSearchRange` / `groupAnchorMode` | `:137-145` |
| `isNextSearch:YES` 表示"在上次结果上筛选"；`Exact` 映射内部 mode 100、`Between` 101、`Fuzzy` 直接用 `fuzzyType` | `:1014-1026` |
| 特征码搜索另有两入口（见 §9.1） | `:379-388` |

> Adapter 影响：现有引擎**已是"句柄化"物理基础**（磁盘结果集 + 单条随机读），Phase 7 的 `VMReportStore` 不必重造存储，但**分页语义要做索引映射**（一次 `getResults(start,count)` 比逐条快，C++ 层已有该接口，见 §5）。

---

## 5. C++ 核心 `VMCore::MemoryCore`（✅ 签名）

头文件 `src/memory/core/MemoryCore.hpp`。`VMMemoryEngine` 持有私有成员 `_core`（`MemoryCore *`），**未对外暴露**，Adapter 不应直接取用；此处仅记录以供确认能力边界。

```cpp
bool attach(pid_t pid);                                                   // :67
bool readMemory(uint64_t address, void *buffer, size_t size);             // :70
bool writeMemory(uint64_t address, const void *buffer, size_t size);      // :71

void takeSnapshot(uint64_t maxTotalSize = 1024*1024*1024);                // :73
void takeSnapshot(uint64_t maxTotalSize, uint64_t priorityStart, uint64_t priorityEnd); // :74
void clearSnapshot();                                                     // :77
bool hasSnapshot() const;                                                 // :79
size_t getSnapshotSize() const;                                           // :80

std::vector<ScanResult> scan(DataType type, const std::string &valueStr,
                             int searchMode, uint64_t start = 0, uint64_t end = 0);       // :86
std::vector<ScanResult> nextScan(const std::vector<ScanResult> &prev, DataType type,
                                 const std::string &valueStr, int searchMode);            // :90
std::vector<ScanResult> scanNearby(const std::vector<ScanResult> &base, DataType type,
                                   const std::string &valueStr, uint64_t range);          // :94
size_t filterResults(FilterMode mode, DataType type,
                     const std::string &v1, const std::string &v2);                       // :98

std::vector<ScanResult> getResults(size_t start, size_t count);           // :239  ← 批量分页
size_t getResultCount() const;                                            // :240
void clearResults();                                                      // :241
void setStoragePath(const std::string &path, const std::string &swapPath);// :235
bool restoreResultsFromFile(const std::string &filePath, size_t count);   // :236
bool readFromSnapshot(uint64_t address, void *buffer, size_t size);       // :243

std::vector<PointerResult> scanPointers(const std::vector<uint64_t> &targets,
                                        uint64_t start, uint64_t end,
                                        uint32_t maxOffset, size_t limit = 0);           // :129
std::vector<std::vector<uint64_t>> autoSearchChain(...);                  // :144-149
std::vector<ScoredPointerResult> scanPointersScored(...);                 // :167
std::vector<EnhancedChainResult> autoSearchChainEnhanced(...);            // :179
std::vector<ForwardSearchResult> forwardSearchChain(...);                 // :191

SignatureData parseSignature(const std::string &sig);                     // :133
std::vector<ScanResult> scanSignature(const std::string &sig,
                                      uint64_t start, uint64_t end);      // :134

void saveBaselineSnapshot();  void clearBaselineSnapshot();
bool hasBaselineSnapshot() const;
std::vector<DiffRegion> compareWithBaseline(uint64_t minChangeSize = 8);  // :202-205

void fastFuzzyInit(uint64_t start = 0, uint64_t end = 0);                 // :219
std::vector<ScanResult> fastFuzzyFilter(DataType type, int filterMode,
                                        uint64_t start = 0, uint64_t end = 0);           // :224
void clearFastFuzzySnapshot();                                            // :227
```

> `getResults(start, count)` 是 Phase 7 分页拉取的关键：Adapter 应暴露 `getSearchResults(limit, offset)` 而非逐条 `getResultItemAtIndex:`。

---

## 6. 硬件断点接口

### 6.1 `VMDebugEngine`（ObjC 门面，✅ 签名，⚠️ 能力受限）

```objc
// src/core/VMDebugEngine.h
+ (instancetype)shared;                                   // :42
+ (BOOL)isAvailable;                                      // :44
- (BOOL)attach;                                           // :46  实现 :569
- (void)detach;                                           // :47  实现 :575
@property (nonatomic, readonly) BOOL isAttached;          // :48
@property (nonatomic, readonly) mach_port_t currentTask;  // :49

- (int)addWatchpoint:(uint64_t)address
                type:(VMWatchType)type
                size:(VMWatchSize)size;                   // :51-53  实现 :587  → 成功返回槽位号，失败 -1
- (BOOL)removeWatchpoint:(uint32_t)index;                 // :54
- (void)removeAllWatchpoints;                             // :55

@property (nonatomic, readonly) uint32_t activeCount;     // :57
@property (nonatomic, readonly) uint32_t maxSlots;        // :58  → 恒为 4

- (BOOL)isSlotActive:(uint32_t)index;                     // :60
- (uint64_t)slotAddress:(uint32_t)index;                  // :61

- (NSArray<VMWatchHit *> *)hitsForSlot:(uint32_t)index;   // :63  ← 全量返回，无 cursor
- (void)clearHitsForSlot:(uint32_t)index;                 // :64
- (void)clearAllHits;                                     // :65

@property (nonatomic, copy, nullable) VMWatchHitBlock hitCallback;  // :67  ← 主队列回调

- (NSArray<NSDictionary *> *)disassembleAt:(uint64_t)address
                               countBefore:(uint32_t)before
                                countAfter:(uint32_t)after
                                moduleName:(nullable NSString *)moduleName;   // :69-72
- (NSArray<NSDictionary *> *)disassembleFunctionAt:(uint64_t)pc
                                        moduleName:(nullable NSString *)moduleName; // :74-75
```

```objc
typedef NS_ENUM(NSUInteger, VMWatchType) { VMWatchTypeWrite = 0, VMWatchTypeRead = 1, VMWatchTypeReadWrite = 2 };  // :25-29
typedef NS_ENUM(NSUInteger, VMWatchSize) { VMWatchSizeByte1 = 0, VMWatchSizeByte2 = 1,
                                           VMWatchSizeByte4 = 2, VMWatchSizeByte8 = 3 };                            // :31-36
typedef void (^VMWatchHitBlock)(VMWatchHit *hit);                                                                   // :38

@interface VMWatchHit : NSObject                          // :14-23
@property uint32_t slotIndex;
@property uint64_t pc;
@property uint64_t address;
@property uint64_t newValue;
@property NSString *imageName;
@property uint64_t offset;
@property NSArray<VMStackFrame *> *stackTrace;             // ⚠️ 恒为空数组
@property double timestamp;
@end

@interface VMStackFrame : NSObject                        // :7-12
@property uint64_t pc; @property NSString *imageName;
@property uint64_t imageBase; @property uint64_t offset;
@end
```

### 6.2 `VMDebug::DebugCore`（C++ 实现）

```cpp
// src/core/VMDebugCore.hpp
static DebugCore &inst();                                  // :71
static constexpr uint32_t MAX_SLOTS = 4;                   // :72   ← 仅 WVR 槽位

bool attach(mach_port_t externalTask);                     // :74
void detach();                                             // :75
bool isAttached() const;  mach_port_t currentTask() const; // :76-77

int addWatch(uint64_t address, WatchType type = WatchType::Write,
             WatchSize size = WatchSize::Byte4);           // :79   -1 = 未 attach / 无空槽 / 装硬件失败
bool removeWatch(uint32_t index);                          // :81
void removeAll();                                          // :82

const std::vector<WatchSlot> &getSlots() const;            // :84
uint32_t activeCount() const;                              // :85
const std::vector<WatchHit> &getHits(uint32_t slotIndex) const;  // :87
void clearHits(uint32_t slotIndex);  void clearAllHits();  // :88-89
void setHitCallback(WatchHitCallback cb);                  // :91
StackFrame symbolicateRemote(uint64_t pc);                 // :93
```

`WatchHit` C++ 结构含 `lr`、`stackTrace`（`:35-45`），但**这两项从未被填充**。

### 6.3 实现事实（决定 Phase 6 可行性）

| # | 事实 | 位置 |
|---|---|---|
| 1 | 异常端口：`task_set_exception_ports(task, EXC_MASK_BREAKPOINT, port, EXCEPTION_DEFAULT\|MACH_EXCEPTION_CODES, ARM_THREAD_STATE64)`，独立 `std::thread` 收 `mach_msg` | `VMDebugCore.cpp:122-134`、`:161-166` |
| 2 | 在异常消息处理路径中读 `ARM_THREAD_STATE64`（仅取 PC/LR）与 `ARM_DEBUG_STATE64`，**寄存器值读完即丢**，只把 PC/LR 写入 `RawHitContext`；`safeProcessHit` 里再读不到寄存器 | `:177-201`、`:255-309` |
| 3 | 先回 `reply(KERN_SUCCESS)`，再 `dispatch_async` 到 global queue 执行 `safeProcessHit` → `usleep(5000)` → 重新 `applyToHardware` 装回；处理期间 `__wcr[i] & 1` 被清零（关断） | `:203-236` |
| 4 | 同槽同 PC 同地址 **80ms 去重** | `:266-277` |
| 5 | 只操作 `__wvr` / `__wcr`（数据观察点），**全仓库无 `__bvr` / `__bcr`** → 无代码断点 | `:435-448`、`:471-485`、`:503-506` |
| 6 | `hit.stackTrace = {}`（C++ 侧显式置空）；ObjC 侧 `hit.stackTrace = @[]` | `:309`、`VMDebugEngine.mm:631`、`:660` |
| 7 | `VMDebugEngine.isAvailable` = `[[VMMemoryEngine shared] isDeviceJailbroken]` → 巨魔环境直接返回 `NO`，UI 在 `:259-260` 据此禁用挂载按钮 | `VMDebugEngine.mm:565-567` |
| 8 | `attach` 复用 `[VMMemoryEngine shared].targetTask`，**不接收 pid** | `VMDebugEngine.mm:569-573` |
| 9 | UI 只暴露"写 + 4 字节"观察点（`type:VMWatchTypeWrite size:VMWatchSizeByte4`） | `VMWatchpointViewController.mm:333`、`:352` |

> 对 Phase 6 的直接影响：
> - `trace-write`（写观察点 + 命中 + 反汇编归因）**可行**。
> - `pc_filter` / `lr_filter` / BVR 非暂停跟踪 / 暂停改寄存器 / 调用栈 / 寄存器现场 **均不可得**。
> - 方案 §5.5 的 `SlotAllocator` 中 `bvrSlots` 预算只能是常量 0。

---

## 7. 反汇编接口（✅ 签名，⚠️ 非 Capstone）

```objc
- (NSArray<NSDictionary *> *)disassembleAt:(uint64_t)address
                               countBefore:(uint32_t)before
                                countAfter:(uint32_t)after
                                moduleName:(nullable NSString *)moduleName;   // VMDebugEngine.h:69
- (NSArray<NSDictionary *> *)disassembleFunctionAt:(uint64_t)pc
                                        moduleName:(nullable NSString *)moduleName; // :74
```

`disassembleAt:` 返回数组元素字段（`VMDebugEngine.mm:709-716`，逐个 4 字节 `mach_vm_read_overwrite`）：

| key | 类型 | 说明 |
|---|---|---|
| `address` | `NSNumber(uint64)` | 当前指令地址 |
| `offset` | `NSNumber(uint64)` | 相对 `moduleName` 基址；未传 module 时为绝对地址 |
| `opcode` | `NSNumber(uint32)` | 原始指令字 |
| `hex` | `NSString` | `%02X%02X%02X%02X` 小端字节序列 |
| `mnemonic` | `NSString` | 文本化指令（自研解码） |
| `isPC` | `NSNumber(BOOL)` | 是否为传入的 `address` |

失败语义：`targetTask == MACH_PORT_NULL` 返回 `@[]`；不可读指令返回 `hex=@"????????"`、`mnemonic=@"???"`。

能力边界：

| 项 | 事实 | 位置 |
|---|---|---|
| 解码器 | 手写 `disasmOne(uint32_t insn, uint64_t pc)`（`VMDebugEngine.mm:59` 起），覆盖 NOP/RET/BR/BLR/B/BL/B.cond 等常见子集，非全指令集 | `VMDebugEngine.mm:59` |
| 函数边界 | 向前/向后最多扫 256 条（`MAX_SCAN`），靠 `isARM64Prologue` / `isARM64Epilogue` 模式匹配；找不到起点则回退 `pc-64*4` | `:723-781` |
| 无 | 无基本块、无 CFG、无 `LC_FUNCTION_STARTS`、无符号化语义、无中英双语描述、无臂64⇄机器码汇编 | 全文件 |
| 模块归属 | `disassembleAt:` 仅按传入 `moduleName` 算 offset；符号化另有 `VMMemoryEngine.symbolicateAddress:` → `"ModName + 0xOFFSET"`，找不到返回 `nil` | `VMMemoryEngine.mm:1704-1712` |

---

## 8. 进程与模块接口

### 8.1 C++ `VMCore::SystemCore`（✅ 推荐 Adapter 数据源）

```cpp
// src/core/SystemCore.hpp
static SystemCore &getInstance();                                        // :29
std::vector<ModuleInfo> getRemoteModules(mach_port_t task);              // :32
uint32_t calculateMachOSize(mach_port_t task, uint64_t loadAddr);        // :34
bool isDeviceJailbroken();                                               // :36
int getPidByBundleID(const std::string &bundleID);                       // :38
std::vector<ProcessInfo> getProcessList();                               // :40

struct ModuleInfo  { uint64_t loadAddress; uint32_t size; std::string path, name; };   // :15-20
struct ProcessInfo { int pid; std::string bundleID, path, name; };                    // :23-27
```

越狱检测实现（`SystemCore.cpp:157-194`）：stat `/var/jb`、`/Applications/Cydia.app`、`/Applications/Sileo.app`、`/var/binpack`、`/Library/MobileSubstrate/MobileSubstrate.dylib`、`/usr/sbin/sshd`、`/etc/apt`、`/var/containers/Bundle/.jbroot`、`/var/mobile/.jbroot`；再查可执行路径与已加载镜像的 `roothide` / `.jbroot-` / `/var/jb/`。

> ⚠️ 该检测**不区分"巨魔 TrollStore"与"完整越狱"**，也不检测 Mach exception 通道是否可用。方案 §11.2 的"两段式探测（wvr 试装 → 撤销）"**必须新建**，现有代码无对应能力。

### 8.2 `VMMemoryEngine` 模块侧

```objc
- (NSArray<VMModuleInfo *> *)loadRemoteModules;                  // :364  实现 :1568（dyld_all_image_infos，上限 5000）
- (uint64_t)findModuleBaseAddress:(NSString *)moduleName;        // :337
- (uint32_t)calculateMachOSizeForAddress:(uint64_t)loadAddr;     // :365
- (BOOL)isRegionExecutable:(uint64_t)address;                    // :368  实现 :1543（mach_vm_region + VM_PROT_EXECUTE）
- (NSString *)symbolicateAddress:(uint64_t)address;              // :199  实现 :1704
- (VMModuleMatch *)findModuleForAddress:(uint64_t)address;       // :200  实现 :1677
```

### 8.3 进程列表

- ❌ 无 ObjC 封装接口。UI 直接 `sysctl(CTL_KERN, KERN_PROC, KERN_PROC_ALL)`（`src/ui/main/VMAppSelectViewController.mm:345`），自建 `name/pid/bundleID/version/bundlePath` 字典。
- ✅ 可用 `SystemCore::getProcessList()`（C++，已封装同样逻辑）。
- ❌ 无 `kill` 封装：UI 内 `kill(pid, SIGKILL)`（`VMAppSelectViewController.mm:816`、`VMBackupListViewController.mm:467`）。

---

## 9. 指针 / 特征码 / 冻结 / 补丁 / 脚本 / 会话 / 审计

### 9.1 指针链

```objc
// include/VMMemoryEngine.h
- (void)scanPointersPointingToAddresses:(NSSet<NSNumber *> *)targets
                             rangeStart:(uint64_t)start rangeEnd:(uint64_t)end
                              maxOffset:(uint32_t)maxOffset
                             completion:(void (^)(NSArray<NSDictionary *> *results))comp;   // :252-258
- (void)autoSearchPointerChain:... progressBlock:... completion:...;     // :260-271
- (void)autoSearchPointerChainEx:... includeDynamic:(BOOL)...;           // :273-284
- (void)autoSearchPointerChainPrecise:... firstLevelOffset: subsequentOffset:;  // :286-294
- (void)autoSearchPointerChainObjC:...;                                  // :296-306
- (void)autoSearchPointerChainObjCEx:...;                                // :308-318
- (void)forwardSearchPointerChain:... maxDepth: maxOffset: maxResults:;  // :320-326
- (void)scanPointerValue:(uint64_t)targetAddress rangeStart: rangeEnd:
              completion:(void (^)(NSArray<VMScanResultItem *> *))completion;  // :328-332
- (uint64_t)resolvePointerChain:(uint64_t)baseAddress offsets:(NSArray<NSNumber *> *)offsets;  // :334-335
```

`scanPointersPointingToAddresses:` 返回字典字段：`addr` / `val` / `offset`（`VMMemoryEngine.mm:1745-1749`）。

模型与存档：

```objc
// include/VMPointerChain.h
@property NSString *moduleName;              // :28
@property uint64_t baseOffset;               // :29
@property NSArray<NSNumber *> *offsets;      // :30
@property uint64_t lastKnownValue;           // :31
@property VMPointerChainType chainType;      // :36
@property NSString *uniqueId;                // :39
@property NSString *runtimeValue;            // :45
@property BOOL isRuntimeValid;               // :46
- (BOOL)isDynamic;                           // :77
- (NSString *)displayString;                 // :79
- (NSString *)exportString;                  // :80
- (NSDictionary *)toDictionary;              // :82
+ (instancetype)fromDictionary:(NSDictionary *)dict;  // :83
```

```objc
// include/VMPointerManager.h
- (NSArray<VMPointerChain *> *)loadChainsFromPath:(NSString *)filePath;                       // :10
- (NSString *)saveChainsToVerifierFile:(NSArray<VMPointerChain *> *)chains bundleID:(NSString *)bundleID;  // :11
- (NSString *)generateUniquePathInFolder:(NSString *)folder baseName:(NSString *)baseName extension:(NSString *)ext;  // :12
- (NSArray<NSString *> *)getSavedApps;                                                        // :14
```

### 9.2 特征码

```objc
- (void)scanSignature:(NSString *)signature rangeStart:(uint64_t)start rangeEnd:(uint64_t)end
           completion:(void (^)(NSArray<VMScanResultItem *> *results))completion;   // :379-383
- (void)fastScanSignature:(NSString *)signature inModule:(NSString *)moduleName
               completion:(void (^)(NSArray<VMScanResultItem *> *results))completion; // :385-388
```

`VMSignatureModel`（`include/VMSignatureModel.h`）仅是数据模型：`moduleName` / `signature` / `offset` / `lockType` / `note` / `author` / `runtimeResults`…，无提取算法。
❌ 方案 §6.1 域 D 的 `vm_sig_extract`（双向采样 + 双快照比对 + 质量评分）**无现有实现**，只有"搜索"没有"提取"。

### 9.3 冻结（lock）

```objc
// include/VMLockEngine.h
+ (instancetype)shared;                                     // :27
- (void)startEngine;  - (void)stopEngine;                   // :31 / :33
@property (nonatomic, readonly) BOOL isRunning;             // :35
@property (nonatomic, assign) float lockInterval;           // :39

- (void)addAddressLock:(uint64_t)address value:(NSString *)value
                  type:(int)dataType note:(nullable NSString *)note;              // :43-46
- (void)addAddressLock:(uint64_t)address value:(NSString *)value
                  type:(int)dataType note:(nullable NSString *)note
        stringEncoding:(VMStringEncoding)encoding;                                // :47-51
- (void)removeAddressLock:(uint64_t)address;                // :53
- (void)setAddressLock:(uint64_t)address enabled:(BOOL)enabled;  // :55
- (void)updateAddressLock:(uint64_t)address value:(NSString *)value;  // :57

- (void)setPointerLock:(NSString *)uniqueId enabled:(BOOL)enabled;   // :61
- (void)updatePointerLock:(NSString *)uniqueId value:(NSString *)value;  // :63

- (NSArray<VMLockItemState *> *)allLockStates;              // :67
- (nullable VMLockItemState *)stateForAddress:(uint64_t)address;  // :69
@property (nonatomic, readonly) NSUInteger activeLockCount;  // :71
- (void)disableAllLocks;  - (void)enableAllLocks;           // :75 / :77
```

注意：`addAddressLock:` 只登记，**周期写由 `startEngine` 启动的循环驱动**；`dataType` 是 `int`（与 `VMDataType` 同值可强转）。

### 9.4 RVA 补丁（⚠️ 实现散落在 UI 与脚本层，无独立引擎类）

```objc
// src/utils/managers/VMScriptManager.h
- (BOOL)patchRVA:(NSString *)moduleName offset:(NSString *)offsetStr patchHex:(NSString *)patchHex;   // :98-101
- (BOOL)restoreRVA:(NSString *)moduleName offset:(NSString *)offsetStr originalHex:(NSString *)originalHex;  // :103-106
- (NSString *)readRVA:(NSString *)moduleName offset:(NSString *)offsetStr length:(int)length;         // :108-111
```

实现（`VMScriptManager.mm:1120-1173`）：`moduleBase + offset` → `mach_vm_protect(RW|COPY)` → `mach_vm_write` → `mach_vm_protect(RX)` → `usleep(5000)` → 回读校验 → 失败时回退 `writeRawData:`。**无越狱门控**（非越狱下 AMFI 会拦截/闪退）。

```cpp
// src/utils/managers/PatchCore.hpp  —— 仅"算地址 + 回调写入"，不持 task
bool applyPatch(const PatchItem &item, bool enable, uint64_t baseAddress,
                std::function<bool(uint64_t addr, const void *data, size_t len)> writer);  // :37-39
std::vector<PatchItem> loadPatches(const std::string &bundleID);   // :32
void savePatches(const std::string &bundleID, const std::vector<PatchItem> &patches);  // :34
void removePatch(const std::string &bundleID, const PatchItem &item);                  // :41
std::string getPatchRootFolder();                                                    // :43
```

`VMRVAPatch`（`include/VMRVAPatch.h`）是**纯数据模型**（`patchHex` / `originalHex` / `isOn` / `offset`…），不含写入逻辑。
另有第三套实现在 `src/ui/patch/VMPatcherViewController.mm:1923`（直接 `mach_vm_protect`）。

> 结论：`vm_patch_apply` / `vm_patch_restore` 应转发 `VMScriptManager` 的 `patchRVA:` 系列（既有封装、带回读校验），不要直调 Mach。

### 9.5 脚本运行时（现有"准工具层"，可作为 Tool 语义参考）

```objc
+ (instancetype)shared;                                                    // :117
- (void)runScript:(NSString *)script completion:(void (^)(NSString *log))completion;  // :118
```

`VMScriptExports`（JavaScriptCore `JSExport`，`:4-113`）暴露给 JS 的能力：

`log` / `toast` / `sleep` / `setFloatTolerance` / `setBaseAddress` / `search` / `searchGroup` / `searchFuzzy` / `searchSign` / `searchBetween` / `nearby` / `refine` / `getResultsCount` / `getResults:skip:` / `getRangesList:` / `clear` / `editAll` / `getValue` / `setValue` / `writeAll` / `write:type:offset:` / `readAddress` / `writeAddress` / `getResultCount` / `count` / `lock` / `unlock` / `lockAll` / `unlockAll` / `resolvePointer` / `writePointer` / `lockPointer` / `patchRVA` / `restoreRVA` / `readRVA`。

> 方案称"脚本运行时（JavaScript，Toolbox 目录）"——实际是 **JavaScriptCore 内存内执行**，脚本模型为 `VMScriptModel`，不是文件目录扫描。

### 9.6 会话导出

```objc
// include/VMDataSession.h
+ (instancetype)sessionWithData:(NSArray *)dataItems bundleID:(NSString *)bundleID dataType:(NSString *)dataType;  // :16
- (NSData *)toJSONDataForExport;                     // :18
- (NSData *)toJSONData;                              // :20
+ (instancetype)fromJSONData:(NSData *)jsonData;     // :22
- (NSData *)toVerifierJSONData;                      // :24
+ (instancetype)fromVerifierJSONData:(NSData *)jsonData;  // :25
- (NSData *)toVerifierBinaryData;                    // :27
+ (instancetype)fromVerifierBinaryData:(NSData *)binaryData;  // :28
+ (instancetype)fromVerifierData:(NSData *)data;     // :30
```

### 9.7 审计（`AuditCore`：代码段差分，不是操作日志）

```cpp
// src/core/AuditCore.hpp
std::vector<AuditModuleInfo> classifyModules(mach_port_t task);                         // :39
std::vector<TextDiffEntry> diffTextSegmentWithDisk(mach_port_t task, const AuditModuleInfo &module);  // :41
bool takeTextSnapshot(mach_port_t task, const std::vector<AuditModuleInfo> &modules);   // :44
std::vector<TextDiffEntry> diffTextSegmentWithSnapshot(mach_port_t task);               // :47
bool hasSnapshot() const;  void clearSnapshot();                                        // :49-51
bool restoreBytes(mach_port_t task, uint64_t address, const std::vector<uint8_t> &originalBytes);  // :53
bool isMachOEncrypted(mach_port_t task, uint64_t loadAddress);                          // :56
```

> ⚠️ 方案 Phase 7 的 `VMAuditLog`（JSONL 操作审计）**无现有实现**；`AuditCore` 是"对比磁盘 Mach-O 与运行时 `__TEXT` 的补丁审计"，命名易混，不可复用为 `tools/call` 日志。

---

## 10. 现有 MCP 工具列表

### ❌ 0 项。本仓库不存在任何 MCP 实现。

检索证据（全仓库、含 `src` / `include` / `tests`）：

| 检索项 | 结果 |
|---|---|
| `MCP`（忽略大小写） | 仅命中 `memcpy` 子串（`VMMemoryEngine.mm:1175,1178,1191,1372`、`VMDataSession.mm:376-439` 等），**无一处 MCP 协议代码** |
| `jsonrpc` / `JSON-RPC` / `Streamable` | 0 命中 |
| `GCDWebServer` / `CocoaHTTPServer` / `NSURLSession` 服务端 | 0 命中（`Makefile:96` 亦无网络框架） |
| `vminion` / `openai` / `anthropic` / `llm` / `agent` | 0 命中（`VMModuleListViewController.mm` 的 `allModules` 为误匹配） |

影响：

1. 方案 §6.1 的 54 项 Catalog **没有可 diff 的基线**；架构文档 Phase 0.1 的 `tool_gap_matrix.md` 无法按"diff 44 项"产出，只能按 Catalog 全新映射（0 → 54）。
2. Phase 2/3 是**纯新建**：HTTP 传输、JSON-RPC 编解码、Session、鉴权全部无参考实现。
3. 现有可复用资产只有 `VMScriptManager` 的 35 个 JSExport 方法（§9.5），可作为 Tool 语义与参数风格的参考来源。

---

## 11. 方案假设 vs 代码现实（差异矩阵）

> 这是本次 Phase 0 最需要你核对的部分。左列为《PROMPT_ENGINEERING.md》/《完整架构与落地方案.md》的原文假设，右列为代码事实。

| # | 方案假设 | 代码现实 | 证据 | 影响 |
|---|---|---|---|---|
| D1 | `Core/VMMemoryEngine.mm`、`VMPointerMap.mm`、`VMWatchpoint.mm`、`VMDisasm.mm`、`VMRVA.mm`、`VMPluginBuilder.mm` | 6 个文件**全部不存在** | 文件系统核对 | 附录 B 文件清单需按真实目录重写 |
| D2 | `[VMMemoryEngine readAddress:addr type:type err:err]`（方案 §5.1 模板） | 无 `err:` 参数，返回 `NSString *`，失败为占位串 | `VMMemoryEngine.h:339`、`.mm:1270-1308` | Adapter 必须自行造 `NSError` |
| D3 | `getWatchpointHitsWithCursor:` 增量拉取 | 只有 `hitsForSlot:` 全量返回；无 cursor、无 PC 聚合 | `VMDebugEngine.h:63` | `vm_watchpoint_poll` 需在 Adapter 侧自建游标 |
| D4 | `pc_filter` / `lr_filter` | 无此参数，无此能力 | `VMDebugEngine.h:51-53` | `vm_watchpoint_set` Schema 必须删掉这两项 |
| D5 | DBGBVR 代码断点（6 槽） | **完全没有**；只有 `__wvr/__wcr`，`MAX_SLOTS=4` | `VMDebugCore.cpp:435-506`、`.hpp:72` | 域 F 的 `vm_code_bkpt_*` 两项不可实现 |
| D6 | 命中抓 GPR/NEON/PTR + FP/LR/SP/PC/NZCV | 只在异常线程内读 `ARM_THREAD_STATE64`/`ARM_DEBUG_STATE64`，**读完即弃**；`VMWatchHit` 无寄存器字段 | `VMDebugCore.cpp:177-201` | 域 G 的 `vm_get_registers`、`vm_set_register` 不可实现 |
| D7 | 调用栈回溯（模块+偏移+符号） | `stackTrace` 恒为空（C++ 与 ObjC 两处显式置空） | `VMDebugCore.cpp:309`、`VMDebugEngine.mm:631,660` | `vm_get_callstack` 不可实现；Phase 6 无法输出调用栈 |
| D8 | Capstone 反汇编 | 手写 `disasmOne` 解码器（`VMDebugEngine.mm:59`） | `VMDebugEngine.mm:59` | `vm_assemble`（Keystone）无实现；反汇编覆盖有限 |
| D9 | `LC_FUNCTION_STARTS` 求函数边界 | prologue/epilogue 模式扫描，上限 256 条 | `VMDebugEngine.mm:723-781` | `vm_function_boundary` 精度低于方案预期 |
| D10 | `detach` 工具 | `VMMemoryEngine` 无 detach；仅 `VMDebugEngine.detach`（拆异常端口） | `VMDebugEngine.h:47` | `vm_detach` 需"清 targetTask"或暂缓 |
| D11 | 进程 kill 管理 | 无封装，UI 直接 `kill(pid,SIGKILL)` | `VMAppSelectViewController.mm:816` | 若暴露 `vm_kill` 需新增封装（属新增代码） |
| D12 | `vm_probe_env` 两段式探测 + 撤销 | 只有 `isDeviceJailbroken`（且不区分巨魔/越狱） | `SystemCore.cpp:157-194` | 环境画像需新建；`exception_channel` 状态需试装探测 |
| D13 | `vm_sig_extract` 特征码提取（双采样+评分） | 只有 `scanSignature` 搜索；`VMSignatureModel` 是数据模型 | `VMMemoryEngine.h:379-388`、`VMSignatureModel.h` | 域 D 缺 1 项能力 |
| D14 | 插件体系（Pointer/Patch/Signature/Rule/Flow 五类） | 无 `VMPluginBuilder`；仅 `VMDataSession` 导入导出 | 全仓库 | 域 J 全部不可实现，Phase 5 的 solidify 需重新定义产物 |
| D15 | MCP Server 已有 44 项工具 | 本仓库 0 项 | §10 | Phase 2/3 从零建；工期估算需重估 |
| D16 | GCDWebServer / GCDAsyncSocket | 均未集成；仓库零三方依赖 | `Makefile:96` | Phase 3 必须先定依赖策略 |
| D17 | 搜索结果是"千万级、需句柄化" | 引擎**已落盘**，`getResults(start,count)` 已支持批量分页 | `MemoryCore.hpp:239`、`VMMemoryEngine.mm:1040,1151` | Phase 7 可轻量化：适配而非重造 |
| D18 | 日志/审计到 Application Support | 现有路径封装为 `VMStoragePathHelper`（`documentsDirectory` / `vansonModDirectory` / `pathForSubdirectory:bundleID:create:`） | `include/VMStoragePathHelper.h` | 新模块统一走该 helper，勿自造路径 |
| D19 | 新增代码放在 `VansonMod/Agent/` | 现目录为 `src/{core,memory,ui,utils}`，`include/` 放对外头文件；`Agent/` 不存在 | 目录树 | 需确认新建 `src/agent/` 还是根级 `Agent/`（见 Q3） |
| D20 | `-fobjc-arc`，ObjC++ | 确认 `-fobjc-arc`、`-std=c++17`、`-I.`（根为 include 基准） | `Makefile:97,101` | 新文件 `#import "VMMemoryEngine.h"` 可直接生效 |

---

## 12. 线程模型事实（Adapter 设计前提）

| 环节 | 事实 | 位置 |
|---|---|---|
| 搜索 | 调用方线程 → 内部 global queue（HIGH）→ 主队列回调 | `VMMemoryEngine.mm:1007-1049` |
| 筛选 | 同上 | `:1093-1150` |
| 指针扫描 | global queue → 主队列回调 | `:1738`、`:1752` |
| 读/写/读原始 | **同步**，调用线程直接 `mach_vm_read_overwrite` / `Core::writeMemory` | `:1270`、`:1316`、`:1452` |
| 断点命中 | `DebugCore` 独立 `std::thread` 收异常 → `hitCallback` 再 `dispatch_async` 主队列 | `VMDebugCore.cpp:161`、`VMDebugEngine.mm:661-663` |
| 断点装/卸 | 调用线程持 `DebugCore::_mutex` | `VMDebugCore.cpp:330-358` |

> 铁律"禁止在 HTTP 线程直接调内存引擎"落地时的现实约束：
> - 同步读写（`readRawMemory` / `writeRawData`）必须由 Adapter 串行化到**单一专用队列**（现有代码无此队列，需新建）。
> - 异步搜索**不要**再包一层 `dispatch_sync` 到同一队列，否则 completion 回调自身会死锁；应使用信号量 + 超时，或改造为 async API。

---

## 13. 对 Phase 1+ 的据实修正建议（仅记录，未改动方案）

1. **Adapter 方法签名需按真实能力重写**，不能照抄方案 §1.3 的 13 个方法：
   - `readMemWithAddress:type:error:` → `type` 用 `VMDataType`（`NSString` → 枚举映射表由 Adapter 负责），成功时**仍需判定** `"(Null)"` / `"? ?"`。
   - `writeMem` 的 `value` 必须是 `NSString`（引擎签名如此），数值走十进制字符串（`UInt64` 尤其注意，见 §3.3）。
   - `detachProcessWithError:` 无底层方法 → 建议 Phase 1 先不注册该工具。
   - `setWatchpointAt:mode:` 需拆成 `type`（r/w/rw）+ `size`（1/2/4/8），并前置 `[VMDebugEngine shared].attach`。
2. **错误模型统一**：新增 `VMError` 域，把 `NO` / `nil` / 占位串 / `-1` / 空数组 四种失败表达收敛为 `NSError`。
3. **同步桥接**：新建 `VMCoreQueue`（serial），所有引擎同步调用经它执行；异步搜索用 `dispatch_semaphore_wait` + 超时（建议 30s）。
4. **Phase 6 必须先改预期**：`trace-write` 可交付 `{hits(pc/newValue/oldValue/imageName/offset), annotated(disasm), degraded}`；`registers` / `callstack` / `pc_filter` / `lr_filter` / `code_bkpt` 五项不可交付。若必须交付，只能修改引擎（违反铁律），需你书面授权。
5. **Phase 3 依赖前置**：HTTP 传输层无现成件，需在 Phase 1 之前决定（GCDWebServer 引入 vs BSD socket 自写）。
6. **Phase 7 可减负**：结果集已落盘 + `getResults(start,count)` 已存在，ReportStore 只需薄封装 + 句柄映射。

---

## 14. 待你核对的 6 个问题（阻塞 Phase 1）

| # | 问题 | 备选方案 | 我的建议 |
|---|---|---|---|
| Q1 | 44 项 MCP / VMinion 是否存在于 Pro 私有仓库？本仓库从 0 实现是否可接受？ | (a) 从 0 建 (b) 等你提供 Pro 代码 (c) 缩范围到 8 个核心工具起步 | (c) → 再扩，符合"Phase 1 先跑通" |
| Q2 | 是否允许修改 `Makefile` 的 `VansonMod_FILES`？ | (a) 允许（唯一必需改动） (b) 不允许 → 只能用 `Makefile` 通配改造 | (a)，且该改动不触碰引擎逻辑 |
| Q3 | 新代码目录：`VansonMod/Agent/`（方案原文）还是 `VansonMod/src/agent/`（贴合现有 `src/` 分层）？ | (a) 根级 `Agent/` (b) `src/agent/` | (b)，与 `src/core|memory|ui|utils` 一致，`-I.` 即可引用 |
| Q4 | HTTP 依赖：引入 GCDWebServer，还是用 BSD socket 自写？ | (a) GCDWebServer（引入三方） (b) 自写（零依赖，工作量大） | (a)，但需你确认"禁止第三方"是否成立 |
| Q5 | 硬件断点缺寄存器/调用栈：接受降级，还是授权修改 `VMDebugCore`？ | (a) 降级交付 PC+反汇编 (b) 授权改引擎导出寄存器快照 | (a)；改引擎违反铁律，必须你明确授权 |
| Q6 | 反汇编：沿用自研 `disasmOne`，还是引入 Capstone？ | (a) 沿用 (b) 引入静态库 | (a) 起步；(b) 作为 Phase 6 可选增强 |

---

## 15. 核验记录（可复现）

```bash
# 文件盘点
find VansonMod -name '*.h' -o -name '*.hpp' -o -name '*.mm' -o -name '*.cpp' | wc -l
ls VansonMod/src/core VansonMod/src/memory VansonMod/src/memory/core

# 确认方案附录 B 的文件名不存在
for f in Core/VMMemoryEngine.mm Core/VMPointerMap.mm Core/VMWatchpoint.mm \
         Core/VMDisasm.mm Core/VMRVA.mm Core/VMPluginBuilder.mm; do
  [ -e "VansonMod/$f" ] && echo "存在: $f" || echo "不存在: $f"
done

# 确认无 MCP / 三方依赖
grep -rn "MCP\|jsonrpc\|Streamable" VansonMod/src VansonMod/include
grep -rn "GCDWebServer\|capstone\|keystone\|SQLite\|libyaml" VansonMod/src VansonMod/include

# 确认只有 WVR 无 BVR
grep -n "__wvr\|__wcr\|__bvr\|__bcr" VansonMod/src/core/VMDebugCore.cpp

# 确认 stackTrace 恒空
grep -n "stackTrace" VansonMod/src/core/*.cpp VansonMod/src/core/*.mm

# 确认无 detach / kill 封装
grep -rn "detach\|SIGKILL" VansonMod/src VansonMod/include
```

全部结果与本文档一致。

---

**Phase 0 状态：待核对**。本文档经你确认（尤其 §11 差异矩阵与 §14 六个问题）后，方可进入 Phase 1。
