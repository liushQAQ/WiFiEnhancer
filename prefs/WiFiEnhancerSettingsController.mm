#import <notify.h>
#import <Preferences/PSListController.h>
#import <Preferences/PSSpecifier.h>
#import <UIKit/UIKit.h>

#import "WiFiEnhancerWhitelistController.h"
#import "WiFiEnhancerPasswordsController.h"
#import "WiFiEnhancerPreferences.h"
#import "WiFiEnhancerConfig.h"
#import "WiFiEnhancerLog.h"
#import "WiFiEnhancerCrashCollector.h"
#import "WiFiEnhancerQR.h"
#import "WiFiEnhancerVersion.h"

#define NSLog(...)

#define PLIST_PATH_Settings "/var/mobile/Library/Preferences/com.liush.wifienhancer.plist"
#define WEN_NOTIFY_SETTINGS "com.liush.wifienhancer/SettingsChanged"

// 项目主页（面板底部入口）
#define WEN_PROJECT_URL "https://github.com/liushQAQ/WiFiEnhancer"

@interface WiFiEnhancerSettingsController : PSListController
{
	UILabel* _label;
	UILabel* underLabel;
}
- (void)HeaderCell;
@end

@interface WiFiEnhancerSettingsController ()
@property (nonatomic, strong) PSSpecifier *whitelistSpecifier;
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
		[spec setProperty:@"打开后回到 WiFi 列表即可看到信号值 / 频段 / WiFi4-6 / 信道 / 加密方式" forKey:@"footerText"];
		[specifiers addObject:spec];

		// 二维码分享入口（显眼）：老总反馈 WiFi 页右上角图标没找到，
		// 这里再放一个明确的按钮，点开就是当前已连接 WiFi 的扫码串。
		[self wifienhancer_addButton:@"分享当前 WiFi 二维码" action:@selector(wifienhancer_shareQR:) to:specifiers];
		spec = [PSSpecifier emptyGroupSpecifier];
		[spec setProperty:@"对方用相机扫一下即可连上；也可在「设置 → 无线局域网」页点右上角「二维码」。密码读不到时会明确提示，不会生成扫不动的空码。" forKey:@"footerText"];
		[specifiers addObject:spec];

		[specifiers addObject:[self gw_switchNamed:@"解除信号强度限制" key:@"removeRSSILimit"]];
		[specifiers addObject:[self gw_switchNamed:@"显示 MAC 地址 (BSSID)" key:@"showMacAddress"]];

		spec = [PSSpecifier emptyGroupSpecifier];
		[spec setProperty:@"iOS 16 起系统默认隐藏弱信号网络，打开「解除信号强度限制」才能扫到" forKey:@"footerText"];
		[specifiers addObject:spec];

		// v2.6.0：系统「已知网络」页 hook 会闪退，已彻底移除；
		// 已存网络密码改在这个独立列表页显示，只读 helper 缓存，绝不碰系统页。
		PSSpecifier* passwordsLink = [PSSpecifier preferenceSpecifierNamed:@"已存网络密码"
																   target:self
																	  set:NULL
																	  get:NULL
																   detail:[WiFiEnhancerPasswordsController class]
																	 cell:PSLinkCell
																	 edit:nil];
		[specifiers addObject:passwordsLink];
		spec = [PSSpecifier emptyGroupSpecifier];
		[spec setProperty:@"点开查看/复制所有已存 WiFi 的密码。系统原生的「已知网络」页本插件已不再改动，不会再闪退。" forKey:@"footerText"];
		[specifiers addObject:spec];

		// ---- 自动择优切换（与显示功能完全独立，默认关）----
		[specifiers addObject:[self gw_switchNamed:@"自动切换到更强的 WiFi" key:@"AutoSwitch" def:@NO]];

		spec = [PSSpecifier emptyGroupSpecifier];
		[spec setProperty:@"跌破阈值才扫描，扫到更强的已知网络才切换；未连接时不会主动扫描。" forKey:@"footerText"];
		[specifiers addObject:spec];

		[specifiers addObject:[self gw_textNamed:@"2.4G 触发阈值 (dBm)" key:@"forceThreshold" def:@(-75) placeholder:@"-75"]];
		[specifiers addObject:[self gw_textNamed:@"5G 触发阈值 (dBm)" key:@"triggerThreshold5G" def:@(-72) placeholder:@"-72"]];
		[specifiers addObject:[self gw_textNamed:@"目标阈值 (dBm)" key:@"intervalThreshold" def:@(-70) placeholder:@"-70"]];

		// 白名单从「手填逗号串」改成可点进去的管理页：右侧显示已加数量，
		// 进去能从扫描快照里直接勾选，也能手动输入。存的仍然是 whitelist 那个逗号串键，
		// 引擎侧读取逻辑一个字都不用改。
		PSSpecifier* whitelistLink = [PSSpecifier preferenceSpecifierNamed:@"优先白名单"
																   target:self
																	  set:NULL
																	  get:@selector(wifienhancer_whitelistSummary:)
																   detail:[WiFiEnhancerWhitelistController class]
																	 cell:PSLinkCell
																	 edit:nil];
		[whitelistLink setProperty:@"whitelist" forKey:@"key"];
		[specifiers addObject:whitelistLink];
		self.whitelistSpecifier = whitelistLink;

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

		// ---- 诊断与日志 ----
		// 出问题时要一眼能拿到证据：日志、崩溃文件、当前扫描快照。
		// 全部走本地文件，不联网、不上报。
		[specifiers addObject:[PSSpecifier preferenceSpecifierNamed:@"诊断与日志"
															target:self
															   set:NULL
															   get:NULL
															detail:nil
															  cell:PSGroupCell
															  edit:nil]];
		[self wifienhancer_addButton:@"运行自检（写日志）" action:@selector(wifienhancer_selfCheck:) to:specifiers];
		[self wifienhancer_addButton:@"立即扫描一次" action:@selector(wifienhancer_forceScanOnce:) to:specifiers];
		[self wifienhancer_addButton:@"查看运行日志" action:@selector(wifienhancer_showLog:) to:specifiers];
		[self wifienhancer_addButton:@"复制日志（发 AI 排障）" action:@selector(wifienhancer_copyLog:) to:specifiers];
		[self wifienhancer_addButton:@"复制崩溃日志（查安全模式）" action:@selector(wifienhancer_copyCrashReport:) to:specifiers];
		[self wifienhancer_addButton:@"分享崩溃文件（发 AI）" action:@selector(wifienhancer_shareCrashFile:) to:specifiers];
		[self wifienhancer_addButton:@"清空日志" action:@selector(wifienhancer_clearLog:) to:specifiers];

		spec = [PSSpecifier emptyGroupSpecifier];
		[spec setProperty:@"日志在 /var/mobile/Library/Logs/com.liush.wifienhancer.log；崩溃文件在 /var/mobile/Library/Logs/CrashReporter。"
				forKey:@"footerText"];
		[specifiers addObject:spec];

		// ---- 关于 ----
		[specifiers addObject:[PSSpecifier preferenceSpecifierNamed:@"关于"
															target:self
															   set:NULL
															   get:NULL
															detail:nil
															  cell:PSGroupCell
															  edit:nil]];
		[self wifienhancer_addButton:@"项目主页（GitHub）" action:@selector(wifienhancer_openProjectPage:) to:specifiers];

		spec = [PSSpecifier emptyGroupSpecifier];
		// v2.7.6：版本号跟 WiFiEnhancerVersion.h 走，不再手写死。
		// 上一版这里写死 2.7.0，日志已经是 2.7.5，面板还显示 2.7.0。
		NSString *footer = [NSString stringWithFormat:
			@"WiFi增强 %s · 基于 julioverne 开源项目 · iOS 16 rootless 适配：liush",
			WIFIENHANCER_VERSION];
		[spec setProperty:footer forKey:@"footerText"];
		[specifiers addObject:spec];

		_specifiers = [specifiers copy];
	}
	return _specifiers;
}

// 按钮项统一加进列表
- (void)wifienhancer_addButton:(NSString *)title action:(SEL)action to:(NSMutableArray *)items
{
	PSSpecifier *item = [PSSpecifier preferenceSpecifierNamed:title
													   target:self
														  set:NULL
														  get:NULL
													   detail:nil
														 cell:PSButtonCell
														 edit:nil];
	item.buttonAction = action;
	[items addObject:item];
}

// 白名单那行右侧的摘要：留空显示「未设置」，只有一两个时显示名字，多了显示数量。
- (id)wifienhancer_whitelistSummary:(PSSpecifier *)specifier
{
	NSString *raw = wifienhancer_readPreferences()[@"whitelist"];
	NSMutableArray<NSString *> *list = [NSMutableArray array];
	if ([raw isKindOfClass:[NSString class]]) {
		for (NSString *part in [raw componentsSeparatedByCharactersInSet:
				[NSCharacterSet characterSetWithCharactersInString:@",，;；\n"]]) {
			NSString *trimmed = [part stringByTrimmingCharactersInSet:
								 [NSCharacterSet whitespaceAndNewlineCharacterSet]];
			if (trimmed.length > 0) [list addObject:trimmed];
		}
	}
	if (list.count == 0) return @"未设置";
	if (list.count == 1) return list.firstObject;
	return [NSString stringWithFormat:@"%lu 个", (unsigned long)list.count];
}

- (void)viewWillAppear:(BOOL)animated
{
	[super viewWillAppear:animated];
	// 从白名单管理页返回后刷新右侧数量。
	if (self.whitelistSpecifier && [self respondsToSelector:@selector(reloadSpecifier:)]) {
		[self reloadSpecifier:self.whitelistSpecifier];
	}
}

- (void)wifienhancer_alert:(NSString *)title message:(NSString *)message
{
	UIAlertController *alert = [UIAlertController alertControllerWithTitle:title
																   message:message
															preferredStyle:UIAlertControllerStyleAlert];
	[alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
	[self presentViewController:alert animated:YES completion:nil];
}

- (void)wifienhancer_shareQR:(id)sender
{
	// v2.7.5：原来在 UI 线程同步 spawn helper，点“二维码”最长卡 8 秒（像没反应）。
	__weak typeof(self) weakSelf = self;
	[WiFiEnhancerQR wifienhancer_currentWiFiInfoAsync:^(NSDictionary *info) {
		NSString *ssid = info[@"ssid"];
		if (!ssid.length) return;
		NSString *pass = info[@"password"] ?: @"";
		NSInteger mode = [info[@"security"] integerValue];
		[WiFiEnhancerQR wifienhancer_presentForSSID:ssid
										  password:pass
									  securityMode:mode
											  host:weakSelf];
	}];
}

- (void)wifienhancer_selfCheck:(id)sender
{
	CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
		(__bridge CFStringRef)WiFiEnhancerSelfCheckNotification, NULL, NULL, true);
	[self wifienhancer_alert:@"已写入自检"
					 message:@"自检结果已写进运行日志，点「复制日志」发我即可。"];
}

- (void)wifienhancer_forceScanOnce:(id)sender
{
	CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
		(__bridge CFStringRef)WiFiEnhancerForceScanNotification, NULL, NULL, true);
	[self wifienhancer_alert:@"已发出扫描请求"
					 message:@"SpringBoard 收到后评估一次；未连接 WiFi 时插件会跳过扫描（此状态下扫描会触发安全模式），结果写入运行日志。"];
}

- (void)wifienhancer_showLog:(id)sender
{
	NSString *tail = [WiFiEnhancerLog wifienhancer_tailWithLines:60];
	if (tail.length == 0) {
		tail = @"暂无日志。请先确认「启用 WiFi增强」是打开的，再点「立即扫描一次」。";
	}
	[self wifienhancer_alert:@"运行日志" message:tail];
}

- (void)wifienhancer_copyLog:(id)sender
{
	NSString *tail = [WiFiEnhancerLog wifienhancer_tailWithLines:120];
	if (tail.length == 0) {
		tail = @"暂无日志。请先确认「启用 WiFi增强」是打开的，再点「立即扫描一次」。";
	}
	[UIPasteboard generalPasteboard].string = tail;
	[self wifienhancer_alert:@"已复制到剪贴板"
					 message:[NSString stringWithFormat:@"最近 120 行日志已复制（%lu 字符），直接粘贴发我排障。",
							  (unsigned long)tail.length]];
}

- (void)wifienhancer_copyCrashReport:(id)sender
{
	// 先本进程直接读；读不到（沙盒受限）就发通知让 SpringBoard 抓一份写盘，再等它写完。
	dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
		NSString *text = WiFiEnhancerCollectCrashReports();
		if (text.length == 0) {
			NSString *outPath = wifienhancer_crashReportOutputPath();
			[[NSFileManager defaultManager] removeItemAtPath:outPath error:NULL];
			CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
				(__bridge CFStringRef)WiFiEnhancerCrashReportNotification, NULL, NULL, true);
			for (int i = 0; i < 16 && text.length == 0; i++) {
				[NSThread sleepForTimeInterval:0.25];
				text = [NSString stringWithContentsOfFile:outPath
												 encoding:NSUTF8StringEncoding error:NULL];
			}
		}
		if (text.length == 0) {
			text = @"没抓到崩溃日志：近 7 天没有 .ips 文件，或两个进程都被沙盒拦住。\n"
				   @"兜底：用 Filza 打开 /var/mobile/Library/Logs/CrashReporter 手动拷 SpringBoard-*.ips。";
		}
		NSString *finalText = text;
		dispatch_async(dispatch_get_main_queue(), ^{
			[UIPasteboard generalPasteboard].string = finalText;
			[self wifienhancer_alert:@"已复制崩溃日志"
							 message:[NSString stringWithFormat:@"全量摘要 + SpringBoard/WiFi 优先全文已复制（%lu 字符），直接粘贴发我。安全模式排障就靠它。",
									  (unsigned long)finalText.length]];
		});
	});
}

- (void)wifienhancer_shareCrashFile:(id)sender
{
	// roothide 会隐藏 Filza 的 URL scheme，直开目录走不通；改在面板内弹清单 + 系统分享。
	NSArray<NSDictionary *> *files = WiFiEnhancerCrashFileList();
	if (files.count == 0) {
		[self wifienhancer_alert:@"没有崩溃文件"
						 message:@"崩溃目录里没有 .ips，或沙盒拦住了读取。"];
		return;
	}
	UIAlertController *pick = [UIAlertController alertControllerWithTitle:@"选一份崩溃日志分享"
		message:@"优先选 SpringBoard / WiFiFWTrap 开头的；分享到微信/隔空投送都行，发我读取即可。"
		preferredStyle:UIAlertControllerStyleActionSheet];
	NSFileManager *fm = [NSFileManager defaultManager];
	NSUInteger shown = 0;
	for (NSDictionary *f in files) {
		if (shown >= 10) break;
		NSString *name = f[@"name"];
		unsigned long long kb = [[fm attributesOfItemAtPath:f[@"path"] error:NULL][NSFileSize] unsignedLongLongValue] / 1024;
		NSString *title = [NSString stringWithFormat:@"%@（%llu KB）", name, kb];
		__block NSString *path = f[@"path"];
		[pick addAction:[UIAlertAction actionWithTitle:title style:UIAlertActionStyleDefault
											   handler:^(__unused UIAlertAction *a) {
			UIActivityViewController *vc = [[UIActivityViewController alloc]
				initWithActivityItems:@[[NSURL fileURLWithPath:path]] applicationActivities:nil];
			vc.popoverPresentationController.sourceView = self.view;
			[self presentViewController:vc animated:YES completion:nil];
		}]];
		shown++;
	}
	[pick addAction:[UIAlertAction actionWithTitle:[NSString stringWithFormat:@"共 %lu 份，只列最近 10 份", (unsigned long)files.count]
											style:UIAlertActionStyleCancel handler:nil]];
	pick.popoverPresentationController.sourceView = self.view;
	[self presentViewController:pick animated:YES completion:nil];
}

- (void)wifienhancer_clearLog:(id)sender
{
	[WiFiEnhancerLog wifienhancer_clear];
	[self wifienhancer_alert:@"日志已清空" message:nil];
}

- (void)wifienhancer_openProjectPage:(id)sender
{
	NSURL *url = [NSURL URLWithString:@WEN_PROJECT_URL];
	if (!url) return;
	[[UIApplication sharedApplication] openURL:url options:@{} completionHandler:^(BOOL success) {
		if (success) return;
		[UIPasteboard generalPasteboard].string = @WEN_PROJECT_URL;
		[self wifienhancer_alert:@"打不开链接" message:@"项目地址已复制到剪贴板，可以粘到浏览器。"];
	}];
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
