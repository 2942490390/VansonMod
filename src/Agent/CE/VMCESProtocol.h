#ifndef VMCESProtocol_h
#define VMCESProtocol_h

#include <stddef.h>
#include <stdint.h>

/*
 * CEServer wire protocol definitions.
 *
 * Command IDs and packed structure layouts are taken from Cheat Engine's
 * official CEServer header (Cheat Engine/ceserver/ceserver.h) and the
 * ceserver-ios ports. All structures are packed (1-byte alignment) and use
 * little-endian byte order (both arm64 iOS and Cheat Engine clients are LE).
 *
 * Do not rename or reorder fields; sizes are verified with static_assert below.
 */

#pragma pack(push, 1)

/* ---- Commands ---- */
#define CMD_GETVERSION                   0
#define CMD_CLOSECONNECTION              1
#define CMD_TERMINATESERVER              2
#define CMD_OPENPROCESS                  3
#define CMD_CREATETOOLHELP32SNAPSHOT     4
#define CMD_PROCESS32FIRST               5
#define CMD_PROCESS32NEXT                6
#define CMD_CLOSEHANDLE                  7
#define CMD_VIRTUALQUERYEX               8
#define CMD_READPROCESSMEMORY            9
#define CMD_WRITEPROCESSMEMORY           10
#define CMD_STARTDEBUG                   11
#define CMD_STOPDEBUG                    12
#define CMD_WAITFORDEBUGEVENT            13
#define CMD_CONTINUEFROMDEBUGEVENT       14
#define CMD_SETBREAKPOINT                15
#define CMD_REMOVEBREAKPOINT             16
#define CMD_SUSPENDTHREAD                17
#define CMD_RESUMETHREAD                 18
#define CMD_GETTHREADCONTEXT             19
#define CMD_SETTHREADCONTEXT             20
#define CMD_GETARCHITECTURE              21
#define CMD_MODULE32FIRST                22
#define CMD_MODULE32NEXT                 23
#define CMD_GETSYMBOLLISTFROMFILE        24
#define CMD_LOADEXTENSION                25
#define CMD_ALLOC                        26
#define CMD_FREE                         27
#define CMD_CREATETHREAD                 28
#define CMD_LOADMODULE                   29
#define CMD_SPEEDHACK_SETSPEED           30
#define CMD_VIRTUALQUERYEXFULL           31
#define CMD_GETREGIONINFO                32
#define CMD_GETABI                       33
#define CMD_SET_CONNECTION_NAME          34
#define CMD_CREATETOOLHELP32SNAPSHOTEX   35
#define CMD_CHANGEMEMORYPROTECTION       36
#define CMD_GETOPTIONS                   37
#define CMD_GETOPTIONVALUE               38
#define CMD_SETOPTIONVALUE               39
#define CMD_GETCESERVERPATH              44
#define CMD_ISANDROID                    45
#define CMD_AOBSCAN                      200
#define CMD_COMMANDLIST2                 255

/* ---- Constants ---- */
#define VMCE_CESERVER_VERSION            6
#define VMCE_CESERVER_VERSION_STRING     "CHEATENGINE Network 2.3"

#define TH32CS_SNAPPROCESS               0x00000002u
#define TH32CS_SNAPTHREAD                0x00000004u
#define TH32CS_SNAPMODULE                0x00000008u
#define TH32CS_SNAPFIRSTMODULE           0x40000000u

#define CES_PAGE_NOACCESS                1u
#define CES_PAGE_READONLY                2u
#define CES_PAGE_READWRITE               4u
#define CES_PAGE_WRITECOPY               8u
#define CES_PAGE_EXECUTE                 16u
#define CES_PAGE_EXECUTE_READ            32u
#define CES_PAGE_EXECUTE_READWRITE       64u

#define CES_MEM_MAPPED                    0x00040000u
#define CES_MEM_PRIVATE                   0x00020000u

#define VQE_PAGEDONLY                     1u
#define VQE_DIRTYONLY                     2u
#define VQE_NOSHARED                      4u

#define CES_ARCH_I386                     0u
#define CES_ARCH_X86_64                   1u
#define CES_ARCH_ARM32                    2u
#define CES_ARCH_ARM64                    3u

typedef uint32_t VMCES_HANDLE;
typedef uint32_t VMCES_DWORD;

typedef enum {
  vmces_htEmpty = 0,
  vmces_htProcessHandle = 1,
  vmces_htThreadHandle = 2,
  vmces_htPipeHandle = 3,
  vmces_htTHSProcess = 4,
  vmces_htTHSModule = 5,
  vmces_htTHSThread = 6,
  vmces_htNativeThreadHandle = 7
} VMCesHandleType;

/* ---- Structures (all packed) ---- */

typedef struct {
  int32_t version;
  uint8_t stringsize;
} CeVersion;

typedef struct {
  uint32_t dwFlags;
  uint32_t th32ProcessID;
} CeCreateToolhelp32Snapshot;

typedef struct {
  int32_t result;
  int32_t pid;
  int32_t processnamesize;
} CeProcessEntry;

typedef struct {
  int32_t result;
  int64_t modulebase;
  int32_t modulepart;
  int32_t modulesize;
  uint32_t modulefileoffset;
  int32_t modulenamesize;
} CeModuleEntry;

typedef struct {
  int32_t handle;
  uint64_t baseaddress;
} CeVirtualQueryExInput;

typedef struct {
  uint8_t result;
  uint32_t protection;
  uint32_t type;
  uint64_t baseaddress;
  uint64_t size;
} CeVirtualQueryExOutput;

typedef struct {
  int32_t handle;
  uint8_t flags;
} CeVirtualQueryExFullInput;

/*
 * NOTE: CMD_VIRTUALQUERYEXFULL sends RegionInfo entries in this exact field
 * order (baseaddress, size, protection, type), matching api.h/RegionInfo used
 * by upstream CEServer and ceserver-ios. The differently ordered
 * CeVirtualQueryExFullOutput struct in ceserver.h is NOT what is sent on wire.
 */
typedef struct {
  uint64_t baseaddress;
  uint64_t size;
  uint32_t protection;
  uint32_t type;
} RegionInfo;

typedef struct {
  uint32_t handle;
  uint64_t address;
  uint32_t size;
  uint8_t compress;
} CeReadProcessMemoryInput;

typedef struct {
  int32_t read;
} CeReadProcessMemoryOutput;

typedef struct {
  int32_t handle;
  int64_t address;
  int32_t size;
} CeWriteProcessMemoryInput;

typedef struct {
  int32_t written;
} CeWriteProcessMemoryOutput;

typedef struct {
  uint32_t hProcess;
  int32_t tid;
  int32_t debugreg;
  uint64_t Address;
  int32_t bptype;
  int32_t bpsize;
} CeSetBreakpointInput;

typedef struct {
  uint32_t hProcess;
  uint32_t tid;
  uint32_t debugreg;
  uint32_t wasWatchpoint;
} CeRemoveBreakpointInput;

typedef struct {
  uint32_t hProcess;
  int32_t tid;
} CeSuspendThreadInput;

typedef struct {
  uint32_t hProcess;
  int32_t tid;
} CeResumeThreadInput;

typedef struct {
  uint32_t hProcess;
  uint32_t tid;
} CeGetThreadContextInput;

typedef struct {
  uint32_t hProcess;
  uint32_t tid;
  uint32_t structsize;
} CeSetThreadContextInput;

typedef struct {
  uint32_t hProcess;
  int32_t timeout;
} CeWaitForDebugEventInput;

typedef struct {
  uint32_t hProcess;
  int32_t tid;
  int32_t ignore;
} CeContinueFromDebugEventInput;

typedef struct {
  uint32_t hProcess;
  uint64_t address;
  uint32_t size;
  uint32_t windowsprotection;
} CeChangeMemoryProtectionInput;

typedef struct {
  uint32_t fileoffset;
  uint32_t symbolpathsize;
} CeGetSymbolListFromFileInput;

typedef struct {
  uint32_t hProcess;
  uint64_t start;
  uint64_t end;
  int32_t inc;
  int32_t protection;
  int32_t scansize;
} CeAobScanInput;

#pragma pack(pop)

#if defined(__cplusplus)
#define VMCE_STATIC_ASSERT(cond, msg) static_assert(cond, msg)
#else
#define VMCE_STATIC_ASSERT(cond, msg) _Static_assert(cond, msg)
#endif

VMCE_STATIC_ASSERT(sizeof(CeVersion) == 5, "CeVersion layout mismatch");
VMCE_STATIC_ASSERT(sizeof(CeCreateToolhelp32Snapshot) == 8,
                   "CeCreateToolhelp32Snapshot layout mismatch");
VMCE_STATIC_ASSERT(sizeof(CeProcessEntry) == 12, "CeProcessEntry layout mismatch");
VMCE_STATIC_ASSERT(sizeof(CeModuleEntry) == 28, "CeModuleEntry layout mismatch");
VMCE_STATIC_ASSERT(sizeof(CeVirtualQueryExInput) == 12,
                   "CeVirtualQueryExInput layout mismatch");
VMCE_STATIC_ASSERT(sizeof(CeVirtualQueryExOutput) == 25,
                   "CeVirtualQueryExOutput layout mismatch");
VMCE_STATIC_ASSERT(sizeof(CeVirtualQueryExFullInput) == 5,
                   "CeVirtualQueryExFullInput layout mismatch");
VMCE_STATIC_ASSERT(sizeof(RegionInfo) == 24, "RegionInfo layout mismatch");
VMCE_STATIC_ASSERT(sizeof(CeReadProcessMemoryInput) == 17,
                   "CeReadProcessMemoryInput layout mismatch");
VMCE_STATIC_ASSERT(sizeof(CeReadProcessMemoryOutput) == 4,
                   "CeReadProcessMemoryOutput layout mismatch");
VMCE_STATIC_ASSERT(sizeof(CeWriteProcessMemoryInput) == 16,
                   "CeWriteProcessMemoryInput layout mismatch");
VMCE_STATIC_ASSERT(sizeof(CeWriteProcessMemoryOutput) == 4,
                   "CeWriteProcessMemoryOutput layout mismatch");
VMCE_STATIC_ASSERT(sizeof(CeSetBreakpointInput) == 28,
                   "CeSetBreakpointInput layout mismatch");
VMCE_STATIC_ASSERT(sizeof(CeRemoveBreakpointInput) == 16,
                   "CeRemoveBreakpointInput layout mismatch");
VMCE_STATIC_ASSERT(sizeof(CeSuspendThreadInput) == 8,
                   "CeSuspendThreadInput layout mismatch");
VMCE_STATIC_ASSERT(sizeof(CeResumeThreadInput) == 8, "CeResumeThreadInput layout mismatch");
VMCE_STATIC_ASSERT(sizeof(CeGetThreadContextInput) == 8,
                   "CeGetThreadContextInput layout mismatch");
VMCE_STATIC_ASSERT(sizeof(CeSetThreadContextInput) == 12,
                   "CeSetThreadContextInput layout mismatch");
VMCE_STATIC_ASSERT(sizeof(CeWaitForDebugEventInput) == 8,
                   "CeWaitForDebugEventInput layout mismatch");
VMCE_STATIC_ASSERT(sizeof(CeContinueFromDebugEventInput) == 12,
                   "CeContinueFromDebugEventInput layout mismatch");
VMCE_STATIC_ASSERT(sizeof(CeChangeMemoryProtectionInput) == 20,
                   "CeChangeMemoryProtectionInput layout mismatch");
VMCE_STATIC_ASSERT(sizeof(CeGetSymbolListFromFileInput) == 8,
                   "CeGetSymbolListFromFileInput layout mismatch");
VMCE_STATIC_ASSERT(sizeof(CeAobScanInput) == 32, "CeAobScanInput layout mismatch");

#undef VMCE_STATIC_ASSERT

#endif /* VMCESProtocol_h */
