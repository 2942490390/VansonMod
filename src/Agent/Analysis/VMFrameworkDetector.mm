#import "VMFrameworkDetector.h"

#import "../VMCoreAdapter.h"

NSString *const VMFrameworkDetectorErrorDomain = @"com.vanson.mod.agent.frameworkdetector";

static NSError *VMFWError(VMFrameworkDetectorErrorCode code, NSString *message) {
  return [NSError errorWithDomain:VMFrameworkDetectorErrorDomain
                             code:code
                         userInfo:@{NSLocalizedDescriptionKey : message ?: @"framework detector error"}];
}

static BOOL VMFWIsSystemPath(NSString *lowerPath) {
  if (lowerPath.length == 0) return NO;
  static NSArray<NSString *> *prefixes;
  static dispatch_once_t onceToken;
  dispatch_once(&onceToken, ^{
    prefixes = @[ @"/usr/", @"/system/", @"/developer/", @"/private/preboot/" ];
  });
  for (NSString *prefix in prefixes) {
    if ([lowerPath hasPrefix:prefix]) return YES;
  }
  return [lowerPath rangeOfString:@"/dyld_shared_cache"].location != NSNotFound;
}

static NSDictionary *VMFWMakeEntry(NSString *identifier,
                                   NSString *displayName,
                                   NSArray<NSString *> *evidence,
                                   NSString *confidence) {
  BOOL detected = evidence.count > 0;
  return @{
    @"id" : identifier,
    @"name" : displayName,
    @"detected" : @(detected),
    @"confidence" : detected ? (confidence ?: @"medium") : @"none",
    @"evidence" : evidence ?: @[],
  };
}

@implementation VMFrameworkDetector

+ (nullable NSDictionary *)detectWithError:(NSError **)err {
  VMCoreAdapter *adapter = [VMCoreAdapter shared];
  NSDictionary *snapshot = [adapter listModulesWithError:err];
  if (!snapshot) {
    if (err && *err == nil) {
      *err = VMFWError(VMFrameworkDetectorErrorEngineFailure, @"failed to list modules");
    }
    return nil;
  }
  NSArray<NSDictionary *> *rawModules = [snapshot[@"modules"] isKindOfClass:[NSArray class]] ? snapshot[@"modules"] : @[];
  NSDictionary *context = [adapter processContextWithError:NULL];

  NSMutableArray<NSDictionary *> *modules = [NSMutableArray arrayWithCapacity:rawModules.count];
  for (NSDictionary *raw in rawModules) {
    NSString *name = [raw[@"name"] isKindOfClass:[NSString class]] ? raw[@"name"] : @"";
    NSString *path = [raw[@"path"] isKindOfClass:[NSString class]] ? raw[@"path"] : @"";
    NSString *lowerName = name.lowercaseString;
    NSString *lowerPath = path.lowercaseString;
    [modules addObject:@{
      @"name" : name,
      @"path" : path,
      @"lowerName" : lowerName,
      @"lowerPath" : lowerPath,
      @"system" : @(VMFWIsSystemPath(lowerPath)),
      @"inAppBundle" : @([lowerPath rangeOfString:@".app/"].location != NSNotFound),
    }];
  }

  NSMutableArray<NSString *> *notes = [NSMutableArray array];
  NSString *appBundleRoot = @"";
  for (NSDictionary *module in modules) {
    NSString *path = module[@"path"];
    NSRange range = [path rangeOfString:@".app/"];
    if (range.location != NSNotFound) {
      appBundleRoot = [path substringToIndex:range.location + 4];
      break;
    }
  }

  NSMutableArray<NSString *> *unityEvidence = [NSMutableArray array];
  NSMutableArray<NSString *> *unrealEvidence = [NSMutableArray array];
  NSMutableArray<NSString *> *swiftEvidence = [NSMutableArray array];
  NSMutableArray<NSString *> *objcEvidence = [NSMutableArray array];
  NSMutableArray<NSString *> *flutterEvidence = [NSMutableArray array];
  NSMutableArray<NSString *> *cocosEvidence = [NSMutableArray array];
  NSMutableArray<NSString *> *luaJSEvidence = [NSMutableArray array];
  BOOL unityStrong = NO;
  BOOL unrealStrong = NO;
  BOOL swiftStrong = NO;
  BOOL flutterStrong = NO;
  BOOL luaJSStrong = NO;
  BOOL ignoredSystemJSC = NO;

  for (NSDictionary *module in modules) {
    NSString *name = module[@"name"];
    NSString *lowerName = module[@"lowerName"];
    NSString *lowerPath = module[@"lowerPath"];
    BOOL system = [module[@"system"] boolValue];
    BOOL inAppBundle = [module[@"inAppBundle"] boolValue];

    // Unity IL2CPP
    if ([lowerName rangeOfString:@"unityframework"].location != NSNotFound ||
        [lowerName rangeOfString:@"gameassembly"].location != NSNotFound ||
        [lowerName rangeOfString:@"libil2cpp"].location != NSNotFound ||
        [lowerPath rangeOfString:@"unityframework.framework"].location != NSNotFound ||
        [lowerPath rangeOfString:@"/gameassembly"].location != NSNotFound) {
      [unityEvidence addObject:name];
      if ([lowerName rangeOfString:@"unityframework"].location != NSNotFound ||
          [lowerName rangeOfString:@"gameassembly"].location != NSNotFound ||
          [lowerName rangeOfString:@"libil2cpp"].location != NSNotFound) {
        unityStrong = YES;
      }
    }

    // Unreal Engine
    if ([lowerName rangeOfString:@"unreal"].location != NSNotFound ||
        [lowerName rangeOfString:@"libue4"].location != NSNotFound ||
        [lowerName rangeOfString:@"libue5"].location != NSNotFound ||
        [lowerName hasPrefix:@"ue4-"] || [lowerName hasPrefix:@"ue5-"] ||
        [lowerPath rangeOfString:@"/unreal"].location != NSNotFound) {
      [unrealEvidence addObject:name];
      if ([lowerName rangeOfString:@"unreal"].location != NSNotFound ||
          [lowerName rangeOfString:@"libue4"].location != NSNotFound ||
          [lowerName rangeOfString:@"libue5"].location != NSNotFound) {
        unrealStrong = YES;
      }
    }

    // Swift
    if ([lowerName rangeOfString:@"libswift"].location != NSNotFound) {
      [swiftEvidence addObject:name];
      if ([lowerName rangeOfString:@"swiftcore"].location != NSNotFound ||
          [lowerName rangeOfString:@"swift_concurrency"].location != NSNotFound) {
        swiftStrong = YES;
      }
    }

    // Objective-C runtime
    if ([lowerName rangeOfString:@"libobjc"].location != NSNotFound) {
      [objcEvidence addObject:name];
    }

    // Flutter
    if ([lowerName rangeOfString:@"flutter"].location != NSNotFound ||
        [lowerPath rangeOfString:@"flutter.framework"].location != NSNotFound) {
      [flutterEvidence addObject:name];
      if ([lowerName rangeOfString:@"flutter"].location != NSNotFound) flutterStrong = YES;
    }

    // Cocos
    if ([lowerName rangeOfString:@"cocos"].location != NSNotFound ||
        [lowerPath rangeOfString:@"/cocos"].location != NSNotFound) {
      [cocosEvidence addObject:name];
    }

    // Lua / JS：系统路径的 JavaScriptCore 不参与业务运行时判定。
    if ([lowerName rangeOfString:@"javascriptcore"].location != NSNotFound) {
      if (system || !inAppBundle) {
        ignoredSystemJSC = YES;
      } else {
        [luaJSEvidence addObject:name];
        luaJSStrong = YES;
      }
      continue;
    }
    if ([lowerName rangeOfString:@"lua"].location != NSNotFound ||
        [lowerPath rangeOfString:@"/lua"].location != NSNotFound) {
      [luaJSEvidence addObject:name];
      if ([lowerName hasPrefix:@"liblua"] || [lowerPath rangeOfString:@"lua.framework"].location != NSNotFound) {
        luaJSStrong = YES;
      }
    } else if (!system &&
               ([lowerName rangeOfString:@"hermes"].location != NSNotFound ||
                [lowerName rangeOfString:@"quickjs"].location != NSNotFound ||
                [lowerName rangeOfString:@"duktape"].location != NSNotFound ||
                [lowerName rangeOfString:@"mujs"].location != NSNotFound ||
                [lowerName rangeOfString:@"libv8"].location != NSNotFound)) {
      [luaJSEvidence addObject:name];
      luaJSStrong = YES;
    }
  }

  if (ignoredSystemJSC) {
    [notes addObject:@"system JavaScriptCore ignored for lua_js detection"];
  }
  if (modules.count == 0) {
    [notes addObject:@"no loaded modules available"];
  }

  NSArray<NSDictionary *> *frameworks = @[
    VMFWMakeEntry(@"unity_il2cpp", @"Unity IL2CPP", unityEvidence, unityStrong ? @"high" : @"medium"),
    VMFWMakeEntry(@"unreal_engine", @"Unreal Engine", unrealEvidence, unrealStrong ? @"high" : @"medium"),
    VMFWMakeEntry(@"swift", @"Swift", swiftEvidence, swiftStrong ? @"high" : @"medium"),
    VMFWMakeEntry(@"objc", @"Objective-C", objcEvidence, @"high"),
    VMFWMakeEntry(@"flutter", @"Flutter", flutterEvidence, flutterStrong ? @"high" : @"medium"),
    VMFWMakeEntry(@"cocos", @"Cocos", cocosEvidence, @"high"),
    VMFWMakeEntry(@"lua_js", @"Lua/JS", luaJSEvidence, luaJSStrong ? @"high" : @"medium"),
  ];
  NSMutableArray<NSString *> *detectedIDs = [NSMutableArray array];
  for (NSDictionary *framework in frameworks) {
    if ([framework[@"detected"] boolValue]) [detectedIDs addObject:framework[@"id"]];
  }

  return @{
    @"process" : context[@"process"] ?: @"",
    @"bundle_id" : context[@"bundle_id"] ?: @"",
    @"app_bundle" : appBundleRoot ?: @"",
    @"module_count" : @(modules.count),
    @"frameworks" : frameworks,
    @"detected_ids" : [detectedIDs copy],
    @"notes" : [notes copy],
  };
}

@end
