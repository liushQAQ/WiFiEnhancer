#import "WiFiEnhancerQR.h"
#import "WiFiEnhancerPaths.h"
#import <CoreImage/CoreImage.h>
#import <dlfcn.h>
#import <spawn.h>
#import <unistd.h>
#import <sys/wait.h>
#import <errno.h>

extern char **environ;

// v2.7.3：点击二维码时现场刷新当前 SSID —— spawn 包内 helper 的 `current` 命令，
// 由持 entitlement 的独立进程读真实连接网络并写 current_wifi.json。
// Preferences 进程自己不能碰 MobileWiFi（没 entitlement 会 SIGBUS），所以必须走 helper。
// 同步等待但设上限（8s），失败就保留上次缓存，绝不误清。
static void WENRefreshCurrentSSIDViaHelper(void)
{
	@try {
		NSString *binary = wifienhancer_helperBinaryPath();
		if (binary.length == 0 || ![[NSFileManager defaultManager] fileExistsAtPath:binary]) return;
		const char *path = [binary fileSystemRepresentation];
		const char *args[] = { path, "current", NULL };
		pid_t pid = -1;
		posix_spawn_file_actions_t actions;
		posix_spawn_file_actions_init(&actions);
		posix_spawn_file_actions_addopen(&actions, STDOUT_FILENO, "/dev/null", O_WRONLY, 0);
		posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0);
		int rc = posix_spawn(&pid, path, &actions, NULL, (char *const *)args, environ);
		posix_spawn_file_actions_destroy(&actions);
		if (rc != 0 || pid <= 0) return;
		int status = 0;
		for (NSInteger waited = 0; waited < 1500; waited += 100) {
			pid_t r = waitpid(pid, &status, WNOHANG);
			if (r == pid || (r < 0 && errno == ECHILD)) break;
			usleep(100 * 1000);
		}
	} @catch (NSException *e) {
	}
}

// ---- 当前已连接 WiFi 的读取：dlsym + 判空，Preferences / SpringBoard 通用 ----
// 不走 hook/WiFiEnhancer.xm 里那套「直接链 MobileWiFi」的 C 函数——那套在没
// entitlement 的 Preferences 进程里，manager 为 NULL 时继续解引用会崩，
// 已知网络页闪退就是这么来的。这里每一步都判空，拿不到就老老实实返回 nil。
typedef void *WENManagerRef;
typedef void *WENDeviceRef;
typedef void *WENNetworkRef;
typedef WENManagerRef (*WENCreateFn)(CFAllocatorRef, uint32_t);
typedef WENDeviceRef (*WENGetDeviceFn)(WENManagerRef);
typedef WENNetworkRef (*WENCurrentNetworkFn)(WENDeviceRef);
typedef CFStringRef (*WENSSIDFn)(WENNetworkRef);
typedef CFStringRef (*WENPasswordFn)(WENNetworkRef);
typedef CFTypeRef (*WENGetPropertyFn)(WENNetworkRef, CFStringRef);

// v2.5.0：当前网络名优先读引擎快照。SBWiFiManager 在 Preferences 进程里
// 拿不到 currentNetworkName（老总实测点了二维码提示「未连接」），而快照是
// SpringBoard 侧引擎每几秒写一次的 real 数据，只读 plist 最可靠、也不崩。
static NSString *WENCurrentSSID(void)
{
	// v2.7.2：优先读引擎每拍(5s)刷新的轻量 current_wifi.json。
	// 快照 snapshot.json 只在信号跌破阈值触发扫描时才写，信号好时长期停在旧 SSID，
	// 是设置面板二维码拿到旧 WiFi 的根因。这里每拍都更新，切网后一拍内即准。
	@try {
		NSString *cwPath = @"/var/mobile/Library/Caches/com.liush.wifienhancer/current_wifi.json";
		NSData *cwData = [NSData dataWithContentsOfFile:cwPath];
		if (cwData.length) {
			id cw = [NSJSONSerialization JSONObjectWithData:cwData options:0 error:NULL];
			if ([cw isKindOfClass:[NSDictionary class]]) {
				NSString *ssid = cw[@"ssid"];
				if ([ssid isKindOfClass:[NSString class]] && ssid.length) return ssid;
			}
		}
	} @catch (NSException *e) {
	}
	// 退路：老快照（信号跌破阈值扫过时才有，可能滞后）
	@try {
		NSString *snapPath = @"/var/mobile/Library/Caches/com.liush.wifienhancer/snapshot.json";
		NSData *data = [NSData dataWithContentsOfFile:snapPath];
		if (data.length) {
			NSError *err = nil;
			id json = [NSJSONSerialization JSONObjectWithData:data options:0 error:&err];
			if ([json isKindOfClass:[NSDictionary class]]) {
				NSDictionary *cur = json[@"current"];
				if ([cur isKindOfClass:[NSDictionary class]]) {
					NSString *ssid = cur[@"ssid"];
					if ([ssid isKindOfClass:[NSString class]] && ssid.length) return ssid;
				}
			}
		}
	} @catch (NSException *e) {
	}
	// 退路：SBWiFiManager 只读接口（部分系统/进程里仍可用）
	@try {
		id wifiManager = [NSClassFromString(@"SBWiFiManager") performSelector:@selector(sharedInstance)];
		if (wifiManager && [wifiManager respondsToSelector:@selector(currentNetworkName)]) {
			NSString *name = [wifiManager performSelector:@selector(currentNetworkName)];
			if ([name isKindOfClass:[NSString class]] && name.length) return name;
		}
	} @catch (NSException *e) {
	}
	return nil;
}

// v2.5.0：密码只读 helper dump 的缓存，Preferences 进程绝不碰 MobileWiFi 密码 API。
static NSString *WENPasswordForSSID(NSString *ssid)
{
	if (!ssid.length) return @"";
	@try {
		NSArray<NSString *> *paths = @[
			@"/var/mobile/Library/Application Support/com.liush.wifienhancer/known_passwords.plist",
			@"/var/mobile/Library/Caches/com.liush.wifienhancer/known_passwords.plist",  // v2.7.5 之前的旧位置
		];
		for (NSString *p in paths) {
			NSDictionary *cache = [NSDictionary dictionaryWithContentsOfFile:p];
			NSString *pass = cache[ssid];
			if ([pass isKindOfClass:[NSString class]]) return pass;
		}
	} @catch (NSException *e) {
	}
	return @"";
}

// 扫码串规范（iOS 相机、微信扫一扫、安卓相机都认这套）：
//   WIFI:T:WPA;S:<SSID>;P:<密码>;H:false;;
// SSID / 密码里的 \ ; , : " 必须反斜杠转义，否则扫码器会截断。
static NSString *WENQREscape(NSString *s)
{
	if (!s.length) return @"";
	NSMutableString *o = [NSMutableString stringWithCapacity:s.length + 8];
	for (NSUInteger i = 0; i < s.length; i++) {
		unichar c = [s characterAtIndex:i];
		if (c == '\\' || c == ';' || c == ',' || c == ':' || c == '"') {
			[o appendString:@"\\"];
		}
		[o appendFormat:@"%C", c];
	}
	return o;
}

@interface WiFiEnhancerQRViewController : UIViewController
@property (nonatomic, copy) NSString *ssid;
@property (nonatomic, copy) NSString *password;
@property (nonatomic) NSInteger securityMode;
@property (nonatomic, strong) UIImage *qrImage;
// v2.6.1：复制提示用视图内小 toast，不再碰 navigationItem.prompt（prompt 会撑高导航栏→sheet 跳动）。
@property (nonatomic, strong) UILabel *toastLabel;
@property (nonatomic, assign) NSUInteger toastToken;
@end

@implementation WiFiEnhancerQRViewController

- (void)viewDidLoad
{
	[super viewDidLoad];
	self.title = @"WiFi 二维码";
	self.view.backgroundColor = [UIColor systemGroupedBackgroundColor];
	self.navigationItem.leftBarButtonItem =
		[[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemDone
													 target:self
													 action:@selector(wen_done)];

	UIScrollView *scroll = [[UIScrollView alloc] initWithFrame:CGRectZero];
	scroll.translatesAutoresizingMaskIntoConstraints = NO;
	[self.view addSubview:scroll];

	UIStackView *stack = [[UIStackView alloc] initWithFrame:CGRectZero];
	stack.axis = UILayoutConstraintAxisVertical;
	stack.alignment = UIStackViewAlignmentCenter;
	stack.spacing = 14.0;
	stack.translatesAutoresizingMaskIntoConstraints = NO;
	[scroll addSubview:stack];

	UILabel *ssidLabel = [[UILabel alloc] initWithFrame:CGRectZero];
	ssidLabel.text = self.ssid;
	ssidLabel.font = [UIFont boldSystemFontOfSize:19.0];
	ssidLabel.textColor = [UIColor labelColor];
	ssidLabel.textAlignment = NSTextAlignmentCenter;
	ssidLabel.numberOfLines = 2;
	ssidLabel.translatesAutoresizingMaskIntoConstraints = NO;
	[stack addArrangedSubview:ssidLabel];
	[ssidLabel.widthAnchor constraintEqualToAnchor:stack.widthAnchor].active = YES;

	if (self.qrImage) {
		UIView *card = [[UIView alloc] initWithFrame:CGRectZero];
		card.backgroundColor = [UIColor whiteColor];
		card.layer.cornerRadius = 14.0;
		card.translatesAutoresizingMaskIntoConstraints = NO;
		[stack addArrangedSubview:card];

		UIImageView *iv = [[UIImageView alloc] initWithImage:self.qrImage];
		iv.translatesAutoresizingMaskIntoConstraints = NO;
		iv.contentMode = UIViewContentModeScaleAspectFit;
		[card addSubview:iv];

		[NSLayoutConstraint activateConstraints:@[
			[card.widthAnchor constraintEqualToConstant:264.0],
			[card.heightAnchor constraintEqualToConstant:264.0],
			[iv.centerXAnchor constraintEqualToAnchor:card.centerXAnchor],
			[iv.centerYAnchor constraintEqualToAnchor:card.centerYAnchor],
			[iv.widthAnchor constraintEqualToConstant:240.0],
			[iv.heightAnchor constraintEqualToConstant:240.0],
		]];

		UILabel *hint = [[UILabel alloc] initWithFrame:CGRectZero];
		hint.text = @"对方用「相机」或「扫一扫」扫描即可直接连上，不用再输密码。";
		hint.font = [UIFont systemFontOfSize:12.5];
		hint.textColor = [UIColor secondaryLabelColor];
		hint.textAlignment = NSTextAlignmentCenter;
		hint.numberOfLines = 0;
		hint.translatesAutoresizingMaskIntoConstraints = NO;
		[stack addArrangedSubview:hint];
		[hint.widthAnchor constraintEqualToAnchor:stack.widthAnchor].active = YES;

		if (self.password.length) {
			UILabel *pass = [[UILabel alloc] initWithFrame:CGRectZero];
			pass.text = [NSString stringWithFormat:@"密码：%@", self.password];
			pass.font = [UIFont monospacedSystemFontOfSize:13.5 weight:UIFontWeightRegular];
			pass.textColor = [UIColor labelColor];
			pass.textAlignment = NSTextAlignmentCenter;
			pass.numberOfLines = 0;
			pass.translatesAutoresizingMaskIntoConstraints = NO;
			[stack addArrangedSubview:pass];
			[pass.widthAnchor constraintEqualToAnchor:stack.widthAnchor].active = YES;
		}

		UIButton *copyBtn = [UIButton buttonWithType:UIButtonTypeSystem];
		[copyBtn setTitle:@"复制密码" forState:UIControlStateNormal];
		[copyBtn addTarget:self action:@selector(wen_copy) forControlEvents:UIControlEventTouchUpInside];
		[stack addArrangedSubview:copyBtn];

		UIButton *shareBtn = [UIButton buttonWithType:UIButtonTypeSystem];
		[shareBtn setTitle:@"分享二维码图片" forState:UIControlStateNormal];
		[shareBtn addTarget:self action:@selector(wen_share) forControlEvents:UIControlEventTouchUpInside];
		[stack addArrangedSubview:shareBtn];

		UILabel *warn = [[UILabel alloc] initWithFrame:CGRectZero];
		warn.text = @"二维码里是明文密码，只给信任的人扫。";
		warn.font = [UIFont systemFontOfSize:11.5];
		warn.textColor = [UIColor tertiaryLabelColor];
		warn.textAlignment = NSTextAlignmentCenter;
		warn.numberOfLines = 0;
		warn.translatesAutoresizingMaskIntoConstraints = NO;
		[stack addArrangedSubview:warn];
		[warn.widthAnchor constraintEqualToAnchor:stack.widthAnchor].active = YES;
	} else {
		UILabel *tip = [[UILabel alloc] initWithFrame:CGRectZero];
		tip.text = self.password.length
			? @"系统没有返回当前网络的加密类型，无法生成二维码。"
			: @"系统没有返回这个网络的密码（企业网 / 未保存 / 权限受限），二维码扫了也连不上，所以不生成。";
		tip.font = [UIFont systemFontOfSize:13.5];
		tip.textColor = [UIColor secondaryLabelColor];
		tip.textAlignment = NSTextAlignmentCenter;
		tip.numberOfLines = 0;
		tip.translatesAutoresizingMaskIntoConstraints = NO;
		[stack addArrangedSubview:tip];
		[tip.widthAnchor constraintEqualToAnchor:stack.widthAnchor].active = YES;
	}

	// v2.6.1：内容居中。stack 用 contentLayoutGuide（内容高度由子项撑开，不被 scroll.frame 挤压），
	// 固定一个最大宽度并让 centerX 对齐到 view —— 这样卡片和所有文字都在屏宽正中。
	[NSLayoutConstraint activateConstraints:@[
		[scroll.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor],
		[scroll.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
		[scroll.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
		[scroll.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],

		[stack.topAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.topAnchor constant:24.0],
		[stack.bottomAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.bottomAnchor constant:-24.0],
		[stack.leadingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.leadingAnchor constant:20.0],
		[stack.trailingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.trailingAnchor constant:-20.0],
		[stack.widthAnchor constraintLessThanOrEqualToConstant:340.0],
		[stack.centerXAnchor constraintEqualToAnchor:self.view.centerXAnchor],
	]];
}

- (void)wen_done
{
	[self dismissViewControllerAnimated:YES completion:nil];
}

- (void)wen_copy
{
	if (!self.password.length) return;
	[UIPasteboard generalPasteboard].string = self.password;

	// v2.6.1：原来用 navigationItem.prompt = @"已复制"，prompt 会撑高导航栏，
	// 整个 sheet 页面跟着跳动错位。改成视图内一个居中的小 toast，不影响任何布局。
	self.toastToken += 1;
	NSUInteger token = self.toastToken;
	if (!self.toastLabel) {
		UILabel *toast = [[UILabel alloc] initWithFrame:CGRectZero];
		toast.text = @"已复制密码";
		toast.font = [UIFont systemFontOfSize:13.0 weight:UIFontWeightMedium];
		toast.textColor = [UIColor whiteColor];
		toast.textAlignment = NSTextAlignmentCenter;
		toast.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.78];
		toast.layer.cornerRadius = 12.0;
		toast.clipsToBounds = YES;
		toast.translatesAutoresizingMaskIntoConstraints = NO;
		toast.alpha = 0.0;
		[self.view addSubview:toast];
		self.toastLabel = toast;
		[NSLayoutConstraint activateConstraints:@[
			[toast.centerXAnchor constraintEqualToAnchor:self.view.centerXAnchor],
			[toast.bottomAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.bottomAnchor constant:-40.0],
			[toast.widthAnchor constraintEqualToConstant:130.0],
			[toast.heightAnchor constraintEqualToConstant:34.0],
		]];
	}
	UILabel *toast = self.toastLabel;
	[UIView animateWithDuration:0.18 animations:^{ toast.alpha = 1.0; }];
	dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.3 * NSEC_PER_SEC)),
				   dispatch_get_main_queue(), ^{
		if (token == self.toastToken) {
			[UIView animateWithDuration:0.25 animations:^{ toast.alpha = 0.0; }];
		}
	});
}

- (void)wen_share
{
	if (!self.qrImage) return;
	UIActivityViewController *act =
		[[UIActivityViewController alloc] initWithActivityItems:@[ self.qrImage ]
										 applicationActivities:nil];
	UIPopoverPresentationController *pop = act.popoverPresentationController;
	if (pop) {
		pop.sourceView = self.view;
		pop.sourceRect = CGRectMake(CGRectGetMidX(self.view.bounds), CGRectGetMidY(self.view.bounds), 1, 1);
	}
	[self presentViewController:act animated:YES completion:nil];
}

@end

@implementation WiFiEnhancerQR

+ (NSDictionary *)wifienhancer_currentWiFiInfo
{
	// v2.7.3：点一次刷一次——先让 helper 现场读当前 SSID 写缓存，再读。
	// 取代 v2.7.2 的引擎心跳方案（老总明确不要心跳）。
	WENRefreshCurrentSSIDViaHelper();
	NSString *ssid = WENCurrentSSID();
	if (!ssid.length) return nil;

	// v2.5.0：全程只读磁盘缓存，Preferences 进程不再 dlopen MobileWiFi。
	// 根因：Preferences 没 wifi.manager-access，create/GetDevice 在 XPC 握手期
	// SIGBUS（信号级 @try 抓不住）——二维码按钮点了没反应/提示未连接就是它。
	// 密码由 helper（有 entitlement）dump 到 known_passwords.plist，这里只读。
	NSString *pass = WENPasswordForSSID(ssid);
	NSInteger security = 4;  // 默认 WPA，扫码串最通用；WEP/开放网络极少，且快照只给字符串描述
	return @{ @"ssid": ssid, @"password": pass, @"security": @(security) };
}

+ (void)wifienhancer_currentWiFiInfoAsync:(void (^)(NSDictionary *))completion
{
	// v2.7.5：扫码刷新要 spawn helper（最长等 1.5 秒），绝不能压在 UI 线程上。
	dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
		NSDictionary *info = [self wifienhancer_currentWiFiInfo];
		dispatch_async(dispatch_get_main_queue(), ^{
			if (completion) completion(info);
		});
	});
}

+ (NSString *)wifienhancer_passwordForSSID:(NSString *)ssid
{
	return WENPasswordForSSID(ssid);
}

+ (NSString *)wifienhancer_payloadForSSID:(NSString *)ssid
								 password:(NSString *)password
							 securityMode:(NSInteger)securityMode
{
	if (!ssid.length) return nil;
	// 与 hook 里的 kCWSecurity* 同一套值：0=none, 1=WEP, 6=DynamicWEP, 其余=WPA 系
	NSString *type = @"WPA";
	if (securityMode == 0) {
		type = @"nopass";
	} else if (securityMode == 1 || securityMode == 6) {
		type = @"WEP";
	}
	NSMutableString *s = [NSMutableString string];
	[s appendFormat:@"WIFI:T:%@;S:%@;", type, WENQREscape(ssid)];
	if (![type isEqualToString:@"nopass"] && password.length) {
		[s appendFormat:@"P:%@;", WENQREscape(password)];
	}
	[s appendString:@"H:false;;"];
	return s;
}

+ (UIImage *)wifienhancer_imageForPayload:(NSString *)payload size:(CGFloat)size
{
	if (!payload.length || size <= 0) return nil;
	NSData *data = [payload dataUsingEncoding:NSUTF8StringEncoding];
	if (!data.length) return nil;
	CIFilter *filter = [CIFilter filterWithName:@"CIQRCodeGenerator"];
	if (!filter) return nil;
	@try {
		[filter setValue:data forKey:@"inputMessage"];
		[filter setValue:@"M" forKey:@"inputCorrectionLevel"];
	} @catch (NSException *e) {
		return nil;
	}
	CIImage *ci = filter.outputImage;
	if (!ci) return nil;

	static CIContext *ctx = nil;
	static dispatch_once_t once;
	dispatch_once(&once, ^{
		ctx = [CIContext contextWithOptions:nil];
	});
	CGImageRef cg = [ctx createCGImage:ci fromRect:ci.extent];
	if (!cg) return nil;

	UIGraphicsImageRenderer *renderer =
		[[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(size, size)];
	UIImage *img = [renderer imageWithActions:^(UIGraphicsImageRendererContext *rc) {
		CGContextRef c = rc.CGContext;
		CGContextSetFillColorWithColor(c, [UIColor whiteColor].CGColor);
		CGContextFillRect(c, CGRectMake(0, 0, size, size));
		CGContextSetInterpolationQuality(c, kCGInterpolationNone);	// 不插值，模块边缘才锐利
		CGContextDrawImage(c, CGRectMake(0, 0, size, size), cg);
	}];
	CGImageRelease(cg);
	return img;
}

+ (void)wifienhancer_presentForSSID:(NSString *)ssid
						   password:(NSString *)password
					   securityMode:(NSInteger)securityMode
							   host:(UIViewController *)host
{
	@try {
		if (!host) return;
		if (!ssid.length) {
			UIAlertController *alert =
				[UIAlertController alertControllerWithTitle:@"没有可分享的网络"
													message:@"当前没有连上 WiFi，或系统还没返回网络名。"
											 preferredStyle:UIAlertControllerStyleAlert];
			[alert addAction:[UIAlertAction actionWithTitle:@"好"
													  style:UIAlertActionStyleCancel
													handler:nil]];
			[host presentViewController:alert animated:YES completion:nil];
			return;
		}
		WiFiEnhancerQRViewController *vc = [[WiFiEnhancerQRViewController alloc] init];
		vc.ssid = ssid;
		vc.password = password;
		vc.securityMode = securityMode;
		NSString *payload = [self wifienhancer_payloadForSSID:ssid
													 password:password
												 securityMode:securityMode];
		BOOL needPass = (securityMode != 0);
		if (!needPass || password.length) {
			vc.qrImage = [self wifienhancer_imageForPayload:payload size:240.0];
		}
		UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:vc];
		nav.modalPresentationStyle = UIModalPresentationAutomatic;
		[host presentViewController:nav animated:YES completion:nil];
	} @catch (NSException *e) {
	}
}

@end
