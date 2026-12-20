#ifndef SC_VIRTUAL_DISPLAY_BRIDGE_H
#define SC_VIRTUAL_DISPLAY_BRIDGE_H

#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>

NS_ASSUME_NONNULL_BEGIN

/// 竖屏模式 B 虚拟显示会话封装（基于 macOS CoreGraphics CGVirtualDisplay）。
/// 已实测锁定 540×1170 (px 1080×2340) @60Hz HiDPI（精确 19.5:9），
/// 严禁使用 macOS 27.2.1 拒绝的 430×932。
@interface SCVirtualDisplaySession : NSObject

/// 虚拟显示器 ID（未激活或已销毁时为 kCGNullDirectDisplay）
@property (nonatomic, readonly) CGDirectDisplayID virtualDisplayID;

/// 被镜像的物理主屏 ID
@property (nonatomic, readonly) CGDirectDisplayID mirroredPhysicalDisplayID;

/// 当前是否处于活跃竖屏镜像态
@property (nonatomic, readonly) BOOL isActive;

/// 检测当前系统是否具备 CGVirtualDisplay 私有类支持（只读，不创建屏幕）
+ (BOOL)isVirtualDisplaySupported;

/// 创建 540×1170 (px 1080×2340) @60Hz HiDPI 竖屏虚拟显示器，并将指定物理屏镜像至该虚拟屏。
/// 流程：创建虚拟屏 -> 解除自动镜像 -> 切入 540×1170 HiDPI -> 物理屏镜像到虚拟屏。
- (BOOL)activatePortrait540x1170HiDPIForPhysicalDisplay:(CGDirectDisplayID)physicalDisplayID
                                                  error:(NSError * _Nullable * _Nullable)error;

/// 创建并激活无头 16:9 虚拟横屏（"ScreenClip Virtual Display"，@2x HiDPI，预置 1152x648~2560x1440 常用档位），
/// 用于显示器切信号源导致无在线物理屏时的自动兜底，绝不唤醒合盖 MacBook 内屏。
- (BOOL)activateHeadlessLandscapeHiDPIWithWidth:(unsigned int)width
                                         height:(unsigned int)height
                                    refreshRate:(double)refreshRate
                                          error:(NSError * _Nullable * _Nullable)error;

/// 在当前已激活的虚拟显示器上直接切换至目标逻辑宽高（优先 2x HiDPI 模式）。
- (BOOL)switchModeToWidth:(unsigned int)width
                   height:(unsigned int)height
              refreshRate:(double)refreshRate
                    error:(NSError * _Nullable * _Nullable)error;

/// 立即解除物理主屏镜像并销毁虚拟显示器（幂等，可重复调用）。
- (void)teardown;

@end

NS_ASSUME_NONNULL_END

#endif /* SC_VIRTUAL_DISPLAY_BRIDGE_H */
