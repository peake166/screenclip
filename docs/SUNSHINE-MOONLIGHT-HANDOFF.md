# 实施总控回流交接单：改用开源 `Sunshine + Moonlight` 底座集成方案

- **目标项目**：`<workspace>/screenclip`（基线 `main@3d954cc + wip`）
- **日期**：`2026-12-19`
- **发起角色**：`implementation-commander` → 移交 **`design-architect`（方案设计）**
- **关联文档**：
  - 权威台账：[docs/EXECUTION-LEDGER.md](EXECUTION-LEDGER.md)
  - 前版暂停蓝图（供复核已定稿交互基线与 `PROTECT_LIST`）：[docs/NATIVE-IOS-REMOTE-BLUEPRINT.md](NATIVE-IOS-REMOTE-BLUEPRINT.md)（v1.1，已因自研传输层与免费无线续签探针受阻暂停）

---

## 1. 原始需求、最新有效更正与用户明确决策（`2026-12-19 22:22–22:44`）

1. **为什么放弃“从零手搓 UDP 传输 + 免费 AltServer 无线续签”路线（一手实测证据）**：
   - **`NP-3`（自研 `SCLP v2` 真机 HEVC 加密流）**：`fail`。虽然 Mac 离屏 3,000 帧 HEVC + AES-256-GCM 基准通过（`avgEncMs=6.81ms`、码率比 H.264 省 `49.6%`），但真机 iPhone 16 连续两轮遭遇大 IDR（最高 319 片）撑爆 iOS 默认小 UDP 缓冲与渲染层黑屏/冻结，从零维护音视频传输 + 弱网 FEC + NAT/TURN 投入产出比严重失衡。
   - **`NP-5`（免费 Apple ID Wi-Fi 自动续签）**：`fail`。本机代理环境下两条免费无线路径均实测受阻：① `AltServer 1.8.7` 直接触发主力 Apple ID `-20209` 风控拦截（已立即停止并卸载 `/Applications/AltServer.app`）；② 原生 `xcrun devicectl` 纯 Wi-Fi 安装在 `utun6` 代理下报 `RemotePairingError (error 4)`（仅 USB 有线装机稳定秒通）。
   - **`NP-4`（CGS 瞬切 + P275MV 黑幕）**：`needs_review`。最高层级黑幕（`CGShieldingWindowLevel()`）+ 5 通道 DDC 下 6/6 次 CGS 瞬切（`0.01–0.04ms`）肉眼**零 350ms 滑动闪屏**、退出 100% 还原亮度；但切全屏 App 空间（`type=4`）第 4 步出现焦点滞留跨空间 Chrome，实证需仅对普通桌面用 CGS、全屏 App 回退 `⌃←/⌃→`。
   - **`NP-1` / `NP-2`**：`unverified`（已暂停，未触碰用户 Cloudflare 账号）。
2. **开源底座 10 分钟裸跑验货实证（`2026-12-19 22:29–22:43`）**：
   - **环境**：Mac 安装官方预编译 `LizardByte/Sunshine v2026.914.233613`（`/Applications/Sunshine.app`，`15 MB` 主二进制，临时隔离配置 `/tmp/sunshine-eval/`），iPhone 16（`iOS 27.3`）从 App Store 安装免费正版 `Moonlight Game Streaming`；
   - **实测结果（`pass`）**：一次配对出图、零黑屏、零卡死；用户亲验确认**画面清晰度和底座表现可用**，唯一缺失的是“原生版偏向游戏手柄，缺少办公工具和定制浮钮/离线中文语音”。
3. **用户最新明确决策**：
   - **不再从零手搓视频传输/分片/FEC/TURN 引擎**；
   - **集成成熟开源底座**：Mac 端保持「截图助手」极简体积（不把庞大代码编译进主程序），通过外部进程按需启停托管开源 `Sunshine`（平时零录屏/零紫点）；「截图助手」专注承载已实测成熟的**办公伴随能力**（5 通道 DDC 压暗 + 最高层级护屏黑幕、`1152×648` / `1680×945` / 8 档分辨率 + `540×1170` 虚拟竖屏切换、Mac 离线中文 `SFSpeechRecognizer` 语音识别 + 6 秒撤回胶囊、`⇧⌘V` 剪贴板直调、`3 次 Esc` / `⌃⌥⌘Esc` 秒退还原）；
   - **移动端基于成熟开源项目 Fork 改壳**：基于开源 **`Moonlight iOS`**（或同源办公增强分支 `VoidLink`，请方案设计对比选型），**保留其工业级零缓冲视频硬解与弱网 FEC 传输核心，砍掉游戏手柄 UI，叠加用户已定稿的专属办公交互层**；
   - **外网 5G 与续签务实边界**：外网 5G 优先评估复用免费正版 **`Tailscale`**（避免自写打洞与 TURN）；iOS 端签名**初期明确接受「每周插 USB 线 10 秒一键脚本重签」**（不碰 AltServer、绝不锁主力 Apple ID）。

---

## 2. 必须继承的既有保护清单与真机定稿体验基线

1. **4 条保护红线（`PROTECT_LIST`）**：
   - `[PROTECT-1]` 截图助手既有 9 项核心能力零退化，不擅自覆盖 `/Applications/截图助手.app`；
   - `[PROTECT-2]` 剪贴板零污染（离线中文语音直输与 6 秒撤回严格走 `CGEvent` Unicode 分块与按 `String.count` 精确退格）；
   - `[PROTECT-3]` 公开仓零个人隐私/凭证/Team ID/邮箱/UDID/家庭 IPv6 泄露；
   - `[PROTECT-4]` 默认 `./build.sh` 保持 `~4.3 MB` 零重依赖极简构建（`Sunshine` 绝不静态编译进截图助手，同时明确 **GPLv3 进程级隔离边界**，避免许可传染主程序）。
2. **用户真机已定稿的办公交互基线（须完整迁移到 Fork 移动端办公壳）**：
   - 横屏 `1152×648 @60Hz HiDPI` + 7 键布局（左右滚轮同水平线 `y=0.44`）+ 不关系统锁一键切横屏 & 180° 翻转；
   - 竖屏 `portrait_fill`（100% 高度铺满 + 锁定缩放防误缩小 + 拖动光标水平漫游）+ 默认 `1680×945 @60Hz HiDPI` + 折叠 8 档分辨率 + `540×1170` 虚拟竖屏模式 B + 6 键右手布局；
   - 轻点左键、长按真震动拖拽、悬浮鼠标主钮 = 右键（右半蓝高亮）；
   - 离线中文语音直输（iPhone 采 16kHz PCM 发往 Mac 伴随服务识别）+ 6 秒退格/撤回本句胶囊；
   - `15%–100%` 浮钮透明度调节 + 收起态工具箱拉耳强制 `>= 0.45` 永不隐形。

---

## 3. 请方案设计重点裁决的 5 个核心设计点

1. **Mac 端「截图助手 + 按需托管 `Sunshine` + 轻量办公伴随服务」架构与 GPLv3 隔离边界**：
   - `Sunshine` 如何以独立外部安装/按需拉起子进程方式运行（确保平时零录屏/零紫点、不让截图助手源码与包体膨胀、严格遵守 GPLv3 边界）；
   - 伴随控制信道设计（用于承载 `Moonlight` 协议之外的专属办公指令：分辨率/虚拟竖屏切换、16kHz PCM 离线语音直输与 6 秒撤回、CGS/系统切桌面、`⇧⌘V` 剪贴板、5 通道 DDC+黑幕协同）；是否复走轻量本地/Tailscale 安全通道（配对密钥 + TLS/HMAC），彻底退役旧 `WebRTC.xcframework`、`RemoteControl/PWA`、`RemoteControl/Worker` 与临时探针。
2. **iOS 开源 Fork 选型（官方 `Moonlight iOS` vs 开源分支 `VoidLink`）与最小改动面**：
   - 评估哪个仓库对最新 Xcode 27.3 / iOS 27.3 编译最顺、代码结构最易剥离游戏手柄 UI 并叠加独立 SwiftUI 办公浮钮层，避免把上游仓库改烂导致难以维护；
   - 明确项目目录隔离策略（例如独立子仓/目录存放 Fork 或最小补丁，确保不让 `screenclip` 主仓代码变得庞大臃肿——用户明确表达了“担心项目代码太庞大”）。
3. **5G 外网接入与 `Sunshine` + 黑幕/合盖外接屏兼容性前置核查**：
   - `Tailscale` 局域网/5G 切换策略（是否同时支持纯局域网直连 + 5G 自动走 Tailscale 虚拟内网，完全省去自建 Worker/TURN）；
   - 明确极少量必测前置探针（如：`Sunshine` 在合盖接 P275MV + `CGShieldingWindowLevel()` 护屏黑幕下采集是否正常不拍黑屏、`Tailscale` 纯 5G 连 `Sunshine` 的实测延迟、Fork 目标仓库本地 Xcode 27.3 能否零错编过）。
4. **初期每周 10 秒 USB 插线一键续签工程闭环**：
   - 纯 Mac 原生 `xcodebuild -allowProvisioningUpdates` + `xcrun devicectl device install app` 一键脚本（自动读本地证书、零隐私入库、不输密码、不碰 AltServer），配合 App 内 `embedded.mobileprovision` 48h/24h 本地到期提醒通知。
5. **现有 `screenclip` 仓库 WIP 的安全清理与退役映射**：
   - 明确现有 `RemoteControl/PWA`、`WebRTC.xcframework`、`RemoteControl/Worker`、`RemoteControl/Probes/` 与 `local/probes/native-np/` 的清理清单，以及 `RemoteControl/Helper/` 中可 100% 复用的资产（`DisplayAndPrivacy.swift`、`InputInjector.swift`、`LocalSpeechRecognizer.swift`）。

---

## 4. 现场状态确认
- 所有测试进程（`Sunshine`、`mac-np13`、`mac-np4`、`AltServer`、`ScreenClipRemoteHelper`）均已停止；`/Applications/AltServer.app` 已卸载；`/Applications/Sunshine.app` 暂留（未运行，供后续验证或卸载）；
- `/Applications/截图助手.app`（`Dec 5 22:01`）与 `<workspace>/personal-agents/` 全程零修改；
- `/tmp` 临时测试配置已清理干净。
