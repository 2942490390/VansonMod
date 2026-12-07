#import "../memory/VMModuleListViewController.h"
#import "include/VMLocalization.h"
#import "../../utils/helpers/VMUIHelper.h"
#define TR(key) ([[VMLocalization shared] localizedString:key])
@interface VMModuleListViewController () <UITableViewDelegate, UITableViewDataSource, UISearchBarDelegate>
@property (nonatomic, strong) UITableView *tableView;
@property (nonatomic, strong) UISearchBar *searchBar;
@property (nonatomic, strong) UIView *searchHeader;
@property (nonatomic, strong) NSLayoutConstraint *searchLeadingConstraint;
@property (nonatomic, strong) NSLayoutConstraint *searchTrailingConstraint;
@property (nonatomic, strong) NSArray<VMModuleInfo *> *allModules;
@property (nonatomic, strong) NSArray<VMModuleInfo *> *displayedModules;
@end
@implementation VMModuleListViewController
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = TR(@"RVA_Select_Hint");
    self.view.backgroundColor = [VMUIHelper canvasColor];

    [self setupUI];
    [self loadData];
}

- (void)setupUI {
    self.searchBar = [[UISearchBar alloc] initWithFrame:CGRectMake(0, 0, self.view.bounds.size.width, 50)];
    self.searchBar.placeholder = TR(@"Patch_Search_Placeholder");
    self.searchBar.delegate = self;
    self.searchBar.searchBarStyle = UISearchBarStyleMinimal;
    self.searchBar.translatesAutoresizingMaskIntoConstraints = NO;

    self.searchHeader = [[UIView alloc] initWithFrame:CGRectMake(0, 0, self.view.bounds.size.width, 50)];
    [self.searchHeader addSubview:self.searchBar];
    self.searchLeadingConstraint =
        [self.searchBar.leadingAnchor constraintEqualToAnchor:self.searchHeader.leadingAnchor constant:12];
    self.searchTrailingConstraint =
        [self.searchBar.trailingAnchor constraintEqualToAnchor:self.searchHeader.trailingAnchor constant:-12];
    [NSLayoutConstraint activateConstraints:@[
        [self.searchBar.topAnchor constraintEqualToAnchor:self.searchHeader.topAnchor],
        [self.searchBar.bottomAnchor constraintEqualToAnchor:self.searchHeader.bottomAnchor],
        self.searchLeadingConstraint,
        self.searchTrailingConstraint
    ]];

    self.tableView = [[UITableView alloc] initWithFrame:self.view.bounds style:UITableViewStyleInsetGrouped];
    self.tableView.showsHorizontalScrollIndicator = NO;
    self.tableView.delegate = self;
    self.tableView.dataSource = self;
    [VMUIHelper styleTableView:self.tableView];
    self.tableView.rowHeight = 72;
    self.tableView.tableHeaderView = self.searchHeader;
    self.tableView.keyboardDismissMode = UIScrollViewKeyboardDismissModeOnDrag;
    self.tableView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;

    [self.view addSubview:self.tableView];
    [VMUIHelper pinViewToHorizontalSafeArea:self.tableView ofHostView:self.view];


}

- (void)loadData {
    self.tableView.backgroundView = [VMUIHelper emptyStateWithTitle:TR(@"Pull_Loading") message:nil symbol:@"shippingbox"];
    pid_t pid = [VMMemoryEngine shared].targetPid;
    mach_port_t task = [VMMemoryEngine shared].targetTask;
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        NSArray *modules = [[[VMMemoryEngine shared] loadRemoteModules] sortedArrayUsingComparator:^NSComparisonResult(VMModuleInfo *a, VMModuleInfo *b) {
            return [@(b.size) compare:@(a.size)];
        }];
        dispatch_async(dispatch_get_main_queue(), ^{
            self.allModules = (pid == [VMMemoryEngine shared].targetPid && task == [VMMemoryEngine shared].targetTask) ? modules : @[];
            [self searchBar:self.searchBar textDidChange:self.searchBar.text ?: @""];
        });
    });
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    CGRect frame = self.searchHeader.frame;
    if (frame.size.width != self.tableView.bounds.size.width) {
        frame.size.width = self.tableView.bounds.size.width;
        self.searchHeader.frame = frame;
        self.tableView.tableHeaderView = self.searchHeader;
    }
    [self updateSearchColumnAlignment];
}

- (void)updateSearchColumnAlignment {
    [self.tableView layoutIfNeeded];
    [self.searchHeader layoutIfNeeded];
    CGRect rowRect = [self.tableView rectForRowAtIndexPath:[NSIndexPath indexPathForRow:0 inSection:0]];
    CGRect rowInHeader = [self.searchHeader convertRect:rowRect fromView:self.tableView];
    CGRect fieldInHeader = [self.searchHeader convertRect:self.searchBar.searchTextField.bounds
                                                 fromView:self.searchBar.searchTextField];
    CGFloat leadingDelta = CGRectGetMinX(rowInHeader) - CGRectGetMinX(fieldInHeader);
    CGFloat trailingDelta = CGRectGetMaxX(rowInHeader) - CGRectGetMaxX(fieldInHeader);
    if (fabs(leadingDelta) > 0.5) self.searchLeadingConstraint.constant += leadingDelta;
    if (fabs(trailingDelta) > 0.5) self.searchTrailingConstraint.constant += trailingDelta;
}

#pragma mark - Search Logic
- (void)searchBar:(UISearchBar *)searchBar textDidChange:(NSString *)searchText {
    if (searchText.length == 0) {
        self.displayedModules = self.allModules;
    } else {
        NSPredicate *pred = [NSPredicate predicateWithFormat:@"name CONTAINS[c] %@", searchText];
        self.displayedModules = [self.allModules filteredArrayUsingPredicate:pred];
    }
    self.tableView.backgroundView = self.displayedModules.count ? nil : [VMUIHelper emptyStateWithTitle:TR(@"Sig_No_Match") message:TR(@"Patch_Search_Placeholder") symbol:@"magnifyingglass"];
    [self.tableView reloadData];
}

- (void)searchBarSearchButtonClicked:(UISearchBar *)searchBar {
    [searchBar resignFirstResponder];
}

#pragma mark - TableView Delegate
- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return 2;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    if (section == 0) return 1;
    return self.displayedModules.count;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    if (section == 0) return nil;
    return [NSString stringWithFormat:TR(@"Mod_List_Title"), (unsigned long)self.displayedModules.count];
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    static NSString *cid = @"modCell";
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:cid];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:cid];
    }

    if (indexPath.section == 0) {
        cell.textLabel.text = TR(@"Sig_Global_Search");
        cell.imageView.tintColor = [VMUIHelper accentColor];
        cell.textLabel.textColor = [VMUIHelper accentColor];
        cell.textLabel.font = [UIFont boldSystemFontOfSize:16];
        cell.detailTextLabel.text = TR(@"Mod_Search_All_Regions");
        cell.imageView.image = [UIImage systemImageNamed:@"square.stack.3d.up"];
    } else {
        VMModuleInfo *info = self.displayedModules[indexPath.row];
        cell.textLabel.text = info.name;
        cell.textLabel.textColor = [UIColor labelColor];
        cell.textLabel.font = [UIFont systemFontOfSize:16];

        cell.detailTextLabel.text = [NSString stringWithFormat:@"0x%llX · %@", info.loadAddress, [NSByteCountFormatter stringFromByteCount:info.size countStyle:NSByteCountFormatterCountStyleMemory]];
        cell.detailTextLabel.textColor = [UIColor secondaryLabelColor];

        if (info.loadAddress == [VMMemoryEngine shared].mainModuleAddress) {
            cell.imageView.image = [UIImage systemImageNamed:@"star.circle.fill"];
            cell.imageView.tintColor = [UIColor systemOrangeColor];
        } else {
            cell.imageView.image = [UIImage systemImageNamed:@"cube.box"];
            cell.imageView.tintColor = [UIColor systemGrayColor];
        }
    }

    cell.detailTextLabel.font = [UIFont monospacedSystemFontOfSize:12 weight:UIFontWeightRegular];
    cell.detailTextLabel.textColor = [UIColor secondaryLabelColor];
    cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    cell.accessibilityTraits = UIAccessibilityTraitButton;
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];

    VMModuleInfo *selected = nil;
    if (indexPath.section == 1) {
        selected = self.displayedModules[indexPath.row];
    }

    if (self.selectionHandler) {
        self.selectionHandler(selected);
    }

    [self.navigationController popViewControllerAnimated:YES];
}

@end
