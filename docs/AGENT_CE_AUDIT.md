# AGENT_CE_AUDIT.md · 阶段 0 信息收集与代码勘察

> 阶段：0（只读勘察 + 文档输出；**未改动任何源码**）
> 仓库：`d:\workSpace\VansonMod`（`2942490390/VansonMod`，`main` 分支）
> 依据：`d:\workSpace\方案\流程.md`、用户阶段 0 提示词、当前仓库源码、Cheat Engine 官方 ceserver 协议与两个 ceserver-ios 参考实现。
> 生成日期：2026-12-20

---

## 0. 先读结论：冲突点与待确认项

以下问题在进入阶段 1 前需要明确；未确认前按“建议方案”记录，不擅自决定。

| # | 冲突/差异 | 依据 | 建议 |
|---|---|---|---|
| C1 | `流程.md §2.1` 指定使用 **GCDWebServer**；提示词阶段 2 要求“优先复用现有 8765 端口 MCP 实现；优先使用 GCDWebServer 或工程已有 HTTP 服务器” | 仓库实际已有 **自写 BSD socket HTTP/1.1 服务器** `Agent/VMMCPServer.mm`，全仓库零三方依赖，`Makefile` 无 GCDWebServer | **不引入 GCDWebServer**，在原 `VMMCPServer` 上扩展 Streamable HTTP（含 SSE）与端口/鉴权/计数；如你坚持用 GCDWebServer 请明确 |
| C2 | 流程/提示词 UI 文案要求显示 **`ceserver v5 · ARM64`** | 官方 `ceserver.h`（Cheat Engine master）与 gmh5225/0xiuks 移植版均定义 `CESERVERVERSION 6`，版本串 `"CHEATENGINE Network 2.3"`（`CMD_GETVERSION` 返回 `version=6`） | 协议层按 **v6** 实现；UI 文案建议显示 `ceserver v6 · ARM64`（或按截图继续显示 v5 仅作装饰，需你确认） |
| C3 | 现有 MCP 默认端口是 **8765**（`VMAgentSettings.mm:17`），目标端口是 **52737** | 代码事实 | 将默认端口改为 **52737**；已持久化的旧值 8765 建议自动迁移为 52737（读取时发现等于旧默认 8765 视为未设置，或一次性写入新默认），需你确认迁移策略 |
| C4 | 现有工具名为 `read_mem / write_mem / search / ...`（共 14 个）；提示词要求 `vm_list_processes / vm_memory_read / vm_memory_write ...` 约 20–35 个 | `Agent/VMToolRegistry.mm`；技能与 Orchestrator 内部按旧名调用 | 建议 **保留旧名作内部/兼容别名**，对外 MCP 暴露提示词规定的 `vm_*` 名称（或同时注册 `vm_*` 别名），避免破坏 `VMSkills`、`VMAgentOrchestrator`；具体命名策略需你确认 |
| C5 | 现有 MCP `protocolVersion` 返回 **`2025-11-25`**（非要求版本） | `Agent/VMMCPServer.mm:22` | 改为协商 `2024-11-05` / `2025-06-18`（回显客户端请求版本，不支持的回落 `2024-11-05`） |
| C6 | 提示词提到“Makefile 的 SOURCES 通配符”；实际 `Makefile` 是**显式文件清单** `VansonMod_FILES`，没有 SOURCES 通配 | `Makefile:12-117` | 所有新增 `.mm` 必须逐条加入 `VansonMod_FILES` |
| C7 | `流程.md §0.1` 要求把审计文档“提交”；提示词要求阶段 0 只汇报、不要进入阶段 1，且不要自动 push | 提示词“执行顺序与暂停规则” | 本次只写入 `docs/AGENT_CE_AUDIT.md`，**未 git commit / 未 push**；等你确认后再处理提交 |
| C8 | 流程阶段 1 说“scan 相关 → VansonMod 的扫描引擎” | CEServer 协议中**没有通用内存扫描命令**：CE 桌面端扫描由客户端自行循环调用 `CMD_VIRTUALQUERYEXFULL` + `CMD_READPROCESSMEMORY` 完成；仅额外有 `CMD_AOBSCAN(200)` | CE 扫描映射=提供区域枚举 + 内存读取；`CMD_AOBSCAN` 为可选增强（响应格式需在阶段 1 对照官方 `ceserver.c:1633` 精确确认，不编造） |
| C9 | 非越狱/TrollStore 环境无法本地 `make clean package FINALPACKAGE=1` | 当前工作区是 Windows（`Platform: win32`），无 macOS/Theos 工具链 | 阶段 5 的本地编译验证在本机不可执行；需在你提供的 macOS/Theos 环境或经你批准 push 后由 GitHub Actions 验证 |

---

## 1. 现有 Agent / MCP 实现分析

### 1.1 目录与文件清单

`Agent/`（Makefile 已收录）：

| 文件 | 角色 |
|---|---|
| `VMCoreAdapter.h/.mm` | 现有引擎的薄适配层：参数转换、NSError 收敛、串行队列 `_engineQueue`、长任务 `_opGate`、结果分页、watchpoint 游标 |
| `VMToolDefinition.h/.m` | 工具定义（name/desc/inputSchema/annotations/guard/handler） |
| `VMToolRegistry.h/.mm` | 工具注册、调用链 Guard → RateLimit → Audit → handler → Audit；14 个工具 |
| `VMMiddleware.h/.mm` | 限流（10 次/秒/工具）+ JSONL 审计写入 |
| `VMJSONRPC.h/.mm` | JSON-RPC 2.0 请求解析与响应构造（仅单对象，不支持 batch） |
| `VMMCPServer.h/.mm` | 进程内 MCP HTTP 传输 + JSON-RPC 分发（**自写 BSD socket**） |
| `VMBudget.h/.mm` | 内置 Agent 每次运行的回合/搜索/attach/槽位预算 |
| `VMElicitation.h/.mm` | 内置 Agent 危险操作弹窗确认 |
| `VMAgentOrchestrator.h/.mm` | 内置 Agent 主循环（OpenAI 兼容 `/chat/completions`） |
| `VMAuditLog.h/.mm` | JSONL 审计日志（10MB 轮转，5 份备份），路径 `VansonMod/Logs/agent-audit-YYYY-MM-DD.jsonl` |
| `VMKeychainHelper.h/.mm` | Keychain generic password 读写封装 |
| `VMAgentSettings.h/.mm` | Agent/MCP 设置模型（UserDefaults + Keychain） |
| `VMSkillDefinition.h/.mm`、`VMSkillRegistry.h/.mm`、`VMSkills/*.mm` | 内置 Agent Skill 体系 |
| `VMReportStore.h/.mm` | 大结果（>4KB）落盘 SQLite，句柄 `vm://report/<uuid>` |

`Agent/` 下新增目录（尚未创建）：`Agent/CE/`；`Agent/MCP/` 尚未创建。

`AgentUI/`：

| 文件 | 角色 |
|---|---|
| `VMAgentViewController.h/.mm` | 内置 Agent 对话页（目标输入、发送/停止、控制台输出） |
| `VMMCPSettingsViewController.h/.mm` | 当前 **“Agent / MCP”** 设置页（单一 MCP 开关/端口/Token/状态） |

`src/ui/main/VMSettingsViewController.mm:1247-1252` 显示设置项 `Agent / MCP`（副标题 `LLM 与 MCP Server`），`1305-1307` push `VMMCPSettingsViewController`。
> 注：`VMMCPSettingsViewController` 当前**没有** Base URL / 模型 / API Key 输入控件（`VMAgentViewController` 提示用户去配置，但该页实际未提供）；属既有缺口，本次不扩大范围，仅记录。

### 1.2 现有 MCP Server（`VMMCPServer`）

**传输层**：自写 BSD socket，`AF_INET / INADDR_LOOPBACK (127.0.0.1)`，`SO_REUSEADDR`，`listen(..., 16)`；`poll` 200ms 驱动 accept；`_acceptQueue`（串行）+ `_connectionQueue`（并发，`dispatch_semaphore` 限 8 连接）+ `_rpcQueue`（串行处理 RPC）；单连接读/写超时 5s；HTTP 头上限 16KB、体上限 1MB。**零三方依赖**。

**协议现状**（`Agent/VMMCPServer.mm`）：

| 项 | 现状 |
|---|---|
| 端口 | 从设置读取，默认 **8765**（`VMAgentSettings.mm:17`） |
| 路径 | 仅 `POST /mcp`（其它路径 404；非 POST 405） |
| 鉴权 | `Authorization: Bearer <token>`，常量时间比较；期望 Token 实时读自 `VMAgentSettings.mcpBearerToken`（Keychain），读不到时回退启动时缓存的 `_token`；失败 401 |
| Origin | 若带 `Origin` 仅允许 `http(s)://127.0.0.1` / `localhost`，否则 403（无 Origin 放行） |
| Content-Type | 若带则必须 `application/json*`，否则 415 |
| 响应 | **仅单 JSON 对象**（`application/json`），**无 SSE**，无 `Mcp-Session-Id` |
| JSON-RPC 方法 | `initialize`、`ping`、`tools/list`、`tools/call`；通知（无 id）返回 202；其它方法 -32601 |
| `initialize` | 返回 `protocolVersion = "2025-11-25"`（**不符合要求**）、`capabilities.tools.listChanged=false`、`serverInfo.name=VansonMod` |
| `tools/list` | 将 registry 的 `input_schema` 映射为 `inputSchema`；**没有默认启用工具过滤，也没有写入开关过滤** |
| `tools/call` | 直接调用 `VMToolRegistry callTool:args:error:`，结果 JSON 文本置入 `content[0].text`；工具错误返回 `isError:true` |
| 启动条件 | `VMMCPServer startWithPort:token:` 内部要求 `settings.mcpEnabled == YES`，否则记录 `lastError` 并返回；`token` 参数被忽略；若 Keychain 无 Token 会自动 `regenerateMCPToken` |
| 运行中修改端口 | `VMMCPSettingsViewController vm_portChanged:`：若运行中先 `stop`、写 `settings.mcpPort`、若原来启用则再次 `startWithPort:`（已有自动重启逻辑，但 `stop` 仅 `shutdown(fd)`，监听 fd 由 accept 循环异步 `close`，存在新 bind 与旧 fd 关闭的竞态风险） |
| 事件日志 | 仅 `NSLog` 错误；无实时日志缓冲、无 UI 日志区、无 REQ 计数 |

**当前工具清单（14 个，`VMToolRegistry.mm`）**：

| 工具名 | 风险注解 | 说明 |
|---|---|---|
| `read_mem` | readOnly | `address`、`type` 读内存 |
| `write_mem` | destructive | 写内存（**当前无默认禁用闸门**） |
| `search` | 非 readOnly | 精确/范围/模糊/邻近筛选 |
| `search_results` | readOnly | 结果集前 N 条（上限 500） |
| `pointer_chain` | readOnly | 指针链搜索（耗时，需 `_opGate`） |
| `disasm` | readOnly | 自研 ARM64 反汇编（1..64 条） |
| `watchpoint_set` | destructive | DBGWVR 观察点（**当前无默认禁用闸门**） |
| `watchpoint_clear` | 非 readOnly | 清除观察点 |
| `watchpoint_hits` | readOnly | 增量命中（adapter 侧游标） |
| `probe_env` | readOnly | 环境/越狱/槽位/范围 |
| `list_modules` | readOnly | 已加载模块 |
| `attach` | destructive | 附加进程（先拆观察点） |
| `detach` | destructive | adapter 置空 `targetTask/targetPid` |
| `get_report` | readOnly | 按句柄取大结果 |

- 工具名过滤：`listToolsWithIncludeRestricted:` 仅按 `rva_` 前缀在非越狱时隐藏（当前并无 `rva_*` 工具实际注册）。
- 调用链中间件：每工具 10 次/秒限流；前后写 `VMAuditLog`；结果 >4096 字节自动转 `VMReportStore` 句柄（Skill 线程与 `get_report` 豁免）。
- 内置 Agent 的 `VMSkills`、`VMAgentOrchestrator` 均按旧工具名调用，改名需保留兼容别名。

### 1.3 设置存储与 Keychain

| 项 | 存储位置 | Key / Service | 默认值 |
|---|---|---|---|
| LLM Base URL | NSUserDefaults | `VMAgentLLMBaseURL` | `https://api.openai.com/v1` |
| LLM Model | NSUserDefaults | `VMAgentLLMModel` | 空 |
| LLM Thinking Level | NSUserDefaults | `VMAgentLLMThinkingLevel` | 空 |
| MCP 启用开关 | NSUserDefaults | `VMAgentMCPEnabled` | NO |
| MCP 端口 | NSUserDefaults | `VMAgentMCPPort` | **8765** |
| LLM API Key | **Keychain** | service `com.vanson.mod.agent.llm`, account `api_key` | 无 |
| MCP Bearer Token | **Keychain** | service `com.vanson.mod.agent.mcp`, account `bearer_token` | 首次初始化生成 UUID 字符串 |

- Token 未写入 UserDefaults / plist / 日志（仅生成失败时 `NSLog` 错误描述）。
- Token 重新生成：`regenerateMCPToken` 覆盖 Keychain；鉴权时实时读 Keychain，因此旧 Token 立即失效（已有能力）。
- 尚无：CE 开关/端口/写入开关；MCP 写入与断点开关；CE 端口持久化。

### 1.4 设置页与日志 UI

`VMMCPSettingsViewController` 当前控件：`启用 MCP Server` 开关、`端口` 输入框、`Bearer Token` 显示（默认掩码，显示/隐藏）、`复制 Token`、`重新生成`、`状态` 标签（运行中显示 `运行中 · http://127.0.0.1:%d/mcp`，停止显示原因）。说明文案写明仅绑定 127.0.0.1、Token 存 Keychain、改端口运行中自动重启。
缺失：双 Tab（CE / MCP）、CE 全部控件、MCP 写入开关、Tools/Req 计数、SSE/协议版本展示、格式选择器与各 Agent 配置复制、端点 URL 复制、iproxy/adb 提示、实时日志区与复制/清空、Token 复制（现有仅有复制 Token，无配置导出）。

---

## 2. 现有内存引擎接口清单

### 2.1 类与职责

| 类 | 头/实现 | 职责 |
|---|---|---|
| `VMMemoryEngine` | `include/VMMemoryEngine.h` / `src/memory/VMMemoryEngine.mm` | 进程附加、内存读写、搜索、模块、指针、特征码、冻结、RVA 补丁数据、会话上下文 |
| `VMCore::MemoryCore` | `src/memory/core/MemoryCore.hpp/.cpp` | C++ 搜索引擎（快照、scan/nextScan、结果落盘、指针扫描、特征码） |
| `VMDebugEngine` / `VMDebug::DebugCore` | `src/core/VMDebugEngine.h/.mm`、`VMDebugCore.cpp` | 硬件数据观察点（仅 DBGWVR 4 槽）+ 自研反汇编 |
| `VMCore::SystemCore` | `src/core/SystemCore.hpp/.cpp` | 进程列表、远程模块、越狱检测 |
| `VMScriptManager` | `src/utils/managers/VMScriptManager.h/.mm` | JavaScriptCore 脚本运行时、`patchRVA/restoreRVA/readRVA` |
| `VMCoreAdapter` | `Agent/VMCoreAdapter.h/.mm` | 现有 Agent 引擎包装层（串行队列/错误归一/分页/游标） |

### 2.2 逐项接口与线程模型

| 能力 | 类/方法签名 | 线程/锁模型 | 备注 |
|---|---|---|---|
| 进程枚举 | `VMCore::SystemCore::getProcessList()` → `std::vector<ProcessInfo{pid,bundleID,path,name}>` | 无锁，调用线程直接 `sysctl(KERN_PROC_ALL)`；**跳过自身 pid**；`name = p_comm` | `VMCoreAdapter` 目前**未暴露**，需新增适配方法 |
| 附加 | `VMMemoryEngine - (BOOL)attachToPid:(pid_t)`（`VMMemoryEngine.mm:333`） | 无锁；调用线程直接 `task_for_pid`；成功后清空会话/快照/时间线/undo/lock/rva、重载模块、发 `VMProcessChangedNotification` | 失败返回 NO（无错误对象）；`VMCoreAdapter attachProcessWithPID:error:` 已封装为 `vm_sync` 串行 + 先拆观察点 |
| 分离 | 引擎无独立 detach；`VMCoreAdapter detachProcessWithError:` 置空 `targetTask/targetPid` | adapter `vm_sync` 串行 | 未 `mach_port_deallocate` 旧 task port（既有小缺陷） |
| 内存读（原始字节） | `VMMemoryEngine - (NSData *)readRawMemory:(uint64_t)address length:(size_t)len`（`:1452`） | **同步**，无锁；内部 `MemoryCore::readMemory` → `mach_vm_read_overwrite` | 失败返回 nil；`VMCoreAdapter` 目前未暴露原始字节接口（需新增 `readRawMemoryAt:length:error:` 经 `_engineQueue`） |
| 内存读（格式化） | `- (NSString *)readAddress:type:`（`:1270`）、`readStringAtAddress:encoding:maxBytes:`（`:1322`） | 同步，无锁 | 占位失败串 `"(Null)"` / `"? ?"`；`VMCoreAdapter readMemWithAddress:type:error:` 已封装（并判定哨兵） |
| 内存写（原始字节） | `- (BOOL)writeRawData:(NSData *)data toAddress:(uint64_t)`（`:1316`） | 同步，无锁；`MemoryCore::writeMemory` → `mach_vm_write` | 失败 NO；需经 adapter 串行队列并受写入闸门控制 |
| 内存写（格式化） | `- (BOOL)writeAddress:value:type:`（`:1376`）、`writeStringAtAddress:...` | 同步，无锁 | 副作用：会同步更新 lock 项的 val；`VMCoreAdapter writeMemWithAddress:type:value:error:` 已封装（`UInt64` 十进制字符串约束需注意） |
| 扫描 | `- (void)scanMemoryWithMode:valStr:dataType:fuzzyType:isNextSearch:completion:`（`:980`） | 内部 `dispatch_async(global HIGH)`，完成回调回**主队列**；无锁，结果落盘 `MemoryCore` | `VMCoreAdapter searchWithValue:type:condition:error:` 用 `dispatch_semaphore` + 30s 超时桥接，并受 `_opGate` 限制（`vm_acquireOp:`） |
| 邻近距离扫描 | `- (void)scanNearbyWithTarget:dataType:range:completion:`（`:1052`） | 同上（global → 主队列回调） | adapter 暂未暴露 |
| 筛选结果 | `- (void)filterResultsWithMode:val1:val2:type:completion:`（`:1081`） | 同上 | 语义映射到 `search` 的 `gt/lt/inc/dec/chg/unchanged` |
| 结果读取 | `- (VMScanResultItem *)getResultItemAtIndex:dataType:`（`:1151`）；`resultCount` | 同步，单条随机读落盘结果 | adapter `getSearchResultsWithLimit:error:` 在 `_engineQueue` 分页读取上限 500，受 `_opGate` 限制 |
| 模块枚举 | `VMMemoryEngine - (NSArray<VMModuleInfo *> *)loadRemoteModules`（`:1568`） | 同步，`task_info(TASK_DYLD_INFO)` + `mach_vm_read_overwrite`，上限 5000，缓存 `_cachedModules` | 需已 attach；`name` 为 lastPathComponent，`path` 完整路径，`size = calculateMachOSizeForAddress:`；adapter `listModulesWithError:` 返回 `{name,base,end,size,path}` |
| 模块查找 | `findModuleBaseAddress:`（`:2965`）、`findModuleForAddress:`（`:1677`）、`symbolicateAddress:`（`:1704`） | 同步，使用 `_cachedModules` | 可用于 RVA→绝对地址、地址符号化 |
| 指针链 | `VMMemoryEngine autoSearchPointerChainObjCEx:...` 等；`VMCoreAdapter pointerChainFrom:depth:error:` | 引擎 global queue → 主队列回调；adapter 用 `_workQueue` 并发 + `_opGate` + 120s 超时桥接 | 需大量内存/时间 |
| 反汇编 | `VMDebugEngine - (NSArray<NSDictionary *> *)disassembleAt:countBefore:countAfter:moduleName:`（`.h:69`） | 同步，逐条 4 字节 `mach_vm_read_overwrite`；无锁 | 自研 `disasmOne` 解码器（非 Capstone）；adapter `disasmAt:count:error:` 已封装 |
| 硬件观察点 | `VMDebugEngine addWatchpoint:type:size:`（`:51`）、`removeWatchpoint:`（`:54`）、`hitsForSlot:`（`:63`） | 装/卸持 `DebugCore::_mutex`；异常线程独立 `std::thread`；命中回调 `dispatch_async` 主队列 | **仅 DBGWVR 4 槽数据观察点**；无 DBGBVR 代码断点、无寄存器导出、无调用栈；`isAvailable` 依赖 `isDeviceJailbroken`（TrollStore 返回 NO）；adapter `setWatchpointAt:mode:error:` / `clearWatchpointAt:` / `getWatchpointHitsWithCursor:` 已封装 |
| RVA Patch | `VMScriptManager - (BOOL)patchRVA:offset:patchHex:` / `restoreRVA:offset:originalHex:` / `readRVA:offset:length:`（`.h:98-111`，`.mm:1120+`） | 同步；直接 `mach_vm_protect(RW|COPY)` → `mach_vm_write` → `mach_vm_protect(RX)` → 回读；**无越狱门控** | 非越狱环境可能失败或触发系统保护，**必须在适配器层先判 `isDeviceJailbroken` 返回明确错误** |
| 脚本执行 | `VMScriptManager - (void)runScript:completion:`（`.mm:68`） | `dispatch_async(global DEFAULT)` → 完成后回调（需查 completion 线程）；无锁 | 暴露 `JSExport` 35+ 方法，含写/补丁/冻结，属最高风险；脚本执行需同步桥接与越狱/写入闸门 |
| 内存区域枚举 | **无现成接口** | — | CE 需要 `mach_vm_region_recurse_64` / `vm_region_recurse_64`，需在 `VMCEServerAdapter` 新增（不修改引擎） |
| 线程枚举 / 挂起恢复 / 寄存器 | **无对应接口**（`VMDebugCore` 内部有异常寄存器读取但读完即丢） | — | CE 调试类命令统一在协议层返回失败并记录降级日志 |

### 2.3 线程模型小结（适配器设计前提）

- `VMMemoryEngine` 的同步读写无内部锁，多线程并发直接调用不安全；搜索/筛选/指针为异步（结果回调回主队列）。
- `VMCoreAdapter` 已提供：
  - `_engineQueue` 串行队列 + 可重入 `vm_sync:`（所有同步引擎调用应经此队列）；
  - `_opGate`（信号量 1）串行化“长任务”（搜索/指针/分页）并带超时；
  - `_workQueue` 并发队列用于指针链等异步桥接；
  - `_hitLock` 保护观察点命中游标。
- 新 CE 适配器与 MCP 扩展应**共用 `VMCoreAdapter` 的串行入口**，不要另建直接访问 `VMMemoryEngine` 的网络线程路径；新增原始读写方法也走 `vm_sync:`。
- 注意：`VMMemoryEngine attachToPid:` 在调用线程发 `VMProcessChangedNotification`；CE `OPENPROCESS` 必须从连接队列（非主线程）调用，且串行化。

---

## 3. CEServer 命令 ↔ VansonMod 引擎接口映射表

### 3.1 协议来源与事实基线

- 官方协议定义：`cheat-engine/cheat-engine` 的 `Cheat Engine/ceserver/ceserver.h`、`ceserver.c`（已核对 `CMD_*` 数值与结构体）。
- 参考实现：
  - `gmh5225/ceserver-ios`：ObjC++/C 移植，`ceserver.mm`、`api.mm`、`porthelp.mm`（本机临时缓存 `api.mm`、`porthelp.mm` 已读；其 README 说明依赖越狱、CE 7.5 验证）；
  - `0xiuks/ceserver-ios`：jailbreak/jailed 双构建，调试/断点/寄存器能力较完整，但其 jailed 采用注入 dylib 模式；其 `ceserver.c` 同样无显式越狱门控，平台层返回失败时协议层表现为“失败回包”。
- 关键协议事实：
  - **全部结构体 `#pragma pack(1)`，小端字节序**（iOS arm64 与 CE PC 均小端，无需字节交换）。
  - 命令帧：每连接 1 字节命令 ID 开头，随后命令专属请求体；响应按命令定义直接写回；无统一帧头。
  - 版本：`CESERVERVERSION = 6`，`versionstring = "CHEATENGINE Network 2.3"`（23 字节）。
  - `CMD_GETVERSION` 响应：`CeVersion{int version; unsigned char stringsize;} = 5 字节` + `stringsize` 字节字符串 = **28 字节**（阶段 1 实测确认字符串长度 23）。
  - 句柄 `HANDLE = uint32_t`，0 无效，从 1 递增分配，需带引用计数（官方 `porthelp.mm` 无锁，我们需加锁）。
  - **扫描**：通用内存扫描由 CE 客户端通过 `CMD_VIRTUALQUERYEXFULL` + 重复 `CMD_READPROCESSMEMORY` 完成；服务端没有通用 scan 命令。`CMD_AOBSCAN(200)` 为额外命令（见 §3.3 待确认项）。
  - **`CMD_VIRTUALQUERYEXFULL` 实际发送的结构是 `RegionInfo{uint64 baseaddress; uint64 size; uint32 protection; uint32 type;}`（24 字节）**；注意不要误用 `ceserver.h` 里 `CeVirtualQueryExFullOutput` 的字段顺序（`protection,type,base,size`），官方/移植实现发送的是 `api.h` 的 `RegionInfo` 顺序。
  - **`CMD_READPROCESSMEMORY` 压缩**：请求中 `compress` 非 0 时，响应不是 `CeReadProcessMemoryOutput + 数据`，而是 `uncompressedSize + compressedSize + zlib deflate 数据`（官方按 64KB 块压缩；gmh5225/0xiuks 实现有该分支）。需链接 `zlib`（`VansonMod_LIBRARIES` 加 `z`）。

结构体布局（pack(1)）：

| 结构体 | 字段（顺序） | 大小 |
|---|---|---|
| `CeVersion` | `int version; uint8 stringsize;` + 字符串 | 5 + N |
| `CeCreateToolhelp32Snapshot` | `DWORD dwFlags; DWORD th32ProcessID;` | 8 |
| `CeProcessEntry` | `int result; int pid; int processnamesize;` + 名字 | 12 + N |
| `CeModuleEntry` | `int32 result; int64 modulebase; int32 modulepart; int32 modulesize; uint32 modulefileoffset; int32 modulenamesize;` + 名字 | 28 + N |
| `CeVirtualQueryExInput` | `int handle; uint64 baseaddress;` | 12 |
| `CeVirtualQueryExOutput` | `uint8 result; uint32 protection; uint32 type; uint64 baseaddress; uint64 size;` | 25 |
| `CeVirtualQueryExFullInput` | `int handle; uint8 flags;` | 5 |
| `RegionInfo`（实际发送） | `uint64 baseaddress; uint64 size; uint32 protection; uint32 type;` | 24 |
| `CeReadProcessMemoryInput` | `uint32 handle; uint64 address; uint32 size; uint8 compress;` | 17 |
| `CeReadProcessMemoryOutput` | `int read;` + read 字节数据（或压缩流） | 4 |
| `CeWriteProcessMemoryInput` | `int32 handle; int64 address; int32 size;` + 数据 | 16 + N |
| `CeWriteProcessMemoryOutput` | `int32 written;` | 4 |
| `CeSetBreapointInput` | `HANDLE hProcess; int tid; int debugreg; uint64 Address; int bptype; int bpsize;` | 28 |
| `CeRemoveBreapointInput` | `HANDLE hProcess; uint32 tid; uint32 debugreg; uint32 wasWatchpoint;` | 16 |
| `CeSuspendThreadInput` / `CeResumeThreadInput` | `HANDLE hProcess; int tid;` | 8 |
| `CeChangeMemoryProtection` | `HANDLE hProcess; uint64 address; uint32 size; uint32 windowsprotection;` | 20 |
| `CeAobScanInput` | `HANDLE hProcess; uint64 start; uint64 end; int inc; int protection; int scansize;` | 32 |

Windows 常量（`porthelp.h`）：`TH32CS_SNAPPROCESS=0x2`、`TH32CS_SNAPTHREAD=0x4`、`TH32CS_SNAPMODULE=0x8`、`TH32CS_SNAPFIRSTMODULE=0x40000000`；`PAGE_NOACCESS=1`、`PAGE_READONLY=2`、`PAGE_READWRITE=4`、`PAGE_WRITECOPY=8`、`PAGE_EXECUTE=16`、`PAGE_EXECUTE_READ=32`、`PAGE_EXECUTE_READWRITE=64`；`MEM_MAPPED=0x40000`、`MEM_PRIVATE=0x20000`；`VQE_PAGEDONLY=1`、`VQE_DIRTYONLY=2`、`VQE_NOSHARED=4`；架构枚举：i386=0、x86_64=1、arm32=2、arm64=3。

### 3.2 命令映射表

说明：状态列中 **适配** = 通过新适配器映射到现有引擎；**复用** = 协议层直接处理/复用现有能力；**降级** = 非越狱或引擎无能力时在协议层明确返回失败并记录日志；**门控** = 受 `allowRemoteWrite` 控制。

| 命令 ID | 命令 | 请求 / 响应 | VansonMod 映射 | 状态 |
|---|---|---|---|---|
| 0 | `CMD_GETVERSION` | 无请求 → `CeVersion(version=6)` + `"CHEATENGINE Network 2.3"`（28 字节） | 协议常量，无需引擎 | 复用 |
| 1 | `CMD_CLOSECONNECTION` | 无 → 关闭当前连接/线程 | 关闭 socket，取消连接任务；不影响监听与另一服务 | 复用 |
| 2 | `CMD_TERMINATESERVER` | 无 | **只停止 CE 服务/关闭连接，绝不 `exit(0)`**（避免杀 App） | 适配（安全改写） |
| 3 | `CMD_OPENPROCESS` | `int pid` → `int handle`（0=失败） | `VMCoreAdapter attachProcessWithPID:error:`（串行队列）取得 `VMMemoryEngine.targetTask`；句柄表登记 pid/引用计数；同 pid 复用句柄 | 适配 |
| 4 | `CMD_CREATETOOLHELP32SNAPSHOT` | `CeCreateToolhelp32Snapshot{DWORD flags, DWORD pid}` → `HANDLE`（4 字节） | 进程/模块快照对象：进程源 `SystemCore::getProcessList()`（或 sysctl 含自身）；模块源 `VMMemoryEngine loadRemoteModules`（需目标已 attach）；线程快照对象返回空表 | 适配 |
| 5 | `CMD_PROCESS32FIRST` | `HANDLE` → `CeProcessEntry{result=1,pid,namesize}+name`，结束返回 `{result=0}` | 快照迭代器 | 适配 |
| 6 | `CMD_PROCESS32NEXT` | 同上 | 同上 | 适配 |
| 7 | `CMD_CLOSEHANDLE` | `HANDLE` → `int 1` | 句柄表引用计数递减/释放；进程句柄释放不销毁引擎附加（或按策略仅释放句柄） | 适配 |
| 8 | `CMD_VIRTUALQUERYEX` | `CeVirtualQueryExInput{HANDLE,uint64 addr}` → `CeVirtualQueryExOutput`（25 字节） | 新增区域遍历：`mach_vm_region_recurse_64(targetTask, ...)`；`vm_prot` 映射 `PAGE_*`；类型 `MEM_PRIVATE`/`MEM_MAPPED` | 适配（新增） |
| 9 | `CMD_READPROCESSMEMORY` | `{handle, address, size, compress}` → 未压缩：`int read` + bytes；压缩：`uint32 uncompressedSize + uint32 compressedSize + deflate` | `VMCoreAdapter readRawMemoryAt:length:error:`（新增，经 `vm_sync`）→ `VMMemoryEngine readRawMemory:length:`；失败回 `read=0`；限制单次读取上限 | 适配 |
| 10 | `CMD_WRITEPROCESSMEMORY` | `{handle, address, size}` + 数据 → `int written` | **先判 `allowRemoteWrite`**：关闭时不读引擎、已读完数据后回 `written=0` 并记录“写操作被拦截”；开启时 `VMCoreAdapter writeRawMemory:toAddress:error:`（新增，经 `vm_sync`）→ `writeRawData:toAddress:` | 门控 + 适配 |
| 11 | `CMD_STARTDEBUG` | `HANDLE` → `int result` | 非越狱/无调试能力：读完请求体后回 `0`，记录降级；不触发 Mach 异常端口 | 降级 |
| 12 | `CMD_STOPDEBUG` | 请求体按官方 `ceserver.c` 为准（可能为 `HANDLE`；**待核对**） → `int result=0` | 不调用引擎/调试器；必须精确消费请求字节以保持流同步 | 降级 |
| 13 | `CMD_WAITFORDEBUGEVENT` | `struct {HANDLE pHandle; int timeout;}`（8 字节）→ `int r=0` | 立即回 0（无调试事件） | 降级 |
| 14 | `CMD_CONTINUEFROMDEBUGEVENT` | `struct {HANDLE pHandle; int tid; int ignore;}`（12 字节）→ `int 0` | 读完回 0 | 降级 |
| 15 | `CMD_SETBREAKPOINT` | `CeSetBreapointInput`（28 字节）→ `int result` | 现有引擎仅 DBGWVR 数据观察点，无 DBGBVR/调试寄存器/代码断点，且非越狱 `isAvailable=NO`；统一消费后回 `0`/失败并记录“当前环境不支持断点/调试寄存器” | 降级 |
| 16 | `CMD_REMOVEBREAKPOINT` | `CeRemoveBreapointInput`（16 字节）→ `int result` | 同上回 0/-1 | 降级 |
| 17 | `CMD_SUSPENDTHREAD` | `CeSuspendThreadInput`（8 字节）→ `int result` | 无线程挂起接口 → 回 `-1`（失败）并日志 | 降级 |
| 18 | `CMD_RESUMETHREAD` | `CeResumeThreadInput`（8 字节）→ `int result` | 回 `-1` | 降级 |
| 19 | `CMD_GETTHREADCONTEXT` | `struct{HANDLE, uint32 tid;}`（8 字节）→ 失败时仅 `uint32 result=0`（4 字节） | 无寄存器导出 → 回 0 | 降级 |
| 20 | `CMD_SETTHREADCONTEXT` | `struct{HANDLE, uint32 tid, uint32 structsize;}`（12 字节）+ `structsize` 字节 → `uint32 result=0` | 读完整个 payload 后回 0（含 structsize 上限校验） | 降级 |
| 21 | `CMD_GETARCHITECTURE` | `HANDLE`（4 字节，CE 7.4.1+）→ `uint8 arch` | arm64 返回 `3`；即使句柄无效也安全返回 `3`（避免 CE 无法识别） | 复用 |
| 22 | `CMD_MODULE32FIRST` | `HANDLE` → `CeModuleEntry{result=1,...}+name`，结束 `{result=0}` | 模块快照：`VMCoreAdapter listModulesWithError:` / `loadRemoteModules`；`modulebase=loadAddress`，`modulesize=size`，`modulepart=0`，`modulefileoffset=0`，名字用 `path`（缺省 `name`） | 适配 |
| 23 | `CMD_MODULE32NEXT` | 同上 | 同上 | 适配 |
| 24 | `CMD_GETSYMBOLLISTFROMFILE` | `struct{uint32 fileoffset; uint32 symbolpathsize;}` + path → 失败 `uint64 0`（8 字节） | 不访问文件系统；按上游/0xiuks 失败回包 | 降级 |
| 25 | `CMD_LOADEXTENSION` | 官方未实现（默认分支） | 记录日志并按官方 default 处理（不触碰引擎） | 降级 |
| 26-36 | 其它（`ALLOC/FREE/CREATETHREAD/LOADMODULE/SPEEDHACK/...`） | — | 未实现；若收到，记录日志并按上游 default 处理（避免误回包破坏流）；`CHANGEMEMORYPROTECTION(36)` 见下 | 降级 |
| 31 | `CMD_VIRTUALQUERYEXFULL` | `CeVirtualQueryExFullInput{HANDLE, uint8 flags}`（5 字节）→ `uint32 count` + `count * RegionInfo`（24 字节/条） | 同 `VIRTUALQUERYEX`，一次遍历全部 region；按 flags 过滤（`VQE_NOSHARED` 等尽量支持，未知位忽略） | 适配（新增） |
| 32 | `CMD_GETREGIONINFO` | `CeVirtualQueryExInput`（12 字节）→ `CeVirtualQueryExOutput`（25 字节）+ `uint8 len` + mapsline | 区域查询 + 尽力从模块表匹配地址所属模块路径作为 mapsline（找不到回空串） | 适配（新增） |
| 33 | `CMD_GETABI` | 无 → `uint8 1`（非 Windows ABI） | 常量 | 复用 |
| 34 | `CMD_SET_CONNECTION_NAME` | `uint32 namelength` + 字节 | 仅用于日志前缀；限制长度上限 | 复用 |
| 35 | `CMD_CREATETOOLHELP32SNAPSHOTEX` | `CeCreateToolhelp32Snapshot`（8 字节）→ 分支响应：<br>• `SNAPTHREAD`：`int threadCount=0`（4 字节）；<br>• `SNAPMODULE`：流式 `CeModuleEntry` 序列 + 结束标记 `CeModuleEntry{result=0,modulenamesize=0}`（28 字节）；<br>• 其它（如 `SNAPPROCESS`）：`HANDLE`（4 字节） | 线程枚举无接口 → 空列表降级；模块列表复用 `loadRemoteModules`；进程快照同 CMD 4；模块快照流式写完后关闭句柄 | 适配 + 降级 |
| 36 | `CMD_CHANGEMEMORYPROTECTION` | `CeChangeMemoryProtection`（20 字节）→ 按 0xiuks 移植版为 `uint32 result + uint32 oldprot`（8 字节，**阶段 1 对照官方 `ceserver.c` 确认**） | 受 `allowRemoteWrite` 门控；非越狱环境/代码页保护失败时返回 `result=0`，不崩溃；开启且允许时用 `mach_vm_protect` 映射 `PAGE_*` | 门控 + 降级 |
| 37 | `CMD_GETOPTIONS` | 无 → `int16 0`（2 字节） | 常量（无扩展选项） | 复用 |
| 44 | `CMD_GETCESERVERPATH` | 无 → string16 `.`（`uint16 len=1` + `.`，3 字节） | 常量 | 复用 |
| 45 | `CMD_ISANDROID` | 无 → `uint8 0` | 常量（iOS） | 复用 |
| 200 | `CMD_AOBSCAN` | `CeAobScanInput`（32 字节）→ **响应格式待按官方 `ceserver.c:1633` 核对** | 可选：映射到 `VMMemoryEngine scanSignature`（或 `scanMemoryWithMode`）；普通 CE 扫描不依赖此命令；阶段 1 先核实再实现，**不编造响应** | 待确认/可选 |
| 其它 | 未列命令（含 `255 COMMANDLIST2`） | 无响应 | 记录 `[CE] unknown command N`，按上游默认结束当前连接；不触碰引擎 | 降级 |

**非越狱降级总原则**：
- 协议层**先完整读取该命令的请求体**，再返回失败码；避免流错位导致 CE 后续命令错乱。
- 断点/调试寄存器/线程上下文/挂起恢复/调试事件：`STARTDEBUG→0`、`SETBREAKPOINT/REMOVE→0`、`GETTHREADCONTEXT→0`、`SETTHREADCONTEXT→0`、`SUSPEND/RESUME→-1`、`WAIT/CONTINUE→0`；写入日志 `[CE] 降级：非越狱/引擎不支持 ...`。
- RVA Patch（由 CE 通过写内存实现，或 MCP 工具 `vm_rva_patch`）：先检查 `isDeviceJailbroken`；非越狱在协议/工具层直接返回明确错误，不调用 `VMScriptManager patchRVA:`（避免 AMFI/闪退风险）。
- 所有引擎失败（未附加、读失败、写失败）都要安全返回协议失败码，不抛异常、不解引用空指针。

---

## 4. 可复用 / 需新增 / 冲突点

### 4.1 可直接复用

- `Agent/VMMCPServer.mm`：自写 BSD socket HTTP 传输骨架、请求解析、Origin/鉴权、JSON-RPC 分发、连接限流；可扩展为 Streamable HTTP + SSE + 计数/日志，**无需 GCDWebServer**。
- `Agent/VMJSONRPC.h/.mm`：单请求 JSON-RPC 解析/响应构造。
- `Agent/VMToolRegistry.mm` + `VMToolDefinition` + `VMMiddleware` + `VMAuditLog` + `VMReportStore`：工具注册/限流/审计/大结果句柄；扩展工具与闸门即可。
- `Agent/VMCoreAdapter.h/.mm`：串行队列 `_engineQueue`、`_opGate`、读/写/搜索/模块/反汇编/观察点/附加的封装；在其上增加原始读写、进程列表、RVA/脚本同步桥接。
- `Agent/VMKeychainHelper`、`Agent/VMAgentSettings`：Keychain 封装与设置模型；增加 CE/MCP 新字段。
- `AgentUI/VMMCPSettingsViewController`：现有 Token/端口/开关交互可迁移进双 Tab。
- `VMMemoryEngine` / `VMDebugEngine` / `SystemCore` / `VMScriptManager`：现有引擎能力；**不改签名和线程模型**。
- 参考协议代码（gmh5225/ceserver-ios `ceserver.h`/`porthelp`/`api` 思路）：只取协议常量、packed 结构、句柄表与命令分发逻辑，不引入其 `main()`、直接 `mach_vm_*`、`exit(0)` 与 `0.0.0.0` 绑定。

### 4.2 需要新增

- CE 协议层（`Agent/CE/`）：协议结构/常量、线程安全句柄表、命令分发 TCP 服务、引擎适配器（含区域枚举、调试降级、写闸门）。
- 共享实时日志中心：`[CE]` / `[MCP]` 前缀、时间戳、订阅回调（主队列）、复制/清空。
- 多 Agent 配置导出器：按当前端口/Token 生成 Cursor/CodeBuddy/WorkBuddy/Codex/Antigravity/dsh-go/OpenMinis 片段与端点 URL。
- MCP 扩展：SSE/JSON 自适应、协议版本协商、工具启用/写闸门、REQ/TOOLS 计数、端口 52737、MCP Tool 名称/新增工具（进程列表、RVA 反汇编/Patch、脚本执行、内存扫描范围参数等）。
- UI：双 Tab 桌面通道页 + 日志区 + 复制按钮 + Token 控制 + 格式选择器 + 转发提示。
- `docs/AGENT_CE_AUDIT.md`（本文档）。

### 4.3 冲突/风险代码点

| 点 | 说明 | 处理 |
|---|---|---|
| `VMMCPServer` 协议版本写死 `2025-11-25` | 与要求不符 | 阶段 2 修正为协商 2024-11-05 / 2025-06-18 |
| `VMMCPServer` 仅有 JSON 响应 | 无 SSE | 阶段 2 按 `Accept` 适配 SSE |
| `VMToolRegistry` 无启用策略/写闸门 | 当前 `write_mem`、`watchpoint_set` 默认可用 | 阶段 2 在 `tools/list` 与 `tools/call` 双重校验写开关；协议层拦截 |
| 工具名与提示词不一致 | 现有 14 个旧名 | 阶段 2 加 `vm_*` 名称/别名，保留旧名供 Skill/Orchestrator 使用 |
| 默认端口 8765 | 与 52737 冲突 | 阶段 2 改默认并迁移（见 C3） |
| `VMMemoryEngine` 无原始读写 adapter 暴露 | CE 需要任意字节读写 | 阶段 1 在 `VMCoreAdapter` 增 `readRawMemoryAt:length:error:` / `writeRawMemory:toAddress:error:`，走现有 `vm_sync` 串行队列 |
| 无进程列表 adapter 接口 | CE 需要进程列表 | 阶段 1 在 `VMCoreAdapter` 增 `listProcessesWithError:`（来源 `SystemCore::getProcessList()`；建议补充自身进程/去重策略） |
| 无内存区域枚举接口 | CE `VirtualQueryEx(Full)` | 阶段 1 在 `VMCEServerAdapter` 直接用 `mach_vm_region_recurse_64` 读取 `engine.targetTask`，不修改引擎 |
| 单引擎单 `targetTask` | CE 与 MCP 共享一个全局附加进程 | 所有 attach 经同一个 adapter 串行队列；CE 切换目标会清空 MCP 的搜索会话——需文档提示；两服务仍独立启停，不因一个停止而中断另一个 |
| `attachToPid:` 在调用线程发通知 | 可能从网络线程发出 | CE `OPENPROCESS` 在连接队列执行；通知观察者需注意线程（既有行为，不新增主线程依赖） |
| `VMMemoryEngine.readMemory:size:` 已知缺陷 | 与远端地址混用 | **禁止**使用；统一用 `readRawMemory:length:` |
| `VMScriptManager patchRVA:` 无越狱门控 | 非越狱可能闪退 | 适配器/工具层先判 `isDeviceJailbroken`，不支持时返回明确 `NSError` |
| `VMDebugEngine` 仅 WVR 且 TrollStore 禁用 | CE 断点/寄存器不可用 | 协议层统一返回失败并日志；不尝试映射到 WVR |
| `VMMCPServer stop` 异步 close 监听 fd | 改端口立即重启可能 bind 竞态 | 阶段 2 让 `stop` 同步关闭/等待 accept 循环退出后再重启；CE 服务同理 |
| Token 输出面 | 新增配置导出会包含 Token | 仅写入剪贴板（用户主动点击）；界面默认隐藏；日志/审计/NSLog 禁止输出 Token 与 Authorization 头 |

---

## 5. 预计修改 / 新增文件清单

### 5.1 新增文件

| 文件 | 作用 | 阶段 |
|---|---|---|
| `docs/AGENT_CE_AUDIT.md` | 本审计文档 | 0 |
| `Agent/CE/VMCESProtocol.h` | CEServer 命令 ID、Windows 常量、`#pragma pack(1)` 结构体、架构枚举、`static_assert` 尺寸校验（依据官方 `ceserver.h`/`porthelp.h`/`api.h`） | 1 |
| `Agent/CE/VMCESHandleTable.h/.mm` | 线程安全句柄表（进程/进程快照/模块快照/线程空快照），基于 `porthelp.mm` 思路加 `NSLock` 与引用计数 | 1 |
| `Agent/CE/VMCEServerAdapter.h/.mm` | 协议→引擎适配器：进程/模块快照、附加、原始读写、区域枚举、模块路径匹配、架构、调试降级、RVA/保护降级、写闸门回调 | 1 |
| `Agent/CE/VMCEServer.h/.mm` | TCP 监听 `127.0.0.1:52736`、accept/连接循环、命令分发、zlib 压缩读写、日志/命令计数、`allowRemoteWrite` 协议层拦截、启动/停止/lastError | 1 |
| `Agent/VMDesktopLog.h/.mm` | 共享实时通信日志（环形缓冲、`[CE]/[MCP]` 前缀、时间戳、订阅、复制文本、清空） | 4（阶段 1 可先落最小实现） |
| `Agent/VMAgentConfigExporter.h/.mm` | 各 Agent 配置片段生成（Cursor/CodeBuddy/WorkBuddy/Codex/Antigravity/dsh-go/OpenMinis）与端点 URL | 3 |
| `Agent/MCP/VMMCPToolPolicy.h/.mm`（可选） | 工具风险分组/启用策略（默认只读、写/断点/补丁/脚本门控）；也可直接在 `VMToolRegistry` 内实现 | 2 |

> `流程.md §2.1` 提到的 `Agent/MCP/VMMCPHTTPServer.h/.mm`、`VMMCPDispatcher.h/.mm`、`VMMCPToolRegistry.h/.mm`：因现有 `VMMCPServer`/`VMJSONRPC`/`VMToolRegistry` 已提供等价能力，建议**不拆新文件**，直接扩展现有文件；若后续决定拆目录再迁移（见 C1）。

### 5.2 修改文件

| 文件 | 修改内容 | 阶段 |
|---|---|---|
| `Makefile` | 逐条加入新 `.mm`（`VansonMod_FILES`）；`VansonMod_LIBRARIES` 增加 `z`（zlib，用于 CEServer 压缩读响应） | 1/2 |
| `Agent/VMAgentSettings.h/.mm` | 新增 `ceEnabled`(NO)、`cePort`(52736)、`ceAllowRemoteWrite`(NO)、`mcpAllowWrite`(NO)；`mcpPort` 默认改 52737（含 8765 迁移）；保留 Token Keychain 逻辑 | 1/2 |
| `Agent/VMCoreAdapter.h/.mm` | 新增 `readRawMemoryAt:length:error:`、`writeRawMemory:toAddress:error:`、`listProcessesWithError:`（均经 `vm_sync`）；可选 `patchRVA`/`scriptExecute` 同步桥接与越狱门控 | 1/2 |
| `Agent/VMToolRegistry.h/.mm` | 新增 `vm_*` 工具/别名与风险分组；与设置联动过滤 `tools/list`；写/断点/补丁/脚本类工具在调用时二次校验（不只靠隐藏）；保留旧名供 Skill/Orchestrator 使用 | 2 |
| `Agent/VMMCPServer.h/.mm` | 默认/配置端口 52737；协议版本协商（2024-11-05 / 2025-06-18）；SSE/JSON 自适应；`initialize` 兼容握手；`tools/list` 只返回启用工具；`tools/call` 二次闸门；REQ 计数；日志回调（`[MCP]`）；`stop` 后重启竞态修复；可选 `Mcp-Session-Id` | 2 |
| `AgentUI/VMMCPSettingsViewController.h/.mm` | 改造为双 Tab 桌面通道页（标题/入口文案可改“桌面通道”）：CE Tab、MCP Tab、Token 显示/复制/重新生成、状态标签（OFFLINE/ONLINE、PRO、MCP 2024-11-05、TOOLS N · REQ M、端点）、端口输入与运行中自动重启、复制 CE 地址/iproxy 命令、复制 MCP 配置 JSON（格式选择器）/端点 URL、写入开关、127.0.0.1 与 USB 转发提示、底部实时日志（复制/清空） | 4（1/2 先接基础控件） |
| `src/ui/main/VMSettingsViewController.mm` | 设置入口标题/说明按“桌面通道”调整（如需）；仍 push 该页 | 4 |
| `Agent/VMAgentOrchestrator.mm` / `VMSkills` | 预期无需修改（旧工具名保留） | — |

---

## 6. 风险点与降级方案

### 6.1 风险

1. **协议字节级错误**：packed 结构、字段顺序（尤其 `RegionInfo` vs `CeVirtualQueryExFullOutput`）、字符串长度前缀、zlib 压缩流布局任一错误都会导致 CE 解析失败/断连。→ 阶段 1 加 `static_assert` 校验每个结构尺寸，并用 PC/本地 mock 脚本逐命令回放。
2. **CE 扫描性能与超时**：CE 桌面扫描会发起大量 `READPROCESSMEMORY`（小粒度请求），全部串行落到 `VMCoreAdapter` 队列；单连接不可复用 HTTP 超时；必须设置 `TCP_NODELAY`、取消 CE 连接的短读超时、控制单次读取/分配上限（例如 64MB）、避免在引擎队列内做重活。
3. **共享单引擎的进程切换副作用**：CE `OPENPROCESS`/`attach` 会重置 `VMMemoryEngine` 会话并清空 MCP 搜索结果与锁/补丁内存状态；这是现有单引擎架构的固有限制，不可在阶段 1 改引擎。→ 文档提示；attach 经同一 adapter 队列串行化。
4. **非越狱/TrollStore 能力差异**：`isDeviceJailbroken` 不区分 TrollStore 与完整越狱（TrollStore 返回 NO，`VMDebugEngine.isAvailable=NO`）；CE 断点/寄存器/调试事件全部不可用；RVA Patch/脚本执行高风险的 `mach_vm_protect` 路径必须门控。→ 统一返回明确失败码/错误对象并写日志，绝不禁用失败路径或强行走 Mach 调用。
5. **请求体消费不完整导致流错位**：降级命令（断点、线程上下文、ChangeMemoryProtection、AOBSCAN、未知命令）必须按上游结构精确读完请求字节，再回包；否则同一 TCP 连接后续命令解析错位。→ 每个命令先写“读请求”再写“写响应”，对 `CMD_STOPDEBUG`/`CMD_CHANGEMEMORYPROTECTION`/`CMD_AOBSCAN` 响应格式阶段 1 对照官方源码复核后再编码。
6. **Token 泄露**：新增配置生成、日志面板、审计文件、复制按钮都可能带 Token。→ 日志中心只记录事件/工具名/耗时/错误，不记录请求头与 Token；配置导出仅写剪贴板；审计日志保持只记录参数摘要（注意 `VMMiddleware` 会把 args 写入 `agent-audit` JSONL，如果工具参数含 Token 需避免；当前工具参数不含 Token）。
7. **MCP 客户端握手差异**：Cursor/CodeBuddy/Antigravity/Codex 对 `Accept`、会话头、初始化通知（`notifications/initialized` → 202）行为不同；SSE 必须 `Content-Type: text/event-stream` 且单次响应后结束还是保持连接需按客户端测试。→ `Accept` 同时含 json 与 event-stream 时优先返回单 JSON（兼容性更稳），仅要求 event-stream 时返回单条 SSE `event: message\ndata: {json}\n\n`；阶段 5 用 curl 与真实客户端验证。
8. **端口重启竞态**：现有 `stop` 仅 `shutdown`，accept 线程 200ms 后 `close` 监听 fd；立即 start 同端口可能 `EADDRINUSE`。→ 新增同步 `stopAndWait`（关闭监听 fd + 等待 accept 循环退出）后再绑定；仍保留 `SO_REUSEADDR`。
9. **构建集成**：Makefile 是显式清单，漏加文件会导致 CI 未编译新代码但本地可能无感；`z` 未加入库会链接失败；ObjC 方法族命名（历史 `copyButton` 问题）需避免以 `copy`/`new`/`alloc` 开头的无参数方法命名。→ 阶段 1/2 每次加文件同步改 `Makefile` 并跑（或在 macOS）`make clean package FINALPACKAGE=1`。
10. **当前环境无法本地构建**：Windows 工作区无 Theos/macOS，阶段 5 的本地编译验证无法在此执行；需你提供 macOS/Theos 环境或批准 push 由 Actions 构建（见 C9）。

### 6.2 非越狱降级方案汇总

| 操作 | 非越狱/TrollStore 行为 |
|---|---|
| CE 进程枚举/附加/读/区域枚举/模块枚举 | 依赖现有引擎链路可用性；失败返回 0/空列表并日志，不崩溃 |
| CE 写内存 | 永远受 `allowRemoteWrite` 闸门；开关关闭时 `written=0`，不触达引擎；开启时走 `writeRawData:`，失败回 0 |
| CE 断点/调试事件/线程上下文/挂起恢复/调试寄存器 | 协议层明确失败（`0` / `-1`），完整消费请求体，日志标注“当前环境不支持断点/调试寄存器/线程控制” |
| CE RVA/代码段保护修改 | `CMD_CHANGEMEMORYPROTECTION` 受写闸门并返回失败；不调用 `mach_vm_protect` 于非越狱代码页 |
| MCP `vm_watchpoint_set` | `VMDebugEngine.isAvailable == NO` → 返回 `Unsupported` 错误，不崩溃 |
| MCP `vm_rva_patch` / `vm_script_execute` | 先查 `isDeviceJailbroken` 与 `allowMCPWrite`；任一不满足返回明确错误（如 “requires write enabled”、“not supported in current environment”），不触碰引擎/脚本 |
| MCP `vm_attach_process`/`vm_memory_write` | 分别受附加合法性检查与 `allowMCPWrite` 门控 |

---

## 7. 阶段 1 实施计划（CE 调试服务，待你确认后执行）

1. **落协议头与句柄表**
   - 新增 `Agent/CE/VMCESProtocol.h`（基于官方命令 ID 与 packed 结构，含 `static_assert(sizeof(...))`；`RegionInfo` 采用 `baseaddress,size,protection,type` 发送顺序）。
   - 新增 `Agent/CE/VMCESHandleTable.h/.mm`（`NSLock` 保护；handle 从 1 起；记录类型 pid/iterator/refcount；`CLOSEHANDLE` 释放）。
2. **扩展 `VMCoreAdapter`**
   - 新增 `readRawMemoryAt:length:error:`、`writeRawMemory:toAddress:error:`（经 `vm_sync:`）、`listProcessesWithError:`（来源 `SystemCore::getProcessList()`，确保包含期望进程信息）。
   - 不改动既有方法签名与行为。
3. **实现 `VMCEServerAdapter`**
   - `openProcess(pid)`：如未附加或目标不同，调用 `[VMCoreAdapter attachProcessWithPID:error:]`；失败返回 0。
   - `read/write`：调用新增 adapter 原始读写；写入口受 `allowRemoteWrite` 回调/属性门控并返回是否被拦截供日志。
   - `virtualQueryEx / virtualQueryExFull / regionInfo`：`mach_vm_region_recurse_64` 遍历 `engine.targetTask`，`vm_prot`→Windows `PAGE_*`、`share_mode`→`MEM_PRIVATE/MEM_MAPPED`，`base/size` 正确填充；`mapsline` 尽力匹配模块路径。
   - 进程/模块快照源；线程快照空表；`getArchitecture` 返回 3；`isAndroid` 0。
   - 调试/断点/寄存器/线程控制类：统一“消费请求 + 失败回包 + 日志”。
   - 非越狱检查辅助（`isDeviceJailbroken`、`VMDebugEngine.isAvailable`）。
4. **实现 `VMCEServer`**
   - 监听仅 `127.0.0.1:52736`（禁止 `0.0.0.0`）；`SO_REUSEADDR`、`TCP_NODELAY`；accept 线程 + 每连接独立队列/线程，命令循环；连接断开清理并关闭所属资源；最大连接数限制。
   - 命令分发：实现 §3.2 标为“复用/适配/降级/门控”的命令；`CMD_READPROCESSMEMORY` 实现未压缩与 zlib 压缩响应（`VansonMod_LIBRARIES += z`）；`CMD_GETVERSION` 返回 v6 字符串。
   - `allowRemoteWrite` 默认 NO：在分发层判断，写命令（`WRITEPROCESSMEMORY`、`CHANGEMEMORYPROTECTION`）关闭时直接拒绝，不调用 adapter 写路径/引擎；记录 `[CE] 写操作被拦截 ...`。
   - 生命周期：`start/stop/isRunning/port/lastError`；与 MCP 服务完全独立的线程与状态；`CMD_TERMINATESERVER` 仅停止 CE 服务。
   - 日志：接入 `VMDesktopLog`（若已建）或先提供事件回调，记录连接/断开、openprocess、命令计数、写拦截、降级。
5. **设置与 UI（阶段 1 最小集）**
   - `VMAgentSettings` 增 `ceEnabled/cePort(52736)/ceAllowRemoteWrite(NO)`；端口持久化；运行中改端口自动重启（复用现有 UI 模式）。
   - `VMMCPSettingsViewController` 先接 CE Tab 基础控件：状态、版本/架构、端点、启动/停止、复制 CE 地址、复制 iproxy 命令（`iproxy 52736 52736` + `adb forward tcp:52736 tcp:52736` 提示）、仅限 127.0.0.1 说明、允许远程写入开关、监听端口输入（`52736`）。完整双 Tab/日志在阶段 4 收口。
6. **Makefile / 验证**
   - 将 `Agent/CE/*.mm` 加入 `VansonMod_FILES`；`z` 加入 `VansonMod_LIBRARIES`。
   - 若在 macOS/Theos：`make clean package FINALPACKAGE=1` 验证编译；真机按 `iproxy 52736 52736` + CE 7.5 Network 连 `127.0.0.1:52736` 验证进程枚举→附加→区域枚举→精确扫描→读内存→模块枚举；关闭写入开关验证写被拒。
   - 当前 Windows 环境无法本地构建：需要你提供 macOS/Theos 或审批通过 Actions 构建；同时可先用本地 mock 客户端/单元测试（C/C++ 脚本）校验协议打包与命令回包。
7. **交付**：阶段 1 完成后仅汇报，不自动 push。

---

## 8. 构建与 CI 事实

- `.github/workflows/build-theos.yml`：
  - 触发：`push` 到 `main`/`master`、`pull_request`、`workflow_dispatch`（可输入 `scheme`：all/rootless/rootfull）。
  - Runner：`macos-latest`；安装 Theos（`waruhachi/theos-action@v2.6.5`，含 altlist/orion）。
  - 命令：
    - rootless：`make clean package FINALPACKAGE=1 THEOS_PACKAGE_SCHEME=rootless ARCHS=arm64`
    - rootfull：`make clean package FINALPACKAGE=1 ARCHS=arm64 SKIP_TIPA=1`
    - rootless 额外 `make tipa`（`continue-on-error: true`）
  - 产物：`packages/*.deb` 上传为 `VansonMod-rootless` / `VansonMod-rootfull`；rootless 的 `packages/*.tipa` 上传为 `VansonMod-tipa-rootless`（缺失仅警告）；失败时上传 `.theos/` 为 `build-log-<scheme>`。
  - 权限字段：`permissions: contents: read`（无 Release 发布步骤，仅 artifact 上传）。
- `Makefile`：`TARGET iphone:clang:latest:14.0`、`ARCHS = arm64`、`APPLICATION_NAME = VansonMod`；显式 `VansonMod_FILES`；框架 UIKit/CoreGraphics/AVFoundation/MobileCoreServices/UniformTypeIdentifiers/LinkPresentation/JavaScriptCore/Security；库 `sqlite3`；`-fobjc-arc -I.`；C++ `-std=c++17`；签名 `VansonMod.entitlements`；`after-package` 自动生成 `packages/VansonMod_v<Version>.tipa`（`SKIP_TIPA=1` 可跳过）。`control` 版本 3.6。
- Entitlements：`task_for_pid-allow`、`com.apple.security.get-task-allow`、`com.apple.security.no-container`、`no-sandbox`、`platform-application` 等。

---

## 9. 阶段 0 状态

- 已完成：仓库现状、现有 Agent/MCP/内存引擎/线程模型、设置与 Keychain、UI 控件、构建/CI、参考协议（官方 ceserver.h/ceserver.c + gmh5225 + 0xiuks）核对及映射表。
- 未做：任何源码修改、任何 git commit / push、阶段 1 实现。
- 待你确认：§0 的 C1、C2、C3、C4（以及是否允许后续修改 `Makefile`/在 macOS 或 Actions 上做构建验证）。确认后进入阶段 1。
