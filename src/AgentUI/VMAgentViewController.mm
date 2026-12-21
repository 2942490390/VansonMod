#import "VMAgentViewController.h"

#import "../Agent/VMAgentOrchestrator.h"
#import "../Agent/VMAgentSettings.h"

static const NSUInteger kVMConsoleArgCap = 240;

@interface VMAgentViewController () <UITextFieldDelegate>

@property (nonatomic, strong) UITextField *goalField;
@property (nonatomic, strong) UIButton *sendButton;
@property (nonatomic, strong) UIButton *stopButton;
@property (nonatomic, strong) UITextView *consoleView;
@property (nonatomic, strong) UIStackView *headerStack;

@end

@implementation VMAgentViewController

- (void)viewDidLoad {
  [super viewDidLoad];
  self.title = @"Agent";
  self.view.backgroundColor = [UIColor systemBackgroundColor];
  [self vm_setupUI];
  [self vm_appendLine:@"输入目标后发送。危险操作会弹窗确认。"];
}

- (void)dealloc {
  [VMAgentOrchestrator shared].eventHandler = nil;
}

#pragma mark - UI

- (void)vm_setupUI {
  self.headerStack = [self vm_buildHeader];
  [self.view addSubview:self.headerStack];
  self.consoleView = [self vm_buildConsole];
  [self.view addSubview:self.consoleView];
  [self vm_activateLayout];
}

- (UIStackView *)vm_buildHeader {
  self.goalField = [[UITextField alloc] init];
  self.goalField.placeholder = @"例如：定位这个数值并追踪谁在写入";
  self.goalField.borderStyle = UITextBorderStyleRoundedRect;
  self.goalField.returnKeyType = UIReturnKeySend;
  self.goalField.delegate = self;
  self.goalField.translatesAutoresizingMaskIntoConstraints = NO;

  self.sendButton = [UIButton buttonWithType:UIButtonTypeSystem];
  [self.sendButton setTitle:@"发送" forState:UIControlStateNormal];
  [self.sendButton addTarget:self action:@selector(vm_send) forControlEvents:UIControlEventTouchUpInside];

  self.stopButton = [UIButton buttonWithType:UIButtonTypeSystem];
  [self.stopButton setTitle:@"停止" forState:UIControlStateNormal];
  [self.stopButton setTitleColor:[UIColor systemRedColor] forState:UIControlStateNormal];
  [self.stopButton addTarget:self action:@selector(vm_stop) forControlEvents:UIControlEventTouchUpInside];
  self.stopButton.enabled = NO;

  UIStackView *buttons = [[UIStackView alloc] initWithArrangedSubviews:@[ self.sendButton, self.stopButton ]];
  buttons.axis = UILayoutConstraintAxisHorizontal;
  buttons.distribution = UIStackViewDistributionFillEqually;
  buttons.spacing = 12;

  UIStackView *header = [[UIStackView alloc] initWithArrangedSubviews:@[ self.goalField, buttons ]];
  header.axis = UILayoutConstraintAxisVertical;
  header.spacing = 8;
  header.translatesAutoresizingMaskIntoConstraints = NO;
  return header;
}

- (UITextView *)vm_buildConsole {
  UITextView *console = [[UITextView alloc] init];
  console.editable = NO;
  console.selectable = YES;
  console.alwaysBounceVertical = YES;
  console.font = [UIFont monospacedSystemFontOfSize:12 weight:UIFontWeightRegular];
  console.backgroundColor = [UIColor secondarySystemBackgroundColor];
  console.layer.cornerRadius = 8;
  console.textContainerInset = UIEdgeInsetsMake(8, 8, 8, 8);
  console.translatesAutoresizingMaskIntoConstraints = NO;
  return console;
}

- (void)vm_activateLayout {
  UIStackView *header = self.headerStack;
  UITextView *console = self.consoleView;
  UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
  [NSLayoutConstraint activateConstraints:@[
    [header.topAnchor constraintEqualToAnchor:safe.topAnchor constant:12],
    [header.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:16],
    [header.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-16],
    [console.topAnchor constraintEqualToAnchor:header.bottomAnchor constant:12],
    [console.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:16],
    [console.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-16],
    [console.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor constant:-12],
  ]];
}

- (void)vm_setBusy:(BOOL)busy {
  self.sendButton.enabled = !busy;
  self.stopButton.enabled = busy;
  self.goalField.enabled = !busy;
}

- (void)vm_appendLine:(NSString *)line {
  NSString *text = line ?: @"";
  dispatch_async(dispatch_get_main_queue(), ^{
    NSString *existing = self.consoleView.text ?: @"";
    self.consoleView.text = [existing stringByAppendingFormat:@"%@\n", text];
    NSRange tail = NSMakeRange(self.consoleView.text.length, 0);
    [self.consoleView scrollRangeToVisible:tail];
  });
}

#pragma mark - 发送

- (BOOL)textFieldShouldReturn:(UITextField *)textField {
  [self vm_send];
  return NO;
}

- (void)vm_send {
  if ([VMAgentOrchestrator shared].isRunning) {
    [self vm_appendLine:@"⚠️ 已有任务在运行，请先停止或等待完成"];
    return;
  }
  NSString *goal = [self.goalField.text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
  if (goal.length == 0) return;

  VMAgentSettings *settings = [VMAgentSettings sharedSettings];
  NSString *apiKey = settings.apiKey;
  if (apiKey.length == 0 || settings.llmModel.length == 0) {
    [self vm_appendLine:@"⚠️ 请先在 设置 → Agent / MCP 配置 Base URL、模型与 API Key"];
    return;
  }
  NSDictionary *config = @{@"base_url" : settings.llmBaseURL,
                           @"model" : settings.llmModel,
                           @"thinking_level" : settings.llmThinkingLevel,
                           @"api_key" : apiKey};

  [self vm_appendLine:[NSString stringWithFormat:@"> %@", goal]];
  self.goalField.text = @"";
  [self vm_setBusy:YES];

  __weak VMAgentViewController *weakSelf = self;
  [VMAgentOrchestrator shared].eventHandler = ^(NSDictionary *event) {
    [weakSelf vm_handleEvent:event];
  };
  [[VMAgentOrchestrator shared] runWithGoal:goal
                                  llmConfig:config
                                 completion:^(NSDictionary *result, NSError *error) {
    dispatch_async(dispatch_get_main_queue(), ^{
      [VMAgentOrchestrator shared].eventHandler = nil;
      [weakSelf vm_setBusy:NO];
      if (error) {
        [weakSelf vm_appendLine:[NSString stringWithFormat:@"✖ %@", error.localizedDescription ?: @"执行失败"]];
      }
    });
  }];
}

- (void)vm_stop {
  [[VMAgentOrchestrator shared] cancel];
  [self vm_appendLine:@"… 已请求停止"];
}

#pragma mark - 事件渲染

- (void)vm_handleEvent:(NSDictionary *)event {
  NSString *type = event[@"type"];
  if ([type isEqualToString:@"tool_call"]) {
    [self vm_appendLine:[NSString stringWithFormat:@"[工具] %@ %@",
                                                   event[@"tool"] ?: @"",
                                                   [self vm_describeArguments:event[@"arguments"]]]];
  } else if ([type isEqualToString:@"tool_result"]) {
    NSString *handle = event[@"handle"];
    NSString *suffix = [handle isKindOfClass:[NSString class]] && handle.length > 0
                           ? [NSString stringWithFormat:@" (handle: %@)", handle]
                           : @"";
    [self vm_appendLine:[NSString stringWithFormat:@"[结果] %@ %@%@",
                                                   event[@"tool"] ?: @"",
                                                   event[@"summary"] ?: @"",
                                                   suffix]];
  } else if ([type isEqualToString:@"final"]) {
    [self vm_appendLine:[NSString stringWithFormat:@"✔ %@", event[@"answer"] ?: @""]];
  } else if ([type isEqualToString:@"error"]) {
    [self vm_appendLine:[NSString stringWithFormat:@"✖ %@", event[@"message"] ?: @""]];
  }
}

- (NSString *)vm_describeArguments:(id)arguments {
  if (![NSJSONSerialization isValidJSONObject:arguments ?: @{}]) return @"{}";
  NSData *data = [NSJSONSerialization dataWithJSONObject:(arguments ?: @{}) options:0 error:NULL];
  NSString *text = data ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : @"{}";
  if (text.length > kVMConsoleArgCap) {
    text = [[text substringToIndex:kVMConsoleArgCap] stringByAppendingString:@"…"];
  }
  return text ?: @"{}";
}

@end
