#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Mach-O 镜像解析/函数扫描错误域。
extern NSString *const VMMachOImageErrorDomain;

typedef NS_ENUM(NSInteger, VMMachOImageErrorCode) {
  VMMachOImageErrorNotAttached = 1,
  VMMachOImageErrorNotFound = 2,
  VMMachOImageErrorInvalidImage = 3,
  VMMachOImageErrorEngineFailure = 4,
  VMMachOImageErrorUnsupported = 5,
};

/// 只读远端 Mach-O 镜像解析器（基于 VMCoreAdapter 读取目标内存，不修改任何引擎）。
@interface VMMachOImage : NSObject

@property (nonatomic, copy, readonly) NSString *moduleName;
@property (nonatomic, copy, readonly) NSString *modulePath;
@property (nonatomic, assign, readonly) uint64_t loadAddress;
@property (nonatomic, assign, readonly) uint64_t textAddress;
@property (nonatomic, assign, readonly) uint64_t textSize;
@property (nonatomic, assign, readonly) uint64_t textVMAddress;
@property (nonatomic, assign, readonly) uint64_t textFileOffset;
@property (nonatomic, assign, readonly) BOOL encrypted;
@property (nonatomic, assign, readonly) BOOL hasFunctionStarts;
@property (nonatomic, assign, readonly) uint64_t functionStartsAddress;
@property (nonatomic, assign, readonly) uint32_t functionStartsSize;
@property (nonatomic, strong, readonly) NSArray<NSDictionary *> *sections;

/// 解析指定模块（moduleName 为空时使用当前附加进程的主模块）。
+ (nullable instancetype)imageForModuleName:(nullable NSString *)moduleName error:(NSError **)err;

/// 按节名/段名查找节；返回 sectname/segname/address(hex)/size/file_offset。
- (nullable NSDictionary *)sectionWithName:(NSString *)sectname segment:(nullable NSString *)segname;

/// 扫描函数入口：优先 LC_FUNCTION_STARTS，缺失时回退 __TEXT prologue 扫描。
/// 返回 `{ module, source, count, truncated, functions, note? }`。
- (nullable NSDictionary *)scanFunctionsWithMaxCount:(NSUInteger)maxCount error:(NSError **)err;

@end

NS_ASSUME_NONNULL_END
