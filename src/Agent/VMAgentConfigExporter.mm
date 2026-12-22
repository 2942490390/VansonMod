#import "VMAgentConfigExporter.h"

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
      return @"~/.cursor/mcp.json 或项目级 .cursor/mcp.json";
    case VMAgentConfigFormatCodeBuddy:
      return @"~/.codebuddy/mcp.json";
    case VMAgentConfigFormatWorkBuddy:
      return @"~/.workbuddy/mcp.json";
    case VMAgentConfigFormatCodex:
      return @"~/.codex/config.toml";
    case VMAgentConfigFormatAntigravity:
      return @"~/.gemini/config/mcp_config.json 或项目级 .agents/mcp_config.json";
    case VMAgentConfigFormatClaude:
      return @"macOS: ~/Library/Application Support/Claude/claude_desktop_config.json\n"
             @"Windows: %APPDATA%\\Claude\\claude_desktop_config.json\n"
             @"Linux: ~/.config/Claude/claude_desktop_config.json\n"
             @"移动端 / 其他 Claude 客户端：按客户端支持的方式粘贴或导入 JSON 配置";
    case VMAgentConfigFormatOpenMinis:
      return @"OpenMinis App：导入或粘贴 JSON 配置（MCP Servers）";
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
      note = @"Codex TOML 仅包含 url；若当前版本不支持自定义 Header，Token 需通过本地代理或环境变量注入（Authorization: Bearer <TOKEN>）。";
      break;
    case VMAgentConfigFormatOpenMinis:
      note = @"OpenMinis：导入或粘贴 JSON 配置（标准 mcpServers，type: \"http\"）。";
      break;
    case VMAgentConfigFormatClaude:
      note = @"Claude Desktop：Settings → Developer → Edit Config 打开配置文件，保存后完全重启 Claude Desktop；"
             @"移动端 / 其他 Claude 客户端按客户端支持的方式粘贴或导入 JSON 配置。";
      break;
    case VMAgentConfigFormatAntigravity:
      note = @"Antigravity 使用 serverUrl 字段（不是 url）。";
      break;
    case VMAgentConfigFormatCursor:
    case VMAgentConfigFormatCodeBuddy:
    case VMAgentConfigFormatWorkBuddy:
      note = @"使用 type: http + url + Authorization Header。";
      break;
  }
  if (!bearerAuthEnabled) {
    note = [note stringByAppendingString:@"\n当前已关闭鉴权，配置不含 Authorization 头（仅限可信网络使用）。"];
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
  NSString *authText = bearerAuthEnabled ? @"开启（需携带 Bearer Token）" : @"关闭（高风险，仅限可信网络）";
  if (!loopbackOnly) {
    NSString *trimmed = @"";
    if ([lanAddress isKindOfClass:[NSString class]]) {
      trimmed = [lanAddress stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    }
    if (trimmed.length == 0) {
      return [NSString stringWithFormat:
          @"LAN 已开启，但未获取到局域网 IP：配置 URL 已回退回环地址 http://127.0.0.1:%d/mcp；"
          @"PC 端需与手机处于同一局域网。USB 回环仍可用（PC 端 iproxy %d %d）。"
          @"Bearer 鉴权：%@；Origin 仅允许本机 LAN IP 与回环来源；写闸门仍受「允许 MCP 写入与断点」控制。",
          effectivePort, effectivePort, effectivePort, authText];
    }
    return [NSString stringWithFormat:
        @"LAN 已开启：配置 URL 使用主 LAN IP http://%@:%d/mcp（PC 端需与手机处于同一局域网）；"
        @"USB 回环仍可用 http://127.0.0.1:%d/mcp（PC 端 iproxy %d %d 或 adb forward tcp:%d tcp:%d）。"
        @"Bearer 鉴权：%@；Origin 仅允许本机 LAN IP 与回环来源；写闸门仍受「允许 MCP 写入与断点」控制。",
        trimmed, effectivePort, effectivePort, effectivePort, effectivePort, effectivePort, effectivePort, authText];
  }
  return [NSString stringWithFormat:
      @"仅限 USB 本机（127.0.0.1）：同设备 Agent 可直接使用回环地址 http://127.0.0.1:%d/mcp；"
      @"PC 上的 Cursor / Codex / CodeBuddy / Antigravity / Claude 等客户端需先做 USB 转发："
      @"iproxy %d %d（或 adb forward tcp:%d tcp:%d）。"
      @"LAN 未开启；Bearer 鉴权：%@；写闸门仍受「允许 MCP 写入与断点」控制。",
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
