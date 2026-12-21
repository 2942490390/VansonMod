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

@implementation VMAgentConfigExporter

+ (NSArray<NSNumber *> *)allFormats {
  return @[
    @(VMAgentConfigFormatCursor),
    @(VMAgentConfigFormatCodeBuddy),
    @(VMAgentConfigFormatWorkBuddy),
    @(VMAgentConfigFormatCodex),
    @(VMAgentConfigFormatAntigravity),
    @(VMAgentConfigFormatDshGo),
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
    case VMAgentConfigFormatDshGo: return @"dsh-go";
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
    case VMAgentConfigFormatDshGo:
      return @".dsh/settings.yml 或 settings.local.yml";
    case VMAgentConfigFormatOpenMinis:
      return @"OpenMinis App 内：设置 → MCP → 添加 HTTP 服务器";
  }
  return @"";
}

+ (NSString *)extraNoteForFormat:(VMAgentConfigFormat)format {
  switch (format) {
    case VMAgentConfigFormatCodex:
      return @"Codex TOML 仅包含 url；若当前版本不支持自定义 Header，Token 需通过本地代理或环境变量注入（Authorization: Bearer <TOKEN>）。";
    case VMAgentConfigFormatOpenMinis:
      return @"在 App 内添加 HTTP 服务器，填写下方端点 URL 与 Authorization Header（Bearer <TOKEN>）。";
    case VMAgentConfigFormatAntigravity:
      return @"Antigravity 使用 serverUrl 字段（不是 url）。";
    case VMAgentConfigFormatDshGo:
      return @"dsh-go 使用 transport: streamable-http。";
    case VMAgentConfigFormatCursor:
    case VMAgentConfigFormatCodeBuddy:
    case VMAgentConfigFormatWorkBuddy:
      return @"使用 type: http + url + Authorization Header。";
  }
  return @"";
}

+ (NSString *)endpointURLStringForPort:(int)port {
  if (port <= 0 || port > 65535) return nil;
  return [NSString stringWithFormat:@"http://127.0.0.1:%d/mcp", port];
}

+ (NSString *)loopbackVisibilityHintForPort:(int)port {
  int effectivePort = (port > 0 && port <= 65535) ? port : 52737;
  return [NSString stringWithFormat:
      @"127.0.0.1 可见性：同设备 Agent（OpenMinis / dsh-go 本机引擎）可直接使用回环地址；"
      @"PC 上的 Cursor / Codex / CodeBuddy / Antigravity 需先做 USB 转发："
      @"iproxy %d %d（或 adb forward tcp:%d tcp:%d）。"
      @"LAN 模式默认关闭；如手动开启必须保留 Bearer Token 鉴权。",
      effectivePort, effectivePort, effectivePort, effectivePort];
}

+ (nullable NSString *)configStringForFormat:(VMAgentConfigFormat)format
                                        port:(int)port
                                       token:(nullable NSString *)token
                                       error:(NSError **)err {
  NSString *endpoint = [self endpointURLStringForPort:port];
  if (endpoint.length == 0) {
    if (err) *err = VMConfigExporterError(1, @"invalid MCP port");
    return nil;
  }
  NSString *tokenText = @"";
  if ([token isKindOfClass:[NSString class]]) {
    tokenText = [token stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
  }
  if (tokenText.length == 0) {
    if (err) *err = VMConfigExporterError(2, @"MCP bearer token is unavailable");
    return nil;
  }
  NSString *authorization = [NSString stringWithFormat:@"Bearer %@", tokenText];

  switch (format) {
    case VMAgentConfigFormatCursor:
    case VMAgentConfigFormatCodeBuddy:
    case VMAgentConfigFormatWorkBuddy: {
      NSDictionary *payload = @{
        @"mcpServers" : @{
          @"vansonmod" : @{
            @"type" : @"http",
            @"url" : endpoint,
            @"headers" : @{@"Authorization" : authorization},
          }
        }
      };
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

    case VMAgentConfigFormatAntigravity: {
      NSDictionary *payload = @{
        @"mcpServers" : @{
          @"vansonmod" : @{
            @"serverUrl" : endpoint,
            @"headers" : @{@"Authorization" : authorization},
          }
        }
      };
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

    case VMAgentConfigFormatCodex: {
      // 不把 Token 写入 TOML；UI 提示使用本地代理或环境变量注入 Authorization。
      return [NSString stringWithFormat:@"[mcp_servers.vansonmod]\nurl = \"%@\"\n",
                                        VMEscapedStringLiteral(endpoint)];
    }

    case VMAgentConfigFormatDshGo: {
      NSString *yamlToken = [authorization stringByReplacingOccurrencesOfString:@"'" withString:@"''"];
      return [NSString stringWithFormat:
          @"mcp:\n"
          @"  - serverName: vansonmod\n"
          @"    transport: streamable-http\n"
          @"    url: %@\n"
          @"    headers:\n"
          @"      Authorization: '%@'\n",
          endpoint, yamlToken];
    }

    case VMAgentConfigFormatOpenMinis: {
      return [NSString stringWithFormat:
          @"OpenMinis App → 设置 → MCP → 添加 HTTP 服务器\n"
          @"URL: %@\n"
          @"Authorization: %@\n",
          endpoint, authorization];
    }
  }

  if (err) *err = VMConfigExporterError(4, @"unsupported config format");
  return nil;
}

@end
