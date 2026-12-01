#import <notify.h>
#import <Preferences/PSListController.h>
#import <Preferences/PSSpecifier.h>

#define NSLog(...)

#define PLIST_PATH_Settings "/var/mobile/Library/Preferences/com.liush.wifienhancer.plist"
#define WEN_NOTIFY_SETTINGS "com.liush.wifienhancer/SettingsChanged"

@interface WiFiEnhancerSettingsController : PSListController
{
	UILabel* _label;
	UILabel* underLabel;
}
- (void)HeaderCell;
@end

@implementation WiFiEnhancerSettingsController

// 统一样式的开关项
- (PSSpecifier *)gw_switchNamed:(NSString *)name key:(NSString *)key
{
	return [self gw_switchNamed:name key:key def:@YES];
}

- (PSSpecifier *)gw_switchNamed:(NSString *)name key:(NSString *)key def:(id)def
{
	PSSpecifier *spec = [PSSpecifier preferenceSpecifierNamed:name
													   target:self
														  set:@selector(setPreferenceValue:specifier:)
														  get:@selector(readPreferenceValue:)
													   detail:nil
														 cell:PSSwitchCell
														 edit:nil];
	[spec setProperty:key forKey:@"key"];
	[spec setProperty:def forKey:@"default"];
	return spec;
}

// 数字/文本输入项（阈值、白名单）
- (PSSpecifier *)gw_textNamed:(NSString *)name key:(NSString *)key def:(id)def placeholder:(NSString *)ph
{
	PSSpecifier *spec = [PSSpecifier preferenceSpecifierNamed:name
													   target:self
														  set:@selector(setPreferenceValue:specifier:)
														  get:@selector(readPreferenceValue:)
													   detail:nil
														 cell:PSEditTextCell
														 edit:nil];
	[spec setProperty:key forKey:@"key"];
	[spec setProperty:def forKey:@"default"];
	if (ph.length) [spec setProperty:ph forKey:@"placeholder"];
	return spec;
}

- (id)specifiers
{
	if (!_specifiers) {
		NSMutableArray* specifiers = [NSMutableArray array];
		PSSpecifier* spec;

		[specifiers addObject:[self gw_switchNamed:@"启用 WiFi增强" key:@"Enabled"]];

		spec = [PSSpecifier emptyGroupSpecifier];
		[spec setProperty:@"打开后回到 WiFi 列表即可看到信号值 / 信道 / 加密方式" forKey:@"footerText"];
		[specifiers addObject:spec];

		[specifiers addObject:[self gw_switchNamed:@"解除信号强度限制" key:@"removeRSSILimit"]];
		[specifiers addObject:[self gw_switchNamed:@"显示已保存的网络" key:@"showKnowNetworks"]];
		[specifiers addObject:[self gw_switchNamed:@"显示 MAC 地址 (BSSID)" key:@"showMacAddress"]];

		spec = [PSSpecifier emptyGroupSpecifier];
		[spec setProperty:@"iOS 16 起系统默认隐藏弱信号网络，打开「解除信号强度限制」才能扫到" forKey:@"footerText"];
		[specifiers addObject:spec];

		// ---- 自动择优切换（与显示功能完全独立，默认关）----
		[specifiers addObject:[self gw_switchNamed:@"自动切换到更强的 WiFi" key:@"AutoSwitch" def:@NO]];

		spec = [PSSpecifier emptyGroupSpecifier];
		[spec setProperty:@"跌破阈值才扫描，扫到更强的已知网络才切换；未连接时不会主动扫描。" forKey:@"footerText"];
		[specifiers addObject:spec];

		[specifiers addObject:[self gw_textNamed:@"2.4G 触发阈值 (dBm)" key:@"forceThreshold" def:@(-75) placeholder:@"-75"]];
		[specifiers addObject:[self gw_textNamed:@"5G 触发阈值 (dBm)" key:@"triggerThreshold5G" def:@(-72) placeholder:@"-72"]];
		[specifiers addObject:[self gw_textNamed:@"目标阈值 (dBm)" key:@"intervalThreshold" def:@(-70) placeholder:@"-70"]];
		[specifiers addObject:[self gw_textNamed:@"优先白名单（逗号分隔）" key:@"whitelist" def:@"" placeholder:@"家里WiFi,公司WiFi"]];
		[specifiers addObject:[self gw_switchNamed:@"锁屏时不扫描" key:@"skipWhenLocked" def:@YES]];

		spec = [PSSpecifier emptyGroupSpecifier];
		[spec setProperty:@"白名单是「加分项」不是门槛：同名信号相差不大时优先连白名单里的。改完登录一次生效。" forKey:@"footerText"];
		[specifiers addObject:spec];

		spec = [PSSpecifier preferenceSpecifierNamed:@"恢复默认设置"
											  target:self
												 set:NULL
												 get:NULL
											  detail:nil
												cell:PSLinkCell
												edit:nil];
		spec->action = @selector(reset);
		[specifiers addObject:spec];

		spec = [PSSpecifier emptyGroupSpecifier];
		[spec setProperty:@"WiFi增强 2.0.0 · 基于 julioverne 开源项目 · iOS 16 rootless 适配：liush" forKey:@"footerText"];
		[specifiers addObject:spec];

		_specifiers = [specifiers copy];
	}
	return _specifiers;
}

- (void)showPrompt
{
	// iOS 15+ 的设置进程受沙箱限制，不能直接 killall SpringBoard；
	// 这里只提示用户自行注销，避免调用失败还留个哑按钮。
	UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"已恢复默认"
																  message:@"设置已写入，注销或重启设置后完全生效。"
														   preferredStyle:UIAlertControllerStyleAlert];
	[alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
	[self presentViewController:alert animated:YES completion:nil];
}

- (void)reset
{
	[@{} writeToFile:@PLIST_PATH_Settings atomically:YES];
	notify_post(WEN_NOTIFY_SETTINGS);
	[self reloadSpecifiers];
	[self showPrompt];
}

- (void)setPreferenceValue:(id)value specifier:(PSSpecifier *)specifier
{
	@autoreleasepool {
		NSMutableDictionary *Prefs = [[NSMutableDictionary alloc] initWithContentsOfFile:@PLIST_PATH_Settings]?:[NSMutableDictionary dictionary];
		// 写入键必须取 spec 的 key 属性，不能用 identifier（identifier 可能是显示名）。
		NSString *key = [specifier propertyForKey:@"key"] ?: [specifier identifier];
		if (key) Prefs[key] = value;
		[Prefs writeToFile:@PLIST_PATH_Settings atomically:YES];
		notify_post(WEN_NOTIFY_SETTINGS);
		if ([[specifier properties] objectForKey:@"PromptRespring"]) {
			[self showPrompt];
		}
	}
}

- (id)readPreferenceValue:(PSSpecifier*)specifier
{
	@autoreleasepool {
		NSDictionary *Prefs = [[NSDictionary alloc] initWithContentsOfFile:@PLIST_PATH_Settings];
		NSString *key = [specifier propertyForKey:@"key"] ?: [specifier identifier];
		id v = key ? Prefs[key] : nil;
		return v ?: [specifier properties][@"default"];
	}
}

// 原版覆写 PSListController 的私有 _returnKeyPressed: 只为收键盘；
// theos 的 PSListController.h 没暴露该方法，且本面板没有输入框，直接去掉。

- (void)HeaderCell
{
	@autoreleasepool {
		UIView *headerView = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 0, 110)];
		CGFloat width = [[UIScreen mainScreen] bounds].size.width;
		CGRect frame = CGRectMake(0, 16, width, 54);
		CGRect botFrame = CGRectMake(0, 62, width, 28);

		_label = [[UILabel alloc] initWithFrame:frame];
		_label.font = [UIFont fontWithName:@"HelveticaNeue-UltraLight" size:38];
		[_label setText:@"WiFi增强"];
		[_label setBackgroundColor:[UIColor clearColor]];
		_label.textColor = [UIColor labelColor];
		_label.textAlignment = NSTextAlignmentCenter;
		_label.alpha = 1;

		underLabel = [[UILabel alloc] initWithFrame:botFrame];
		underLabel.font = [UIFont fontWithName:@"HelveticaNeue-Light" size:13];
		[underLabel setText:@"iOS 16 · 信号 / 频段 / 信道 / 加密"];
		[underLabel setBackgroundColor:[UIColor clearColor]];
		underLabel.textColor = [UIColor secondaryLabelColor];
		underLabel.textAlignment = NSTextAlignmentCenter;
		underLabel.alpha = 1;

		[headerView addSubview:_label];
		[headerView addSubview:underLabel];

		// 原版直接读私有 ivar _table，iOS 16 上名字可能变；
		// 这里走 KVC（ivar 或同名方法都能取到），取不到就不设表头，绝不崩。
		UITableView *tv = nil;
		@try {
			id v = [self valueForKey:@"table"];
			if ([v isKindOfClass:[UITableView class]]) tv = (UITableView *)v;
		} @catch (__unused NSException *e) {
		}
		[tv setTableHeaderView:headerView];
	}
}

- (void)loadView
{
	[super loadView];
	self.title = @"WiFi增强";
	[self HeaderCell];
}

@end
