#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// ARM64 汇编器错误域。
extern NSString *const VMARM64AssemblerErrorDomain;

typedef NS_ENUM(NSInteger, VMARM64AssemblerErrorCode) {
  VMARM64AssemblerErrorEmptyInput = 1,        // 输入为空
  VMARM64AssemblerErrorSyntax = 2,            // 行语法/操作数格式错误
  VMARM64AssemblerErrorUnsupportedMnemonic = 3, // 未支持的助记符
  VMARM64AssemblerErrorUnsupportedOperand = 4,  // 已支持助记符但操作数组合未支持
  VMARM64AssemblerErrorImmediateOutOfRange = 5, // 立即数/分支偏移超出编码范围
};

/// 独立 ARM64/ARM64e 编码器（不依赖目标进程与现有引擎）。
/// 输入指令按换行或 `;` 分隔，每条指令编码为 4 字节小端机器码。
@interface VMARM64Assembler : NSObject

/// 汇编并返回 `{ count, hex, bytes, instructions }`；失败返回 nil 并给出带行号的 NSError。
+ (nullable NSDictionary *)assemble:(NSString *)source error:(NSError **)err;

@end

NS_ASSUME_NONNULL_END
