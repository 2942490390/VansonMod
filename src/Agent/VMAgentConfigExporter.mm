#import "VMAgentConfigExporter.h"
#import "../../include/VMLocalization.h"

NSString *const VMAgentConfigExporterErrorDomain = @"com.vanson.mod.agent.configexporter";

static NSError *VMConfigExporterError(NSInteger code, NSString *message) {
  return [NSError errorWithDomain:VMAgentConfigExporterErrorDomain
                             code:code
                         userInfo:@{NSLocalizedDescriptionKey : message ?: @"config export error"}];
}

static NSString *VMEscapedStringLiteral(NSString *value) {
  NSString *escaped = value ?: @"";
  escaped = [escaped stringByReplacingOccurrencesOfString:@"\\" withString:@"\\\\"];
  escaped = [escaped stringByReplacingOccurrencesOfString:@"\"" withString:@"\\\""];
  escaped = [escaped stringByReplacingOccurrencesOfString:@"\n" withString:@"\\n"];
  escaped = [escaped stringByReplacingOccurrencesOfString:@"\r" withString:@"\\r"];
  escaped = [escaped stringByReplacingOccurrencesOfString:@"\t" withString:@"\\t"];
  return escaped;
}

/// 生成标准 mcpServers.vansonmod JSON 文本（pretty + sorted keys）。
static NSString *VMJSONConfigString(NSDictionary *serverEntry, NSError **err) {
  if (![serverEntry isKindOfClass:[NSDictionary class]]) {
    if (err) *err = VMConfigExporterError(3, @"invalid config entry");
    return nil;
  }
  NSDictionary *payload = @{@"mcpServers" : @{@"vansonmod" : serverEntry}};
  NSError *jsonError = nil;
  NSData *data = [NSJSONSerialization dataWithJSONObject:payload
                                                 options:(NSJSONWritingPrettyPrinted | NSJSONWritingSortedKeys)
                                                   error:&jsonError];
  if (!data) {
    if (err) *err = jsonError ?: VMConfigExporterError(3, @"failed to serialize JSON config");
    return nil;
  }
  return [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
}

@implementation VMAgentConfigExporter

+ (NSArray<NSNumber *> *)allFormats {
  return @[
    @(VMAgentConfigFormatCursor),
    @(VMAgentConfigFormatCodeBuddy),
    @(VMAgentConfigFormatWorkBuddy),
    @(VMAgentConfigFormatCodex),
    @(VMAgentConfigFormatAntigravity),
    @(VMAgentConfigFormatClaude),
    @(VMAgentConfigFormatOpenMinis),
  ];
}

+ (NSString *)displayNameForFormat:(VMAgentConfigFormat)format {
  switch (format) {
    case VMAgentConfigFormatCursor: return @"Cursor";
    case VMAgentConfigFormatCodeBuddy: return @"CodeBuddy";
    case VMAgentConfigFormatWorkBuddy: return @"WorkBuddy";
    case VMAgentConfigFormatCodex: return @"Codex";
    case VMAgentConfigFormatAntigravity: return @"Antigravity";
    case VMAgentConfigFormatClaude: return @"Claude";
    case VMAgentConfigFormatOpenMinis: return @"OpenMinis";
  }
  return @"Cursor";
}

+ (NSString *)configPathHintForFormat:(VMAgentConfigFormat)format {
  switch (format) {
    case VMAgentConfigFormatCursor:
      return VMLocal(@"Export_Path_Cursor");
    case VMAgentConfigFormatCodeBuddy:
      return VMLocal(@"Export_Path_CodeBuddy");
    case VMAgentConfigFormatWorkBuddy:
      return VMLocal(@"Export_Path_WorkBuddy");
    case VMAgentConfigFormatCodex:
      return VMLocal(@"Export_Path_Codex");
    case VMAgentConfigFormatAntigravity:
      return VMLocal(@"Export_Path_Antigravity");
    case VMAgentConfigFormatClaude:
      return VMLocal(@"Export_Path_Claude");
    case VMAgentConfigFormatOpenMinis:
      return VMLocal(@"Export_Path_OpenMinis");
  }
  return @"";
}

+ (NSString *)extraNoteForFormat:(VMAgentConfigFormat)format {
  return [self extraNoteForFormat:format bearerAuthEnabled:YES];
}

+ (NSString *)extraNoteForFormat:(VMAgentConfigFormat)format bearerAuthEnabled:(BOOL)bearerAuthEnabled {
  NSString *note = @"";
  switch (format) {
    case VMAgentConfigFormatCodex:
      note = VMLocal(@"Export_Note_Codex");
      break;
    case VMAgentConfigFormatOpenMinis:
      note = VMLocal(@"Export_Note_OpenMinis");
      break;
    case VMAgentConfigFormatClaude:
      note = VMLocal(@"Export_Note_Claude");
      break;
    case VMAgentConfigFormatAntigravity:
      note = VMLocal(@"Export_Note_Antigravity");
      break;
    case VMAgentConfigFormatCursor:
    case VMAgentConfigFormatCodeBuddy:
    case VMAgentConfigFormatWorkBuddy:
      note = VMLocal(@"Export_Note_HTTP");
      break;
  }
  if (!bearerAuthEnabled) {
    note = [note stringByAppendingString:VMLocal(@"Export_Note_BearerOffSuffix")];
  }
  return note;
}

+ (NSString *)endpointURLStringForPort:(int)port {
  return [self endpointURLStringForPort:port loopbackOnly:YES lanAddress:nil];
}

+ (NSString *)endpointURLStringForPort:(int)port
                          loopbackOnly:(BOOL)loopbackOnly
                            lanAddress:(NSString *)lanAddress {
  if (port <= 0 || port > 65535) return nil;
  NSString *host = @"127.0.0.1";
  if (!loopbackOnly) {
    NSString *trimmed = @"";
    if ([lanAddress isKindOfClass:[NSString class]]) {
      trimmed = [lanAddress stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    }
    if (trimmed.length > 0) host = trimmed;
  }
  return [NSString stringWithFormat:@"http://%@:%d/mcp", host, port];
}

+ (NSString *)loopbackVisibilityHintForPort:(int)port {
  return [self loopbackVisibilityHintForPort:port loopbackOnly:YES bearerAuthEnabled:YES lanAddress:nil];
}

+ (NSString *)loopbackVisibilityHintForPort:(int)port
                               loopbackOnly:(BOOL)loopbackOnly
                          bearerAuthEnabled:(BOOL)bearerAuthEnabled
                                 lanAddress:(NSString *)lanAddress {
  int effectivePort = (port > 0 && port <= 65535) ? port : 52737;
  NSString *authText = bearerAuthEnabled ? VMLocal(@"Export_Auth_On") : VMLocal(@"Export_Auth_Off");
  if (!loopbackOnly) {
    NSString *trimmed = @"";
    if ([lanAddress isKindOfClass:[NSString class]]) {
      trimmed = [lanAddress stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    }
    if (trimmed.length == 0) {
      return [NSString stringWithFormat:VMLocal(@"Export_Hint_LANNoIP_Fmt"),
              effectivePort, effectivePort, effectivePort, authText];
    }
    return [NSString stringWithFormat:VMLocal(@"Export_Hint_LAN_Fmt"),
            trimmed, effectivePort, effectivePort, effectivePort, effectivePort, effectivePort, effectivePort, authText];
  }
  return [NSString stringWithFormat:VMLocal(@"Export_Hint_Loopback_Fmt"),
          effectivePort, effectivePort, effectivePort, effectivePort, effectivePort, authText];
}

+ (NSString *)configStringForFormat:(VMAgentConfigFormat)format
                               port:(int)port
                              token:(NSString *)token
                              error:(NSError **)err {
  return [self configStringForFormat:format
                                port:port
                               token:token
                       bearerEnabled:YES
                        loopbackOnly:YES
                          lanAddress:nil
                               error:err];
}

+ (NSString *)configStringForFormat:(VMAgentConfigFormat)format
                               port:(int)port
                              token:(NSString *)token
                      bearerEnabled:(BOOL)bearerEnabled
                       loopbackOnly:(BOOL)loopbackOnly
                         lanAddress:(NSString *)lanAddress
                              error:(NSError **)err {
  NSString *endpoint = [self endpointURLStringForPort:port loopbackOnly:loopbackOnly lanAddress:lanAddress];
  if (endpoint.length == 0) {
    if (err) *err = VMConfigExporterError(1, @"invalid MCP port");
    return nil;
  }

  // Bearer 关闭：不读取/不使用 token，配置本体不生成 Authorization；附注由 UI 提示追加。
  NSString *authorization = nil;
  if (bearerEnabled) {
    NSString *tokenText = @"";
    if ([token isKindOfClass:[NSString class]]) {
      tokenText = [token stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    }
    if (tokenText.length == 0) {
      if (err) *err = VMConfigExporterError(2, @"MCP bearer token is unavailable");
      return nil;
    }
    authorization = [NSString stringWithFormat:@"Bearer %@", tokenText];
  }

  switch (format) {
    case VMAgentConfigFormatCursor:
    case VMAgentConfigFormatCodeBuddy:
    case VMAgentConfigFormatWorkBuddy:
    case VMAgentConfigFormatClaude:
    case VMAgentConfigFormatOpenMinis: {
      NSMutableDictionary *server = [NSMutableDictionary dictionary];
      server[@"type"] = @"http";
      server[@"url"] = endpoint;
      if (authorization.length > 0) {
        server[@"headers"] = @{@"Authorization" : authorization};
      }
      return VMJSONConfigString([server copy], err);
    }

    case VMAgentConfigFormatAntigravity: {
      NSMutableDictionary *server = [NSMutableDictionary dictionary];
      server[@"serverUrl"] = endpoint;
      if (authorization.length > 0) {
        server[@"headers"] = @{@"Authorization" : authorization};
      }
      return VMJSONConfigString([server copy], err);
    }

    case VMAgentConfigFormatCodex: {
      // Codex TOML 不写 Token；UI 提示使用本地代理或环境变量注入 Authorization。
      return [NSString stringWithFormat:@"[mcp_servers.vansonmod]\nurl = \"%@\"\n",
                                        VMEscapedStringLiteral(endpoint)];
    }
  }

  if (err) *err = VMConfigExporterError(4, @"unsupported config format");
  return nil;
}

@end
