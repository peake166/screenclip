#import "VirtualDisplayBridge.h"
#import <math.h>
#import <unistd.h>

// 动态调用 macOS CoreGraphics 内部 CGVirtualDisplay 接口的最小声明
@interface SCPrivCGVirtualDisplayMode : NSObject
- (instancetype)initWithWidth:(unsigned int)width
                       height:(unsigned int)height
                  refreshRate:(double)refreshRate;
@end

@interface SCPrivCGVirtualDisplaySettings : NSObject
@property (nonatomic) unsigned int hiDPI;
@property (nonatomic, retain) NSArray *modes;
@end

@interface SCPrivCGVirtualDisplayDescriptor : NSObject
@property (nonatomic, retain) dispatch_queue_t queue;
@property (nonatomic, retain) NSString *name;
@property (nonatomic) unsigned int maxPixelsWide;
@property (nonatomic) unsigned int maxPixelsHigh;
@property (nonatomic) CGSize sizeInMillimeters;
@property (nonatomic) unsigned int productID;
@property (nonatomic) unsigned int vendorID;
@property (nonatomic) unsigned int serialNum;
@property (nonatomic) CGPoint whitePoint;
@property (nonatomic) CGPoint redPrimary;
@property (nonatomic) CGPoint greenPrimary;
@property (nonatomic) CGPoint bluePrimary;
@end

@interface SCPrivCGVirtualDisplay : NSObject
@property (nonatomic, readonly) CGDirectDisplayID displayID;
- (instancetype)initWithDescriptor:(id)descriptor;
- (BOOL)applySettings:(id)settings;
@end

static NSString *const SCVirtualDisplayErrorDomain = @"com.local.screenclip.remote.virtualdisplay";

@interface SCVirtualDisplaySession ()
@property (nonatomic, strong, nullable) id virtualDisplayObject;
@property (nonatomic, assign) CGDirectDisplayID virtualDisplayID;
@property (nonatomic, assign) CGDirectDisplayID mirroredPhysicalDisplayID;
@property (nonatomic, assign) BOOL isActive;
@property (nonatomic, strong) NSLock *stateLock;
@end

@implementation SCVirtualDisplaySession

- (instancetype)init {
    self = [super init];
    if (self) {
        _virtualDisplayID = kCGNullDirectDisplay;
        _mirroredPhysicalDisplayID = kCGNullDirectDisplay;
        _isActive = NO;
        _stateLock = [[NSLock alloc] init];
    }
    return self;
}

- (void)dealloc {
    [self teardown];
}

+ (BOOL)isVirtualDisplaySupported {
    return NSClassFromString(@"CGVirtualDisplay") != nil &&
           NSClassFromString(@"CGVirtualDisplayDescriptor") != nil &&
           NSClassFromString(@"CGVirtualDisplaySettings") != nil &&
           NSClassFromString(@"CGVirtualDisplayMode") != nil;
}

+ (BOOL)anyBuiltinDisplayOnline {
    uint32_t count = 0;
    if (CGGetOnlineDisplayList(0, NULL, &count) != kCGErrorSuccess || count == 0) {
        return NO;
    }
    CGDirectDisplayID *ids = calloc(count, sizeof(CGDirectDisplayID));
    if (!ids) {
        return NO;
    }
    BOOL hasBuiltin = NO;
    if (CGGetOnlineDisplayList(count, ids, &count) == kCGErrorSuccess) {
        for (uint32_t i = 0; i < count; i++) {
            if (CGDisplayIsBuiltin(ids[i])) {
                hasBuiltin = YES;
                break;
            }
        }
    }
    free(ids);
    return hasBuiltin;
}

- (BOOL)activatePortrait540x1170HiDPIForPhysicalDisplay:(CGDirectDisplayID)physicalDisplayID
                                                  error:(NSError * _Nullable * _Nullable)error {
    [self.stateLock lock];
    @try {
        if (self.isActive) {
            return YES;
        }

        Class descClass = NSClassFromString(@"CGVirtualDisplayDescriptor");
        Class dispClass = NSClassFromString(@"CGVirtualDisplay");
        Class settingsClass = NSClassFromString(@"CGVirtualDisplaySettings");
        Class modeClass = NSClassFromString(@"CGVirtualDisplayMode");

        if (!descClass || !dispClass || !settingsClass || !modeClass) {
            if (error) {
                *error = [NSError errorWithDomain:SCVirtualDisplayErrorDomain
                                             code:1001
                                         userInfo:@{NSLocalizedDescriptionKey: @"当前系统不支持 CGVirtualDisplay 接口"}];
            }
            return NO;
        }

        // 记录创建前内屏是否在线（合盖外接屏态为 NO），用于事后保护校验
        BOOL builtinBefore = [SCVirtualDisplaySession anyBuiltinDisplayOnline];

        // 1. 构造描述符（对齐 iPhone 16 19.5:9 竖屏物理尺寸与像素上限）
        SCPrivCGVirtualDisplayDescriptor *desc = [[descClass alloc] init];
        desc.queue = dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0);
        desc.name = @"ScreenClip Portrait HiDPI";
        desc.maxPixelsWide = 1179;
        desc.maxPixelsHigh = 2556;
        desc.sizeInMillimeters = CGSizeMake(68.0, 147.0);
        desc.productID = 0x1239;
        desc.vendorID = 0x5678;
        desc.serialNum = 0x0006;
        desc.whitePoint = CGPointMake(0.3127, 0.3290);
        desc.redPrimary = CGPointMake(0.6400, 0.3300);
        desc.greenPrimary = CGPointMake(0.3000, 0.6000);
        desc.bluePrimary = CGPointMake(0.1500, 0.0600);

        SCPrivCGVirtualDisplay *vdisp = [[dispClass alloc] initWithDescriptor:desc];
        if (!vdisp || vdisp.displayID == kCGNullDirectDisplay) {
            if (error) {
                *error = [NSError errorWithDomain:SCVirtualDisplayErrorDomain
                                             code:1002
                                         userInfo:@{NSLocalizedDescriptionKey: @"创建竖屏虚拟显示器失败"}];
            }
            return NO;
        }

        CGDirectDisplayID vID = vdisp.displayID;

        // 2. 应用 540×1170 (px 1080×2340) @60Hz HiDPI 设置（已实测 macOS 27.2.1 稳定通过）
        SCPrivCGVirtualDisplaySettings *settings = [[settingsClass alloc] init];
        settings.hiDPI = 1;
        id mode540 = [[modeClass alloc] initWithWidth:540 height:1170 refreshRate:60.0];
        settings.modes = @[mode540];

        if (![vdisp applySettings:settings]) {
            vdisp = nil;
            if (error) {
                *error = [NSError errorWithDomain:SCVirtualDisplayErrorDomain
                                             code:1003
                                         userInfo:@{NSLocalizedDescriptionKey: @"应用 540×1170 HiDPI 虚拟显示配置失败"}];
            }
            return NO;
        }
        usleep(600000);

        // 3. 先解除系统可能自动建立的镜像，确保虚拟屏独立枚举全部 HiDPI 模式
        CGDisplayConfigRef cfg = NULL;
        if (CGBeginDisplayConfiguration(&cfg) == kCGErrorSuccess) {
            CGConfigureDisplayMirrorOfDisplay(cfg, vID, kCGNullDirectDisplay);
            if (physicalDisplayID != kCGNullDirectDisplay) {
                CGConfigureDisplayMirrorOfDisplay(cfg, physicalDisplayID, kCGNullDirectDisplay);
            }
            CGCompleteDisplayConfiguration(cfg, kCGConfigureForSession);
        }
        usleep(500000);

        // 4. 精确匹配 540×1170 (px 1080×2340) HiDPI 模式并通过 CGDisplaySetDisplayMode 切换
        CFDictionaryRef opts = (__bridge CFDictionaryRef)@{
            (__bridge NSString *)kCGDisplayShowDuplicateLowResolutionModes: @YES
        };
        CFArrayRef allModes = CGDisplayCopyAllDisplayModes(vID, opts);
        BOOL modeApplied = NO;
        CGError setErr = kCGErrorFailure;
        if (allModes) {
            CFIndex count = CFArrayGetCount(allModes);
            for (CFIndex i = 0; i < count; i++) {
                CGDisplayModeRef dm = (CGDisplayModeRef)CFArrayGetValueAtIndex(allModes, i);
                size_t w = CGDisplayModeGetWidth(dm);
                size_t h = CGDisplayModeGetHeight(dm);
                size_t pw = CGDisplayModeGetPixelWidth(dm);
                size_t ph = CGDisplayModeGetPixelHeight(dm);
                if (w == 540 && h == 1170 && pw == 1080 && ph == 2340) {
                    setErr = CGDisplaySetDisplayMode(vID, dm, NULL);
                    if (setErr == kCGErrorSuccess) {
                        modeApplied = YES;
                        break;
                    }
                }
            }
            CFRelease(allModes);
        }

        if (!modeApplied) {
            vdisp = nil;
            if (error) {
                *error = [NSError errorWithDomain:SCVirtualDisplayErrorDomain
                                             code:1004
                                         userInfo:@{
                                             NSLocalizedDescriptionKey: [NSString stringWithFormat:@"切换虚拟屏至 540×1170 HiDPI 失败 (CGError=%d)", setErr]
                                         }];
            }
            return NO;
        }
        usleep(350000);

        // 5. 将物理主屏镜像至虚拟屏（收窄桌面至 19.5:9 竖屏且不点亮合盖内屏）
        if (physicalDisplayID != kCGNullDirectDisplay && physicalDisplayID != vID) {
            cfg = NULL;
            CGError mirrorErr = CGBeginDisplayConfiguration(&cfg);
            if (mirrorErr == kCGErrorSuccess && cfg != NULL) {
                CGConfigureDisplayMirrorOfDisplay(cfg, physicalDisplayID, vID);
                mirrorErr = CGCompleteDisplayConfiguration(cfg, kCGConfigureForSession);
            }
            if (mirrorErr != kCGErrorSuccess) {
                vdisp = nil;
                if (error) {
                    *error = [NSError errorWithDomain:SCVirtualDisplayErrorDomain
                                                 code:1005
                                             userInfo:@{
                                                 NSLocalizedDescriptionKey: [NSString stringWithFormat:@"将物理主屏镜像至竖屏虚拟屏失败 (CGError=%d)", mirrorErr]
                                             }];
                }
                return NO;
            }
            usleep(500000);
        }

        // 6. 合盖保护校验：如果原本无内屏在线，但意外点亮了内屏，立即回退销毁
        if (!builtinBefore && [SCVirtualDisplaySession anyBuiltinDisplayOnline]) {
            if (physicalDisplayID != kCGNullDirectDisplay) {
                cfg = NULL;
                if (CGBeginDisplayConfiguration(&cfg) == kCGErrorSuccess) {
                    CGConfigureDisplayMirrorOfDisplay(cfg, physicalDisplayID, kCGNullDirectDisplay);
                    CGCompleteDisplayConfiguration(cfg, kCGConfigureForSession);
                }
            }
            vdisp = nil;
            if (error) {
                *error = [NSError errorWithDomain:SCVirtualDisplayErrorDomain
                                             code:1006
                                         userInfo:@{NSLocalizedDescriptionKey: @"检测到合盖状态下内屏被意外点亮，已自动中止竖屏模式 B 并回退"}];
            }
            return NO;
        }

        self.virtualDisplayObject = vdisp;
        self.virtualDisplayID = vID;
        self.mirroredPhysicalDisplayID = physicalDisplayID;
        self.isActive = YES;
        return YES;
    } @finally {
        [self.stateLock unlock];
    }
}

+ (BOOL)applyLogicalModeOnDisplay:(CGDirectDisplayID)displayID
                            width:(unsigned int)width
                           height:(unsigned int)height
                      refreshRate:(double)refreshRate
                         outError:(CGError *)outError {
    if (outError) {
        *outError = kCGErrorFailure;
    }
    CFDictionaryRef opts = (__bridge CFDictionaryRef)@{
        (__bridge NSString *)kCGDisplayShowDuplicateLowResolutionModes: @YES
    };
    CFArrayRef allModes = CGDisplayCopyAllDisplayModes(displayID, opts);
    if (!allModes) {
        if (outError) {
            *outError = kCGErrorCannotComplete;
        }
        return NO;
    }

    size_t targetW = (size_t)width;
    size_t targetH = (size_t)height;
    size_t expectedPW = targetW * 2;
    size_t expectedPH = targetH * 2;
    double targetHz = refreshRate > 1.0 ? refreshRate : 60.0;

    CGDisplayModeRef exactHiDPI = NULL;
    CGDisplayModeRef anyHiDPI = NULL;
    CGDisplayModeRef anyLogical = NULL;

    CFIndex count = CFArrayGetCount(allModes);
    for (CFIndex i = 0; i < count; i++) {
        CGDisplayModeRef dm = (CGDisplayModeRef)CFArrayGetValueAtIndex(allModes, i);
        size_t w = CGDisplayModeGetWidth(dm);
        size_t h = CGDisplayModeGetHeight(dm);
        if (w != targetW || h != targetH) {
            continue;
        }
        size_t pw = CGDisplayModeGetPixelWidth(dm);
        size_t ph = CGDisplayModeGetPixelHeight(dm);
        double hz = CGDisplayModeGetRefreshRate(dm);
        if (pw == expectedPW && ph == expectedPH) {
            if (fabs(hz - targetHz) < 0.5 || hz <= 0.1) {
                exactHiDPI = dm;
                break;
            }
            if (!anyHiDPI) {
                anyHiDPI = dm;
            }
        } else if (!anyLogical) {
            anyLogical = dm;
        }
    }

    CGDisplayModeRef chosen = exactHiDPI ? exactHiDPI : (anyHiDPI ? anyHiDPI : anyLogical);
    if (!chosen) {
        CFRelease(allModes);
        if (outError) {
            *outError = kCGErrorCannotComplete;
        }
        return NO;
    }

    CGDisplayConfigRef cfg = NULL;
    CGError err = CGBeginDisplayConfiguration(&cfg);
    if (err == kCGErrorSuccess && cfg != NULL) {
        err = CGConfigureDisplayWithDisplayMode(cfg, displayID, chosen, NULL);
        if (err == kCGErrorSuccess) {
            err = CGCompleteDisplayConfiguration(cfg, kCGConfigureForSession);
        } else {
            CGCancelDisplayConfiguration(cfg);
        }
    }
    if (err != kCGErrorSuccess) {
        err = CGDisplaySetDisplayMode(displayID, chosen, NULL);
    }

    CFRelease(allModes);
    if (outError) {
        *outError = err;
    }
    return err == kCGErrorSuccess;
}

- (BOOL)activateHeadlessLandscapeHiDPIWithWidth:(unsigned int)width
                                         height:(unsigned int)height
                                    refreshRate:(double)refreshRate
                                          error:(NSError * _Nullable * _Nullable)error {
    [self.stateLock lock];
    @try {
        if (self.isActive && self.virtualDisplayID != kCGNullDirectDisplay) {
            CGError switchErr = kCGErrorSuccess;
            if ([SCVirtualDisplaySession applyLogicalModeOnDisplay:self.virtualDisplayID
                                                             width:width
                                                            height:height
                                                       refreshRate:refreshRate
                                                          outError:&switchErr]) {
                return YES;
            }
        }

        Class descClass = NSClassFromString(@"CGVirtualDisplayDescriptor");
        Class dispClass = NSClassFromString(@"CGVirtualDisplay");
        Class settingsClass = NSClassFromString(@"CGVirtualDisplaySettings");
        Class modeClass = NSClassFromString(@"CGVirtualDisplayMode");

        if (!descClass || !dispClass || !settingsClass || !modeClass) {
            if (error) {
                *error = [NSError errorWithDomain:SCVirtualDisplayErrorDomain
                                             code:2001
                                         userInfo:@{NSLocalizedDescriptionKey: @"当前系统不支持 CGVirtualDisplay 接口"}];
            }
            return NO;
        }

        unsigned int targetW = (width >= 640 && width <= 2560) ? width : 1920;
        unsigned int targetH = (height >= 360 && height <= 1440) ? height : 1080;
        double targetHz = refreshRate > 1.0 ? refreshRate : 60.0;

        // 记录创建前内屏是否在线（合盖态为 NO），事后做零唤醒兜底校验
        BOOL builtinBefore = [SCVirtualDisplaySession anyBuiltinDisplayOnline];

        // 1. 构造 16:9 无头虚拟横屏描述符（最高支持 2560x1440 @2x = 5120x2880）
        SCPrivCGVirtualDisplayDescriptor *desc = [[descClass alloc] init];
        desc.queue = dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0);
        desc.name = @"ScreenClip Virtual Display";
        desc.maxPixelsWide = 5120;
        desc.maxPixelsHigh = 2880;
        desc.sizeInMillimeters = CGSizeMake(597.0, 336.0);
        desc.productID = 0x1240;
        desc.vendorID = 0x5678;
        desc.serialNum = 0x0007;
        desc.whitePoint = CGPointMake(0.3127, 0.3290);
        desc.redPrimary = CGPointMake(0.6400, 0.3300);
        desc.greenPrimary = CGPointMake(0.3000, 0.6000);
        desc.bluePrimary = CGPointMake(0.1500, 0.0600);

        SCPrivCGVirtualDisplay *vdisp = [[dispClass alloc] initWithDescriptor:desc];
        if (!vdisp || vdisp.displayID == kCGNullDirectDisplay) {
            if (error) {
                *error = [NSError errorWithDomain:SCVirtualDisplayErrorDomain
                                             code:2002
                                         userInfo:@{NSLocalizedDescriptionKey: @"创建无头 16:9 虚拟横屏失败"}];
            }
            return NO;
        }

        CGDirectDisplayID vID = vdisp.displayID;

        // 2. 一次性注册常用 16:9 HiDPI 模式表（目标分辨率放首位，确保随时可无感切档）
        static const unsigned int presetModes[][2] = {
            {1152, 648},
            {1280, 720},
            {1440, 810},
            {1536, 864},
            {1680, 945},
            {1920, 1080},
            {2048, 1152},
            {2560, 1440}
        };
        NSMutableArray *modes = [NSMutableArray array];
        id primaryMode = [[modeClass alloc] initWithWidth:targetW height:targetH refreshRate:targetHz];
        if (primaryMode) {
            [modes addObject:primaryMode];
        }
        size_t presetCount = sizeof(presetModes) / sizeof(presetModes[0]);
        for (size_t i = 0; i < presetCount; i++) {
            unsigned int pw = presetModes[i][0];
            unsigned int ph = presetModes[i][1];
            if (pw == targetW && ph == targetH) {
                continue;
            }
            id m = [[modeClass alloc] initWithWidth:pw height:ph refreshRate:targetHz];
            if (m) {
                [modes addObject:m];
            }
        }

        SCPrivCGVirtualDisplaySettings *settings = [[settingsClass alloc] init];
        settings.hiDPI = 1;
        settings.modes = modes;

        if (![vdisp applySettings:settings]) {
            vdisp = nil;
            if (error) {
                *error = [NSError errorWithDomain:SCVirtualDisplayErrorDomain
                                             code:2003
                                         userInfo:@{NSLocalizedDescriptionKey: @"应用无头 16:9 虚拟横屏 HiDPI 模式表失败"}];
            }
            return NO;
        }
        usleep(500000);

        // 3. 解除任何自动镜像并切到请求的目标 HiDPI 分辨率
        CGDisplayConfigRef cfg = NULL;
        if (CGBeginDisplayConfiguration(&cfg) == kCGErrorSuccess && cfg != NULL) {
            CGConfigureDisplayMirrorOfDisplay(cfg, vID, kCGNullDirectDisplay);
            CGCompleteDisplayConfiguration(cfg, kCGConfigureForSession);
        }
        usleep(200000);

        CGError setErr = kCGErrorSuccess;
        if (![SCVirtualDisplaySession applyLogicalModeOnDisplay:vID
                                                          width:targetW
                                                         height:targetH
                                                    refreshRate:targetHz
                                                       outError:&setErr]) {
            // 若首次切换暂未就绪，再稍等一次重读模式表重试
            usleep(250000);
            [SCVirtualDisplaySession applyLogicalModeOnDisplay:vID
                                                         width:targetW
                                                        height:targetH
                                                   refreshRate:targetHz
                                                      outError:&setErr];
        }

        // 4. 合盖保护校验：绝不允许唤醒合盖 MacBook 内屏
        if (!builtinBefore && [SCVirtualDisplaySession anyBuiltinDisplayOnline]) {
            vdisp = nil;
            if (error) {
                *error = [NSError errorWithDomain:SCVirtualDisplayErrorDomain
                                             code:2006
                                         userInfo:@{NSLocalizedDescriptionKey: @"检测到合盖状态下内屏被意外点亮，已自动中止无头虚拟横屏并回退"}];
            }
            return NO;
        }

        self.virtualDisplayObject = vdisp;
        self.virtualDisplayID = vID;
        self.mirroredPhysicalDisplayID = kCGNullDirectDisplay;
        self.isActive = YES;
        return YES;
    } @finally {
        [self.stateLock unlock];
    }
}

- (BOOL)switchModeToWidth:(unsigned int)width
                   height:(unsigned int)height
              refreshRate:(double)refreshRate
                    error:(NSError * _Nullable * _Nullable)error {
    [self.stateLock lock];
    @try {
        if (!self.isActive || self.virtualDisplayID == kCGNullDirectDisplay) {
            if (error) {
                *error = [NSError errorWithDomain:SCVirtualDisplayErrorDomain
                                             code:2010
                                         userInfo:@{NSLocalizedDescriptionKey: @"虚拟显示器当前未激活"}];
            }
            return NO;
        }
        CGError cgErr = kCGErrorSuccess;
        BOOL ok = [SCVirtualDisplaySession applyLogicalModeOnDisplay:self.virtualDisplayID
                                                               width:width
                                                              height:height
                                                         refreshRate:refreshRate
                                                            outError:&cgErr];
        if (!ok && error) {
            *error = [NSError errorWithDomain:SCVirtualDisplayErrorDomain
                                         code:2011
                                     userInfo:@{
                                         NSLocalizedDescriptionKey: [NSString stringWithFormat:@"切换虚拟显示器模式至 %ux%u 失败 (CGError=%d)", width, height, cgErr]
                                     }];
        }
        return ok;
    } @finally {
        [self.stateLock unlock];
    }
}

- (void)teardown {
    [self.stateLock lock];
    @try {
        if (!self.isActive && self.virtualDisplayObject == nil) {
            return;
        }

        CGDirectDisplayID physID = self.mirroredPhysicalDisplayID;
        CGDirectDisplayID vID = self.virtualDisplayID;

        // 1. 先解除物理屏与虚拟屏的镜像关系
        CGDisplayConfigRef cfg = NULL;
        if (CGBeginDisplayConfiguration(&cfg) == kCGErrorSuccess && cfg != NULL) {
            if (physID != kCGNullDirectDisplay) {
                CGConfigureDisplayMirrorOfDisplay(cfg, physID, kCGNullDirectDisplay);
            }
            if (vID != kCGNullDirectDisplay) {
                CGConfigureDisplayMirrorOfDisplay(cfg, vID, kCGNullDirectDisplay);
            }
            CGCompleteDisplayConfiguration(cfg, kCGConfigureForSession);
        }

        // 2. 释放 CGVirtualDisplay 对象触发系统销毁虚拟屏
        self.virtualDisplayObject = nil;
        self.virtualDisplayID = kCGNullDirectDisplay;
        self.mirroredPhysicalDisplayID = kCGNullDirectDisplay;
        self.isActive = NO;

        // 给予 WindowServer 短暂缓冲以完成拓扑清理
        usleep(450000);
    } @finally {
        [self.stateLock unlock];
    }
}

@end
