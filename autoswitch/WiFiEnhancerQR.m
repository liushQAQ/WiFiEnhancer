#import "WiFiEnhancerQR.h"
#import <CoreImage/CoreImage.h>
#import <dlfcn.h>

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

static NSString *WENCurrentSSID(void)
{
	// 系统 WiFi 页正在显示的当前网络名：UIApplication 的 SBWiFiManager 只读接口，
	// 不需要 wlan entitlement，Preferences 里也拿得到。作为第一优先。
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

static NSInteger WENSecurityModeForNetwork(WENNetworkRef network, WENGetPropertyFn getProp)
{
	@try {
		if (!network || !getProp) return 4;	// 默认按 WPA 处理（扫码串写 WPA 最通用）
		CFTypeRef wep = getProp(network, CFSTR("WEP"));
		BOOL isWEP = wep && CFGetTypeID(wep) == CFBooleanGetTypeID() && CFBooleanGetValue((CFBooleanRef)wep);
		if (isWEP) return 1;				// kCWSecurityWEP
		CFTypeRef sec = getProp(network, CFSTR("SecurityMode"));
		if (sec && CFGetTypeID(sec) == CFNumberGetTypeID()) {
			int m = 0;
			CFNumberGetValue((CFNumberRef)sec, kCFNumberIntType, &m);
			if (m > 0) return m;
		}
	} @catch (NSException *e) {
	}
	return 4;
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
	[stack addArrangedSubview:ssidLabel];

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
		[stack addArrangedSubview:hint];

		if (self.password.length) {
			UILabel *pass = [[UILabel alloc] initWithFrame:CGRectZero];
			pass.text = [NSString stringWithFormat:@"密码：%@", self.password];
			pass.font = [UIFont monospacedSystemFontOfSize:13.5 weight:UIFontWeightRegular];
			pass.textColor = [UIColor labelColor];
			pass.textAlignment = NSTextAlignmentCenter;
			pass.numberOfLines = 0;
			[stack addArrangedSubview:pass];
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
		[stack addArrangedSubview:warn];
	} else {
		UILabel *tip = [[UILabel alloc] initWithFrame:CGRectZero];
		tip.text = self.password.length
			? @"系统没有返回当前网络的加密类型，无法生成二维码。"
			: @"系统没有返回这个网络的密码（企业网 / 未保存 / 权限受限），二维码扫了也连不上，所以不生成。";
		tip.font = [UIFont systemFontOfSize:13.5];
		tip.textColor = [UIColor secondaryLabelColor];
		tip.textAlignment = NSTextAlignmentCenter;
		tip.numberOfLines = 0;
		[stack addArrangedSubview:tip];
	}

	[NSLayoutConstraint activateConstraints:@[
		[scroll.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor],
		[scroll.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
		[scroll.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
		[scroll.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],

		[stack.topAnchor constraintEqualToAnchor:scroll.topAnchor constant:24.0],
		[stack.bottomAnchor constraintEqualToAnchor:scroll.bottomAnchor constant:-24.0],
		[stack.leadingAnchor constraintEqualToAnchor:scroll.leadingAnchor constant:20.0],
		[stack.trailingAnchor constraintEqualToAnchor:scroll.trailingAnchor constant:-20.0],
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
	self.navigationItem.prompt = @"已复制";
	dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.2 * NSEC_PER_SEC)),
				   dispatch_get_main_queue(), ^{
		self.navigationItem.prompt = nil;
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
	NSString *ssid = WENCurrentSSID();
	if (!ssid.length) return nil;

	// 密码必须走 MobileWiFi（只有它读得到已保存网络密码），全程判空：
	void *handle = dlopen("/System/Library/PrivateFrameworks/MobileWiFi.framework/MobileWiFi", RTLD_NOW);
	if (!handle) {
		return @{ @"ssid": ssid, @"password": @"", @"security": @(4) };
	}
	@try {
		WENCreateFn create = (WENCreateFn)dlsym(handle, "WiFiManagerClientCreate");
		WENGetDeviceFn getDevice = (WENGetDeviceFn)dlsym(handle, "WiFiManagerClientGetDevice");
		WENCurrentNetworkFn current = (WENCurrentNetworkFn)dlsym(handle, "WiFiDeviceClientCopyCurrentNetwork");
		if (!current) current = (WENCurrentNetworkFn)dlsym(handle, "WiFiDeviceClientGetCurrentNetwork");
		WENSSIDFn getSSID = (WENSSIDFn)dlsym(handle, "WiFiNetworkGetSSID");
		WENPasswordFn copyPass = (WENPasswordFn)dlsym(handle, "WiFiNetworkCopyPassword");
		WENGetPropertyFn getProp = (WENGetPropertyFn)dlsym(handle, "WiFiNetworkGetProperty");

		WENManagerRef manager = create ? create(NULL, 0) : NULL;
		if (!manager) {
			return @{ @"ssid": ssid, @"password": @"", @"security": @(4) };
		}
		WENDeviceRef device = getDevice ? getDevice(manager) : NULL;
		WENNetworkRef network = (device && current) ? current(device) : NULL;
		NSString *pass = @"";
		NSInteger security = 4;
		if (network) {
			security = WENSecurityModeForNetwork(network, getProp);
			// 校验 MobileWiFi 报的当前网络名与 UI 一致，不一致就不拿它的密码（防止连错网络）
			CFStringRef mwSSID = getSSID ? getSSID(network) : NULL;
			if (mwSSID && CFGetTypeID(mwSSID) == CFStringGetTypeID()) {
				NSString *mwName = (__bridge NSString *)mwSSID;
				if ([mwName isEqualToString:ssid] && copyPass) {
					CFStringRef p = copyPass(network);
					if (p && CFGetTypeID(p) == CFStringGetTypeID() && CFStringGetLength(p) > 0) {
						pass = (__bridge NSString *)p;
					}
					// CopyPassword 是 Get 系还是 Copy 系不明确，不能贸然 CFRelease——
					// 判断网络页老代码就是没判空 + 乱释放才闪退的。宁可泄漏一个字符串，绝不崩。
				}
			}
		}
		return @{ @"ssid": ssid, @"password": pass, @"security": @(security) };
	} @catch (NSException *e) {
		return @{ @"ssid": ssid, @"password": @"", @"security": @(4) };
	}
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
