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

#include <math.h>

#define TR(key) ([[VMLocalization shared] localizedString:key])

typedef NS_ENUM(NSInteger, VMPillStyle) {
  VMPillStyleNeutral = 0,
  VMPillStyleAccent,
  VMPillStyleOnline,
  VMPillStyleOffline
};

static UIColor *VMAgentAccentColor(void) {
  return [UIColor systemPurpleColor];
}

static UIColor *VMAgentSoftAccentColor(void) {
  return [UIColor colorWithDynamicProvider:^UIColor *(UITraitCollection *traits) {
    UIColor *base = [[UIColor systemPurpleColor] resolvedColorWithTraitCollection:traits];
    CGFloat alpha = (traits.userInterfaceStyle == UIUserInterfaceStyleDark) ? 0.26 : 0.13;
    return [base colorWithAlphaComponent:alpha];
  }];
}

static UIColor *VMAgentOnlineTextColor(void) {
  return [UIColor colorWithDynamicProvider:^UIColor *(UITraitCollection *traits) {
    if (traits.userInterfaceStyle == UIUserInterfaceStyleDark) {
      return [UIColor systemGreenColor];
    }
    return [UIColor colorWithRed:0.09 green:0.50 blue:0.23 alpha:1.0];
  }];
}

static UIColor *VMAgentOnlinePillBackgroundColor(void) {
  return [UIColor colorWithDynamicProvider:^UIColor *(UITraitCollection *traits) {
    UIColor *base = [[UIColor systemGreenColor] resolvedColorWithTraitCollection:traits];
    CGFloat alpha = (traits.userInterfaceStyle == UIUserInterfaceStyleDark) ? 0.24 : 0.15;
    return [base colorWithAlphaComponent:alpha];
  }];
}

static UIColor *VMAgentCardColor(void) {
  return [UIColor secondarySystemGroupedBackgroundColor];
}

static UIColor *VMAgentPageColor(void) {
  return [UIColor systemGroupedBackgroundColor];
}

@interface VMPillLabel : UILabel
@property (nonatomic, assign) UIEdgeInsets contentInsets;
@end

@implementation VMPillLabel

- (instancetype)initWithFrame:(CGRect)frame {
  self = [super initWithFrame:frame];
  if (self) {
    _contentInsets = UIEdgeInsetsMake(4, 9, 4, 9);
    self.textAlignment = NSTextAlignmentCenter;
    self.lineBreakMode = NSLineBreakByWordWrapping;
    self.numberOfLines = 0;
    self.layer.masksToBounds = YES;
    self.layer.cornerCurve = kCACornerCurveContinuous;
  }
  return self;
}

- (void)drawTextInRect:(CGRect)rect {
  UIEdgeInsets insets = self.contentInsets;
  CGRect insetRect = CGRectMake(rect.origin.x + insets.left,
                                rect.origin.y + insets.top,
                                MAX(0, rect.size.width - insets.left - insets.right),
                                MAX(0, rect.size.height - insets.top - insets.bottom));
  [super drawTextInRect:insetRect];
}

- (CGSize)sizeThatFits:(CGSize)size {
  UIEdgeInsets insets = self.contentInsets;
  CGFloat maxWidth = size.width > 0 ? MAX(0, size.width - insets.left - insets.right) : CGFLOAT_MAX;
  CGFloat maxHeight = size.height > 0 ? MAX(0, size.height - insets.top - insets.bottom) : CGFLOAT_MAX;
  CGSize inner = [super sizeThatFits:CGSizeMake(maxWidth, maxHeight)];
  return CGSizeMake(ceil(inner.width) + insets.left + insets.right,
                    ceil(inner.height) + insets.top + insets.bottom);
}

- (CGSize)intrinsicContentSize {
  CGSize size = [super intrinsicContentSize];
  UIEdgeInsets insets = self.contentInsets;
  return CGSizeMake(ceil(size.width) + insets.left + insets.right,
                    ceil(size.height) + insets.top + insets.bottom);
}

- (void)layoutSubviews {
  [super layoutSubviews];
  CGFloat height = self.bounds.size.height;
  self.layer.cornerRadius = height > 0 ? height / 2.0 : 0;
}

@end

@interface VMBadgeFlowView : UIView
@property (nonatomic, strong) NSMutableArray<UIView *> *badges;
@property (nonatomic, assign) CGFloat horizontalSpacing;
@property (nonatomic, assign) CGFloat verticalSpacing;
@property (nonatomic, assign) CGFloat lastLayoutWidth;
- (void)addBadge:(UIView *)badge;
- (void)vm_reflow;
@end

@implementation VMBadgeFlowView

- (instancetype)initWithFrame:(CGRect)frame {
  self = [super initWithFrame:frame];
  if (self) {
    _badges = [NSMutableArray array];
    _horizontalSpacing = 6;
    _verticalSpacing = 6;
    self.translatesAutoresizingMaskIntoConstraints = NO;
  }
  return self;
}

- (void)addBadge:(UIView *)badge {
  if (!badge) return;
  [self.badges addObject:badge];
  [self addSubview:badge];
  [self vm_reflow];
}

- (CGFloat)vm_layoutForWidth:(CGFloat)width apply:(BOOL)apply {
  if (width <= 0) return 0;
  BOOL rtl = (self.effectiveUserInterfaceLayoutDirection == UIUserInterfaceLayoutDirectionRightToLeft);
  CGFloat x = 0;
  CGFloat y = 0;
  CGFloat rowHeight = 0;
  for (UIView *badge in self.badges) {
    CGSize natural = [badge sizeThatFits:CGSizeMake(CGFLOAT_MAX, CGFLOAT_MAX)];
    CGFloat w = ceil(natural.width);
    CGFloat h = ceil(natural.height);
    if (w > width) {
      w = width;
      h = ceil([badge sizeThatFits:CGSizeMake(width, CGFLOAT_MAX)].height);
    }
    if (w <= 0) w = 1;
    if (x > 0.5 && x + w > width + 0.5) {
      x = 0;
      y += rowHeight + self.verticalSpacing;
      rowHeight = 0;
    }
    if (apply) {
      CGFloat originX = rtl ? (width - x - w) : x;
      badge.frame = CGRectMake(originX, y, w, h);
    }
    rowHeight = MAX(rowHeight, h);
    x += w + self.horizontalSpacing;
  }
  return ceil(y + rowHeight);
}

- (void)vm_reflow {
  CGFloat width = self.bounds.size.width;
  if (width <= 0) {
    width = MAX(1, [UIScreen mainScreen].bounds.size.width - 64.0);
  }
  CGFloat height = [self vm_layoutForWidth:width apply:NO];
  if (fabs(height - self.bounds.size.height) > 0.5 || fabs(width - self.lastLayoutWidth) > 0.5) {
    [self invalidateIntrinsicContentSize];
  }
  [self setNeedsLayout];
}

- (CGSize)intrinsicContentSize {
  CGFloat width = self.bounds.size.width;
  if (width <= 0) {
    width = MAX(1, [UIScreen mainScreen].bounds.size.width - 64.0);
  }
  CGFloat height = [self vm_layoutForWidth:width apply:NO];
  return CGSizeMake(UIViewNoIntrinsicMetric, height);
}

- (CGSize)sizeThatFits:(CGSize)size {
  CGFloat width = size.width;
  if (width <= 0 || width == CGFLOAT_MAX) {
    width = self.bounds.size.width > 0 ? self.bounds.size.width : MAX(1, [UIScreen mainScreen].bounds.size.width - 64.0);
  }
  return CGSizeMake(width, [self vm_layoutForWidth:width apply:NO]);
}

- (void)layoutSubviews {
  [super layoutSubviews];
  CGFloat width = self.bounds.size.width;
  if (width <= 0) return;
  if (fabs(width - self.lastLayoutWidth) > 0.5) {
    self.lastLayoutWidth = width;
    [self invalidateIntrinsicContentSize];
  }
  [self vm_layoutForWidth:width apply:YES];
}

@end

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

@property (nonatomic, strong) VMBadgeFlowView *ceBadgeFlow;
@property (nonatomic, strong) VMBadgeFlowView *mcpBadgeFlow;
@property (nonatomic, strong) UILabel *ceReasonLabel;
@property (nonatomic, strong) UILabel *mcpReasonLabel;
@property (nonatomic, strong) UILabel *ceProBadgeLabel;
@property (nonatomic, strong) UILabel *ceServerBadgeLabel;
@property (nonatomic, strong) UILabel *ceCommandBadgeLabel;
@property (nonatomic, strong) UILabel *mcpProBadgeLabel;
@property (nonatomic, strong) UILabel *mcpProtocolBadgeLabel;
@property (nonatomic, strong) UILabel *mcpToolsReqBadgeLabel;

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
- (VMPillLabel *)vm_makePillLabel;
- (void)vm_applyPillStyle:(VMPillStyle)style toPill:(UILabel *)pill;
- (UILabel *)vm_cardTitleLabel:(NSString *)text;
- (UIView *)vm_cardWithContentView:(UIView *)contentView;
- (UIView *)vm_settingRowWithTitle:(NSString *)title
                        description:(NSString *)description
                            control:(UIView *)control;
- (UIView *)vm_separatorView;
- (void)vm_stylePrimaryButton:(UIButton *)button;
- (void)vm_styleSecondaryButton:(UIButton *)button;
- (void)vm_styleTextButton:(UIButton *)button;
- (void)vm_styleMenuButton:(UIButton *)button;
- (void)vm_styleTextField:(UITextField *)field;

@end

@implementation VMMCPSettingsViewController

- (void)viewDidLoad {
  [super viewDidLoad];
  self.title = TR(@"MCP_Title");
  self.view.backgroundColor = VMAgentPageColor();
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
  self.tabControl.selectedSegmentTintColor = VMAgentAccentColor();
  self.tabControl.backgroundColor = VMAgentSoftAccentColor();
  self.tabControl.tintColor = VMAgentAccentColor();
  UIFont *normalTabFont = [[UIFontMetrics metricsForTextStyle:UIFontTextStyleSubheadline] scaledFontForFont:[UIFont systemFontOfSize:15 weight:UIFontWeightMedium]];
  UIFont *selectedTabFont = [[UIFontMetrics metricsForTextStyle:UIFontTextStyleSubheadline] scaledFontForFont:[UIFont systemFontOfSize:15 weight:UIFontWeightSemibold]];
  [self.tabControl setTitleTextAttributes:@{ NSFontAttributeName: normalTabFont, NSForegroundColorAttributeName: [UIColor secondaryLabelColor] }
                                 forState:UIControlStateNormal];
  [self.tabControl setTitleTextAttributes:@{ NSFontAttributeName: selectedTabFont, NSForegroundColorAttributeName: [UIColor whiteColor] }
                                 forState:UIControlStateSelected];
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
  container.spacing = 14;
  container.translatesAutoresizingMaskIntoConstraints = NO;
  [self.contentScroll addSubview:container];

  UILabel *logTitle = [[UILabel alloc] init];
  logTitle.text = TR(@"MCP_Log_Title");
  logTitle.font = [[UIFontMetrics metricsForTextStyle:UIFontTextStyleFootnote] scaledFontForFont:[UIFont systemFontOfSize:12 weight:UIFontWeightSemibold]];
  logTitle.adjustsFontForContentSizeCategory = YES;
  logTitle.textColor = [UIColor secondaryLabelColor];
  logTitle.numberOfLines = 0;
  [logTitle setContentHuggingPriority:UILayoutPriorityDefaultLow forAxis:UILayoutConstraintAxisHorizontal];

  self.logCopyButton = [UIButton buttonWithType:UIButtonTypeSystem];
  [self.logCopyButton setTitle:TR(@"MCP_Log_Copy") forState:UIControlStateNormal];
  [self.logCopyButton addTarget:self
                         action:@selector(vm_copyLog)
               forControlEvents:UIControlEventTouchUpInside];
  [self vm_styleTextButton:self.logCopyButton];
  [self.logCopyButton setContentCompressionResistancePriority:UILayoutPriorityRequired
                                                     forAxis:UILayoutConstraintAxisHorizontal];

  self.clearLogButton = [UIButton buttonWithType:UIButtonTypeSystem];
  [self.clearLogButton setTitle:TR(@"MCP_Log_Clear") forState:UIControlStateNormal];
  [self.clearLogButton addTarget:self
                          action:@selector(vm_clearLog)
                forControlEvents:UIControlEventTouchUpInside];
  [self vm_styleTextButton:self.clearLogButton];
  [self.clearLogButton setContentCompressionResistancePriority:UILayoutPriorityRequired
                                                       forAxis:UILayoutConstraintAxisHorizontal];

  UIStackView *logHeader = [[UIStackView alloc] initWithArrangedSubviews:@[
    logTitle, self.logCopyButton, self.clearLogButton
  ]];
  logHeader.axis = UILayoutConstraintAxisHorizontal;
  logHeader.alignment = UIStackViewAlignmentCenter;
  logHeader.spacing = 8;
  logHeader.translatesAutoresizingMaskIntoConstraints = NO;

  UIView *logCard = [[UIView alloc] init];
  logCard.translatesAutoresizingMaskIntoConstraints = NO;
  logCard.backgroundColor = VMAgentCardColor();
  logCard.layer.cornerRadius = 16;
  logCard.layer.cornerCurve = kCACornerCurveContinuous;
  [self.view addSubview:logCard];
  [logCard addSubview:logHeader];

  self.logTextView = [[UITextView alloc] init];
  self.logTextView.editable = NO;
  self.logTextView.selectable = YES;
  self.logTextView.alwaysBounceVertical = YES;
  self.logTextView.font = [[UIFontMetrics metricsForTextStyle:UIFontTextStyleCaption1] scaledFontForFont:[UIFont monospacedSystemFontOfSize:11 weight:UIFontWeightRegular]];
  self.logTextView.adjustsFontForContentSizeCategory = YES;
  self.logTextView.backgroundColor = [UIColor tertiarySystemGroupedBackgroundColor];
  self.logTextView.textColor = [UIColor labelColor];
  self.logTextView.layer.cornerRadius = 10;
  self.logTextView.layer.cornerCurve = kCACornerCurveContinuous;
  self.logTextView.textContainerInset = UIEdgeInsetsMake(10, 10, 10, 10);
  self.logTextView.translatesAutoresizingMaskIntoConstraints = NO;
  [logCard addSubview:self.logTextView];

  NSLayoutConstraint *logHeight = [self.logTextView.heightAnchor constraintEqualToConstant:140];
  logHeight.priority = UILayoutPriorityDefaultHigh;
  UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
  [NSLayoutConstraint activateConstraints:@[
    [self.tabControl.topAnchor constraintEqualToAnchor:safe.topAnchor constant:12],
    [self.tabControl.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:16],
    [self.tabControl.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-16],
    [self.tabControl.heightAnchor constraintGreaterThanOrEqualToConstant:40],

    [self.contentScroll.topAnchor constraintEqualToAnchor:self.tabControl.bottomAnchor constant:10],
    [self.contentScroll.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor],
    [self.contentScroll.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor],

    [logCard.topAnchor constraintEqualToAnchor:self.contentScroll.bottomAnchor constant:8],
    [logCard.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:16],
    [logCard.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-16],
    [logCard.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor constant:-8],

    [logHeader.topAnchor constraintEqualToAnchor:logCard.topAnchor constant:12],
    [logHeader.leadingAnchor constraintEqualToAnchor:logCard.leadingAnchor constant:12],
    [logHeader.trailingAnchor constraintEqualToAnchor:logCard.trailingAnchor constant:-12],

    [self.logTextView.topAnchor constraintEqualToAnchor:logHeader.bottomAnchor constant:8],
    [self.logTextView.leadingAnchor constraintEqualToAnchor:logCard.leadingAnchor constant:12],
    [self.logTextView.trailingAnchor constraintEqualToAnchor:logCard.trailingAnchor constant:-12],
    [self.logTextView.bottomAnchor constraintEqualToAnchor:logCard.bottomAnchor constant:-12],
    logHeight,

    [container.topAnchor constraintEqualToAnchor:self.contentScroll.contentLayoutGuide.topAnchor constant:8],
    [container.leadingAnchor constraintEqualToAnchor:self.contentScroll.frameLayoutGuide.leadingAnchor constant:16],
    [container.trailingAnchor constraintEqualToAnchor:self.contentScroll.frameLayoutGuide.trailingAnchor constant:-16],
    [container.bottomAnchor constraintEqualToAnchor:self.contentScroll.contentLayoutGuide.bottomAnchor constant:-16],
  ]];
}

- (void)vm_buildControls {
  self.ceStatusLabel = [self vm_makePillLabel];
  self.ceStatusLabel.text = TR(@"MCP_Badge_Offline");
  [self vm_applyPillStyle:VMPillStyleOffline toPill:self.ceStatusLabel];

  self.ceProBadgeLabel = [self vm_makePillLabel];
  self.ceProBadgeLabel.text = TR(@"MCP_Badge_Pro");
  [self vm_applyPillStyle:VMPillStyleAccent toPill:self.ceProBadgeLabel];

  self.ceServerBadgeLabel = [self vm_makePillLabel];
  self.ceServerBadgeLabel.text = TR(@"MCP_Badge_CEServer");
  [self vm_applyPillStyle:VMPillStyleNeutral toPill:self.ceServerBadgeLabel];

  self.ceCommandBadgeLabel = [self vm_makePillLabel];
  self.ceCommandBadgeLabel.text = [NSString stringWithFormat:TR(@"MCP_Badge_CECommands_Fmt"), 0ULL];
  [self vm_applyPillStyle:VMPillStyleNeutral toPill:self.ceCommandBadgeLabel];

  self.ceReasonLabel = [[UILabel alloc] init];
  self.ceReasonLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleFootnote];
  self.ceReasonLabel.textColor = [UIColor systemRedColor];
  self.ceReasonLabel.numberOfLines = 0;
  self.ceReasonLabel.hidden = YES;

  self.ceEndpointLabel = [[UILabel alloc] init];
  self.ceEndpointLabel.font = [[UIFontMetrics metricsForTextStyle:UIFontTextStyleFootnote] scaledFontForFont:[UIFont monospacedSystemFontOfSize:12 weight:UIFontWeightRegular]];
  self.ceEndpointLabel.adjustsFontForContentSizeCategory = YES;
  self.ceEndpointLabel.textColor = [UIColor labelColor];
  self.ceEndpointLabel.numberOfLines = 0;

  self.ceToggleButton = [UIButton buttonWithType:UIButtonTypeSystem];
  [self.ceToggleButton setTitle:TR(@"MCP_Btn_StartCE") forState:UIControlStateNormal];
  [self.ceToggleButton addTarget:self
                          action:@selector(vm_toggleCE)
                forControlEvents:UIControlEventTouchUpInside];
  [self vm_stylePrimaryButton:self.ceToggleButton];
  [self.ceToggleButton.heightAnchor constraintGreaterThanOrEqualToConstant:48].active = YES;

  self.ceAddressButton = [UIButton buttonWithType:UIButtonTypeSystem];
  [self.ceAddressButton setTitle:TR(@"MCP_Btn_CopyCEAddress") forState:UIControlStateNormal];
  [self.ceAddressButton addTarget:self
                           action:@selector(vm_copyCEAddress)
                 forControlEvents:UIControlEventTouchUpInside];
  [self vm_styleSecondaryButton:self.ceAddressButton];
  [self.ceAddressButton.heightAnchor constraintGreaterThanOrEqualToConstant:44].active = YES;

  self.ceIproxyButton = [UIButton buttonWithType:UIButtonTypeSystem];
  [self.ceIproxyButton setTitle:TR(@"MCP_Btn_CopyIproxy") forState:UIControlStateNormal];
  [self.ceIproxyButton addTarget:self
                          action:@selector(vm_copyCEIproxy)
                forControlEvents:UIControlEventTouchUpInside];
  [self vm_styleSecondaryButton:self.ceIproxyButton];
  [self.ceIproxyButton.heightAnchor constraintGreaterThanOrEqualToConstant:44].active = YES;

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
  self.cePortField.keyboardType = UIKeyboardTypeNumberPad;
  self.cePortField.textAlignment = NSTextAlignmentRight;
  self.cePortField.delegate = self;
  [self.cePortField addTarget:self
                       action:@selector(vm_cePortChanged:)
             forControlEvents:UIControlEventEditingDidEnd];
  [self vm_styleTextField:self.cePortField];
  [self.cePortField.widthAnchor constraintEqualToConstant:92].active = YES;

  self.ceNoteLabel = [[UILabel alloc] init];
  self.ceNoteLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleCaption1];
  self.ceNoteLabel.textColor = [UIColor tertiaryLabelColor];
  self.ceNoteLabel.numberOfLines = 0;

  self.mcpStatusLabel = [self vm_makePillLabel];
  self.mcpStatusLabel.text = TR(@"MCP_Badge_Offline");
  [self vm_applyPillStyle:VMPillStyleOffline toPill:self.mcpStatusLabel];

  self.mcpProBadgeLabel = [self vm_makePillLabel];
  self.mcpProBadgeLabel.text = TR(@"MCP_Badge_Pro");
  [self vm_applyPillStyle:VMPillStyleAccent toPill:self.mcpProBadgeLabel];

  self.mcpProtocolBadgeLabel = [self vm_makePillLabel];
  NSString *initialProtocol = [VMMCPProtocol normalizedVersion:[VMAgentSettings sharedSettings].mcpProtocolVersion];
  self.mcpProtocolBadgeLabel.text = [NSString stringWithFormat:TR(@"MCP_Badge_DefaultProtocol_Fmt"), initialProtocol];
  [self vm_applyPillStyle:VMPillStyleNeutral toPill:self.mcpProtocolBadgeLabel];

  self.mcpToolsReqBadgeLabel = [self vm_makePillLabel];
  NSUInteger initialToolCount = [[VMToolRegistry shared] listMCPTools].count;
  self.mcpToolsReqBadgeLabel.text = [NSString stringWithFormat:TR(@"MCP_Badge_ToolsReq_Fmt"),
                                                               (unsigned long)initialToolCount, 0ULL];
  [self vm_applyPillStyle:VMPillStyleNeutral toPill:self.mcpToolsReqBadgeLabel];

  self.mcpReasonLabel = [[UILabel alloc] init];
  self.mcpReasonLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleFootnote];
  self.mcpReasonLabel.textColor = [UIColor systemRedColor];
  self.mcpReasonLabel.numberOfLines = 0;
  self.mcpReasonLabel.hidden = YES;

  self.mcpEndpointLabel = [[UILabel alloc] init];
  self.mcpEndpointLabel.font = [[UIFontMetrics metricsForTextStyle:UIFontTextStyleFootnote] scaledFontForFont:[UIFont monospacedSystemFontOfSize:12 weight:UIFontWeightRegular]];
  self.mcpEndpointLabel.adjustsFontForContentSizeCategory = YES;
  self.mcpEndpointLabel.textColor = [UIColor labelColor];
  self.mcpEndpointLabel.numberOfLines = 0;

  self.mcpToggleButton = [UIButton buttonWithType:UIButtonTypeSystem];
  [self.mcpToggleButton setTitle:TR(@"MCP_Btn_StartMCP") forState:UIControlStateNormal];
  [self.mcpToggleButton addTarget:self
                           action:@selector(vm_toggleMCP)
                 forControlEvents:UIControlEventTouchUpInside];
  [self vm_stylePrimaryButton:self.mcpToggleButton];
  [self.mcpToggleButton.heightAnchor constraintGreaterThanOrEqualToConstant:48].active = YES;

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
  self.mcpPortField.keyboardType = UIKeyboardTypeNumberPad;
  self.mcpPortField.textAlignment = NSTextAlignmentRight;
  self.mcpPortField.delegate = self;
  [self.mcpPortField addTarget:self
                        action:@selector(vm_mcpPortChanged:)
              forControlEvents:UIControlEventEditingDidEnd];
  [self vm_styleTextField:self.mcpPortField];
  [self.mcpPortField.widthAnchor constraintEqualToConstant:92].active = YES;

  self.tokenLabel = [[UILabel alloc] init];
  self.tokenLabel.font = [[UIFontMetrics metricsForTextStyle:UIFontTextStyleFootnote] scaledFontForFont:[UIFont monospacedSystemFontOfSize:12 weight:UIFontWeightRegular]];
  self.tokenLabel.adjustsFontForContentSizeCategory = YES;
  self.tokenLabel.textColor = [UIColor labelColor];
  self.tokenLabel.lineBreakMode = NSLineBreakByTruncatingMiddle;
  self.tokenLabel.numberOfLines = 1;
  [self.tokenLabel setContentCompressionResistancePriority:UILayoutPriorityDefaultLow
                                                  forAxis:UILayoutConstraintAxisHorizontal];
  [self.tokenLabel setContentHuggingPriority:UILayoutPriorityDefaultLow
                                     forAxis:UILayoutConstraintAxisHorizontal];

  self.revealButton = [UIButton buttonWithType:UIButtonTypeSystem];
  [self.revealButton setTitle:TR(@"MCP_Btn_Show") forState:UIControlStateNormal];
  [self.revealButton addTarget:self
                        action:@selector(vm_toggleReveal)
              forControlEvents:UIControlEventTouchUpInside];
  [self.revealButton setContentHuggingPriority:UILayoutPriorityRequired
                                       forAxis:UILayoutConstraintAxisHorizontal];
  [self vm_styleTextButton:self.revealButton];

  self.clipboardButton = [UIButton buttonWithType:UIButtonTypeSystem];
  [self.clipboardButton setTitle:TR(@"MCP_Btn_CopyToken") forState:UIControlStateNormal];
  [self.clipboardButton addTarget:self
                           action:@selector(vm_copyToken)
                 forControlEvents:UIControlEventTouchUpInside];
  [self vm_styleSecondaryButton:self.clipboardButton];
  [self.clipboardButton.heightAnchor constraintGreaterThanOrEqualToConstant:44].active = YES;

  self.regenerateButton = [UIButton buttonWithType:UIButtonTypeSystem];
  [self.regenerateButton setTitle:TR(@"MCP_Btn_Regenerate") forState:UIControlStateNormal];
  [self.regenerateButton addTarget:self
                            action:@selector(vm_regenerateToken)
                  forControlEvents:UIControlEventTouchUpInside];
  [self vm_styleSecondaryButton:self.regenerateButton];
  [self.regenerateButton.heightAnchor constraintGreaterThanOrEqualToConstant:44].active = YES;

  self.configFormatButton = [UIButton buttonWithType:UIButtonTypeSystem];
  self.configFormatButton.contentHorizontalAlignment = UIControlContentHorizontalAlignmentRight;
  [self.configFormatButton setTitle:[VMAgentConfigExporter displayNameForFormat:VMAgentConfigFormatCursor]
                             forState:UIControlStateNormal];
  self.configFormatButton.showsMenuAsPrimaryAction = YES;
  [self vm_rebuildConfigFormatMenu];
  [self vm_styleMenuButton:self.configFormatButton];

  self.protocolVersionButton = [UIButton buttonWithType:UIButtonTypeSystem];
  self.protocolVersionButton.contentHorizontalAlignment = UIControlContentHorizontalAlignmentRight;
  self.protocolVersionButton.showsMenuAsPrimaryAction = YES;
  [self vm_rebuildProtocolVersionMenu];
  [self vm_styleMenuButton:self.protocolVersionButton];

  self.configCopyButton = [UIButton buttonWithType:UIButtonTypeSystem];
  [self.configCopyButton setTitle:TR(@"MCP_Btn_CopyConfig") forState:UIControlStateNormal];
  [self.configCopyButton addTarget:self
                            action:@selector(vm_copyMCPConfig)
                  forControlEvents:UIControlEventTouchUpInside];
  [self vm_styleSecondaryButton:self.configCopyButton];
  [self.configCopyButton.heightAnchor constraintGreaterThanOrEqualToConstant:44].active = YES;

  self.endpointCopyButton = [UIButton buttonWithType:UIButtonTypeSystem];
  [self.endpointCopyButton setTitle:TR(@"MCP_Btn_CopyEndpoint") forState:UIControlStateNormal];
  [self.endpointCopyButton addTarget:self
                              action:@selector(vm_copyEndpointURL)
                    forControlEvents:UIControlEventTouchUpInside];
  [self vm_styleSecondaryButton:self.endpointCopyButton];
  [self.endpointCopyButton.heightAnchor constraintGreaterThanOrEqualToConstant:44].active = YES;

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
  self.ceBadgeFlow = [[VMBadgeFlowView alloc] init];
  [self.ceBadgeFlow addBadge:self.ceStatusLabel];
  [self.ceBadgeFlow addBadge:self.ceProBadgeLabel];
  [self.ceBadgeFlow addBadge:self.ceServerBadgeLabel];
  [self.ceBadgeFlow addBadge:self.ceCommandBadgeLabel];
  UIStackView *badgeSection = [[UIStackView alloc] initWithArrangedSubviews:@[
    self.ceBadgeFlow, self.ceReasonLabel
  ]];
  badgeSection.axis = UILayoutConstraintAxisVertical;
  badgeSection.spacing = 6;

  UIStackView *endpointContent = [[UIStackView alloc] initWithArrangedSubviews:@[
    [self vm_cardTitleLabel:TR(@"MCP_Card_CEEndpoint")], self.ceEndpointLabel
  ]];
  endpointContent.axis = UILayoutConstraintAxisVertical;
  endpointContent.spacing = 8;
  UIView *endpointCard = [self vm_cardWithContentView:endpointContent];

  UIStackView *copyRow = [[UIStackView alloc] initWithArrangedSubviews:@[
    self.ceAddressButton, self.ceIproxyButton
  ]];
  copyRow.axis = UILayoutConstraintAxisHorizontal;
  copyRow.distribution = UIStackViewDistributionFillEqually;
  copyRow.spacing = 10;

  UIStackView *actions = [[UIStackView alloc] initWithArrangedSubviews:@[
    self.ceToggleButton, copyRow
  ]];
  actions.axis = UILayoutConstraintAxisVertical;
  actions.spacing = 10;

  UIStackView *gateStack = [[UIStackView alloc] initWithArrangedSubviews:@[
    [self vm_cardTitleLabel:TR(@"MCP_Card_SecurityGate")],
    [self vm_settingRowWithTitle:TR(@"MCP_Row_LoopbackOnly")
                     description:TR(@"MCP_Desc_LoopbackOnly")
                         control:self.ceLoopbackSwitch],
    [self vm_separatorView],
    [self vm_settingRowWithTitle:TR(@"MCP_Row_CEAllowWrite")
                     description:TR(@"MCP_Desc_CEAllowWrite")
                         control:self.ceWriteSwitch],
    [self vm_separatorView],
    [self vm_settingRowWithTitle:TR(@"MCP_Row_ListenPort")
                     description:nil
                         control:self.cePortField],
    self.ceLanWarningLabel,
  ]];
  gateStack.axis = UILayoutConstraintAxisVertical;
  gateStack.spacing = 12;
  UIView *gateCard = [self vm_cardWithContentView:gateStack];

  UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:@[
    badgeSection, endpointCard, actions, gateCard, self.ceNoteLabel
  ]];
  stack.axis = UILayoutConstraintAxisVertical;
  stack.spacing = 14;
  return stack;
}

- (UIStackView *)vm_buildMCPTabStack {
  self.mcpBadgeFlow = [[VMBadgeFlowView alloc] init];
  [self.mcpBadgeFlow addBadge:self.mcpStatusLabel];
  [self.mcpBadgeFlow addBadge:self.mcpProBadgeLabel];
  [self.mcpBadgeFlow addBadge:self.mcpProtocolBadgeLabel];
  [self.mcpBadgeFlow addBadge:self.mcpToolsReqBadgeLabel];
  UIStackView *badgeSection = [[UIStackView alloc] initWithArrangedSubviews:@[
    self.mcpBadgeFlow, self.mcpReasonLabel
  ]];
  badgeSection.axis = UILayoutConstraintAxisVertical;
  badgeSection.spacing = 6;

  UIStackView *endpointContent = [[UIStackView alloc] initWithArrangedSubviews:@[
    [self vm_cardTitleLabel:TR(@"MCP_Card_MCPEndpoint")], self.mcpEndpointLabel
  ]];
  endpointContent.axis = UILayoutConstraintAxisVertical;
  endpointContent.spacing = 8;
  UIView *endpointCard = [self vm_cardWithContentView:endpointContent];

  UIStackView *exportButtonRow = [[UIStackView alloc] initWithArrangedSubviews:@[
    self.configCopyButton, self.endpointCopyButton
  ]];
  exportButtonRow.axis = UILayoutConstraintAxisHorizontal;
  exportButtonRow.distribution = UIStackViewDistributionFillEqually;
  exportButtonRow.spacing = 10;

  UIStackView *actions = [[UIStackView alloc] initWithArrangedSubviews:@[
    self.mcpToggleButton, exportButtonRow
  ]];
  actions.axis = UILayoutConstraintAxisVertical;
  actions.spacing = 10;

  UIStackView *gateStack = [[UIStackView alloc] initWithArrangedSubviews:@[
    [self vm_cardTitleLabel:TR(@"MCP_Card_SecurityGate")],
    [self vm_settingRowWithTitle:TR(@"MCP_Row_LoopbackOnly")
                     description:TR(@"MCP_Desc_LoopbackOnly")
                         control:self.mcpLoopbackSwitch],
    [self vm_separatorView],
    [self vm_settingRowWithTitle:TR(@"MCP_Row_BearerAuth")
                     description:TR(@"MCP_Desc_BearerAuth")
                         control:self.mcpAuthSwitch],
    [self vm_separatorView],
    [self vm_settingRowWithTitle:TR(@"MCP_Row_MCPAllowWrite")
                     description:TR(@"MCP_Desc_MCPAllowWrite")
                         control:self.mcpWriteSwitch],
    [self vm_separatorView],
    [self vm_settingRowWithTitle:TR(@"MCP_Row_ListenPort")
                     description:nil
                         control:self.mcpPortField],
    self.mcpLanWarningLabel,
  ]];
  gateStack.axis = UILayoutConstraintAxisVertical;
  gateStack.spacing = 12;
  UIView *gateCard = [self vm_cardWithContentView:gateStack];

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
  tokenActions.spacing = 10;

  UIStackView *tokenContent = [[UIStackView alloc] initWithArrangedSubviews:@[
    [self vm_cardTitleLabel:TR(@"MCP_Row_BearerToken")], tokenLine, tokenActions
  ]];
  tokenContent.axis = UILayoutConstraintAxisVertical;
  tokenContent.spacing = 10;
  UIView *tokenCard = [self vm_cardWithContentView:tokenContent];

  UIStackView *exportContent = [[UIStackView alloc] initWithArrangedSubviews:@[
    [self vm_cardTitleLabel:TR(@"MCP_Card_Export")],
    [self vm_settingRowWithTitle:TR(@"MCP_Row_DefaultProtocol")
                     description:nil
                         control:self.protocolVersionButton],
    [self vm_separatorView],
    [self vm_settingRowWithTitle:TR(@"MCP_Row_AgentFormat")
                     description:nil
                         control:self.configFormatButton],
    [self vm_separatorView],
    self.configHintLabel,
    self.endpointVisibilityLabel,
  ]];
  exportContent.axis = UILayoutConstraintAxisVertical;
  exportContent.spacing = 12;
  UIView *exportCard = [self vm_cardWithContentView:exportContent];

  UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:@[
    badgeSection, endpointCard, actions, gateCard, tokenCard, exportCard, self.mcpNoteLabel
  ]];
  stack.axis = UILayoutConstraintAxisVertical;
  stack.spacing = 14;
  return stack;
}

- (VMPillLabel *)vm_makePillLabel {
  VMPillLabel *label = [[VMPillLabel alloc] initWithFrame:CGRectZero];
  label.font = [[UIFontMetrics metricsForTextStyle:UIFontTextStyleCaption1] scaledFontForFont:[UIFont systemFontOfSize:12 weight:UIFontWeightSemibold]];
  label.adjustsFontForContentSizeCategory = YES;
  label.numberOfLines = 0;
  return label;
}

- (void)vm_applyPillStyle:(VMPillStyle)style toPill:(UILabel *)pill {
  switch (style) {
    case VMPillStyleOnline:
      pill.backgroundColor = VMAgentOnlinePillBackgroundColor();
      pill.textColor = VMAgentOnlineTextColor();
      break;
    case VMPillStyleAccent:
      pill.backgroundColor = VMAgentSoftAccentColor();
      pill.textColor = VMAgentAccentColor();
      break;
    case VMPillStyleOffline:
    case VMPillStyleNeutral:
    default:
      pill.backgroundColor = [UIColor tertiarySystemFillColor];
      pill.textColor = [UIColor secondaryLabelColor];
      break;
  }
}

- (UILabel *)vm_cardTitleLabel:(NSString *)text {
  UILabel *label = [[UILabel alloc] init];
  label.text = text;
  label.font = [[UIFontMetrics metricsForTextStyle:UIFontTextStyleFootnote] scaledFontForFont:[UIFont systemFontOfSize:12 weight:UIFontWeightSemibold]];
  label.adjustsFontForContentSizeCategory = YES;
  label.textColor = [UIColor secondaryLabelColor];
  label.numberOfLines = 0;
  return label;
}

- (UIView *)vm_cardWithContentView:(UIView *)contentView {
  UIView *card = [[UIView alloc] init];
  card.translatesAutoresizingMaskIntoConstraints = NO;
  card.backgroundColor = VMAgentCardColor();
  card.layer.cornerRadius = 16;
  card.layer.cornerCurve = kCACornerCurveContinuous;
  contentView.translatesAutoresizingMaskIntoConstraints = NO;
  [card addSubview:contentView];
  [NSLayoutConstraint activateConstraints:@[
    [contentView.topAnchor constraintEqualToAnchor:card.topAnchor constant:14],
    [contentView.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:14],
    [contentView.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-14],
    [contentView.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-14],
  ]];
  return card;
}

- (UIView *)vm_settingRowWithTitle:(NSString *)title
                        description:(NSString *)description
                            control:(UIView *)control {
  UILabel *titleLabel = [[UILabel alloc] init];
  titleLabel.text = title;
  titleLabel.font = [[UIFontMetrics metricsForTextStyle:UIFontTextStyleBody] scaledFontForFont:[UIFont systemFontOfSize:16 weight:UIFontWeightRegular]];
  titleLabel.adjustsFontForContentSizeCategory = YES;
  titleLabel.textColor = [UIColor labelColor];
  titleLabel.numberOfLines = 0;

  NSMutableArray<UIView *> *textViews = [NSMutableArray arrayWithObject:titleLabel];
  if (description.length > 0) {
    UILabel *descLabel = [[UILabel alloc] init];
    descLabel.text = description;
    descLabel.font = [[UIFontMetrics metricsForTextStyle:UIFontTextStyleCaption1] scaledFontForFont:[UIFont systemFontOfSize:12 weight:UIFontWeightRegular]];
    descLabel.adjustsFontForContentSizeCategory = YES;
    descLabel.textColor = [UIColor secondaryLabelColor];
    descLabel.numberOfLines = 0;
    [textViews addObject:descLabel];
  }
  UIStackView *textStack = [[UIStackView alloc] initWithArrangedSubviews:textViews];
  textStack.axis = UILayoutConstraintAxisVertical;
  textStack.alignment = UIStackViewAlignmentLeading;
  textStack.spacing = 2;

  [control setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
  [control setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
  UIStackView *row = [[UIStackView alloc] initWithArrangedSubviews:@[ textStack, control ]];
  row.axis = UILayoutConstraintAxisHorizontal;
  row.alignment = UIStackViewAlignmentCenter;
  row.spacing = 12;
  return row;
}

- (UIView *)vm_separatorView {
  UIView *view = [[UIView alloc] init];
  view.translatesAutoresizingMaskIntoConstraints = NO;
  view.backgroundColor = [UIColor separatorColor];
  CGFloat scale = UIScreen.mainScreen.scale > 0 ? UIScreen.mainScreen.scale : 2.0;
  [view.heightAnchor constraintEqualToConstant:1.0 / scale].active = YES;
  return view;
}

- (void)vm_stylePrimaryButton:(UIButton *)button {
  button.translatesAutoresizingMaskIntoConstraints = NO;
  button.backgroundColor = VMAgentAccentColor();
  [button setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
  button.titleLabel.font = [[UIFontMetrics metricsForTextStyle:UIFontTextStyleHeadline] scaledFontForFont:[UIFont systemFontOfSize:16 weight:UIFontWeightSemibold]];
  button.titleLabel.adjustsFontForContentSizeCategory = YES;
  button.titleLabel.numberOfLines = 0;
  button.titleLabel.textAlignment = NSTextAlignmentCenter;
  button.contentHorizontalAlignment = UIControlContentHorizontalAlignmentCenter;
  button.contentEdgeInsets = UIEdgeInsetsMake(12, 16, 12, 16);
  button.layer.cornerRadius = 14;
  button.layer.cornerCurve = kCACornerCurveContinuous;
  button.layer.masksToBounds = YES;
}

- (void)vm_styleSecondaryButton:(UIButton *)button {
  button.translatesAutoresizingMaskIntoConstraints = NO;
  button.backgroundColor = VMAgentSoftAccentColor();
  [button setTitleColor:VMAgentAccentColor() forState:UIControlStateNormal];
  button.titleLabel.font = [[UIFontMetrics metricsForTextStyle:UIFontTextStyleSubheadline] scaledFontForFont:[UIFont systemFontOfSize:14 weight:UIFontWeightMedium]];
  button.titleLabel.adjustsFontForContentSizeCategory = YES;
  button.titleLabel.numberOfLines = 0;
  button.titleLabel.textAlignment = NSTextAlignmentCenter;
  button.contentHorizontalAlignment = UIControlContentHorizontalAlignmentCenter;
  button.contentEdgeInsets = UIEdgeInsetsMake(10, 10, 10, 10);
  button.layer.cornerRadius = 12;
  button.layer.cornerCurve = kCACornerCurveContinuous;
  button.layer.masksToBounds = YES;
}

- (void)vm_styleTextButton:(UIButton *)button {
  [button setTitleColor:VMAgentAccentColor() forState:UIControlStateNormal];
  button.titleLabel.font = [[UIFontMetrics metricsForTextStyle:UIFontTextStyleSubheadline] scaledFontForFont:[UIFont systemFontOfSize:14 weight:UIFontWeightSemibold]];
  button.titleLabel.adjustsFontForContentSizeCategory = YES;
  button.titleLabel.numberOfLines = 0;
  button.contentEdgeInsets = UIEdgeInsetsMake(4, 6, 4, 6);
}

- (void)vm_styleMenuButton:(UIButton *)button {
  button.translatesAutoresizingMaskIntoConstraints = NO;
  [button setTitleColor:VMAgentAccentColor() forState:UIControlStateNormal];
  button.titleLabel.font = [[UIFontMetrics metricsForTextStyle:UIFontTextStyleSubheadline] scaledFontForFont:[UIFont systemFontOfSize:15 weight:UIFontWeightSemibold]];
  button.titleLabel.adjustsFontForContentSizeCategory = YES;
  button.titleLabel.textAlignment = NSTextAlignmentRight;
  button.contentHorizontalAlignment = UIControlContentHorizontalAlignmentRight;
  [button setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
  [button setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
}

- (void)vm_styleTextField:(UITextField *)field {
  field.translatesAutoresizingMaskIntoConstraints = NO;
  field.borderStyle = UITextBorderStyleNone;
  field.backgroundColor = [UIColor tertiarySystemFillColor];
  field.textColor = [UIColor labelColor];
  field.tintColor = VMAgentAccentColor();
  field.font = [[UIFontMetrics metricsForTextStyle:UIFontTextStyleBody] scaledFontForFont:[UIFont systemFontOfSize:15 weight:UIFontWeightRegular]];
  field.adjustsFontForContentSizeCategory = YES;
  field.layer.cornerRadius = 10;
  field.layer.cornerCurve = kCACornerCurveContinuous;
  field.layer.masksToBounds = YES;
  field.contentVerticalAlignment = UIControlContentVerticalAlignmentCenter;
  [field.heightAnchor constraintGreaterThanOrEqualToConstant:38].active = YES;
}

- (UIView *)vm_rowWithTitle:(NSString *)title control:(UIView *)control {
  return [self vm_settingRowWithTitle:title description:nil control:control];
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
  BOOL ceOnline = ceServer.isRunning;
  self.ceStatusLabel.text = ceOnline ? TR(@"MCP_Badge_Online") : TR(@"MCP_Badge_Offline");
  [self vm_applyPillStyle:(ceOnline ? VMPillStyleOnline : VMPillStyleOffline) toPill:self.ceStatusLabel];
  self.ceCommandBadgeLabel.text = [NSString stringWithFormat:TR(@"MCP_Badge_CECommands_Fmt"),
                                                               (unsigned long long)ceServer.requestCount];
  NSString *ceReason = @"";
  if (!ceOnline && ceServer.lastError.length > 0) {
    NSString *formatted = [NSString stringWithFormat:TR(@"MCP_Reason_Fmt"), ceServer.lastError];
    ceReason = [formatted stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
  }
  self.ceReasonLabel.text = ceReason;
  self.ceReasonLabel.hidden = (ceReason.length == 0);
  [self.ceBadgeFlow vm_reflow];
  [self.ceToggleButton setTitle:(ceOnline ? TR(@"MCP_Btn_StopCE") : TR(@"MCP_Btn_StartCE"))
                       forState:UIControlStateNormal];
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
  BOOL mcpOnline = mcpServer.isRunning;
  self.mcpStatusLabel.text = mcpOnline ? TR(@"MCP_Badge_Online") : TR(@"MCP_Badge_Offline");
  [self vm_applyPillStyle:(mcpOnline ? VMPillStyleOnline : VMPillStyleOffline) toPill:self.mcpStatusLabel];
  self.mcpProtocolBadgeLabel.text = [NSString stringWithFormat:TR(@"MCP_Badge_DefaultProtocol_Fmt"), defaultProtocol];
  self.mcpToolsReqBadgeLabel.text = [NSString stringWithFormat:TR(@"MCP_Badge_ToolsReq_Fmt"),
                                                                 (unsigned long)toolCount,
                                                                 (unsigned long long)mcpServer.requestCount];
  NSString *mcpReason = @"";
  if (!mcpOnline && mcpServer.lastError.length > 0) {
    NSString *formatted = [NSString stringWithFormat:TR(@"MCP_Reason_Fmt"), mcpServer.lastError];
    mcpReason = [formatted stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
  }
  self.mcpReasonLabel.text = mcpReason;
  self.mcpReasonLabel.hidden = (mcpReason.length == 0);
  [self.mcpBadgeFlow vm_reflow];
  [self.mcpToggleButton setTitle:(mcpOnline ? TR(@"MCP_Btn_StopMCP") : TR(@"MCP_Btn_StartMCP"))
                        forState:UIControlStateNormal];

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
