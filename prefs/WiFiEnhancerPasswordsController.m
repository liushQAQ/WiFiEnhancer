#import "WiFiEnhancerPasswordsController.h"

// helper（有 wifi.manager-access entitlement）启动时把已存网络 SSID→密码 dump 到这个文件。
// 本页只读它，Preferences 进程绝不调 MobileWiFi——这是「已知网络页闪退」的根治。
// v2.7.5：改放 Application Support（Caches 会被系统清空），旧位置保留只读回落。
static NSString * const kWENKnownPasswordsPath =
    @"/var/mobile/Library/Application Support/com.liush.wifienhancer/known_passwords.plist";
static NSString * const kWENKnownPasswordsLegacyPath =
    @"/var/mobile/Library/Caches/com.liush.wifienhancer/known_passwords.plist";

@interface WiFiEnhancerPasswordsController () <UISearchResultsUpdating>
@property (nonatomic, strong) UITableView *tableView;
@property (nonatomic, strong) NSArray<NSDictionary *> *rows;       // 全量 @{@"ssid":..., @"pwd":...}
@property (nonatomic, strong) NSArray<NSDictionary *> *shownRows;  // 搜索过滤后的显示数据
@property (nonatomic, strong) UIRefreshControl *refresh;
@property (nonatomic, strong) UISearchController *search;
@end

@implementation WiFiEnhancerPasswordsController

- (void)loadView {
    UITableView *table = [[UITableView alloc] initWithFrame:CGRectZero
                                                     style:UITableViewStyleInsetGrouped];
    table.dataSource = self;
    table.delegate = self;
    self.view = table;
    self.tableView = table;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"已存网络密码";
    self.navigationItem.rightBarButtonItem =
        [[UIBarButtonItem alloc] initWithTitle:@"刷新"
                                         style:UIBarButtonItemStylePlain
                                        target:self
                                        action:@selector(wifienhancer_reload)];
    UIRefreshControl *rc = [[UIRefreshControl alloc] init];
    [rc addTarget:self action:@selector(wifienhancer_reload) forControlEvents:UIControlEventValueChanged];
    self.refresh = rc;
    self.tableView.refreshControl = rc;

    // v2.7.0：下拉搜索框，几百个网络也能秒找。
    UISearchController *search = [[UISearchController alloc] initWithSearchResultsController:nil];
    search.obscuresBackgroundDuringPresentation = NO;
    search.searchBar.placeholder = @"搜索 WiFi 名称";
    search.searchResultsUpdater = self;
    self.search = search;
    if (@available(iOS 11.0, *)) {
        self.navigationItem.searchController = search;
        self.navigationItem.hidesSearchBarWhenScrolling = NO;
    } else {
        self.tableView.tableHeaderView = search.searchBar;
    }
    self.definesPresentationContext = YES;

    [self wifienhancer_load];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self wifienhancer_reload];   // 每次进来读最新缓存
}

#pragma mark - 数据

- (void)wifienhancer_reload {
    [self wifienhancer_load];
    [self.refresh endRefreshing];
}

- (void)wifienhancer_load {
    NSDictionary *cache = [NSDictionary dictionaryWithContentsOfFile:kWENKnownPasswordsPath];
    if (![cache isKindOfClass:[NSDictionary class]]) {
        cache = [NSDictionary dictionaryWithContentsOfFile:kWENKnownPasswordsLegacyPath];
    }
    NSMutableArray<NSDictionary *> *rows = [NSMutableArray array];
    if ([cache isKindOfClass:[NSDictionary class]]) {
        NSArray *ssids = [[cache allKeys] sortedArrayUsingSelector:@selector(caseInsensitiveCompare:)];
        for (NSString *ssid in ssids) {
            if (![ssid isKindOfClass:[NSString class]] || ssid.length == 0) continue;
            id pwd = cache[ssid];
            NSString *pwdStr = [pwd isKindOfClass:[NSString class]] ? pwd : @"";
            [rows addObject:@{ @"ssid": ssid, @"pwd": pwdStr }];
        }
    }
    self.rows = rows;
    [self wifienhancer_applyFilter];
}

// 按搜索框里的关键字过滤 SSID（大小写不敏感）；空串显示全部。
- (void)wifienhancer_applyFilter
{
    NSString *query = self.search.searchBar.text;
    NSArray<NSDictionary *> *source = self.rows ?: @[];
    if (query.length == 0) {
        self.shownRows = source;
    } else {
        NSString *low = query.lowercaseString;
        NSMutableArray<NSDictionary *> *hits = [NSMutableArray array];
        for (NSDictionary *row in source) {
            NSString *ssid = row[@"ssid"] ?: @"";
            if ([ssid.lowercaseString containsString:low]) [hits addObject:row];
        }
        self.shownRows = hits;
    }
    [self.tableView reloadData];
}

- (void)updateSearchResultsForSearchController:(UISearchController *)searchController
{
    [self wifienhancer_applyFilter];
}

- (void)wifienhancer_flash:(NSString *)text {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:nil
        message:text preferredStyle:UIAlertControllerStyleAlert];
    [self presentViewController:alert animated:YES completion:nil];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [alert dismissViewControllerAnimated:YES completion:nil];
    });
}

#pragma mark - UITableView

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return 2;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    if (section == 0) return self.shownRows.count > 0 ? self.shownRows.count : 1;
    return 1;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    if (section == 0) {
        BOOL searching = self.search.searchBar.text.length > 0;
        if (searching) {
            return [NSString stringWithFormat:@"搜索结果（%lu / %lu）",
                    (unsigned long)self.shownRows.count, (unsigned long)self.rows.count];
        }
        return self.rows.count > 0
            ? [NSString stringWithFormat:@"已存网络（%lu）", (unsigned long)self.rows.count]
            : @"已存网络";
    }
    return @"说明";
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    if (section == 0) {
        if (self.search.searchBar.text.length > 0) return @"没有匹配的 WiFi，换个关键词试试。";
        return self.rows.count > 0
            ? @"点任意一行复制密码。顶部搜索框可按名称快速筛选。"
            : @"还没有数据。引擎启动后约 3 秒会自动读取一次，稍等几秒再点「刷新」。";
    }
    return @"系统「已知网络」页在 iOS 16 上会闪退，本插件已不再修改它。密码改在这里查看，来源与二维码分享相同。";
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    static NSString *identifier = @"WiFiEnhancerPasswordCell";
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:identifier];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:identifier];
        cell.detailTextLabel.font = [UIFont systemFontOfSize:12];
        cell.textLabel.font = [UIFont systemFontOfSize:15];
    }
    cell.accessoryType = UITableViewCellAccessoryNone;
    cell.selectionStyle = UITableViewCellSelectionStyleDefault;

    if (indexPath.section == 1) {
        cell.textLabel.text = @"如何更新密码列表";
        cell.detailTextLabel.text = @"重新连接一次 WiFi 后，回到这页下拉刷新";
        cell.textLabel.textColor = [UIColor labelColor];
        return cell;
    }

    if (self.shownRows.count == 0) {
        BOOL searching = self.search.searchBar.text.length > 0;
        cell.textLabel.text = searching ? @"没有匹配的网络" : @"暂无已存网络";
        cell.detailTextLabel.text = searching ? @"换个关键词搜索" : @"引擎启动后自动生成，点右上「刷新」重试";
        cell.textLabel.textColor = [UIColor secondaryLabelColor];
        return cell;
    }

    NSDictionary *row = self.shownRows[indexPath.row];
    NSString *pwd = row[@"pwd"] ?: @"";
    cell.textLabel.text = row[@"ssid"];
    cell.textLabel.textColor = [UIColor labelColor];
    cell.detailTextLabel.text = pwd.length > 0 ? pwd : @"（开放网络 / 未保存密码）";
    cell.detailTextLabel.textColor = pwd.length > 0 ? [UIColor secondaryLabelColor] : [UIColor tertiaryLabelColor];
    cell.accessoryType = pwd.length > 0 ? UITableViewCellAccessoryDisclosureIndicator : UITableViewCellAccessoryNone;
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (indexPath.section != 0 || self.shownRows.count == 0) return;
    NSDictionary *row = self.shownRows[indexPath.row];
    NSString *pwd = row[@"pwd"] ?: @"";
    if (pwd.length == 0) {
        [self wifienhancer_flash:@"这个网络没有保存密码（开放网络）"];
        return;
    }
    [[UIPasteboard generalPasteboard] setString:pwd];
    [self wifienhancer_flash:[NSString stringWithFormat:@"已复制 %@ 的密码", row[@"ssid"] ?: @""]];
}

@end
