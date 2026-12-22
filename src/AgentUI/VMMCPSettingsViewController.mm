#import "VMMCPSettingsViewController.h"

#import "../Agent/VMAgentConfigExporter.h"
#import "../Agent/VMAgentSettings.h"
#import "../Agent/VMMCPProtocol.h"
#import "../Agent/VMLANAddress.h"
#import "../Agent/VMMCPServer.h"
#import "../Agent/VMToolRegistry.h"
#import "../Agent/VMDesktopLog.h"
#import "../Agent/CE/VMCEServer.h"
#import "include/VMLocalization.h"

#define TR(key) ([[VMLocalization shared] localizedString:key])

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
  self.title = TR(@"MCP_Title");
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

  self.tabControl = [[UISegmentedControl alloc] initWithItems:@[ TR(@"MCP_Tab_CE"), TR(@"MCP_Tab_MCP") ]];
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
  logTitle.text = TR(@"MCP_Log_Title");
  logTitle.font = [UIFont preferredFontForTextStyle:UIFontTextStyleFootnote];
  logTitle.textColor = [UIColor secondaryLabelColor];
  [logTitle setContentHuggingPriority:UILayoutPriorityDefaultLow forAxis:UILayoutConstraintAxisHorizontal];

  self.logCopyButton = [UIButton buttonWithType:UIButtonTypeSystem];
  [self.logCopyButton setTitle:TR(@"MCP_Log_Copy") forState:UIControlStateNormal];
  [self.logCopyButton addTarget:self
                         action:@selector(vm_copyLog)
               forControlEvents:UIControlEventTouchUpInside];

  self.clearLogButton = [UIButton buttonWithType:UIButtonTypeSystem];
  [self.clearLogButton setTitle:TR(@"MCP_Log_Clear") forState:UIControlStateNormal];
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
  [self.ceToggleButton setTitle:TR(@"MCP_Btn_StartCE") forState:UIControlStateNormal];
  [self.ceToggleButton addTarget:self
                          action:@selector(vm_toggleCE)
                forControlEvents:UIControlEventTouchUpInside];

  self.ceAddressButton = [UIButton buttonWithType:UIButtonTypeSystem];
  [self.ceAddressButton setTitle:TR(@"MCP_Btn_CopyCEAddress") forState:UIControlStateNormal];
  [self.ceAddressButton addTarget:self
                           action:@selector(vm_copyCEAddress)
                 forControlEvents:UIControlEventTouchUpInside];

  self.ceIproxyButton = [UIButton buttonWithType:UIButtonTypeSystem];
  [self.ceIproxyButton setTitle:TR(@"MCP_Btn_CopyIproxy") forState:UIControlStateNormal];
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
  [self.mcpToggleButton setTitle:TR(@"MCP_Btn_StartMCP") forState:UIControlStateNormal];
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
  [self.revealButton setTitle:TR(@"MCP_Btn_Show") forState:UIControlStateNormal];
  [self.revealButton addTarget:self
                        action:@selector(vm_toggleReveal)
              forControlEvents:UIControlEventTouchUpInside];
  [self.revealButton setContentHuggingPriority:UILayoutPriorityRequired
                                       forAxis:UILayoutConstraintAxisHorizontal];

  self.clipboardButton = [UIButton buttonWithType:UIButtonTypeSystem];
  [self.clipboardButton setTitle:TR(@"MCP_Btn_CopyToken") forState:UIControlStateNormal];
  [self.clipboardButton addTarget:self
                           action:@selector(vm_copyToken)
                 forControlEvents:UIControlEventTouchUpInside];

  self.regenerateButton = [UIButton buttonWithType:UIButtonTypeSystem];
  [self.regenerateButton setTitle:TR(@"MCP_Btn_Regenerate") forState:UIControlStateNormal];
  [self.regenerateButton addTarget:self
                            action:@selector(vm_regenerateToken)
                  forControlEvents:UIControlEventTouchUpInside];

  self.configFormatButton = [UIButton buttonWithType:UIButtonTypeSystem];
  self.configFormatButton.contentHorizontalAlignment = UIControlContentHorizontalAlignmentRight;
  [self.configFormatButton setTitle:[VMAgentConfigExporter displayNameForFormat:VMAgentConfigFormatCursor]
                             forState:UIControlStateNormal];
  self.configFormatButton.showsMenuAsPrimaryAction = YES;
  [self vm_rebuildConfigFormatMenu];

  self.protocolVersionButton = [UIButton buttonWithType:UIButtonTypeSystem];
  self.protocolVersionButton.contentHorizontalAlignment = UIControlContentHorizontalAlignmentRight;
  self.protocolVersionButton.showsMenuAsPrimaryAction = YES;
  [self vm_rebuildProtocolVersionMenu];

  self.configCopyButton = [UIButton buttonWithType:UIButtonTypeSystem];
  [self.configCopyButton setTitle:TR(@"MCP_Btn_CopyConfig") forState:UIControlStateNormal];
  [self.configCopyButton addTarget:self
                            action:@selector(vm_copyMCPConfig)
                  forControlEvents:UIControlEventTouchUpInside];

  self.endpointCopyButton = [UIButton buttonWithType:UIButtonTypeSystem];
  [self.endpointCopyButton setTitle:TR(@"MCP_Btn_CopyEndpoint") forState:UIControlStateNormal];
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
    [self vm_titledStack:TR(@"MCP_Row_Status") content:self.ceStatusLabel],
    [self vm_titledStack:TR(@"MCP_Row_Endpoint") content:self.ceEndpointLabel],
    actions,
    [self vm_rowWithTitle:TR(@"MCP_Row_LoopbackOnly") control:self.ceLoopbackSwitch],
    [self vm_rowWithTitle:TR(@"MCP_Row_CEAllowWrite") control:self.ceWriteSwitch],
    [self vm_rowWithTitle:TR(@"MCP_Row_ListenPort") control:self.cePortField],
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
    [self vm_titledStack:TR(@"MCP_Row_Status") content:self.mcpStatusLabel],
    [self vm_titledStack:TR(@"MCP_Row_Endpoint") content:self.mcpEndpointLabel],
    actions,
    [self vm_rowWithTitle:TR(@"MCP_Row_LoopbackOnly") control:self.mcpLoopbackSwitch],
    [self vm_rowWithTitle:TR(@"MCP_Row_BearerAuth") control:self.mcpAuthSwitch],
    [self vm_rowWithTitle:TR(@"MCP_Row_MCPAllowWrite") control:self.mcpWriteSwitch],
    [self vm_titledStack:TR(@"MCP_Row_BearerToken") content:tokenStack],
    [self vm_rowWithTitle:TR(@"MCP_Row_ListenPort") control:self.mcpPortField],
    [self vm_rowWithTitle:TR(@"MCP_Row_DefaultProtocol") control:self.protocolVersionButton],
    [self vm_rowWithTitle:TR(@"MCP_Row_AgentFormat") control:self.configFormatButton],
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
    [self vm_flashButton:self.logCopyButton title:TR(@"MCP_Log_Empty") revertTo:TR(@"MCP_Log_Copy")];
    return;
  }
  [UIPasteboard generalPasteboard].string = text;
  [self vm_flashButton:self.logCopyButton title:TR(@"MCP_Copied") revertTo:TR(@"MCP_Log_Copy")];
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
  [self.revealButton setTitle:(self.tokenRevealed ? TR(@"MCP_Btn_Hide") : TR(@"MCP_Btn_Show")) forState:UIControlStateNormal];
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
    self.ceStatusLabel.text = [NSString stringWithFormat:TR(@"MCP_CEStatus_Online_Fmt"),
                                                         (unsigned long long)ceServer.requestCount];
    self.ceStatusLabel.textColor = [UIColor systemGreenColor];
    [self.ceToggleButton setTitle:TR(@"MCP_Btn_StopCE") forState:UIControlStateNormal];
  } else {
    NSMutableString *status = [NSMutableString stringWithString:TR(@"MCP_CEStatus_Offline")];
    if (ceServer.lastError.length > 0) {
      [status appendFormat:TR(@"MCP_Reason_Fmt"), ceServer.lastError];
    }
    self.ceStatusLabel.text = status;
    self.ceStatusLabel.textColor = [UIColor secondaryLabelColor];
    [self.ceToggleButton setTitle:TR(@"MCP_Btn_StartCE") forState:UIControlStateNormal];
  }
  if (!settings.ceLoopbackOnly) {
    NSString *lanEndpoint = lanIP.length > 0
        ? [NSString stringWithFormat:@"%@:%d", lanIP, cePort]
        : TR(@"MCP_LAN_NoIP");
    self.ceEndpointLabel.text = [NSString stringWithFormat:TR(@"MCP_CEEndpoint_LAN_Fmt"), cePort, lanEndpoint];
    self.ceLanWarningLabel.hidden = NO;
    self.ceLanWarningLabel.textColor = [UIColor systemRedColor];
    self.ceLanWarningLabel.text = TR(@"MCP_CEWarning_LAN");
    self.ceNoteLabel.text = [NSString stringWithFormat:TR(@"MCP_CENote_LAN_Fmt"),
        lanIP.length > 0 ? lanIP : @"<LAN_IP>", cePort, cePort];
  } else {
    self.ceEndpointLabel.text = [NSString stringWithFormat:TR(@"MCP_CEEndpoint_Loopback_Fmt"), cePort];
    self.ceLanWarningLabel.hidden = YES;
    self.ceLanWarningLabel.text = @"";
    self.ceNoteLabel.text = [NSString stringWithFormat:TR(@"MCP_CENote_Loopback_Fmt"),
        cePort, cePort, cePort, cePort, cePort];
  }

  VMMCPServer *mcpServer = [VMMCPServer shared];
  int mcpPort = [self vm_currentMCPPort];
  NSUInteger toolCount = [[VMToolRegistry shared] listMCPTools].count;
  NSString *defaultProtocol = [VMMCPProtocol normalizedVersion:settings.mcpProtocolVersion];
  NSString *baseStatus = [NSString stringWithFormat:TR(@"MCP_MCPStatus_Fmt"),
                                                     defaultProtocol,
                                                     (unsigned long)toolCount,
                                                     (unsigned long long)mcpServer.requestCount];
  if (mcpServer.isRunning) {
    self.mcpStatusLabel.text = [NSString stringWithFormat:TR(@"MCP_Online_Fmt"), baseStatus];
    self.mcpStatusLabel.textColor = [UIColor systemGreenColor];
    [self.mcpToggleButton setTitle:TR(@"MCP_Btn_StopMCP") forState:UIControlStateNormal];
  } else {
    NSMutableString *status = [NSMutableString stringWithFormat:TR(@"MCP_Offline_Fmt"), baseStatus];
    if (mcpServer.lastError.length > 0) {
      [status appendFormat:TR(@"MCP_Reason_Fmt"), mcpServer.lastError];
    }
    self.mcpStatusLabel.text = status;
    self.mcpStatusLabel.textColor = [UIColor secondaryLabelColor];
    [self.mcpToggleButton setTitle:TR(@"MCP_Btn_StartMCP") forState:UIControlStateNormal];
  }

  BOOL mcpLAN = !settings.mcpLoopbackOnly;
  BOOL authOn = settings.mcpBearerAuthEnabled;
  if (mcpLAN) {
    NSString *lanEndpoint = lanIP.length > 0
        ? [NSString stringWithFormat:@"http://%@:%d/mcp", lanIP, mcpPort]
        : TR(@"MCP_LAN_NoIP");
    self.mcpEndpointLabel.text = [NSString stringWithFormat:TR(@"MCP_MCPEndpoint_LAN_Fmt"), mcpPort, lanEndpoint];
  } else {
    self.mcpEndpointLabel.text = [NSString stringWithFormat:TR(@"MCP_MCPEndpoint_Loopback_Fmt"), mcpPort];
  }
  if (mcpLAN && !authOn) {
    self.mcpLanWarningLabel.hidden = NO;
    self.mcpLanWarningLabel.textColor = [UIColor systemRedColor];
    self.mcpLanWarningLabel.text = TR(@"MCP_MCPWarning_LANNoAuth");
  } else if (mcpLAN) {
    self.mcpLanWarningLabel.hidden = NO;
    self.mcpLanWarningLabel.textColor = [UIColor systemOrangeColor];
    self.mcpLanWarningLabel.text = TR(@"MCP_MCPWarning_LANOnly");
  } else {
    self.mcpLanWarningLabel.hidden = YES;
    self.mcpLanWarningLabel.text = @"";
  }
  self.mcpNoteLabel.text = [NSString stringWithFormat:TR(@"MCP_MCPNote_Fmt"),
      mcpLAN ? TR(@"MCP_Bind_LAN") : TR(@"MCP_Bind_Loopback"),
      authOn ? TR(@"MCP_Auth_On") : TR(@"MCP_Auth_Off")];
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
  if (token.length == 0) return TR(@"MCP_Token_NotGenerated");
  return self.tokenRevealed ? token : [self vm_maskToken:token];
}

- (NSString *)vm_maskToken:(NSString *)token {
  if (token.length == 0) return TR(@"MCP_Token_NotGenerated");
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
    [self vm_setCopyButtonTitle:TR(@"MCP_Token_NotReady")];
    return;
  }
  [UIPasteboard generalPasteboard].string = token;
  [self vm_setCopyButtonTitle:TR(@"MCP_Copied")];
}

- (void)vm_setCopyButtonTitle:(NSString *)title {
  [self.clipboardButton setTitle:title forState:UIControlStateNormal];
  __weak VMMCPSettingsViewController *weakSelf = self;
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)),
                 dispatch_get_main_queue(), ^{
                   [weakSelf.clipboardButton setTitle:TR(@"MCP_Btn_CopyToken") forState:UIControlStateNormal];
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
  [alert addAction:[UIAlertAction actionWithTitle:TR(@"Btn_OK") style:UIAlertActionStyleDefault handler:nil]];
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
    [self vm_presentConfirmationWithTitle:TR(@"MCP_CEConfirm_Title")
                                   message:TR(@"MCP_CEConfirm_Message")
                              confirmTitle:TR(@"MCP_Confirm_ContinueOn")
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
                  title:TR(@"MCP_Copied")
              revertTo:TR(@"MCP_Btn_CopyCEAddress")];
}

- (void)vm_copyCEIproxy {
  int port = [self vm_currentCEPort];
  NSString *command = [NSString stringWithFormat:@"iproxy %d %d", port, port];
  [UIPasteboard generalPasteboard].string = command;
  [self vm_flashButton:self.ceIproxyButton
                  title:TR(@"MCP_Copied")
              revertTo:TR(@"MCP_Btn_CopyIproxy")];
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
      [self vm_presentConfirmationWithTitle:TR(@"MCP_MCPLANConfirm_Title")
                                     message:TR(@"MCP_MCPLANConfirm_Message")
                                confirmTitle:TR(@"MCP_Confirm_ContinueOn")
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
    [self vm_presentConfirmationWithTitle:TR(@"MCP_BearerConfirm_Title")
                                   message:TR(@"MCP_BearerConfirm_Message")
                              confirmTitle:TR(@"MCP_Confirm_ContinueOff")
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
  [alert addAction:[UIAlertAction actionWithTitle:TR(@"Btn_Cancel")
                                            style:UIAlertActionStyleCancel
                                          handler:^(UIAlertAction *action) {
                                            (void)action;
                                            [weakSelf vm_refresh];
                                          }]];
  [alert addAction:[UIAlertAction actionWithTitle:confirmTitle ?: TR(@"MCP_Confirm_ContinueOn")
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
  NSMutableString *hint = [NSMutableString stringWithFormat:TR(@"MCP_ConfigPathPrefix_Fmt"), pathHint];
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
                    title:TR(@"MCP_ExportFailed")
                revertTo:TR(@"MCP_Btn_CopyConfig")];
    return;
  }
  [UIPasteboard generalPasteboard].string = config;
  [self vm_flashButton:self.configCopyButton
                  title:TR(@"MCP_Copied")
              revertTo:TR(@"MCP_Btn_CopyConfig")];
}

- (void)vm_copyEndpointURL {
  VMAgentSettings *settings = [VMAgentSettings sharedSettings];
  int port = [self vm_currentMCPPort];
  NSString *url = [VMAgentConfigExporter endpointURLStringForPort:port
                                                     loopbackOnly:settings.mcpLoopbackOnly
                                                       lanAddress:[VMLANAddress primaryLANIPv4Address]];
  if (url.length == 0) {
    [self vm_flashButton:self.endpointCopyButton
                    title:TR(@"MCP_ExportFailed")
                revertTo:TR(@"MCP_Btn_CopyEndpoint")];
    return;
  }
  [UIPasteboard generalPasteboard].string = url;
  [self vm_flashButton:self.endpointCopyButton
                  title:TR(@"MCP_Copied")
              revertTo:TR(@"MCP_Btn_CopyEndpoint")];
}

@end
