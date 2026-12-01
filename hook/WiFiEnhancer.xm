#import "WiFiEnhancer.h"
// 自动择优切换引擎（同一份 dylib 内，SpringBoard 侧运行）
#import "WiFiEnhancerConfig.h"
#import "WiFiEnhancerEngine.h"
// 协议代际探测失败时落一条诊断到日志，便于真机定位属性名（最多 3 条）
#import "WiFiEnhancerLog.h"
// WiFi 二维码分享（扫码直连）
#import "WiFiEnhancerQR.h"


#define NSLog1(...)

#define PLIST_PATH_Settings "/var/mobile/Library/Preferences/com.liush.wifienhancer.plist"
#define WEN_NOTIFY_SETTINGS "com.liush.wifienhancer/SettingsChanged"

static BOOL Enabled;
static BOOL showKnowNetworks;
static BOOL removeRSSILimit;
static BOOL showMacAddress;


static WiFiManagerRef wifiManager()
{
	static WiFiManagerRef manager;
	if(!manager) {
		manager = WiFiManagerClientCreate(kCFAllocatorDefault, 0);
	}
	return manager;
}

static CFArrayRef networksListArr()
{
	static time_t lastTime;
	static CFArrayRef networks;
	@try {
		if(networks && (([[NSDate date] timeIntervalSince1970]-lastTime) > 5) ) { // 5secs refetch timeout
			CFRelease(networks);
			networks = nil;
		}
		if(!networks) {
			// 关键判空：Preferences 进程没 wifi.manager-access 时 create 返回 NULL，
			// 拿 NULL 去 CopyNetworks 会 EXC_BAD_ACCESS（@try 抓不住）——已知网络页闪退根因。
			WiFiManagerRef manager = wifiManager();
			if(!manager) return NULL;
			lastTime = [[NSDate date] timeIntervalSince1970];
			networks = WiFiManagerClientCopyNetworks(manager);
		}
	} @catch(NSException* ex) {
		networks = nil;
	}
	return networks;
}

static NSString* getPassForNetworkName(NSString* networkName)
{
	NSString* passwordRet = nil;
	@try {
		if(networkName) {
			if(CFArrayRef networks = networksListArr()) {
				for(id networkNow in (__bridge NSArray*)networks) {
					if(CFStringRef name = WiFiNetworkGetSSID((__bridge WiFiNetworkRef)networkNow)) {
						if([(__bridge NSString*)name isEqualToString:networkName]) {
							CFStringRef pass = WiFiNetworkCopyPassword((__bridge WiFiNetworkRef)networkNow);
							if(pass && CFGetTypeID(pass) == CFStringGetTypeID()) {
								// 用 ARC 桥接接管所有权，不手动 CFRelease——
								// CopyPassword 在部分 iOS 是 Get 系（+0），手动释放会崩。
								passwordRet = CFBridgingRelease(CFRetain(pass));
							}
							break;
						}
					}					
				}
			}
		}
	} @catch(NSException* ex) {
	}
	return passwordRet;
}

static NSString* getPassForNetworkAtIndex(int Index)
{
	NSString* passwordRet = nil;
	@try {
		if(CFArrayRef networks = networksListArr()) {
			NSArray *list = (__bridge NSArray *)networks;
			if(Index >= 0 && Index < (int)list.count) {
				CFStringRef pass = WiFiNetworkCopyPassword((__bridge WiFiNetworkRef)list[Index]);
				if(pass && CFGetTypeID(pass) == CFStringGetTypeID()) {
					passwordRet = CFBridgingRelease(CFRetain(pass));
				}
			}
		}
	} @catch(NSException* ex) {
	}
	return passwordRet;
}

static NSString* stringForSecurityMode(int securityMode)
{
	switch(securityMode)
	{
		case kCWSecurityNone:
			return nil;
		case kCWSecurityWEP:
			return @"WEP";
		case kCWSecurityWPAPersonal:
			return @"WPA-PSK";
		case kCWSecurityWPAPersonalMixed:
			return @"WPA-PSK/Mix";
		case kCWSecurityWPA2Personal:
			return @"WPA2-PSK";
		case kCWSecurityPersonal:
			return @"PSK";
		case kCWSecurityDynamicWEP:
			return @"WEP/Dync";
		case kCWSecurityWPAEnterprise:
			return @"WPA";
		case kCWSecurityWPAEnterpriseMixed:
			return @"WPA/Mix";
		case kCWSecurityWPA2Enterprise:
			return @"WPA2";
	case kCWSecurityEnterprise:
		return @"WPA";
	}
	return nil;
}

// ---- iOS 16 适配层 ----
// 原版直接 object_getIvar(self, class_getInstanceVariable(cls, "_signalImageView"))：
//  iOS 16 的 WFNetworkListCell 私有 ivar 可能改名/不存在，class_getInstanceVariable 返回
//  NULL 时 object_getIvar 会直接崩。这里改为「多候选名 + 判空 + 异常兜底」。
static id WENIVarValue(id obj, NSArray *names)
{
	@try {
		if (!obj) return nil;
		Class cls = [obj class];
		for (NSString *n in names) {
			Ivar iv = class_getInstanceVariable(cls, n.UTF8String);
			if (iv) {
				id v = object_getIvar(obj, iv);
				if (v) return v;
			}
		}
	} @catch (NSException *e) {
	}
	return nil;
}

static NSString* WENFormatRssi(WFNetworkScanRecord *net)
{
	@try {
		return [NSString stringWithFormat:@"%lld dBm", (long long)[net rssi]];
	} @catch (NSException *e) {
		return nil;
	}
}

// 副标题专用短加密名：原始名（WPA-PSK/Mix、WPA2-PSK…）太长，一行放不下。
static NSString* WENShortSecurity(int mode)
{
	switch(mode)
	{
		case kCWSecurityNone:				return nil;
		case kCWSecurityWEP:				return @"WEP";
		case kCWSecurityDynamicWEP:			return @"WEP";
		case kCWSecurityWPAPersonal:		return @"WPA";
		case kCWSecurityWPAPersonalMixed:	return @"WPA/WPA2";
		case kCWSecurityWPA2Personal:		return @"WPA2";
		case kCWSecurityPersonal:			return @"WPA2";
		case kCWSecurityWPAEnterprise:		return @"WPA-Ent";
		case kCWSecurityWPAEnterpriseMixed:	return @"WPA/WPA2";
		case kCWSecurityWPA2Enterprise:		return @"WPA2-Ent";
		case kCWSecurityEnterprise:			return @"WPA2-Ent";
	}
	return nil;
}

// 频段判定：按信道号，不看 SSID 名字（SSID 里带 "5G" 的 2.4G 热点很常见）。
// ch 1~14 = 2.4G；15~177 = 5G；更高留给 6E。
static NSString* WENBandString(WFNetworkScanRecord *net)
{
	@try {
		NSNumber *ch = [net channel];
		if (!ch) return nil;
		NSInteger c = [ch integerValue];
		if (c >= 1 && c <= 14) return @"2.4G";
		if (c > 14 && c <= 177) return @"5G";
		if (c > 177) return @"6G";
	} @catch (NSException *e) {
	}
	return nil;
}

// ---- 协议代际（WiFi4 / WiFi5 / WiFi6）----
// 只看真实能力位，不看 SSID 名字、不按频段猜：
//   802.11n  = HT  Capabilities，IE 45
//   802.11ac = VHT Capabilities，IE 191
//   802.11ax = HE  Capabilities，扩展 IE 255/35
// 数据来源按可靠性依次尝试：ieData（方法/KVC）→ attributes 里的原始 IE → phyMode 能力位。
// 全都拿不到就返回 nil，宁可不显示也不瞎猜。
static BOOL WENParseIEList(const uint8_t *p, NSUInteger n, NSUInteger start,
						   BOOL *outHT, BOOL *outVHT, BOOL *outHE)
{
	NSUInteger i = start;
	while (i + 2 <= n) {
		uint8_t eid = p[i];
		uint8_t len = p[i + 1];
		if (i + 2 + (NSUInteger)len > n) return NO;	// 长度越界 → 这段不是合法 IE 链
		const uint8_t *body = p + i + 2;
		if (eid == 45) {								// HT Capabilities
			*outHT = YES;
		} else if (eid == 191) {						// VHT Capabilities
			*outVHT = YES;
		} else if (eid == 255 && len >= 1 && body[0] == 35) {	// HE Capabilities
			*outHE = YES;
		}
		i += 2 + (NSUInteger)len;
	}
	return (i == n);
}

static void WENScanIEs(NSData *data, BOOL *ht, BOOL *vht, BOOL *he)
{
	if (![data isKindOfClass:[NSData class]] || data.length < 4) return;
	const uint8_t *p = (const uint8_t *)data.bytes;
	NSUInteger n = data.length;
	BOOL a = NO, b = NO, c = NO;
	if (WENParseIEList(p, n, 0, &a, &b, &c)) {
		*ht = *ht || a; *vht = *vht || b; *he = *he || c;
		return;
	}
	// 部分系统给的是整段 beacon 帧体：跳过 8(时间戳)+2(信标间隔)+2(能力) 再解析
	a = b = c = NO;
	if (WENParseIEList(p, n, 12, &a, &b, &c)) {
		*ht = *ht || a; *vht = *vht || b; *he = *he || c;
	}
}

// Apple80211 的 PHYMode 是能力位掩码：A=1 B=2 G=4 N=8 AC=16 AX=32
// 最后一道兜底：从 MobileWiFi 里按 BSSID 找那条「已保存网络」读 PHYMode。
// dlsym 动态取符号——符号不存在也不会让链接失败（老 SDK 头里没这个声明）。
static NSInteger WENPhyModeFromSavedNetwork(NSString *bssid)
{
	if (!bssid.length) return -1;
	static CFTypeRef (*getProp)(WiFiNetworkRef, CFStringRef) = NULL;
	static BOOL resolved = NO;
	if (!resolved) {
		resolved = YES;
		getProp = (CFTypeRef (*)(WiFiNetworkRef, CFStringRef))dlsym(RTLD_DEFAULT, "WiFiNetworkGetProperty");
	}
	if (!getProp) return -1;
	NSInteger mode = -1;
	@try {
		CFArrayRef nets = networksListArr();
		if (!nets) return -1;
		for (id obj in (__bridge NSArray *)nets) {
			CFTypeRef bRef = getProp((__bridge WiFiNetworkRef)obj, CFSTR("BSSID"));
			if (!bRef) continue;						// Get 语义返回 +0，不释放
			NSString *sb = [NSString stringWithString:(__bridge NSString *)bRef];
			if (![sb caseInsensitiveCompare:bssid]) {
				CFTypeRef pRef = getProp((__bridge WiFiNetworkRef)obj, CFSTR("PHYMode"));
				if (!pRef) pRef = getProp((__bridge WiFiNetworkRef)obj, CFSTR("PhyMode"));
				if (pRef && CFGetTypeID(pRef) == CFNumberGetTypeID()) {
					CFNumberGetValue((CFNumberRef)pRef, kCFNumberNSIntegerType, &mode);
				}
				break;
			}
		}
	} @catch (NSException *e) {
	}
	return mode;
}

// 探测失败时的一次性诊断：把「类名 / 候选属性有没有、是什么类型 / attributes 的 key 列表 /
// 类里跟代际有关的方法名」写进日志。最多 3 条，不影响滚动性能。
static NSString* WENProbeMethods(id obj)
{
	NSMutableArray *out = [NSMutableArray array];
	@try {
		unsigned int n = 0;
		Method *ms = class_copyMethodList([obj class], &n);
		for (unsigned i = 0; i < n && out.count < 80; i++) {
			NSString *nm = NSStringFromSelector(method_getName(ms[i]));
			NSString *low = nm.lowercaseString;
			if ([low containsString:@"ie"] || [low containsString:@"mode"] || [low containsString:@"proto"] ||
				[low containsString:@"phy"] || [low containsString:@"cap"] || [low containsString:@"gener"] ||
				[low containsString:@"type"]) {
				[out addObject:nm];
			}
		}
		if (ms) free(ms);
	} @catch (NSException *e) {
	}
	return [out componentsJoinedByString:@","];
}

static void WENDiagScanRecord(WFNetworkScanRecord *net)
{
	static NSInteger fired = 0;
	if (fired >= 3 || !net) return;
	fired++;
	@try {
		NSMutableString *s = [NSMutableString stringWithFormat:@"[diag] 协议探测未命中 class=%@ ssid=%@ bssid=%@ ch=%@",
							  NSStringFromClass([net class]), net.ssid, net.bssid, [net channel]];
		NSArray *sels = @[@"ieData", @"phyMode", @"rawScanResult", @"supportedPHYModes", @"ie",
						  @"informationElementData", @"protocol", @"networkType", @"wifiNetwork"];
		for (NSString *sn in sels) {
			BOOL has = [net respondsToSelector:NSSelectorFromString(sn)];
			NSString *desc = @"-";
			if (has) {
				id v = nil;
				@try {
					v = [net valueForKey:sn];
				} @catch (NSException *e) {
				}
				if ([v isKindOfClass:[NSData class]]) {
					desc = [NSString stringWithFormat:@"NSData(%lu)", (unsigned long)[(NSData *)v length]];
				} else {
					desc = v ? NSStringFromClass([v class]) : @"nil";
				}
			}
			[s appendFormat:@" | %@=%@", sn, desc];
		}
		NSDictionary *attr = nil;
		@try {
			attr = [net attributes];
		} @catch (NSException *e) {
		}
		if ([attr isKindOfClass:[NSDictionary class]] && attr.count) {
			[s appendFormat:@" || attrKeys=%@", [[attr allKeys] componentsJoinedByString:@","]];
		}
		[s appendFormat:@" || methods=%@", WENProbeMethods(net)];
		[WiFiEnhancerLog wifienhancer_log:@"%@", s];
	} @catch (NSException *e) {
	}
}

static NSString* WENGenerationCompute(WFNetworkScanRecord *net)
{
	@try {
		if (!net) return nil;
		BOOL ht = NO, vht = NO, he = NO;

		id ie = nil;
		@try {
			if ([net respondsToSelector:@selector(ieData)]) {
				ie = [net performSelector:@selector(ieData)];
			}
		} @catch (NSException *e) {
		}
		if (![ie isKindOfClass:[NSData class]]) {
			@try {
				ie = [net valueForKey:@"ieData"];
			} @catch (NSException *e) {
			}
		}
		if (![ie isKindOfClass:[NSData class]]) {
			@try {
				id attr = [net attributes];
				if ([attr isKindOfClass:[NSDictionary class]]) {
					ie = attr[@"ieData"] ?: attr[@"IE"] ?: attr[@"ie"];
					if (![ie isKindOfClass:[NSData class]]) {
						ie = attr[@"rawScanResult"];
					}
				}
			} @catch (NSException *e) {
			}
		}
		if ([ie isKindOfClass:[NSData class]]) {
			WENScanIEs((NSData *)ie, &ht, &vht, &he);
		}

		if (!he && !vht && !ht) {
			// 拿不到 IE 时再看 PHYMode 能力位（只有真是位掩码才会命中，纯枚举不会误判）
			id pm = nil;
			@try {
				pm = [net valueForKey:@"phyMode"];
			} @catch (NSException *e) {
			}
			if ([pm isKindOfClass:[NSString class]]) {
				NSString *s = [(NSString *)pm lowercaseString];
				if ([s containsString:@"ax"] || [s containsString:@"wifi6"]) he = YES;
				else if ([s containsString:@"ac"] || [s containsString:@"wifi5"]) vht = YES;
				else if ([s containsString:@"n"]) ht = YES;
			} else if ([pm isKindOfClass:[NSNumber class]]) {
				NSInteger m = [pm integerValue];
				if (m & 32) he = YES;
				else if (m & 16) vht = YES;
				else if (m & 8) ht = YES;
			}

			if (!he && !vht && !ht) {
				NSString *bssid = nil;
				@try {
					bssid = net.bssid;
				} @catch (NSException *e) {
				}
				NSInteger m2 = WENPhyModeFromSavedNetwork(bssid);
				if (m2 >= 0) {
					if (m2 & 32) he = YES;
					else if (m2 & 16) vht = YES;
					else if (m2 & 8) ht = YES;
				}
			}
		}

		if (he) {
			// 6GHz 上的 HE 就是 WiFi 6E
			NSNumber *ch = nil;
			@try {
				ch = [net channel];
			} @catch (NSException *e) {
			}
			if ([ch isKindOfClass:[NSNumber class]] && [ch integerValue] > 177) return @"WiFi6E";
			return @"WiFi6";
		}
		if (vht) return @"WiFi5";
		if (ht) return @"WiFi4";
	} @catch (NSException *e) {
	}
	WENDiagScanRecord(net);
	return nil;
}

// 结果按扫描记录对象缓存一次（layoutSubviews 每帧都会调，IE 解析不必重复做）；
// 协议能力不会变，缓存安全。查不到记录 NSNull，避免每帧反复去翻已保存网络。
static NSString* WENGenerationString(WFNetworkScanRecord *net)
{
	if (!net) return nil;
	static void *kGenCacheKey = &kGenCacheKey;
	id cached = nil;
	@try {
		cached = objc_getAssociatedObject(net, kGenCacheKey);
	} @catch (NSException *e) {
	}
	if (cached) {
		return (cached == [NSNull null]) ? nil : (NSString *)cached;
	}
	NSString *result = WENGenerationCompute(net);
	@try {
		objc_setAssociatedObject(net, kGenCacheKey, result ?: [NSNull null], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
	} @catch (NSException *e) {
	}
	return result;
}

// 拼一行详情：-95dBm·Ch2·WPA2·74:7D:24:C0:01:2B（BSSID 受开关控制）
// 全部用无空格分隔符，是因为副标题可用宽度只有 210~240pt；
// 带空格时「-95 dBm · Ch 2 · WPA/Mix · BSSID」会超出并被折成两行。
// 长度还有硬上限：超过 32 字符先砍加密名（锁图标已表达加密），
// 这样即使系统标签不支持自动缩字号，也绝不会折行撑宽。
static NSString* WENDetailString(WFNetworkScanRecord *net, NSString *rssiStr, BOOL withMac)
{
	@try {
		NSMutableArray *parts = [NSMutableArray array];
		if (rssiStr.length) {
			[parts addObject:[rssiStr stringByReplacingOccurrencesOfString:@" " withString:@""]];
		}
		@try {
			NSNumber *ch = [net channel];
			if (ch) [parts addObject:[NSString stringWithFormat:@"Ch%@", ch]];
		} @catch (NSException *e) {
		}
		NSString *sec = WENShortSecurity((int)[net securityMode]);
		if (sec.length) [parts addObject:sec];
		if (withMac) {
			NSString *bssid = nil;
			@try {
				bssid = net.bssid;
			} @catch (NSException *e) {
			}
			if (bssid.length) [parts addObject:[bssid uppercaseString]];
		}
		NSString *line = [parts componentsJoinedByString:@"·"];
		if (line.length > 32 && sec.length) {
			[parts removeObject:sec];
			line = [parts componentsJoinedByString:@"·"];
		}
		return line;
	} @catch (NSException *e) {
		return nil;
	}
}

%group iOS10

%hook APTableCell
%property (nonatomic, retain) id labelRssi;
%property (nonatomic, retain) id labelCan;
%property (nonatomic, retain) id labelSec;
-(void)__layoutNetwork
{
	%orig;
	
	@try {
		if(UIView* tabVi = [self.contentView viewWithTag:4455]) {
			[tabVi removeFromSuperview];
		}
		if(UIView* tabVi = [self.contentView viewWithTag:4456]) {
			[tabVi removeFromSuperview];
		}
		if(UIView* tabVi = [self.contentView viewWithTag:4457]) {
			[tabVi removeFromSuperview];
		}
		if(Enabled&&self.network) {
			
			[self setDetailText:showMacAddress?/*[self.network ip].length>0?[self.network ip]:*/[self.network BSSID]:@""];
			
			UIImageView* _barsView = (UIImageView *)object_getIvar(self, class_getInstanceVariable([self class], "_barsView"));
			UIImageView* _lockView = (UIImageView *)object_getIvar(self, class_getInstanceVariable([self class], "_lockView"));
			
			if(_lockView) {
				if(!self.labelSec) {
					self.labelSec = [[UILabel alloc] init];
					self.labelSec.tag = 4455;
				}
				self.labelSec.center = _lockView.center;
				self.labelSec.frame = CGRectMake(self.labelSec.frame.origin.x, self.labelSec.frame.origin.y + self.labelSec.frame.size.height + 3, 30, 8);
				[self.labelSec setText:stringForSecurityMode([self.network securityMode])];
				[self.labelSec setBackgroundColor:[UIColor clearColor]];
				[self.labelSec setNumberOfLines:0];
				self.labelSec.font = [UIFont systemFontOfSize:7];
				self.labelSec.textAlignment = NSTextAlignmentCenter;
				self.labelSec.adjustsFontSizeToFitWidth = YES;
				[self.contentView addSubview:self.labelSec];
			}
			
			if(_barsView) {
				if(!self.labelRssi) {
					self.labelRssi = [[UILabel alloc] init];
					self.labelRssi.tag = 4456;
				}
				self.labelRssi.center = _barsView.center;
				self.labelRssi.frame = CGRectMake(self.labelRssi.frame.origin.x, self.labelRssi.frame.origin.y + (self.labelRssi.frame.size.height - 3), 20, 8);
				NSString* rssiSignal = nil;
				@try {
					rssiSignal = [[self.network dictionary][@"wifi--setup"][@"RSSI"] stringValue];
				} @catch(NSException* ex) {
					
				}
				[self.labelRssi setText:rssiSignal];
				[self.labelRssi setBackgroundColor:[UIColor clearColor]];
				[self.labelRssi setNumberOfLines:0];
				self.labelRssi.font = [UIFont systemFontOfSize:7];
				self.labelRssi.textAlignment = NSTextAlignmentCenter;
				self.labelRssi.adjustsFontSizeToFitWidth = YES;
				[self.contentView addSubview:self.labelRssi];
				
				if(!self.labelCan) {
					self.labelCan = [[UILabel alloc] init];
					self.labelCan.tag = 4457;
				}
				self.labelCan.center = _barsView.center;
				self.labelCan.frame = CGRectMake(self.labelCan.frame.origin.x, self.labelCan.frame.origin.y - (_barsView.frame.size.height + 5), 32, 8);
				NSString* canNumber = nil;
				@try {
					canNumber = [[self.network dictionary][@"wifi--setup"][@"CHANNEL"] stringValue];
					if(canNumber) {
						canNumber = [NSString stringWithFormat:@"Ch: %@", canNumber];
					}
				} @catch(NSException* ex) {
					
				}
				[self.labelCan setText:canNumber];
				[self.labelCan setBackgroundColor:[UIColor clearColor]];
				[self.labelCan setNumberOfLines:0];
				self.labelCan.font = [UIFont systemFontOfSize:7];
				self.labelCan.textAlignment = NSTextAlignmentCenter;
				self.labelCan.adjustsFontSizeToFitWidth = YES;
				[self.contentView addSubview:self.labelCan];
			}
		}
	} @catch(NSException* ex) {
	}
}
%end

%hook APNetworksController
- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath
{
	UITableViewCell* cell = %orig;
	@try {
		if(cell) {
			
			PSSpecifier* powerWIFI = (PSSpecifier *)object_getIvar(self, class_getInstanceVariable([self class], "_powerSpecifier"));
			
			if(indexPath == [self indexPathForSpecifier:powerWIFI]) {			
				cell.detailTextLabel.text = nil;
				PSSpecifier* currentNetwork = (PSSpecifier *)object_getIvar(self, class_getInstanceVariable([self class], "_currentNetworkSpecifier"));
				if(currentNetwork) {
					if(NSDictionary* userInfoNet = [currentNetwork userInfo]) {
						if(WiFiNetwork* network = userInfoNet[@"wifi-network"]) {
							cell.detailTextLabel.text = [network ip].length>0?[network ip]:nil;
						}
					}
				}
			}
		}
	} @catch(NSException* ex) {
	}
	return cell;	
}
%new
- (void)WiFiEnhancerFixWiFiManager
{
	@try {
		static __strong UIRefreshControl *refreshControl;
		if(!refreshControl) {
			refreshControl = [[UIRefreshControl alloc] init];
			[refreshControl addTarget:self action:@selector(refreshScan:) forControlEvents:UIControlEventValueChanged];
			refreshControl.tag = 8654;
		}	
		if(UITableView* tableV = (UITableView *)object_getIvar(self, class_getInstanceVariable([self class], "_table"))) {
			if(UIView* rem = [tableV viewWithTag:8654]) {
				[rem removeFromSuperview];
			}
			[tableV addSubview:refreshControl];
		}
		if(id _manager = (id)object_getIvar(self, class_getInstanceVariable([self class], "_manager"))) {
			MSHookIvar<int>(_manager, "_rssiThreshold") = Enabled&&removeRSSILimit?(-1000):(-80);
			MSHookIvar<BOOL>(_manager, "_showKnownNetworksUI") = Enabled&&showKnowNetworks?YES:NO;
		}
	} @catch(NSException* ex) {
	}
}
%new
- (void)refreshScan:(UIRefreshControl *)refresh
{
	[self stopScanning];
	[self scanForNetworks:nil];
	[refresh endRefreshing];
}
- (void)scanForNetworks:(id)arg1
{
	[self WiFiEnhancerFixWiFiManager];
	%orig;
}
- (void)viewWillAppear:(BOOL)arg1
{
	%orig;
	[self WiFiEnhancerFixWiFiManager];
	[self reloadSpecifiers];
}
- (void)viewDidLayoutSubviews
{
	%orig;
	if(UITableView* tableV = (UITableView *)object_getIvar(self, class_getInstanceVariable([self class], "_table"))) {
		[tableV reloadData];
	}
}
%end

%hook APKnownNetworksController
- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath
{
	UITableViewCell* cell = %orig;
	cell.detailTextLabel.text = getPassForNetworkAtIndex(indexPath.row)?:@"";
	return cell;	
}
%new
- (BOOL)tableView:(UITableView *)tableView shouldShowMenuForRowAtIndexPath:(NSIndexPath *)indexPath
{
    return YES;
}
%new
- (BOOL)tableView:(UITableView *)tableView canPerformAction:(SEL)action forRowAtIndexPath:(NSIndexPath *)indexPath withSender:(id)sender
{
    return (action == @selector(copy:));
}
%new
- (void)tableView:(UITableView *)tableView performAction:(SEL)action forRowAtIndexPath:(NSIndexPath *)indexPath withSender:(id)sender
{
    if(action == @selector(copy:)) {
		@try {
			UITableViewCell *cell = [tableView cellForRowAtIndexPath:indexPath];
			if(cell) {
				[[UIPasteboard generalPasteboard] setString:cell.detailTextLabel.text];
			}
		} @catch(NSException* ex) {
		}
    }
}	
%end

%end // end Group iOS10



%group iOS11



static NSArray* networksList;
static WFNetworkScanRecord* currNetwork;

static WFNetworkScanRecord* networkForName(NSString* name)
{
	@try {
		if(networksList) {
			for(WFNetworkScanRecord* netNow in networksList) {
				if(netNow.ssid && [netNow.ssid isEqualToString:name]) {
					return netNow;
				}
			}
		}
		if(currNetwork) {
			if(currNetwork.ssid && [currNetwork.ssid isEqualToString:name]) {
				return currNetwork;
			}
		}
	} @catch(NSException* ex) {
	}
	return nil;
}

%hook WFNetworkListCell
%property (nonatomic, retain) id network;
- (void)layoutSubviews
{
	@try {
		// iOS 16 不一定还有 title 属性，方法不存在时直接调用会崩，先探再取。
		NSString *gwCellTitle = nil;
		@try {
			if ([self respondsToSelector:@selector(title)]) gwCellTitle = [self title];
		} @catch (__unused NSException *e) {
		}
		if (!gwCellTitle.length) gwCellTitle = self.textLabel.text;
		self.network = networkForName(gwCellTitle);

		// v1.0.2：图标区域不再叠加任何小字。
		// 旧版把 dBm 叠在信号图标下、信道叠在信号图标上、加密叠在锁图标下，
		// iOS 16 的 cell 内部布局和 iOS 11 不同，硬编码偏移对不上，
		// 结果小字压住原生图标，同时和副标题里的同一份数据重复显示两次。
		// 这里统一清理：把以前加过的小标签摘掉，信息只保留在副标题一处。
		UIImageView* _barsView = (UIImageView *)WENIVarValue(self, @[@"_signalImageView", @"_barsImageView", @"_signalView", @"_wifiImageView"]);
		UIImageView* _lockView = (UIImageView *)WENIVarValue(self, @[@"_lockImageView", @"_lockView", @"_secureImageView", @"_lockIconView"]);
		NSArray *hosts = @[ _barsView ?: (id)[NSNull null], _lockView ?: (id)[NSNull null] ];
		for (id host in hosts) {
			if ([host isKindOfClass:[UIView class]]) {
				for (NSInteger t = 4455; t <= 4457; t++) {
					UIView *old = [(UIView *)host viewWithTag:t];
					if (old) [old removeFromSuperview];
				}
			}
		}
	} @catch (NSException* ex) {
	}

	%orig;

	// 副标题 + 频段标签都放在 %orig 之后写：系统自己的 layoutSubviews 会重设这些标签，
	// 先写会被覆盖掉。这里每帧重算一次，且是「覆盖」不是「追加」，
	// 不会出现文案越滚越长。
	@try {
		if (Enabled && self.network) {
			NSString *detail = WENDetailString(self.network, WENFormatRssi(self.network), showMacAddress);
			if (detail.length && [self respondsToSelector:@selector(setSubtitle:)]) {
				[self setSubtitle:detail];

				// 强制单行 + 超长自动缩字号：内容再长也不会折成第二行把行高撑开。
				UILabel *sub = nil;
				@try {
					if ([self respondsToSelector:@selector(detailTextLabel)]) sub = self.detailTextLabel;
				} @catch (__unused NSException *e) {
				}
				if (!sub) sub = (UILabel *)WENIVarValue(self, @[@"_subtitleLabel", @"_detailLabel", @"_subtitle", @"_statusLabel"]);
				if ([sub isKindOfClass:[UILabel class]]) {
					sub.numberOfLines = 1;
					sub.lineBreakMode = NSLineBreakByTruncatingTail;
					sub.adjustsFontSizeToFitWidth = YES;
					sub.minimumScaleFactor = 0.7;
				}
			}

			// 图标区两行小字：上方协议代际（WiFi4/5/6/6E），下方频段（2.4G/5G/6G）。
			// 坐标都是从图标「真实 frame」换算到 contentView 系得到的，不是 iOS11 那套
			// 硬编码偏移——所以不会压到原生图标上；上下都做边界夹紧，翻不出去也绝不重叠。
			// 全表只在这两处显示，副标题里不重复。
			UIImageView *bar = (UIImageView *)WENIVarValue(self, @[@"_signalImageView", @"_barsImageView", @"_signalView", @"_wifiImageView"]);
			NSString *bandText = WENBandString(self.network);
			NSString *genText = WENGenerationString(self.network);
			UILabel *band = (UILabel *)[self.contentView viewWithTag:4460];
			UILabel *gen = (UILabel *)[self.contentView viewWithTag:4461];
			if (bar && bar.superview && (bandText.length || genText.length)) {
				CGRect iconRect = [bar convertRect:bar.bounds toView:self.contentView];
				CGFloat bh = 8.0, gap = 1.5;
				CGFloat limit = CGRectGetHeight(self.contentView.bounds) - 1.0;

				if (bandText.length) {
					if (!band) {
						band = [[UILabel alloc] init];
						band.tag = 4460;
						band.backgroundColor = [UIColor clearColor];
						band.textAlignment = NSTextAlignmentCenter;
						band.numberOfLines = 1;
						band.font = [UIFont boldSystemFontOfSize:7.5];
						band.adjustsFontSizeToFitWidth = YES;
						band.minimumScaleFactor = 0.8;
						[self.contentView addSubview:band];
					}
					CGFloat bw = MAX(CGRectGetWidth(iconRect) + 10.0, 26.0);
					CGFloat by = CGRectGetMaxY(iconRect) + gap;
					if (by + bh > limit) by = MAX(limit - bh, 0);	// 夹回 cell 内，不再往上翻（上方留给协议标签）
					if (by < CGRectGetMaxY(iconRect)) by = CGRectGetMaxY(iconRect);
					band.frame = CGRectMake(CGRectGetMidX(iconRect) - bw / 2.0, by, bw, bh);
					band.text = bandText;
					band.textColor = [bandText isEqualToString:@"5G"] ? [UIColor systemBlueColor] : [UIColor secondaryLabelColor];
					band.hidden = NO;
				} else if (band) {
					band.hidden = YES;
				}

				if (genText.length) {
					if (!gen) {
						gen = [[UILabel alloc] init];
						gen.tag = 4461;
						gen.backgroundColor = [UIColor clearColor];
						gen.textAlignment = NSTextAlignmentCenter;
						gen.numberOfLines = 1;
						gen.font = [UIFont boldSystemFontOfSize:7.5];
						gen.adjustsFontSizeToFitWidth = YES;
						gen.minimumScaleFactor = 0.7;
						[self.contentView addSubview:gen];
					}
					CGFloat gw = MAX(CGRectGetWidth(iconRect) + 12.0, 30.0);
					CGFloat gy = CGRectGetMinY(iconRect) - gap - bh;
					BOOL fits = YES;
					if (gy < 0) {
						// 上方空间不够：顺延到频段标签下面，绝不压住原生图标
						CGFloat top = (band && !band.hidden) ? CGRectGetMaxY(band.frame) : CGRectGetMaxY(iconRect);
						gy = top + gap;
						if (gy + bh > limit) fits = NO;
					}
					gen.frame = CGRectMake(CGRectGetMidX(iconRect) - gw / 2.0, gy, gw, bh);
					gen.text = genText;
					if ([genText hasPrefix:@"WiFi6"]) {
						gen.textColor = [UIColor systemGreenColor];
					} else if ([genText isEqualToString:@"WiFi5"]) {
						gen.textColor = [UIColor systemTealColor];
					} else {
						gen.textColor = [UIColor secondaryLabelColor];
					}
					gen.hidden = !fits;
				} else if (gen) {
					gen.hidden = YES;
				}
			} else {
				if (band) band.hidden = YES;
				if (gen) gen.hidden = YES;
			}
		} else {
			UILabel *band = (UILabel *)[self.contentView viewWithTag:4460];
			if (band) band.hidden = YES;
			UILabel *gen = (UILabel *)[self.contentView viewWithTag:4461];
			if (gen) gen.hidden = YES;
		}
	} @catch (NSException* ex) {
	}
}
%end

static WFNetworkListController* currDelegate;

%hook WFAirportViewController
-(void)setListDelegate:(id)arg1
{
	currDelegate = arg1;
	%orig;
}
-(void)setNetworks:(NSSet*)arg1
{
	@try {
		networksList = arg1?[[arg1 allObjects] copy]:nil;
	}@catch(NSException* ex) {
	}
	%orig;
}
- (void)viewWillAppear:(BOOL)arg1
{
	%orig;
	static __strong UIRefreshControl *refreshControl;
		//if(!refreshControl) {
			refreshControl = [[UIRefreshControl alloc] init];
			[refreshControl addTarget:self action:@selector(refreshScan:) forControlEvents:UIControlEventValueChanged];
			refreshControl.tag = 8654;
		//}
		if(UITableView* tableV = self.tableView) {
			if(UIView* rem = [tableV viewWithTag:8654]) {
				[rem removeFromSuperview];
			}
			[tableV addSubview:refreshControl];
		}

		// 二维码分享按钮：viewWillAppear / viewDidAppear 各装一次。
		// iOS 16 会在后一个时机重建导航栏，只装一次会被冲掉——这就是「找不到」的原因。
		[self wifienhancer_installQRButton];
}
- (void)viewDidAppear:(BOOL)arg1
{
	%orig;
	[self wifienhancer_installQRButton];
}
%new
- (void)wifienhancer_installQRButton
{
	@try {
		// 用 title 而不是纯 SF Symbol 图标：图标太小，老总反馈「没找到」。
		// tag 4462 认领，不覆盖系统原有的「编辑」按钮。
		BOOL found = NO;
		for (UIBarButtonItem *it in (self.navigationItem.rightBarButtonItems ?: @[])) {
			if (it.tag == 4462) found = YES;
		}
		if (!found) {
			UIBarButtonItem *qr =
				[[UIBarButtonItem alloc] initWithTitle:@"二维码"
												style:UIBarButtonItemStylePlain
											   target:self
											   action:@selector(wifienhancer_showQRCode:)];
			qr.tag = 4462;
			NSMutableArray *items = [NSMutableArray arrayWithArray:(self.navigationItem.rightBarButtonItems ?: @[])];
			[items insertObject:qr atIndex:0];
			self.navigationItem.rightBarButtonItems = items;
		}
	} @catch(NSException* ex) {
	}
}
%new
- (void)wifienhancer_showQRCode:(id)sender
{
	@try {
		// 走 WiFiEnhancerQR 的安全读取（dlsym + 全程判空），不再用
		// hook 里那套直接链 MobileWiFi 的 getPassForNetworkName——
		// 那套在没 entitlement 的进程里会崩，已知网络页闪退就是它引起的。
		NSDictionary *info = [WiFiEnhancerQR wifienhancer_currentWiFiInfo];
		NSString *ssid = info[@"ssid"];
		NSString *pass = info[@"password"];
		NSInteger mode = [info[@"security"] integerValue];
		if (!ssid.length) {
			// 退路：从 WiFi 页当前网络对象直接取名字（不取密码）
			@try {
				WFNetworkScanRecord *cur = [self currentNetwork];
				ssid = cur.ssid;
				mode = (NSInteger)[cur securityMode];
			} @catch(NSException* ex) {
			}
		}
		[WiFiEnhancerQR wifienhancer_presentForSSID:ssid
										  password:pass
									  securityMode:mode
											  host:self];
	} @catch(NSException* ex) {
	}
}
%new
- (void)refreshScan:(UIRefreshControl *)refresh
{
	@try {
		[currDelegate stopScanning];
		[currDelegate startScanning];
	}@catch(NSException* ex) {
	}
	[refresh endRefreshing];
}
- (WFNetworkListCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath
{
	WFNetworkListCell* cell = %orig;
	@try {
		cell.network = nil;
		if(indexPath == [self _currentNetworkCellIndexPath]) {
			currNetwork = [self currentNetwork];
			cell.network = currNetwork;
		} else if(networksList && indexPath.section == 1) {
			for(WFNetworkScanRecord* netNow in networksList) {
				if(netNow.ssid && [netNow.ssid isEqualToString:cell.textLabel.text]) {
					cell.network = netNow;
					break;
				}
			}
		}
	}@catch(NSException* ex) {
	}
	return cell;
}
%end


%hook WFClient
- (BOOL)isKnownNetworkUIEnabled
{
	if(Enabled&&showKnowNetworks) {
		return YES;
	}
	return %orig;
}
%end

%hook WFScanRequest
- (BOOL)applyRssiThresholdFilter
{
	if(Enabled&&removeRSSILimit) {
		return NO;
	}
	return %orig;
}
%end

%hook WFKnownNetworksViewController
- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath
{
	UITableViewCell* cell = %orig;
	@try {
		// 先清掉本插件以前加过的标签。用遍历而不是 viewWithTag：
		// 老代码把约束加在 cell 上、label 却在 contentView 里，iOS 16 在
		// layout 阶段解约束时抛异常（@try 抓不住）→ 已知网络页一点就闪退。
		// 现在只保留纯 frame + autoresizing，不碰任何 AutoLayout 约束。
		for (UIView *sub in [cell.contentView.subviews copy]) {
			if (sub.tag == 6532) [sub removeFromSuperview];
		}
		UILabel *countLabel = [[UILabel alloc] init];
		countLabel.tag = 6532;
		countLabel.backgroundColor = [UIColor clearColor];
		countLabel.numberOfLines = 1;
		countLabel.font = [UIFont systemFontOfSize:11];
		countLabel.textColor = [UIColor grayColor];
		countLabel.textAlignment = NSTextAlignmentRight;
		countLabel.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin |
			UIViewAutoresizingFlexibleTopMargin | UIViewAutoresizingFlexibleBottomMargin;
		CGFloat cw = CGRectGetWidth(cell.contentView.bounds);
		CGFloat ch = CGRectGetHeight(cell.contentView.bounds);
		countLabel.frame = CGRectMake(cw - 200.0, 0, 180.0, ch);
		[cell.contentView addSubview:countLabel];
		countLabel.text = getPassForNetworkName(cell.textLabel.text) ?: @"";
	} @catch(NSException* ex) {
	}
	
	return cell;	
}
%new
- (BOOL)tableView:(UITableView *)tableView shouldShowMenuForRowAtIndexPath:(NSIndexPath *)indexPath
{
    return YES;
}
%new
- (BOOL)tableView:(UITableView *)tableView canPerformAction:(SEL)action forRowAtIndexPath:(NSIndexPath *)indexPath withSender:(id)sender
{
    return (action == @selector(copy:));
}
%new
- (void)tableView:(UITableView *)tableView performAction:(SEL)action forRowAtIndexPath:(NSIndexPath *)indexPath withSender:(id)sender
{
    if (action == @selector(copy:)) {
		@try {
			UITableViewCell *cell = [tableView cellForRowAtIndexPath:indexPath];
			UIPasteboard *pasteBoard = [UIPasteboard generalPasteboard];
			[pasteBoard setString:getPassForNetworkName(cell.textLabel.text)?:@""];
		} @catch(NSException* ex) {
		}
    }
}	
%end

%hook WFKnownNetworkDetailsViewController
%new
- (BOOL)tableView:(UITableView *)tableView shouldShowMenuForRowAtIndexPath:(NSIndexPath *)indexPath
{
    return YES;
}
%new
- (BOOL)tableView:(UITableView *)tableView canPerformAction:(SEL)action forRowAtIndexPath:(NSIndexPath *)indexPath withSender:(id)sender
{
    return (action == @selector(copy:));
}
%new
- (void)tableView:(UITableView *)tableView performAction:(SEL)action forRowAtIndexPath:(NSIndexPath *)indexPath withSender:(id)sender
{
    if (action == @selector(copy:)) {
		@try {
			UITableViewCell *cell = [tableView cellForRowAtIndexPath:indexPath];
			UIPasteboard *pasteBoard = [UIPasteboard generalPasteboard];
			[pasteBoard setString:cell.detailTextLabel.text];
		} @catch(NSException* ex) {
		}
    }
}	
%end

%end // end Group iOS11



static void settingsChangedWiFiEnhancer(CFNotificationCenterRef center, void *observer, CFStringRef name, const void *object, CFDictionaryRef userInfo)
{
	@autoreleasepool {
		NSDictionary *Prefs = [[[NSDictionary alloc] initWithContentsOfFile:@PLIST_PATH_Settings]?:@{} copy];
		Enabled = (BOOL)[Prefs[@"Enabled"]?:@YES boolValue];
		showKnowNetworks = (BOOL)[Prefs[@"showKnowNetworks"]?:@YES boolValue];
		removeRSSILimit = (BOOL)[Prefs[@"removeRSSILimit"]?:@YES boolValue];
		showMacAddress = (BOOL)[Prefs[@"showMacAddress"]?:@YES boolValue];
	}
}

// 自动择优切换的启动入口（只对 SpringBoard 生效：Preferences 进程里没有 SpringBoard 类，
// Logos 挂不上也不会报错）。老工程 v5.4.3 就是「这条 + 下面的定时兜底」双保险，
// 少一条就会在某些重启路径上不启动。
// 单独成组：本文件里有多个分组，顶层 hook 是否自动初始化依赖 Logos 版本行为，
// 显式 init 才不会在改过 Logos 的环境里静默失效。
%group SBEngine

%hook SpringBoard

- (void)applicationDidFinishLaunching:(id)application {
	%orig;
	[[WiFiEnhancerEngine wifienhancer_shared] wifienhancer_start];
}

%end

%end // end Group SBEngine

%ctor
{
	@autoreleasepool {
		// 本 dylib 同时注入 SpringBoard 与 Preferences（见 WiFiEnhancer.plist）。
		// SpringBoard 里只跑自动择优切换引擎——WiFi 页那些 hook 目标在 SpringBoard
		// 里压根不存在，而且没必要把 WiFiKit 再拉一遍，直接分流。
		NSString *procName = [[NSProcessInfo processInfo] processName];
		if ([procName isEqualToString:@"SpringBoard"]) {
			// 拉起 SpringBoard 启动回调 hook，作为引擎的主启动路径。
			%init(SBEngine);
			// 只读配置快照，不扫描；节奏完全交给引擎自己的定时器。
			[WiFiEnhancerConfig wifienhancer_shared];
			// 部分重启路径不走 applicationDidFinishLaunching，补一条兜底启动。
			dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(12 * NSEC_PER_SEC)),
						   dispatch_get_main_queue(), ^{
				[[WiFiEnhancerEngine wifienhancer_shared] wifienhancer_start];
			});
			return;
		}

		CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(), NULL, settingsChangedWiFiEnhancer, CFSTR(WEN_NOTIFY_SETTINGS), NULL, CFNotificationSuspensionBehaviorCoalesce);
		settingsChangedWiFiEnhancer(NULL, NULL, NULL, NULL, NULL);
		dlopen("/System/Library/PreferenceBundles/AirPortSettings.bundle/AirPortSettings", RTLD_LAZY);
		dlopen("/System/Library/PrivateFrameworks/WiFiKit.framework/WiFiKit", RTLD_LAZY);
		dlopen("/System/Library/PrivateFrameworks/WiFiKitUI.framework/WiFiKitUI", RTLD_LAZY);
		if(kCFCoreFoundationVersionNumber >= 1443.00) { // >= 11.0
			%init(iOS11);
		} else {
			%init(iOS10);
		}
	}
}
