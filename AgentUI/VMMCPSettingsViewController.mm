#import "VMMCPSettingsViewController.h"

#import "../Agent/VMAgentSettings.h"
#import "../Agent/VMMCPServer.h"

@interface VMMCPSettingsViewController () <UITextFieldDelegate>

@property (nonatomic, strong) UISwitch *enableSwitch;
@property (nonatomic, strong) UITextField *portField;
@property (nonatomic, strong) UILabel *tokenLabel;
@property (nonatomic, strong) UILabel *statusLabel;
@property (nonatomic, strong) UIButton *regenerateButton;
@property (nonatomic, strong) UIButton *revealButton;
@property (nonatomic, strong) UIButton *clipboardButton;
@property (nonatomic, assign) BOOL tokenRevealed;

- (NSString *)vm_displayToken;
- (void)vm_setCopyButtonTitle:(NSString *)title;

@end

@implementation VMMCPSettingsViewController

- (void)viewDidLoad {
  [super viewDidLoad];
  self.title = @"Agent / MCP";
  self.view.backgroundColor = [UIColor systemGroupedBackgroundColor];
  [self vm_setupUI];
  [self vm_refresh];
}

- (void)viewWillAppear:(BOOL)animated {
  [super viewWillAppear:animated];
  [self vm_refresh];
}

#pragma mark - UI

- (void)vm_setupUI {
  [self vm_buildControls];
  UIScrollView *scroll = [[UIScrollView alloc] init];
  scroll.translatesAutoresizingMaskIntoConstraints = NO;
  scroll.alwaysBounceVertical = YES;
  [self.view addSubview:scroll];

  UIStackView *stack = [self vm_contentStack];
  [scroll addSubview:stack];
  [self vm_activateScroll:scroll stack:stack];
}

- (void)vm_buildControls {
  self.enableSwitch = [[UISwitch alloc] init];
  [self.enableSwitch addTarget:self action:@selector(vm_toggleChanged:) forControlEvents:UIControlEventValueChanged];

  self.portField = [[UITextField alloc] init];
  self.portField.borderStyle = UITextBorderStyleRoundedRect;
  self.portField.keyboardType = UIKeyboardTypeNumberPad;
  self.portField.textAlignment = NSTextAlignmentRight;
  self.portField.delegate = self;
  [self.portField addTarget:self action:@selector(vm_portChanged:) forControlEvents:UIControlEventEditingDidEnd];
  [self.portField.widthAnchor constraintEqualToConstant:92].active = YES;

  self.tokenLabel = [[UILabel alloc] init];
  self.tokenLabel.font = [UIFont monospacedSystemFontOfSize:12 weight:UIFontWeightRegular];
  self.tokenLabel.textColor = [UIColor secondaryLabelColor];
  self.tokenLabel.lineBreakMode = NSLineBreakByTruncatingMiddle;

  self.regenerateButton = [UIButton buttonWithType:UIButtonTypeSystem];
  [self.regenerateButton setTitle:@"重新生成" forState:UIControlStateNormal];
  [self.regenerateButton addTarget:self
                            action:@selector(vm_regenerateToken)
                  forControlEvents:UIControlEventTouchUpInside];

  self.revealButton = [UIButton buttonWithType:UIButtonTypeSystem];
  [self.revealButton setTitle:@"显示" forState:UIControlStateNormal];
  [self.revealButton addTarget:self action:@selector(vm_toggleReveal) forControlEvents:UIControlEventTouchUpInside];
  [self.revealButton setContentHuggingPriority:UILayoutPriorityRequired
                                      forAxis:UILayoutConstraintAxisHorizontal];

  self.clipboardButton = [UIButton buttonWithType:UIButtonTypeSystem];
  [self.clipboardButton setTitle:@"复制 Token" forState:UIControlStateNormal];
  [self.clipboardButton addTarget:self action:@selector(vm_copyToken) forControlEvents:UIControlEventTouchUpInside];

  self.statusLabel = [[UILabel alloc] init];
  self.statusLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleFootnote];
  self.statusLabel.textColor = [UIColor secondaryLabelColor];
  self.statusLabel.numberOfLines = 0;
}

- (UIStackView *)vm_contentStack {
  UIStackView *tokenLine = [[UIStackView alloc] initWithArrangedSubviews:@[ self.tokenLabel, self.revealButton ]];
  tokenLine.axis = UILayoutConstraintAxisHorizontal;
  tokenLine.spacing = 8;
  tokenLine.alignment = UIStackViewAlignmentCenter;

  UIStackView *tokenActions = [[UIStackView alloc] initWithArrangedSubviews:@[ self.clipboardButton, self.regenerateButton ]];
  tokenActions.axis = UILayoutConstraintAxisHorizontal;
  tokenActions.distribution = UIStackViewDistributionFillEqually;
  tokenActions.spacing = 8;

  UIStackView *tokenStack = [[UIStackView alloc] initWithArrangedSubviews:@[ tokenLine, tokenActions ]];
  tokenStack.axis = UILayoutConstraintAxisVertical;
  tokenStack.spacing = 6;

  UILabel *note = [[UILabel alloc] init];
  note.text = @"服务仅绑定 127.0.0.1；Token 存于 Keychain，重新生成后旧 Token 立即失效。"
              @"点「显示」查看完整 Token，点「复制 Token」后粘贴到 CodeBuddy 的 mcp.json。"
              @"修改端口时若服务在运行会自动重启。";
  note.font = [UIFont preferredFontForTextStyle:UIFontTextStyleCaption1];
  note.textColor = [UIColor tertiaryLabelColor];
  note.numberOfLines = 0;

  UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:@[
    [self vm_rowWithTitle:@"启用 MCP Server" control:self.enableSwitch],
    [self vm_rowWithTitle:@"端口" control:self.portField],
    [self vm_titledStack:@"Bearer Token" content:tokenStack],
    [self vm_titledStack:@"状态" content:self.statusLabel],
    note,
  ]];
  stack.axis = UILayoutConstraintAxisVertical;
  stack.spacing = 16;
  stack.translatesAutoresizingMaskIntoConstraints = NO;
  return stack;
}

- (void)vm_activateScroll:(UIScrollView *)scroll stack:(UIStackView *)stack {
  UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
  [NSLayoutConstraint activateConstraints:@[
    [scroll.topAnchor constraintEqualToAnchor:safe.topAnchor],
    [scroll.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor],
    [scroll.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor],
    [scroll.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor],
    [stack.topAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.topAnchor constant:20],
    [stack.leadingAnchor constraintEqualToAnchor:scroll.frameLayoutGuide.leadingAnchor constant:20],
    [stack.trailingAnchor constraintEqualToAnchor:scroll.frameLayoutGuide.trailingAnchor constant:-20],
    [stack.bottomAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.bottomAnchor constant:-20],
  ]];
}

- (UIView *)vm_rowWithTitle:(NSString *)title control:(UIView *)control {
  UILabel *label = [[UILabel alloc] init];
  label.text = title;
  label.font = [UIFont preferredFontForTextStyle:UIFontTextStyleBody];
  UIStackView *row = [[UIStackView alloc] initWithArrangedSubviews:@[ label, control ]];
  row.axis = UILayoutConstraintAxisHorizontal;
  row.alignment = UIStackViewAlignmentCenter;
  row.spacing = 12;
  return row;
}

- (UIView *)vm_titledStack:(NSString *)title content:(UIView *)content {
  UILabel *label = [[UILabel alloc] init];
  label.text = title;
  label.font = [UIFont preferredFontForTextStyle:UIFontTextStyleBody];
  UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:@[ label, content ]];
  stack.axis = UILayoutConstraintAxisVertical;
  stack.spacing = 6;
  return stack;
}

#pragma mark - 状态刷新

- (void)vm_refresh {
  VMAgentSettings *settings = [VMAgentSettings sharedSettings];
  self.enableSwitch.on = settings.mcpEnabled;
  if (![self.portField isFirstResponder]) {
    self.portField.text = [NSString stringWithFormat:@"%d", settings.mcpPort];
  }
  self.tokenLabel.text = [self vm_displayToken];
  [self.revealButton setTitle:(self.tokenRevealed ? @"隐藏" : @"显示") forState:UIControlStateNormal];

  VMMCPServer *server = [VMMCPServer shared];
  if (server.isRunning) {
    self.statusLabel.text = [NSString stringWithFormat:@"运行中 · http://127.0.0.1:%d/mcp", server.port];
    self.statusLabel.textColor = [UIColor systemGreenColor];
  } else {
    NSString *reason = server.lastError.length > 0 ? [NSString stringWithFormat:@" · %@", server.lastError] : @"";
    self.statusLabel.text = [NSString stringWithFormat:@"已停止%@", reason];
    self.statusLabel.textColor = [UIColor secondaryLabelColor];
  }
}

- (NSString *)vm_displayToken {
  NSString *token = [VMAgentSettings sharedSettings].mcpBearerToken;
  if (token.length == 0) return @"（未生成）";
  return self.tokenRevealed ? token : [self vm_maskToken:token];
}

- (NSString *)vm_maskToken:(NSString *)token {
  if (token.length == 0) return @"（未生成）";
  if (token.length <= 8) return @"••••";
  return [NSString stringWithFormat:@"%@…%@",
                                    [token substringToIndex:4],
                                    [token substringFromIndex:token.length - 4]];
}

#pragma mark - 动作

- (void)vm_toggleReveal {
  self.tokenRevealed = !self.tokenRevealed;
  [self vm_refresh];
}

- (void)vm_copyToken {
  NSString *token = [VMAgentSettings sharedSettings].mcpBearerToken;
  if (token.length == 0) {
    [self vm_setCopyButtonTitle:@"尚未生成"];
    return;
  }
  [UIPasteboard generalPasteboard].string = token;
  [self vm_setCopyButtonTitle:@"已复制 ✓"];
}

- (void)vm_setCopyButtonTitle:(NSString *)title {
  [self.clipboardButton setTitle:title forState:UIControlStateNormal];
  __weak VMMCPSettingsViewController *weakSelf = self;
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
    [weakSelf.clipboardButton setTitle:@"复制 Token" forState:UIControlStateNormal];
  });
}

- (void)vm_toggleChanged:(UISwitch *)sender {
  VMAgentSettings *settings = [VMAgentSettings sharedSettings];
  settings.mcpEnabled = sender.isOn;
  if (sender.isOn) {
    [self vm_startServer];
  } else {
    [[VMMCPServer shared] stop];
  }
  [self vm_refresh];
}

- (void)vm_portChanged:(UITextField *)field {
  int port = field.text.intValue;
  if (port <= 0 || port > 65535) {
    [self vm_refresh];
    return;
  }
  VMAgentSettings *settings = [VMAgentSettings sharedSettings];
  BOOL wasRunning = [VMMCPServer shared].isRunning;
  if (wasRunning) [[VMMCPServer shared] stop];
  settings.mcpPort = port;
  if (wasRunning && settings.mcpEnabled) [self vm_startServer];
  [self vm_refresh];
}

- (void)vm_regenerateToken {
  [[VMAgentSettings sharedSettings] regenerateMCPToken];
  [self vm_refresh];
}

- (void)vm_startServer {
  VMAgentSettings *settings = [VMAgentSettings sharedSettings];
  [[VMMCPServer shared] startWithPort:settings.mcpPort token:@""];
}

@end
