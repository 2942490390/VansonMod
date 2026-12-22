#import "VMMCPSettingsViewController.h"

#import "../Agent/VMAgentConfigExporter.h"
#import "../Agent/VMAgentSettings.h"
#import "../Agent/VMMCPProtocol.h"
#import "../Agent/VMLANAddress.h"
#import "../Agent/VMMCPServer.h"
#import "../Agent/VMToolRegistry.h"
#import "../Agent/VMDesktopLog.h"
#import "../Agent/CE/VMCEServer.h"

@interface VMMCPSettingsViewController () <UITextFieldDelegate>

@property (nonatomic, strong) UISegmentedControl *tabControl;
@property (nonatomic, strong) UIScrollView *contentScroll;
@property (nonatomic, strong) UIStackView *ceTabStack;
@property (nonatomic, strong) UIStackView *mcpTabStack;

@property (nonatomic, strong) UILabel *ceStatusLabel;
@property (nonatomic, strong) UILabel *ceEndpointLabel;
@property (nonatomic, strong) UIButton *ceToggleButton;
@property (nonatomic, strong) UIButton *ceAddressButton;
@property (nonatomic, strong) UIButton *ceIproxyButton;
@property (nonatomic, strong) UISwitch *ceLoopbackSwitch;
@property (nonatomic, strong) UISwitch *ceWriteSwitch;
@property (nonatomic, strong) UITextField *cePortField;
@property (nonatomic, strong) UILabel *ceNoteLabel;
@property (nonatomic, strong) UILabel *ceLanWarningLabel;

@property (nonatomic, strong) UILabel *mcpStatusLabel;
@property (nonatomic, strong) UILabel *mcpEndpointLabel;
@property (nonatomic, strong) UIButton *mcpToggleButton;
@property (nonatomic, strong) UISwitch *mcpLoopbackSwitch;
@property (nonatomic, strong) UISwitch *mcpAuthSwitch;
@property (nonatomic, strong) UISwitch *mcpWriteSwitch;
@property (nonatomic, strong) UITextField *mcpPortField;
@property (nonatomic, strong) UIButton *protocolVersionButton;
@property (nonatomic, strong) UILabel *tokenLabel;
@property (nonatomic, strong) UIButton *revealButton;
@property (nonatomic, strong) UIButton *clipboardButton;
@property (nonatomic, strong) UIButton *regenerateButton;
@property (nonatomic, assign) BOOL tokenRevealed;

@property (nonatomic, assign) VMAgentConfigFormat configFormat;
@property (nonatomic, strong) UIButton *configFormatButton;
@property (nonatomic, strong) UIButton *configCopyButton;
@property (nonatomic, strong) UIButton *endpointCopyButton;
@property (nonatomic, strong) UILabel *configHintLabel;
@property (nonatomic, strong) UILabel *endpointVisibilityLabel;
@property (nonatomic, strong) UILabel *mcpNoteLabel;
@property (nonatomic, strong) UILabel *mcpLanWarningLabel;

@property (nonatomic, strong) UITextView *logTextView;
@property (nonatomic, strong) UIButton *logCopyButton;
@property (nonatomic, strong) UIButton *clearLogButton;
@property (nonatomic, strong, nullable) NSTimer *refreshTimer;

- (NSString *)vm_displayToken;
- (void)vm_setCopyButtonTitle:(NSString *)title;
- (int)vm_currentCEPort;
- (int)vm_currentMCPPort;
- (void)vm_rebuildProtocolVersionMenu;
- (void)vm_rebuildConfigFormatMenu;
- (void)vm_refreshExportUI;
- (void)vm_refreshStatus;
- (void)vm_refreshEndpointVisibilityLabel;
- (UILabel *)vm_makeWarningLabel;
- (void)vm_applyCELANEnabled:(BOOL)lanEnabled;
- (void)vm_applyMCPLANEnabled:(BOOL)lanEnabled;
- (void)vm_applyMCPBearerAuthEnabled:(BOOL)authEnabled;
- (void)vm_presentConfirmationWithTitle:(NSString *)title
                                 message:(NSString *)message
                            confirmTitle:(NSString *)confirmTitle
                               onConfirm:(void (^)(void))onConfirm;
- (void)vm_showAlertWithTitle:(NSString *)title message:(NSString *)message;
- (void)vm_flashButton:(UIButton *)button
                 title:(NSString *)title
             revertTo:(NSString *)defaultTitle;
- (void)vm_appendLogLine:(NSString *)line;

@end

@implementation VMMCPSettingsViewController

- (void)viewDidLoad {
  [super viewDidLoad];
  self.title = @"桌面通道";
  self.view.backgroundColor = [UIColor systemGroupedBackgroundColor];
  self.configFormat = VMAgentConfigFormatCursor;
  [self vm_setupUI];
  [self vm_installLogObserver];
  [self vm_reloadLogText];
  [self vm_refresh];
  [self vm_startRefreshTimer];
}

- (void)viewWillAppear:(BOOL)animated {
  [super viewWillAppear:animated];
  [self vm_reloadLogText];
  [self vm_refresh];
}

- (void)dealloc {
  [_refreshTimer invalidate];
  _refreshTimer = nil;
}

#pragma mark - UI 搭建

- (void)vm_setupUI {
  [self vm_buildControls];

  self.tabControl = [[UISegmentedControl alloc] initWithItems:@[ @"CE 调试服务", @"MCP 协作服务" ]];
  self.tabControl.selectedSegmentIndex = 0;
  self.tabControl.translatesAutoresizingMaskIntoConstraints = NO;
  [self.tabControl addTarget:self
                      action:@selector(vm_tabChanged:)
            forControlEvents:UIControlEventValueChanged];
  [self.view addSubview:self.tabControl];

  self.contentScroll = [[UIScrollView alloc] init];
  self.contentScroll.translatesAutoresizingMaskIntoConstraints = NO;
  self.contentScroll.alwaysBounceVertical = YES;
  self.contentScroll.keyboardDismissMode = UIScrollViewKeyboardDismissModeOnDrag;
  [self.view addSubview:self.contentScroll];

  self.ceTabStack = [self vm_buildCETabStack];
  self.mcpTabStack = [self vm_buildMCPTabStack];
  self.mcpTabStack.hidden = YES;

  UIStackView *container = [[UIStackView alloc] initWithArrangedSubviews:@[ self.ceTabStack, self.mcpTabStack ]];
  container.axis = UILayoutConstraintAxisVertical;
  container.spacing = 16;
  container.translatesAutoresizingMaskIntoConstraints = NO;
  [self.contentScroll addSubview:container];

  UILabel *logTitle = [[UILabel alloc] init];
  logTitle.text = @"实时通信日志";
  logTitle.font = [UIFont preferredFontForTextStyle:UIFontTextStyleFootnote];
  logTitle.textColor = [UIColor secondaryLabelColor];
  [logTitle setContentHuggingPriority:UILayoutPriorityDefaultLow forAxis:UILayoutConstraintAxisHorizontal];

  self.logCopyButton = [UIButton buttonWithType:UIButtonTypeSystem];
  [self.logCopyButton setTitle:@"复制日志" forState:UIControlStateNormal];
  [self.logCopyButton addTarget:self
                         action:@selector(vm_copyLog)
               forControlEvents:UIControlEventTouchUpInside];

  self.clearLogButton = [UIButton buttonWithType:UIButtonTypeSystem];
  [self.clearLogButton setTitle:@"清空" forState:UIControlStateNormal];
  [self.clearLogButton addTarget:self
                          action:@selector(vm_clearLog)
                forControlEvents:UIControlEventTouchUpInside];

  UIStackView *logHeader = [[UIStackView alloc] initWithArrangedSubviews:@[
    logTitle, self.logCopyButton, self.clearLogButton
  ]];
  logHeader.axis = UILayoutConstraintAxisHorizontal;
  logHeader.alignment = UIStackViewAlignmentCenter;
  logHeader.spacing = 12;
  logHeader.translatesAutoresizingMaskIntoConstraints = NO;
  [self.view addSubview:logHeader];

  self.logTextView = [[UITextView alloc] init];
  self.logTextView.editable = NO;
  self.logTextView.selectable = YES;
  self.logTextView.alwaysBounceVertical = YES;
  self.logTextView.font = [UIFont monospacedSystemFontOfSize:11 weight:UIFontWeightRegular];
  self.logTextView.backgroundColor = [UIColor secondarySystemBackgroundColor];
  self.logTextView.layer.cornerRadius = 8;
  self.logTextView.textContainerInset = UIEdgeInsetsMake(8, 8, 8, 8);
  self.logTextView.translatesAutoresizingMaskIntoConstraints = NO;
  [self.view addSubview:self.logTextView];

  UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
  [NSLayoutConstraint activateConstraints:@[
    [self.tabControl.topAnchor constraintEqualToAnchor:safe.topAnchor constant:12],
    [self.tabControl.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:16],
    [self.tabControl.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-16],

    [self.contentScroll.topAnchor constraintEqualToAnchor:self.tabControl.bottomAnchor constant:10],
    [self.contentScroll.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor],
    [self.contentScroll.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor],

    [logHeader.topAnchor constraintEqualToAnchor:self.contentScroll.bottomAnchor constant:8],
    [logHeader.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:16],
    [logHeader.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-16],

    [self.logTextView.topAnchor constraintEqualToAnchor:logHeader.bottomAnchor constant:6],
    [self.logTextView.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:16],
    [self.logTextView.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-16],
    [self.logTextView.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor constant:-8],
    [self.logTextView.heightAnchor constraintEqualToConstant:150],

    [container.topAnchor constraintEqualToAnchor:self.contentScroll.contentLayoutGuide.topAnchor constant:16],
    [container.leadingAnchor constraintEqualToAnchor:self.contentScroll.frameLayoutGuide.leadingAnchor constant:16],
    [container.trailingAnchor constraintEqualToAnchor:self.contentScroll.frameLayoutGuide.trailingAnchor constant:-16],
    [container.bottomAnchor constraintEqualToAnchor:self.contentScroll.contentLayoutGuide.bottomAnchor constant:-16],
  ]];
}

- (void)vm_buildControls {
  self.ceStatusLabel = [[UILabel alloc] init];
  self.ceStatusLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleFootnote];
  self.ceStatusLabel.textColor = [UIColor secondaryLabelColor];
  self.ceStatusLabel.numberOfLines = 0;

  self.ceEndpointLabel = [[UILabel alloc] init];
  self.ceEndpointLabel.font = [UIFont monospacedSystemFontOfSize:12 weight:UIFontWeightRegular];
  self.ceEndpointLabel.textColor = [UIColor secondaryLabelColor];
  self.ceEndpointLabel.numberOfLines = 0;

  self.ceToggleButton = [UIButton buttonWithType:UIButtonTypeSystem];
  [self.ceToggleButton setTitle:@"启动 CE 调试服务" forState:UIControlStateNormal];
  [self.ceToggleButton addTarget:self
                          action:@selector(vm_toggleCE)
                forControlEvents:UIControlEventTouchUpInside];

  self.ceAddressButton = [UIButton buttonWithType:UIButtonTypeSystem];
  [self.ceAddressButton setTitle:@"复制 CE 地址" forState:UIControlStateNormal];
  [self.ceAddressButton addTarget:self
                           action:@selector(vm_copyCEAddress)
                 forControlEvents:UIControlEventTouchUpInside];

  self.ceIproxyButton = [UIButton buttonWithType:UIButtonTypeSystem];
  [self.ceIproxyButton setTitle:@"复制 iproxy 命令" forState:UIControlStateNormal];
  [self.ceIproxyButton addTarget:self
                          action:@selector(vm_copyCEIproxy)
                forControlEvents:UIControlEventTouchUpInside];

  self.ceLoopbackSwitch = [[UISwitch alloc] init];
  self.ceLoopbackSwitch.on = YES;
  [self.ceLoopbackSwitch addTarget:self
                             action:@selector(vm_ceLoopbackChanged:)
                   forControlEvents:UIControlEventValueChanged];

  self.ceWriteSwitch = [[UISwitch alloc] init];
  self.ceWriteSwitch.on = NO;
  [self.ceWriteSwitch addTarget:self
                         action:@selector(vm_ceWriteChanged:)
               forControlEvents:UIControlEventValueChanged];

  self.cePortField = [[UITextField alloc] init];
  self.cePortField.borderStyle = UITextBorderStyleRoundedRect;
  self.cePortField.keyboardType = UIKeyboardTypeNumberPad;
  self.cePortField.textAlignment = NSTextAlignmentRight;
  self.cePortField.delegate = self;
  [self.cePortField addTarget:self
                       action:@selector(vm_cePortChanged:)
             forControlEvents:UIControlEventEditingDidEnd];
  [self.cePortField.widthAnchor constraintEqualToConstant:92].active = YES;

  self.ceNoteLabel = [[UILabel alloc] init];
  self.ceNoteLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleCaption1];
  self.ceNoteLabel.textColor = [UIColor tertiaryLabelColor];
  self.ceNoteLabel.numberOfLines = 0;

  self.mcpStatusLabel = [[UILabel alloc] init];
  self.mcpStatusLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleFootnote];
  self.mcpStatusLabel.textColor = [UIColor secondaryLabelColor];
  self.mcpStatusLabel.numberOfLines = 0;

  self.mcpEndpointLabel = [[UILabel alloc] init];
  self.mcpEndpointLabel.font = [UIFont monospacedSystemFontOfSize:12 weight:UIFontWeightRegular];
  self.mcpEndpointLabel.textColor = [UIColor secondaryLabelColor];
  self.mcpEndpointLabel.numberOfLines = 0;

  self.mcpToggleButton = [UIButton buttonWithType:UIButtonTypeSystem];
  [self.mcpToggleButton setTitle:@"启动 MCP 协作服务" forState:UIControlStateNormal];
  [self.mcpToggleButton addTarget:self
                           action:@selector(vm_toggleMCP)
                 forControlEvents:UIControlEventTouchUpInside];

  self.mcpLoopbackSwitch = [[UISwitch alloc] init];
  self.mcpLoopbackSwitch.on = YES;
  [self.mcpLoopbackSwitch addTarget:self
                              action:@selector(vm_mcpLoopbackChanged:)
                    forControlEvents:UIControlEventValueChanged];

  self.mcpAuthSwitch = [[UISwitch alloc] init];
  self.mcpAuthSwitch.on = YES;
  [self.mcpAuthSwitch addTarget:self
                         action:@selector(vm_mcpAuthChanged:)
               forControlEvents:UIControlEventValueChanged];

  self.mcpWriteSwitch = [[UISwitch alloc] init];
  self.mcpWriteSwitch.on = NO;
  [self.mcpWriteSwitch addTarget:self
                          action:@selector(vm_mcpWriteChanged:)
                forControlEvents:UIControlEventValueChanged];

  self.mcpPortField = [[UITextField alloc] init];
  self.mcpPortField.borderStyle = UITextBorderStyleRoundedRect;
  self.mcpPortField.keyboardType = UIKeyboardTypeNumberPad;
  self.mcpPortField.textAlignment = NSTextAlignmentRight;
  self.mcpPortField.delegate = self;
  [self.mcpPortField addTarget:self
                        action:@selector(vm_mcpPortChanged:)
              forControlEvents:UIControlEventEditingDidEnd];
  [self.mcpPortField.widthAnchor constraintEqualToConstant:92].active = YES;

  self.tokenLabel = [[UILabel alloc] init];
  self.tokenLabel.font = [UIFont monospacedSystemFontOfSize:12 weight:UIFontWeightRegular];
  self.tokenLabel.textColor = [UIColor secondaryLabelColor];
  self.tokenLabel.lineBreakMode = NSLineBreakByTruncatingMiddle;

  self.revealButton = [UIButton buttonWithType:UIButtonTypeSystem];
  [self.revealButton setTitle:@"显示" forState:UIControlStateNormal];
  [self.revealButton addTarget:self
                        action:@selector(vm_toggleReveal)
              forControlEvents:UIControlEventTouchUpInside];
  [self.revealButton setContentHuggingPriority:UILayoutPriorityRequired
                                       forAxis:UILayoutConstraintAxisHorizontal];

  self.clipboardButton = [UIButton buttonWithType:UIButtonTypeSystem];
  [self.clipboardButton setTitle:@"复制 Token" forState:UIControlStateNormal];
  [self.clipboardButton addTarget:self
                           action:@selector(vm_copyToken)
                 forControlEvents:UIControlEventTouchUpInside];

  self.regenerateButton = [UIButton buttonWithType:UIButtonTypeSystem];
  [self.regenerateButton setTitle:@"重新生成" forState:UIControlStateNormal];
  [self.regenerateButton addTarget:self
                            action:@selector(vm_regenerateToken)
                  forControlEvents:UIControlEventTouchUpInside];

  self.configFormatButton = [UIButton buttonWithType:UIButtonTypeSystem];
  self.configFormatButton.contentHorizontalAlignment = UIControlContentHorizontalAlignmentRight;
  [self.configFormatButton setTitle:@"Cursor" forState:UIControlStateNormal];
  self.configFormatButton.showsMenuAsPrimaryAction = YES;
  [self vm_rebuildConfigFormatMenu];

  self.protocolVersionButton = [UIButton buttonWithType:UIButtonTypeSystem];
  self.protocolVersionButton.contentHorizontalAlignment = UIControlContentHorizontalAlignmentRight;
  self.protocolVersionButton.showsMenuAsPrimaryAction = YES;
  [self vm_rebuildProtocolVersionMenu];

  self.configCopyButton = [UIButton buttonWithType:UIButtonTypeSystem];
  [self.configCopyButton setTitle:@"复制 MCP 配置 JSON" forState:UIControlStateNormal];
  [self.configCopyButton addTarget:self
                            action:@selector(vm_copyMCPConfig)
                  forControlEvents:UIControlEventTouchUpInside];

  self.endpointCopyButton = [UIButton buttonWithType:UIButtonTypeSystem];
  [self.endpointCopyButton setTitle:@"复制端点 URL" forState:UIControlStateNormal];
  [self.endpointCopyButton addTarget:self
                              action:@selector(vm_copyEndpointURL)
                    forControlEvents:UIControlEventTouchUpInside];

  self.configHintLabel = [[UILabel alloc] init];
  self.configHintLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleFootnote];
  self.configHintLabel.textColor = [UIColor secondaryLabelColor];
  self.configHintLabel.numberOfLines = 0;

  self.endpointVisibilityLabel = [[UILabel alloc] init];
  self.endpointVisibilityLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleCaption1];
  self.endpointVisibilityLabel.textColor = [UIColor tertiaryLabelColor];
  self.endpointVisibilityLabel.numberOfLines = 0;

  self.mcpNoteLabel = [[UILabel alloc] init];
  self.mcpNoteLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleCaption1];
  self.mcpNoteLabel.textColor = [UIColor tertiaryLabelColor];
  self.mcpNoteLabel.numberOfLines = 0;

  self.ceLanWarningLabel = [self vm_makeWarningLabel];
  self.mcpLanWarningLabel = [self vm_makeWarningLabel];
}

- (UILabel *)vm_makeWarningLabel {
  UILabel *label = [[UILabel alloc] init];
  label.font = [UIFont preferredFontForTextStyle:UIFontTextStyleFootnote];
  label.textColor = [UIColor systemRedColor];
  label.numberOfLines = 0;
  label.hidden = YES;
  return label;
}

- (UIStackView *)vm_buildCETabStack {
  UIStackView *copyRow = [[UIStackView alloc] initWithArrangedSubviews:@[
    self.ceAddressButton, self.ceIproxyButton
  ]];
  copyRow.axis = UILayoutConstraintAxisHorizontal;
  copyRow.distribution = UIStackViewDistributionFillEqually;
  copyRow.spacing = 8;

  UIStackView *actions = [[UIStackView alloc] initWithArrangedSubviews:@[
    self.ceToggleButton, copyRow
  ]];
  actions.axis = UILayoutConstraintAxisVertical;
  actions.spacing = 8;

  UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:@[
    [self vm_titledStack:@"状态" content:self.ceStatusLabel],
    [self vm_titledStack:@"端点" content:self.ceEndpointLabel],
    actions,
    [self vm_rowWithTitle:@"仅限 USB 本机监听 (127.0.0.1)" control:self.ceLoopbackSwitch],
    [self vm_rowWithTitle:@"允许远程写入" control:self.ceWriteSwitch],
    [self vm_rowWithTitle:@"监听端口" control:self.cePortField],
    self.ceLanWarningLabel,
    self.ceNoteLabel,
  ]];
  stack.axis = UILayoutConstraintAxisVertical;
  stack.spacing = 16;
  return stack;
}

- (UIStackView *)vm_buildMCPTabStack {
  UIStackView *tokenLine = [[UIStackView alloc] initWithArrangedSubviews:@[
    self.tokenLabel, self.revealButton
  ]];
  tokenLine.axis = UILayoutConstraintAxisHorizontal;
  tokenLine.spacing = 8;
  tokenLine.alignment = UIStackViewAlignmentCenter;

  UIStackView *tokenActions = [[UIStackView alloc] initWithArrangedSubviews:@[
    self.clipboardButton, self.regenerateButton
  ]];
  tokenActions.axis = UILayoutConstraintAxisHorizontal;
  tokenActions.distribution = UIStackViewDistributionFillEqually;
  tokenActions.spacing = 8;

  UIStackView *tokenStack = [[UIStackView alloc] initWithArrangedSubviews:@[
    tokenLine, tokenActions
  ]];
  tokenStack.axis = UILayoutConstraintAxisVertical;
  tokenStack.spacing = 6;

  UIStackView *exportButtonRow = [[UIStackView alloc] initWithArrangedSubviews:@[
    self.configCopyButton, self.endpointCopyButton
  ]];
  exportButtonRow.axis = UILayoutConstraintAxisHorizontal;
  exportButtonRow.distribution = UIStackViewDistributionFillEqually;
  exportButtonRow.spacing = 8;

  UIStackView *actions = [[UIStackView alloc] initWithArrangedSubviews:@[
    self.mcpToggleButton, exportButtonRow
  ]];
  actions.axis = UILayoutConstraintAxisVertical;
  actions.spacing = 8;

  UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:@[
    [self vm_titledStack:@"状态" content:self.mcpStatusLabel],
    [self vm_titledStack:@"端点" content:self.mcpEndpointLabel],
    actions,
    [self vm_rowWithTitle:@"仅限 USB 本机监听 (127.0.0.1)" control:self.mcpLoopbackSwitch],
    [self vm_rowWithTitle:@"MCP Bearer Token 鉴权" control:self.mcpAuthSwitch],
    [self vm_rowWithTitle:@"允许 MCP 写入与断点" control:self.mcpWriteSwitch],
    [self vm_titledStack:@"Bearer Token" content:tokenStack],
    [self vm_rowWithTitle:@"监听端口" control:self.mcpPortField],
    [self vm_rowWithTitle:@"默认协议版本" control:self.protocolVersionButton],
    [self vm_rowWithTitle:@"Agent 格式" control:self.configFormatButton],
    self.configHintLabel,
    self.endpointVisibilityLabel,
    self.mcpLanWarningLabel,
    self.mcpNoteLabel,
  ]];
  stack.axis = UILayoutConstraintAxisVertical;
  stack.spacing = 16;
  return stack;
}

- (UIView *)vm_rowWithTitle:(NSString *)title control:(UIView *)control {
  UILabel *label = [[UILabel alloc] init];
  label.text = title;
  label.font = [UIFont preferredFontForTextStyle:UIFontTextStyleBody];
  label.numberOfLines = 0;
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

#pragma mark - 定时刷新 / 日志观察

- (void)vm_startRefreshTimer {
  if (self.refreshTimer) return;
  __weak VMMCPSettingsViewController *weakSelf = self;
  NSTimer *timer = [NSTimer timerWithTimeInterval:1.0
                                          repeats:YES
                                            block:^(NSTimer *t) {
                                              (void)t;
                                              [weakSelf vm_refreshStatus];
                                            }];
  [[NSRunLoop mainRunLoop] addTimer:timer forMode:NSRunLoopCommonModes];
  self.refreshTimer = timer;
}

- (void)vm_installLogObserver {
  __weak VMMCPSettingsViewController *weakSelf = self;
  [VMDesktopLog shared].observer = ^(NSString *line) {
    [weakSelf vm_appendLogLine:line];
  };
}

- (void)vm_reloadLogText {
  self.logTextView.text = [[VMDesktopLog shared] snapshotText] ?: @"";
  NSRange tail = NSMakeRange(self.logTextView.text.length, 0);
  [self.logTextView scrollRangeToVisible:tail];
}

- (void)vm_appendLogLine:(NSString *)line {
  NSString *existing = self.logTextView.text ?: @"";
  NSString *updated = [existing stringByAppendingFormat:@"%@\n", line ?: @""];
  self.logTextView.text = updated;
  NSRange tail = NSMakeRange(updated.length, 0);
  [self.logTextView scrollRangeToVisible:tail];
}

- (void)vm_copyLog {
  NSString *text = [[VMDesktopLog shared] snapshotText] ?: @"";
  if (text.length == 0) {
    [self vm_flashButton:self.logCopyButton title:@"暂无日志" revertTo:@"复制日志"];
    return;
  }
  [UIPasteboard generalPasteboard].string = text;
  [self vm_flashButton:self.logCopyButton title:@"已复制 ✓" revertTo:@"复制日志"];
}

- (void)vm_clearLog {
  [[VMDesktopLog shared] clear];
  self.logTextView.text = @"";
}

- (void)vm_tabChanged:(UISegmentedControl *)sender {
  BOOL showCE = (sender.selectedSegmentIndex == 0);
  self.ceTabStack.hidden = !showCE;
  self.mcpTabStack.hidden = showCE;
  [self.contentScroll setContentOffset:CGPointZero animated:NO];
  [self vm_refresh];
}

#pragma mark - 状态刷新

- (void)vm_refresh {
  VMAgentSettings *settings = [VMAgentSettings sharedSettings];

  if (![self.cePortField isFirstResponder]) {
    self.cePortField.text = [NSString stringWithFormat:@"%d", settings.cePort];
  }
  self.ceLoopbackSwitch.on = settings.ceLoopbackOnly;
  self.ceWriteSwitch.on = settings.ceAllowRemoteWrite;

  if (![self.mcpPortField isFirstResponder]) {
    self.mcpPortField.text = [NSString stringWithFormat:@"%d", settings.mcpPort];
  }
  self.mcpLoopbackSwitch.on = settings.mcpLoopbackOnly;
  self.mcpAuthSwitch.on = settings.mcpBearerAuthEnabled;
  self.mcpWriteSwitch.on = settings.mcpAllowWrite;
  [self vm_rebuildProtocolVersionMenu];
  self.tokenLabel.text = [self vm_displayToken];
  [self.revealButton setTitle:(self.tokenRevealed ? @"隐藏" : @"显示") forState:UIControlStateNormal];
  [self vm_refreshStatus];
  [self vm_refreshExportUI];
}

/// 轻量状态刷新（主队列定时器调用）：仅更新真实监听状态、计数、端点与按钮标题，不读 Keychain。
- (void)vm_refreshStatus {
  VMAgentSettings *settings = [VMAgentSettings sharedSettings];
  NSString *lanIP = [VMLANAddress primaryLANIPv4Address];

  VMCEServer *ceServer = [VMCEServer shared];
  int cePort = [self vm_currentCEPort];
  if (ceServer.isRunning) {
    self.ceStatusLabel.text = [NSString stringWithFormat:@"ONLINE · ceserver v6 · ARM64 · 命令 %llu",
                                                         (unsigned long long)ceServer.requestCount];
    self.ceStatusLabel.textColor = [UIColor systemGreenColor];
    [self.ceToggleButton setTitle:@"停止 CE 调试服务" forState:UIControlStateNormal];
  } else {
    NSMutableString *status = [NSMutableString stringWithString:@"OFFLINE · ceserver v6 · ARM64 · 命令 0"];
    if (ceServer.lastError.length > 0) {
      [status appendFormat:@"\n原因：%@", ceServer.lastError];
    }
    self.ceStatusLabel.text = status;
    self.ceStatusLabel.textColor = [UIColor secondaryLabelColor];
    [self.ceToggleButton setTitle:@"启动 CE 调试服务" forState:UIControlStateNormal];
  }
  if (!settings.ceLoopbackOnly) {
    NSString *lanEndpoint = lanIP.length > 0
        ? [NSString stringWithFormat:@"%@:%d", lanIP, cePort]
        : @"未获取到局域网 IP";
    self.ceEndpointLabel.text = [NSString stringWithFormat:@"USB ▸ 127.0.0.1:%d\nLAN ▸ %@", cePort, lanEndpoint];
    self.ceLanWarningLabel.hidden = NO;
    self.ceLanWarningLabel.textColor = [UIColor systemRedColor];
    self.ceLanWarningLabel.text = @"警告：LAN 已开启，CE 协议无 Bearer 令牌校验，局域网内任何设备均可连接；"
                                   @"写入/断点仍受「允许远程写入」与越狱条件限制，请仅在可信网络使用。";
    self.ceNoteLabel.text = [NSString stringWithFormat:
        @"LAN 已开启（绑定 0.0.0.0）：局域网设备可用 CE 连接 %@:%d；USB 回环仍可用 127.0.0.1:%d。"
        @"写入默认关闭；断点/调试寄存器类命令在非越狱环境会明确返回不支持。",
        lanIP.length > 0 ? lanIP : @"<LAN_IP>", cePort, cePort];
  } else {
    self.ceEndpointLabel.text = [NSString stringWithFormat:@"USB ▸ 127.0.0.1:%d\nLAN ▸ 未开启（仅限 USB）", cePort];
    self.ceLanWarningLabel.hidden = YES;
    self.ceLanWarningLabel.text = @"";
    self.ceNoteLabel.text = [NSString stringWithFormat:
        @"仅限 USB 本机监听 (127.0.0.1)。PC 端先执行 iproxy %d %d（Android 环境：adb forward tcp:%d tcp:%d），"
        @"CE 选 Network 连接 127.0.0.1:%d。写入默认关闭；断点/调试寄存器类命令在非越狱环境会明确返回不支持。",
        cePort, cePort, cePort, cePort, cePort];
  }

  VMMCPServer *mcpServer = [VMMCPServer shared];
  int mcpPort = [self vm_currentMCPPort];
  NSUInteger toolCount = [[VMToolRegistry shared] listMCPTools].count;
  NSString *defaultProtocol = [VMMCPProtocol normalizedVersion:settings.mcpProtocolVersion];
  NSString *baseStatus = [NSString stringWithFormat:@"PRO · 默认协议版本 MCP %@ · TOOLS %lu · REQ %llu",
                                                     defaultProtocol,
                                                     (unsigned long)toolCount,
                                                     (unsigned long long)mcpServer.requestCount];
  if (mcpServer.isRunning) {
    self.mcpStatusLabel.text = [NSString stringWithFormat:@"ONLINE · %@", baseStatus];
    self.mcpStatusLabel.textColor = [UIColor systemGreenColor];
    [self.mcpToggleButton setTitle:@"停止 MCP 协作服务" forState:UIControlStateNormal];
  } else {
    NSMutableString *status = [NSMutableString stringWithFormat:@"OFFLINE · %@", baseStatus];
    if (mcpServer.lastError.length > 0) {
      [status appendFormat:@"\n原因：%@", mcpServer.lastError];
    }
    self.mcpStatusLabel.text = status;
    self.mcpStatusLabel.textColor = [UIColor secondaryLabelColor];
    [self.mcpToggleButton setTitle:@"启动 MCP 协作服务" forState:UIControlStateNormal];
  }

  BOOL mcpLAN = !settings.mcpLoopbackOnly;
  BOOL authOn = settings.mcpBearerAuthEnabled;
  if (mcpLAN) {
    NSString *lanEndpoint = lanIP.length > 0
        ? [NSString stringWithFormat:@"http://%@:%d/mcp", lanIP, mcpPort]
        : @"未获取到局域网 IP";
    self.mcpEndpointLabel.text = [NSString stringWithFormat:@"USB ▸ http://127.0.0.1:%d/mcp\nLAN ▸ %@", mcpPort, lanEndpoint];
  } else {
    self.mcpEndpointLabel.text = [NSString stringWithFormat:@"USB ▸ http://127.0.0.1:%d/mcp\nLAN ▸ 未开启", mcpPort];
  }
  if (mcpLAN && !authOn) {
    self.mcpLanWarningLabel.hidden = NO;
    self.mcpLanWarningLabel.textColor = [UIColor systemRedColor];
    self.mcpLanWarningLabel.text = @"警告：已开启 LAN 且关闭 Bearer 鉴权，局域网内任何设备均可调用 MCP 工具"
                                   @"（仍保留 Origin 校验与写闸门），请仅在可信网络使用。";
  } else if (mcpLAN) {
    self.mcpLanWarningLabel.hidden = NO;
    self.mcpLanWarningLabel.textColor = [UIColor systemOrangeColor];
    self.mcpLanWarningLabel.text = @"LAN 已开启：局域网设备需携带 Bearer Token，Origin 仅允许本机 LAN IP；请仅在可信网络使用。";
  } else {
    self.mcpLanWarningLabel.hidden = YES;
    self.mcpLanWarningLabel.text = @"";
  }
  self.mcpNoteLabel.text = [NSString stringWithFormat:
      @"监听：%@；Bearer 鉴权：%@。Token 存于 Keychain，重新生成后旧 Token 立即失效；"
      @"修改端口时若服务在运行会自动重启；写入与断点类工具仅在开启上方开关后可见可用（与 LAN/鉴权开关独立）。"
      @"「默认协议版本」仅用于客户端 initialize 未传 protocolVersion 时的协商，实际协商以 initialize 回显为准；"
      @"支持 2024-11-05 / 2025-06-18 / 2025-11-25（2025-06-18 起工具对象结果附带 structuredContent）；"
      @"Accept 含 text/event-stream 时返回 SSE。",
      mcpLAN ? @"0.0.0.0（LAN，Origin 仅允许本机 LAN IP）" : @"127.0.0.1（仅限本机回环）",
      authOn ? @"开启（Bearer）" : @"已关闭（无令牌校验，仅限可信网络）"];
  [self vm_refreshEndpointVisibilityLabel];
}

/// 端点可见性 / USB / LAN 提示统一由 VMAgentConfigExporter 生成（单一来源）。
- (void)vm_refreshEndpointVisibilityLabel {
  VMAgentSettings *settings = [VMAgentSettings sharedSettings];
  int port = [self vm_currentMCPPort];
  self.endpointVisibilityLabel.text =
      [VMAgentConfigExporter loopbackVisibilityHintForPort:port
                                              loopbackOnly:settings.mcpLoopbackOnly
                                         bearerAuthEnabled:settings.mcpBearerAuthEnabled
                                                lanAddress:[VMLANAddress primaryLANIPv4Address]];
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

#pragma mark - 通用动作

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
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)),
                 dispatch_get_main_queue(), ^{
                   [weakSelf.clipboardButton setTitle:@"复制 Token" forState:UIControlStateNormal];
                 });
}

- (void)vm_regenerateToken {
  [[VMAgentSettings sharedSettings] regenerateMCPToken];
  [self vm_refresh];
}

- (void)vm_showAlertWithTitle:(NSString *)title message:(NSString *)message {
  UIAlertController *alert = [UIAlertController alertControllerWithTitle:title
                                                                 message:message
                                                          preferredStyle:UIAlertControllerStyleAlert];
  [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
  [self presentViewController:alert animated:YES completion:nil];
}

- (void)vm_flashButton:(UIButton *)button
                 title:(NSString *)title
             revertTo:(NSString *)defaultTitle {
  [button setTitle:title forState:UIControlStateNormal];
  __weak UIButton *weakButton = button;
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)),
                 dispatch_get_main_queue(), ^{
                   [weakButton setTitle:defaultTitle forState:UIControlStateNormal];
                 });
}

#pragma mark - CE 调试服务

- (int)vm_currentCEPort {
  VMCEServer *server = [VMCEServer shared];
  if (server.isRunning) return server.port;
  return [VMAgentSettings sharedSettings].cePort;
}

- (void)vm_toggleCE {
  VMCEServer *server = [VMCEServer shared];
  VMAgentSettings *settings = [VMAgentSettings sharedSettings];
  if (server.isRunning) {
    settings.ceEnabled = NO;
    [server stop];
  } else {
    settings.ceEnabled = YES;
    [server startWithPort:settings.cePort];
  }
  [self vm_refresh];
}

- (void)vm_cePortChanged:(UITextField *)field {
  int port = field.text.intValue;
  if (port <= 0 || port > 65535) {
    [self vm_refresh];
    return;
  }
  VMCEServer *server = [VMCEServer shared];
  VMAgentSettings *settings = [VMAgentSettings sharedSettings];
  BOOL wasRunning = server.isRunning;
  if (wasRunning) [server stop];
  settings.cePort = port;
  if (wasRunning) {
    settings.ceEnabled = YES;
    [server startWithPort:port];
  }
  [self vm_refresh];
}

- (void)vm_ceLoopbackChanged:(UISwitch *)sender {
  if (!sender.isOn) {
    __weak VMMCPSettingsViewController *weakSelf = self;
    [self vm_presentConfirmationWithTitle:@"开启 CE LAN 接入？"
                                   message:@"CE 协议无 Bearer 令牌校验，开启后局域网内任何设备均可连接；"
                                           @"写入/断点仍受「允许远程写入」与越狱条件限制，请仅在可信网络使用。"
                              confirmTitle:@"继续开启"
                                 onConfirm:^{
                                   [weakSelf vm_applyCELANEnabled:YES];
                                 }];
    return;
  }
  [self vm_applyCELANEnabled:NO];
}

- (void)vm_applyCELANEnabled:(BOOL)lanEnabled {
  [VMAgentSettings sharedSettings].ceLoopbackOnly = !lanEnabled;
  VMCEServer *server = [VMCEServer shared];
  if (server.isRunning) {
    int port = [self vm_currentCEPort];
    [server stop];
    [server startWithPort:port];
  }
  [[VMDesktopLog shared] logChannel:@"CE"
                             format:@"LAN 接入%@", lanEnabled ? @"已开启（无令牌校验，仅限可信网络）" : @"已关闭"];
  [self vm_refresh];
}

- (void)vm_ceWriteChanged:(UISwitch *)sender {
  [VMAgentSettings sharedSettings].ceAllowRemoteWrite = sender.isOn;
}

- (void)vm_copyCEAddress {
  int port = [self vm_currentCEPort];
  NSString *address = [NSString stringWithFormat:@"127.0.0.1:%d", port];
  [UIPasteboard generalPasteboard].string = address;
  [self vm_flashButton:self.ceAddressButton
                  title:@"已复制 ✓"
              revertTo:@"复制 CE 地址"];
}

- (void)vm_copyCEIproxy {
  int port = [self vm_currentCEPort];
  NSString *command = [NSString stringWithFormat:@"iproxy %d %d", port, port];
  [UIPasteboard generalPasteboard].string = command;
  [self vm_flashButton:self.ceIproxyButton
                  title:@"已复制 ✓"
              revertTo:@"复制 iproxy 命令"];
}

#pragma mark - MCP 协作服务

- (int)vm_currentMCPPort {
  VMMCPServer *server = [VMMCPServer shared];
  if (server.isRunning) return server.port;
  return [VMAgentSettings sharedSettings].mcpPort;
}

- (void)vm_toggleMCP {
  VMMCPServer *server = [VMMCPServer shared];
  VMAgentSettings *settings = [VMAgentSettings sharedSettings];
  if (server.isRunning) {
    settings.mcpEnabled = NO;
    [server stop];
  } else {
    settings.mcpEnabled = YES;
    [server startWithPort:settings.mcpPort token:@""];
  }
  [self vm_refresh];
}

- (void)vm_mcpPortChanged:(UITextField *)field {
  int port = field.text.intValue;
  if (port <= 0 || port > 65535) {
    [self vm_refresh];
    return;
  }
  VMMCPServer *server = [VMMCPServer shared];
  VMAgentSettings *settings = [VMAgentSettings sharedSettings];
  BOOL wasRunning = server.isRunning;
  if (wasRunning) [server stop];
  settings.mcpPort = port;
  if (wasRunning) {
    settings.mcpEnabled = YES;
    [server startWithPort:port token:@""];
  }
  [self vm_refresh];
}

- (void)vm_mcpLoopbackChanged:(UISwitch *)sender {
  if (!sender.isOn) {
    if (![VMAgentSettings sharedSettings].mcpBearerAuthEnabled) {
      __weak VMMCPSettingsViewController *weakSelf = self;
      [self vm_presentConfirmationWithTitle:@"开启 MCP LAN 接入？"
                                     message:@"当前已关闭 MCP Bearer Token 鉴权，开启 LAN 后局域网内任何设备均可调用 MCP 工具"
                                             @"（仍保留 Origin 校验与写闸门），请仅在可信网络使用。"
                                confirmTitle:@"继续开启"
                                   onConfirm:^{
                                     [weakSelf vm_applyMCPLANEnabled:YES];
                                   }];
      return;
    }
    [self vm_applyMCPLANEnabled:YES];
    return;
  }
  [self vm_applyMCPLANEnabled:NO];
}

- (void)vm_applyMCPLANEnabled:(BOOL)lanEnabled {
  VMAgentSettings *settings = [VMAgentSettings sharedSettings];
  settings.mcpLoopbackOnly = !lanEnabled;
  VMMCPServer *server = [VMMCPServer shared];
  if (server.isRunning) {
    int port = [self vm_currentMCPPort];
    [server stop];
    settings.mcpEnabled = YES;
    [server startWithPort:port token:@""];
  }
  [[VMDesktopLog shared] logChannel:@"MCP" format:@"LAN 接入%@", lanEnabled ? @"已开启（Origin 仅允许本机 LAN IP）" : @"已关闭"];
  [self vm_refresh];
}

- (void)vm_mcpAuthChanged:(UISwitch *)sender {
  if (!sender.isOn) {
    __weak VMMCPSettingsViewController *weakSelf = self;
    [self vm_presentConfirmationWithTitle:@"关闭 MCP Bearer Token 鉴权？"
                                   message:@"关闭令牌校验后，局域网内任何设备均可调用内存操作工具，请仅在可信网络使用"
                              confirmTitle:@"继续关闭"
                                 onConfirm:^{
                                   [weakSelf vm_applyMCPBearerAuthEnabled:NO];
                                 }];
    return;
  }
  [self vm_applyMCPBearerAuthEnabled:YES];
}

- (void)vm_applyMCPBearerAuthEnabled:(BOOL)authEnabled {
  [VMAgentSettings sharedSettings].mcpBearerAuthEnabled = authEnabled;
  [[VMDesktopLog shared] logChannel:@"MCP"
                             format:@"Bearer 鉴权%@", authEnabled ? @"已开启（立即恢复 401 校验）" : @"已关闭（安全警告：仅限可信网络）"];
  [self vm_refresh];
}

- (void)vm_presentConfirmationWithTitle:(NSString *)title
                                 message:(NSString *)message
                            confirmTitle:(NSString *)confirmTitle
                               onConfirm:(void (^)(void))onConfirm {
  UIAlertController *alert = [UIAlertController alertControllerWithTitle:title
                                                                 message:message
                                                          preferredStyle:UIAlertControllerStyleAlert];
  __weak VMMCPSettingsViewController *weakSelf = self;
  [alert addAction:[UIAlertAction actionWithTitle:@"取消"
                                            style:UIAlertActionStyleCancel
                                          handler:^(UIAlertAction *action) {
                                            (void)action;
                                            [weakSelf vm_refresh];
                                          }]];
  [alert addAction:[UIAlertAction actionWithTitle:confirmTitle ?: @"继续"
                                            style:UIAlertActionStyleDestructive
                                          handler:^(UIAlertAction *action) {
                                            (void)action;
                                            if (onConfirm) onConfirm();
                                          }]];
  [self presentViewController:alert animated:YES completion:nil];
}

- (void)vm_mcpWriteChanged:(UISwitch *)sender {
  [VMAgentSettings sharedSettings].mcpAllowWrite = sender.isOn;
  [self vm_refresh];
}

#pragma mark - Agent 配置导出

- (void)vm_rebuildProtocolVersionMenu {
  NSString *current = [VMMCPProtocol normalizedVersion:[VMAgentSettings sharedSettings].mcpProtocolVersion];
  NSMutableArray<UIAction *> *actions = [NSMutableArray array];
  __weak VMMCPSettingsViewController *weakSelf = self;
  for (NSString *version in [VMMCPProtocol supportedVersions]) {
    UIAction *action = [UIAction actionWithTitle:version
                                           image:nil
                                      identifier:nil
                                         handler:^(__kindof UIAction *selectedAction) {
                                           (void)selectedAction;
                                           [VMAgentSettings sharedSettings].mcpProtocolVersion = version;
                                           [weakSelf vm_rebuildProtocolVersionMenu];
                                           [weakSelf vm_refresh];
                                           [[VMDesktopLog shared]
                                               logChannel:@"MCP"
                                                  format:@"默认协议版本已设为 %@（下一次 initialize 生效）", version];
                                         }];
    if ([version isEqualToString:current]) {
      action.state = UIMenuElementStateOn;
    }
    [actions addObject:action];
  }
  self.protocolVersionButton.menu = [UIMenu menuWithTitle:@"" children:actions];
  [self.protocolVersionButton setTitle:current forState:UIControlStateNormal];
}

- (void)vm_rebuildConfigFormatMenu {
  NSMutableArray<UIAction *> *actions = [NSMutableArray array];
  __weak VMMCPSettingsViewController *weakSelf = self;
  for (NSNumber *number in [VMAgentConfigExporter allFormats]) {
    VMAgentConfigFormat format = (VMAgentConfigFormat)number.integerValue;
    UIAction *action = [UIAction actionWithTitle:[VMAgentConfigExporter displayNameForFormat:format]
                                           image:nil
                                      identifier:nil
                                         handler:^(__kindof UIAction *selectedAction) {
                                           (void)selectedAction;
                                           weakSelf.configFormat = format;
                                           [weakSelf vm_rebuildConfigFormatMenu];
                                           [weakSelf vm_refresh];
                                         }];
    if (format == self.configFormat) {
      action.state = UIMenuElementStateOn;
    }
    [actions addObject:action];
  }
  self.configFormatButton.menu = [UIMenu menuWithTitle:@"" children:actions];
  [self.configFormatButton setTitle:[VMAgentConfigExporter displayNameForFormat:self.configFormat]
                           forState:UIControlStateNormal];
}

- (void)vm_refreshExportUI {
  [self vm_rebuildConfigFormatMenu];
  VMAgentSettings *settings = [VMAgentSettings sharedSettings];
  NSString *pathHint = [VMAgentConfigExporter configPathHintForFormat:self.configFormat] ?: @"";
  NSString *extraNote = [VMAgentConfigExporter extraNoteForFormat:self.configFormat
                                                bearerAuthEnabled:settings.mcpBearerAuthEnabled] ?: @"";
  NSMutableString *hint = [NSMutableString stringWithFormat:@"配置路径：%@", pathHint];
  if (extraNote.length > 0) {
    [hint appendFormat:@"\n%@", extraNote];
  }
  self.configHintLabel.text = hint;
  [self vm_refreshEndpointVisibilityLabel];
}

- (void)vm_copyMCPConfig {
  VMAgentSettings *settings = [VMAgentSettings sharedSettings];
  int port = [self vm_currentMCPPort];
  // Bearer 关闭时不读取 Keychain、不生成 Authorization；成功才写剪贴板，失败不输出半截含 Token 文本。
  NSString *token = settings.mcpBearerAuthEnabled ? settings.mcpBearerToken : nil;
  NSError *error = nil;
  NSString *config = [VMAgentConfigExporter configStringForFormat:self.configFormat
                                                             port:port
                                                            token:token
                                                    bearerEnabled:settings.mcpBearerAuthEnabled
                                                     loopbackOnly:settings.mcpLoopbackOnly
                                                       lanAddress:[VMLANAddress primaryLANIPv4Address]
                                                            error:&error];
  if (config.length == 0) {
    [self vm_flashButton:self.configCopyButton
                    title:@"导出失败"
                revertTo:@"复制 MCP 配置 JSON"];
    return;
  }
  [UIPasteboard generalPasteboard].string = config;
  [self vm_flashButton:self.configCopyButton
                  title:@"已复制 ✓"
              revertTo:@"复制 MCP 配置 JSON"];
}

- (void)vm_copyEndpointURL {
  VMAgentSettings *settings = [VMAgentSettings sharedSettings];
  int port = [self vm_currentMCPPort];
  NSString *url = [VMAgentConfigExporter endpointURLStringForPort:port
                                                     loopbackOnly:settings.mcpLoopbackOnly
                                                       lanAddress:[VMLANAddress primaryLANIPv4Address]];
  if (url.length == 0) {
    [self vm_flashButton:self.endpointCopyButton
                    title:@"导出失败"
                revertTo:@"复制端点 URL"];
    return;
  }
  [UIPasteboard generalPasteboard].string = url;
  [self vm_flashButton:self.endpointCopyButton
                  title:@"已复制 ✓"
              revertTo:@"复制端点 URL"];
}

@end
