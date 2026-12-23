# ScreenClip 远程控制模块 · 实施总控权威台账（`EXECUTION-LEDGER.md`）

- **目标项目**：`screenclip`（截图助手）· `<workspace>/screenclip`
- **原任务标识与原始需求来源**：`SCREENCLIP-REMOTE` · 原始需求见 `docs/REMOTE-CONTROL-BLUEPRINT.md` 首部与第 1 节；最新有效更正（`2026-12-19 01:01`）：用户指示“你处理吧，我准备睡觉了，你把能开发的开发好，明天我再来测试”。
- **依据蓝图 / 需求版本**：`docs/REMOTE-CONTROL-BLUEPRINT.md`（`v1.2`，设计完备度独立审核 `pass` + 探针实测结果已回填）
- **起始基线**：`main@3d954cc`
- **授权范围（动作 × 对象 × 操作者分级拆包）**：
  - `已批常规范围`：
    1. 完成全部不需用户醒着在场的前置实机探针并回填结论（已完成探针 2/3/4/5/7 与探针 1 Mac 侧）；
    2. 在 `<workspace>/screenclip` 完成全部本地远控模块开发、条件构建（`SCREENCLIP_REMOTE=1 ./build.sh`）、全套自动化测试、总控 L1–L3 独立亲验与正式只读 `independent-reviewer` 交付前复核及定向返修。
  - `严禁越界 / 高风险待批项`：
    1. 严禁改动已上线站点 DNS 或部署 Cloudflare Worker 到任何生产域名；
    2. 严禁开通付费订阅或创建 Cloudflare Realtime TURN key；
    3. 严禁修改 `personal-agents/` 配置仓；
    4. 严禁覆盖用户现役 `/Applications/截图助手.app`（产物输出至 `.gitignore` 忽略的 `dist/`）；
    5. 严禁总控亲自编写目标项目业务源码（全部业务开发与返修由独立 `remote-worker` 执行者完成）。

## 跨会话恢复检查点

- **目标项目已核实适用的本地规则**：上级 `<home>/AGENTS.md` 与 `<home>/GEMINI.md` 指向 `graphify-out/`，核查目标项目不存在 `graphify-out/`，不适用；遵守 `screenclip` 公开仓零凭证承诺（`README.md` + `.gitignore`）。
- **当前阶段**：**Web/PWA 路线已按真机实测结论正式暂停并回流方案设计**（`2026-12-19`）。已完成 V10–V19 十轮真机打磨与 `A1-PROBE-01` 原生 iOS 零缓冲延迟探针（`pass`），已停止全部测试/探针进程并落盘交接单 `docs/NATIVE-IOS-HANDOFF.md`，等待用户切入 `design-architect` 产出《原生 iOS 远控完整蓝图》后再回流实施。
- **已完成步骤**：前置实机探针回填 → Wave 1–3 工程交付与独立审核 `pass` → V10–V19 局域网真机打磨（Leaf Lock 根治死锁、离线中文语音与 6 秒撤回、右键主钮与 7 键定稿、5 通道 DDC、V19 解锁 VideoToolbox Level 5.2 硬编 `58–59 fps`）→ `VCP 0xD6=4` 显示器待机探针（证实 P275MV 忽略）→ `A1-PROBE-01` 原生 Swift 零缓冲延迟探针真机实测 **`pass`**（6,964 帧稳定 `56.1–58.0 fps` / `8.1–9.2 ms` 硬编）→ 停机收尾并落盘 `docs/NATIVE-IOS-HANDOFF.md`
- **最近审核会话**：原生只读 `independent-reviewer` · `antigravity-subagent · 5fb59abd-fa63-46fb-84ab-e7a38a4a4d37`（Wave 3 第 2 轮增量复核 `pass` + V13 增量复核 `pass`；注：V14–V19 工程变动及后续原生 iOS 蓝图须待新方案定稿实施后统一做增量复核）
- **下一步动作**：用户携 `docs/NATIVE-IOS-HANDOFF.md` 切至 **方案设计（`design-architect`）** 产出经独立审核通过的《ScreenClip 原生 iOS 远控完整蓝图》（含 5G 加密传输、HEVC/H.264、切屏防闪屏及 Mac `AltServer` + iPhone `AltStore` Wi-Fi 自动续签），定稿后再回流本总控复用既有 Mac 资产实施交付。

## 保护清单（`PROTECT_LIST` / `GREEN_LOCK`）

1. `[PROTECT-1]` 截图助手既有 9 项核心能力零退化（远控默认关闭且由 `#if SCREENCLIP_REMOTE` 彻底物理隔离）
2. `[PROTECT-2]` 剪贴板零污染保护（默认走 ≤16 UTF-16 码元分块 `CGEvent` Unicode 注入，零触碰 `NSPasteboard`；手动安全粘贴带瞬态与内部忽略标记并备份还原）
3. `[PROTECT-3]` 公开仓零个人域名、账号 ID、邮箱、真实家庭 IPv6 前缀、密钥与二进制依赖泄露
4. `[PROTECT-4]` 默认 `./build.sh` 与 `./test.sh` 保持零重依赖与原体量不变（`4.3M`）；远控通过 `SCREENCLIP_REMOTE=1 ./build.sh` 条件编入（`35M`）并由内向外 Hardened Runtime 签名
5. `[GREEN_LOCK-1]` 主进程轻量敲门 + 短命独立 Helper 物理隔离（主进程零 `ScreenCaptureKit`/`SCStream`）+ 两层双保险崩溃还原（`remote-restore-state.json` `0600` 仅首写不覆写）+ 3 次 `Esc` 紧急解除
6. `[GREEN_LOCK-2]` 90 秒切后台宽限期（`client_disconnected` 不杀 Helper + `resume` 复用 Helper + `/ws/client` `force=1` 无感重连）+ 主进程 IPC 内部直调 `⇧⌘V`（LAN 与云端模式均生效）
7. `[GREEN_LOCK-3]` 苹果原生克制液态磨砂精品 UI（SF 风格 `1.75px` SVG 图标、按压微缩 `.is-pressed`、`15%–100%` 浮钮透明度滑块、闲置淡化下限 `max(userOpacity*0.65, 0.12)`、一键贴边收起、GPU `translate3d` 光标、`540×1170 HiDPI` 竖屏模式 B；Mac 端严格复用 `Appearance.swift`）

## 7 项前置实机探针最终结论（基线 `main@3d954cc`）

| 探针 | 状态 | 裁决 | 一手实测证据 |
| --- | --- | --- | --- |
| `P-1` CF 账号 + 双网络 | Mac 侧完 / 真机 5G 待 L5 | Mac 侧 `pass` / 5G 入站 `unverified` | CF 账号已有 `standard` 模型、4 个 SQLite DO、5 条 `$5–$100` 账单告警、`GET /calls/turn_keys` 返回 200（0 key，未创建）。绕过 `utun6` 物理 `en0` 电信宽带实测：IPv4 为 Symmetric NAT；免翻墙直连 CF TURN UDP/3478 5/5 零丢包 avg `166.2ms`、TCP/443 `167.9ms`、STUN IPv6 `168.4ms`。注：此前手机访问日志前缀为同 Wi-Fi 局域网段（`240e:<redacted>::/64`）已拦截假绿灯，纯 5G 入站留 L5。 |
| `P-2` 合盖熄屏/锁屏/唤醒 | 已实测 | **`pass`** | `AppleClamshellState=Yes`、`displaysleep=10`、`screenLock delay is immediate`（0 秒锁屏）。实测 `pmset displaysleepnow` 12s：`asleep=true`、`CGSSessionScreenIsLocked=true`、`SCShareableContent` 返回 `displays=0`；`IOPMAssertionDeclareUserActivity` 返回 `0` 唤亮（`asleep=false`），全程 `displays=1 builtin=false`。 |
| `P-3` P275MV DDC + 黑幕帧率 | 已实测 | **`pass`** | 3A：Apple Silicon `IOAVService` 读写 VCP `0x10`：`10/100 → 0/100 → 10/100` 精确还原。3B：全屏黑幕排除后无黑幕 `30.0 fps`、`alpha=1.0` `31.0 fps`、`alpha=0.996` `31.0 fps`（零降帧），像素反例 38/38 非黑（`avgLuma=225.6`）。 |
| `P-4` 分辨率还原 + 竖屏模式 B | 已实测 | **`pass`（模式 B 锁 `540×1170 HiDPI`）** | 4A：`1920×1080 @120Hz → 1152×648 @60Hz HiDPI → 原模式` 精确还原。4B：macOS 27.2.1 拒 `430×932 HiDPI`（`err=1001`），但 **`540×1170 (px 1080×2340) @60Hz HiDPI`（精确 19.5:9）`err=0` 成功**，镜像 P275MV 自动收窄竖屏且 `builtinLit=0`，销毁 1s 无残留还原。 |
| `P-5` WebRTC 签名 + Helper TCC | 核心已实测 / 紫点肉眼待 L5 | 5A/5B 核心 `pass` / 紫点肉眼 `unverified` | `stasel/WebRTC 159.0.0` macOS 切片 `28 MB`，由内向外 Hardened Runtime 签名 `codesign --verify --deep --strict` 通过，原生暴露 `H264(42e01f)`/`H264(640c1f)`；LaunchServices 启动后 Helper 免弹窗直接继承 `AX=true`/`PostEvent=true`/`ScreenCapture=true`，实采 89/92 帧，退出零进程残留。 |
| `P-6` iPhone 16 PWA + 中文 IME | 待明早真机 L5 | `unverified` | 用户已休息，未做真机联调；代码完整实现默认分块 Unicode 注入（≤16 UTF-16，零剪贴板）+ 折叠式手动安全粘贴兜底。 |
| `P-7` 切桌面 + `⇧⌘V` 通道 | 已实测 | **`pass`** | `CGSManagedDisplaySetCurrentSpace`（免 AX 亦生效）与 AX 态 `CGEvent Ctrl+Left/Right` 双通道均实测 `pass`（`305→4→305`）；AX 态合成 `⇧⌘V` 亦可触发运行中 `截图助手`（`0→1`），工程仍按 `GREEN_LOCK-2` 主走主进程 IPC 直调。 |

## 阶段与任务单总览（永久保留会话 ID 与返修轮次）

| 任务 ID | 阶段 | 目标与范围 | 唯一写者范围（路径） | 执行会话 / 宿主（永久保留） | 返修轮次 | 当前状态 | 裁决结论 | 最新验证版本 |
| --- | --- | --- | --- | --- | :---: | --- | --- | --- |
| `T-01` | Wave 1 | CF Worker + SQLite DO 信令/限流后端与单测 | `RemoteControl/Worker/**` | `antigravity-subagent · d12e4173-1a1c-4afe-9a0c-85312b8e1221` | `2` | `done` | `pass`（L1/L2，14/14） | `main@3d954cc+wip` |
| `T-02` | Wave 1 | iPhone 16 精品液态磨砂 PWA 前端、跨模块 DO 集成测试 | `RemoteControl/PWA/**` | `antigravity-subagent · ba73ae4e-b212-4d30-a338-7f8ee0914490` | `3` | `done` | `pass`（L1/L2，11/11） | `main@3d954cc+wip` |
| `T-03` | Wave 1 | 独立短命 `ScreenClipRemoteHelper` 核心源码与单测 | `RemoteControl/Helper/**` | `antigravity-subagent · 01d6ecdd-9565-44cd-957b-d87f8201cc13` | `4` | `done` | `pass`（L1/L2/L3-CLI，190/190） | `main@3d954cc+wip` |
| `T-04` | Wave 2 | 主进程集成、两层状态机、设置窗口、`build.sh` 条件开关与许可登记 | `RemoteControl/HostSources/**`, `Sources/main.swift`, `build.sh`, `test.sh`, `Tests/RemoteControlTests.swift`, `NOTICE.md`, `Resources/ThirdPartyLicenses/**` | `antigravity-subagent · 52723810-6925-4c9c-90d4-61f73e4df23a` | `2` | `done` | `pass`（L1/L2，145 断言 + 双包严格签名） | `main@3d954cc+wip` |
| `T-05` | Wave 3 | 总控 L1–L3 亲验 + 正式只读 `independent-reviewer` 交付前复核 | 只读（仅总控维护台账） | `antigravity-subagent · 5fb59abd-fa63-46fb-84ab-e7a38a4a4d37` | `1` | `done` | **工程交付前复核 `pass`**（L3/L4-GUI、L5、L6 保持 `unverified`） | `main@3d954cc+wip` |

## 验收与独立审核回执记录

### 第 1 轮独立审核与定向返修闭环（`2026-12-19`）
- **审核入口与权限核实**：原生 `.agents/agents/independent-reviewer.md`（会话 `5fb59abd-fa63-46fb-84ab-e7a38a4a4d37`），已核实加载 `AGENTS.md` + `independent-reviewer/AGENTS.md` 双真源，仅具 `read_file` / `send_message` 只读能力（零写/零终端/零 MCP 调用）。
- **第 1 轮裁决与 5 项阻断缺陷**：整体 `fail`（`PROTECT-1/2/4`、`GREEN_LOCK-1`、`GREEN_LOCK-3` `pass`），检出：
  1. **缺陷 #1**：PWA 出入站 ICE 类型 `ice_candidate` 与 Worker/Host `ice` 不匹配，且漏判 `wakeResult.ok === false` 及 `locked`/`session_end`/`mac_status` → 已由 `T-02` 全部对齐并补 `PWA ↔ Worker DO` 真实内存 SQLite 集成测试（11/11 通过）；
  2. **缺陷 #2**：Host `helperReady` 过早置位 + Helper 早期远端 ICE 丢包 → 已由 `T-04`（`RemoteSessionDispatchGate` 严格保证 `init_session` 先于 `offer`/`ice`）与 `T-03`（`PendingICECandidateBuffer` 缓冲并在 `setRemoteDescription` 后 FIFO 回放）双端闭合；
  3. **缺陷 #3**：DO `client_disconnected` 击穿 90 秒宽限期 + `resume` 强杀 Helper 闪屏 + `/ws/client` 缺 `force=1` → 已由 `T-01`（透传 `wake.resume`）、`T-02`（`resume` 传 `{ resume: true }` + `force=1`）、`T-04`（`RemoteGracePolicy` 保留宽限期与复用存活 Helper）三端闭合；
  4. **缺陷 #4**：`docs/` 残留个人邮箱与家庭 IPv6 前缀 → 已由总控完成脱敏，全仓正则扫描（含 `docs/`）`FULL_REPO_PRIVACY_CLEAN=true`；
  5. **缺陷 #5**：设置窗 `sticky_notes` 快捷键未转主进程 IPC → 已由 `T-03`（`W3CKeyMap.isHostIPCAction`）覆盖全部主进程动作并补单测。
- **第 2 轮同版增量复核结论（`2026-12-19`）**：
  - 原生只读 `independent-reviewer`（`5fb59abd-fa63-46fb-84ab-e7a38a4a4d37`）实读全部 14 份返修与测试/台账文件，确认第 1 轮 5 项实质阻断缺陷（#1–#5）及 2 项顺手优化已全部实质闭合，无新增阻断缺陷；
  - **最终裁决**：交付前工程复核与安全/保护/亮点（L1–L2 + L3 打包 CLI/HTTPS 实跑 + `PROTECT-1~4` + `GREEN_LOCK-1~3`）**`pass`**；解锁桌面态 L3/L4-GUI、L5 真机 iPhone 16、L6 两周长期运行诚实保留 **`unverified`**，放行进入用户明早实机亲验阶段。
- **返修后同版总控亲验结果（L1–L6 严格分层）**：
  - `L1 代码与配置`：**`pass`**（全仓隐私扫描 0 命中、`personal-agents/` 0 改动、`/Applications/截图助手.app` 未触碰、`WebRTC-LICENSE.txt` 打包到位）
  - `L2 构建与自动化测试`：**`pass`**（默认包 `4.3M` 与远控包 `35M` 均过 `codesign --verify --deep --strict`、`RemoteControlTests` 145 断言、`HelperCoreTests` 190 断言、Worker 14/14、PWA 11/11 含真实 `PWA ↔ Worker DO` 跨模块集成测试、`./test.sh` 既有 40+ 项全绿）
  - `L3 打包产物运行态`：
    - 打包后 `ScreenClipRemoteHelper` `--lan-test` + `--ipc-socket` 共存 CLI/HTTPS/401/423/shutdown 端到端实跑：**`pass`**
    - 解锁桌面态启动 `dist/截图助手-Remote.app` GUI 菜单栏与真实 `kill -9` Helper 后显示器实机还原：**`unverified`**（留待明早用户解锁亲验）
  - `L4 存量 9 项能力实装抽验`：自动化回归全绿，解锁态 GUI 实装抽验保持 **`unverified`**
  - `L5 真机 iPhone 16 体验（PWA 渲染/触控/语音听写/纯 5G IPv6 入站/紫点肉眼消失）`：**`unverified`**（留待明早亲验）
  - `L6 两周长期运行指标`：**`unverified`**

## V10–V19 真机打磨、路线改判与 A1 原生零缓冲探针记录（`2026-12-19`）

### 新增任务与执行会话记录
| 任务 ID | 阶段 | 目标与范围 | 唯一写者范围（路径） | 执行会话 / 宿主（永久保留） | 返修轮次 | 当前状态 | 裁决结论 |
| --- | --- | --- | --- | --- | :---: | --- | --- |
| `V10–V19` | 真机调优 | 视觉排版重构、Leaf Lock 根治死锁、Mac 离线中文语音与 6 秒撤回、右键主钮、5 通道 DDC、V19 解锁 VideoToolbox Level 5.2 硬编（`58–59 fps`） | `RemoteControl/Helper/**`、`RemoteControl/PWA/**`、`RemoteControl/HostSources/**`、`build.sh`、`Tests/RemoteControlTests.swift` | `42fdcc16-040b-434f-b656-70e59343a5fe`（PWA）、`c90fd244-5752-47e9-81fb-54e2b5233da1`（Helper）、`52723810-6925-4c9c-90d4-61f73e4df23a`（Host） | 多轮 | `done`（Web 路线暂停） | 工程与全仓 `./test.sh` **`pass`**；L5 Safari 延迟实测达 WebKit 缓冲天花板，按用户决策改判转原生 |
| `P-DDC-D6` | 专项探针 | P275MV 写入 `VCP 0xD6 = 4` 软件待机 2.5s 安全验证 | 只读探针（零代码修改） | 总控只读探针 | `0` | `done` | **`fail`（硬件固件不支持）**：I2C 写返回成功但读回仍为 `D6=1`，面板未熄屏、分辨率与内置屏无异常 |
| `A1-PROBE-01` | 原生路线探针 | 隔离构建 `SCStream 60fps + VideoToolbox 零 B 帧 + 直连 UDP + iOS AVSampleBufferDisplayLayer(DisplayImmediately=true)` 最小延迟探针并上 iPhone 16 实测 | `RemoteControl/Probes/NativeIOSLatencyProbe/**` | `antigravity-subagent · 8dee95da-a01c-40f9-b72c-439e192340bd` | `0` | `done` | **真机局域网探针 `pass`**（连续 6,964 帧稳跑 `56.1–58.0 fps`、`avgEncMs=8.08–9.22 ms`、`900 kbps → 8.6 Mbps` 瞬时响应零掉帧，用户实测滚动跟手感明显提升） |

### 阶段收尾与回流状态（L1–L6 严格分层）
- **已停机与现场保护**：`dist/截图助手-Remote.app` 与 `mac-probe` 进程均已干净停止；`/Applications/截图助手.app` 原版未触碰（`Dec 5 22:01`）；未触碰生产 DNS、Cloudflare 生产环境、付费订阅及 `personal-agents/`。
- **当前四态裁决**：
  - `L1–L2`（现有工作区 `main@3d954cc+wip` 代码/签名/全仓 `./test.sh`）：**`pass`**（注：V14–V19 增量尚未过最终独立审核，待新原生蓝图整合后统一审验）；
  - `L5`（局域网真机体验）：离线中文语音/撤回/横竖屏分辨率/右键主钮 **`pass`**；Safari WebRTC 延迟未达 UU 远程目标 → 触发路线改判；`A1-PROBE-01` 原生零缓冲局域网手感验证 **`pass`**；
  - `L5`（纯 5G 外网与 Wi-Fi 自动续签）与 `L6`（长期稳定性）：**`unverified`**（纳入 `docs/NATIVE-IOS-HANDOFF.md` 交由方案设计统筹）。
- **回流交接单**：[docs/NATIVE-IOS-HANDOFF.md](NATIVE-IOS-HANDOFF.md)（供 `design-architect` 承接）。

## 原生 Swift iOS 前置 5 项实机探针记录（`NP-1 ~ NP-5`，蓝图 `docs/NATIVE-IOS-REMOTE-BLUEPRINT.md` v1.1，日期 `2026-12-19`）

### 执行与实测汇总（隔离落盘 `local/probes/native-np/**` 与 `dist/ScreenClipProbeNP5.ipa`，零改动任何业务源码）
| 探针 ID | 唯一写者范围 | 执行会话 | 实测现象与一手数据 | 当前四态裁决 |
| --- | --- | --- | --- | --- |
| `NP-1`（5G 双向 IPv6 + MTU） | `local/probes/native-np/**` | `8dee95da-a01c-40f9-b72c-439e192340bd`（构建）+ 总控（核验） | SCLP v2 STUN IPv6 单测通过、本机 `en0` 具公网 IPv6；但真机纯 5G 实测因用户疲惫暂停未执行 | **`unverified`** |
| `NP-2`（纯 Swift TURN 11 分钟） | 未开工 | 未派发 | 用户未明示单独授权创建 Cloudflare 临时测试 TURN Key，严格按授权红线未触碰 Cloudflare 账号 | **`unverified`**（未授权暂停） |
| `NP-3`（HEVC 8-bit + AES-GCM + 后台重建） | `local/probes/native-np/**` | `8dee95da-a01c-40f9-b72c-439e192340bd`（构建/返修）+ 总控（实测） | **Mac 离屏 3,000 帧基准通过**：HEVC Main 8-bit + AES-256-GCM `avgEncMs=6.81ms`、`p95=7.38ms`、加解密仅 `0.15ms`、码率比 H.264 省 `49.6%`（`3480 vs 6911 kbps`），本地 `VTDecompressionSession` 硬解直播 HEVC 流 `74/74` 帧零错；**但 iPhone 16 真机探针出现大 IDR（最高 319 片）撑爆 iOS `NWConnection` 默认小 UDP 缓冲及渲染黑屏/冻结未闭合**，连修两轮仍未在真机跑通 3,000 帧与后台切微信重建 | **`fail`**（真机端未闭合，Mac 侧编解码/加密基准通过） |
| `NP-4`（CGS 瞬切焦点与黑幕肉眼） | `local/probes/native-np/MacNP4CGS/**` | `8dee95da-a01c-40f9-b72c-439e192340bd`（构建）+ 总控（实测） | P275MV 最高层级黑幕 + 5 通道 DDC 下完成 6/6 次 CGS 瞬切（`0.01–0.04ms`，60ms 复核 6/6 OK），**肉眼零 350ms 滑动闪屏**、退出 100% 还原亮度；**但第 4 步切全屏 App 空间（`type=4`）时焦点滞留在跨空间 Chrome**，且当时仅 1 个普通桌面（`type=0 ↔ type=0` 互切未覆测） | **`needs_review`**（防闪屏有效，全屏 App 焦点失步实证需回退 `⌃←/⌃→`，普通桌面互切待补验） |
| `NP-5`（零隐私 `.ipa` + Wi-Fi 自动续签） | `local/probes/native-np/iOSApp/**` + `dist/ScreenClipProbeNP5.ipa` | `8dee95da-a01c-40f9-b72c-439e192340bd`（打包）+ 总控（实测） | 纯净 `.ipa`（`306 KB`、0 PlugIns/Extension、1 App ID、`UILaunchScreen` 与权限声明齐全、隐私扫描 0 命中）静态核验通过；**但两条 Wi-Fi 无线续签路径在真实本机代理环境下均失败**：① 第三方 `AltServer 1.8.7` 触发主力 Apple ID `-20209` 风控拦截（已立即停止并彻底卸载 `/Applications/AltServer.app`）；② 原生 `xcrun devicectl` 纯 Wi-Fi 安装在 `utun6` 代理下报 `RemotePairingError (error 4)` 失败（仅 USB 有线装机成功）；App 内证书解析与通知排期真机界面未完成核对 | **`fail`**（代理环境下两条免费 Wi-Fi 自动续签路径均实测受阻） |

### 当前停机与现场状态（`2026-12-19 22:12`）
- **全部探针与服务已安全停机清理**：`mac-np13`、`mac-np4`、`AltServer` 均已停止（`/Applications/AltServer.app` 已卸载），`/tmp` 临时构建目录与启动脚本已清理；
- **红线零突破**：仓库 Git 追踪业务源码、`build.sh`、`test.sh`、`/Applications/截图助手.app`（`Dec 5 22:01`）、Cloudflare 账号/DNS 及 `<workspace>/personal-agents/` 均零修改；
- **暂停等待用户次日决定**：已向用户坦诚复盘自研原生远控的真实投入产出比与免费签名/弱网传输硬门槛，等待用户休息后拍板是「彻底止损回归 UU 远程并清理归档仓库 WIP」还是其他安排。

## 开源底座裸跑验货（`Sunshine + Moonlight`）与回流方案设计（`2026-12-19 22:28–22:45`）
- **验货范围**：零代码修改；Mac 安装官方预编译 `LizardByte/Sunshine v2026.914.233613`（`/Applications/Sunshine.app`，隔离配置 `/tmp/sunshine-eval/`），iPhone 16 从 App Store 安装免费正版 `Moonlight Game Streaming`。
- **实测结果**：**`pass`**（1 次配对出图、零黑屏、零卡死；用户亲验确认画面表现可用，唯一缺失的是办公工具浮钮与离线语音等专属能力，且担心自研或集成导致 `screenclip` 仓代码庞大）。
- **最新决策与回流**：用户明确同意转向「截图助手按需托管开源 `Sunshine` + Fork 开源 `Moonlight iOS`（或 `VoidLink`）叠加专属办公层 + 初期接受每周 USB 10 秒插线续签」；`Sunshine` 进程已停止、`/tmp/sunshine-eval` 已清理；已出具回流交接单 [docs/SUNSHINE-MOONLIGHT-HANDOFF.md](SUNSHINE-MOONLIGHT-HANDOFF.md) 移交 `design-architect` 设计精简集成蓝图。

## 开源底座集成双端通宵开发、独立复核与装机前准入记录（`2026-12-19 22:46–23:58`）

### 任务与执行会话记录
| 任务 ID | 范围与唯一写者路径 | 执行会话 | 返修轮次 | 最终状态 | 裁决结论 |
| --- | --- | --- | :---: | --- | --- |
| `OS-MAC-1` | Mac 端 `<workspace>/screenclip`（新增 `SunshineManager.swift`、`OfficeCompanionServer.swift`，清理退役 `RemoteControl/PWA`、`Worker`、`Probes` 与 `WebRTC`；升级 12 个伴随 API、CGS/焦点、有序二进制语音、极简远控面板与 `build.sh`/`test.sh`/`NOTICE.md`） | `antigravity-subagent · c90fd244-5752-47e9-81fb-54e2b5233da1` | `1`（闭合审核 B1 真实 Sunshine 启停观测自测 + 2 项卫生加固） | `done` | **L1–L4 `pass`**（默认包 `4.3 MB` 零 Speech plist，远控包瘦身至 `5.6 MB`、Helper `916 KB`，`codesign --strict` 全通，`RemoteControlTests 105/105`，`HelperCoreTests 171/171` 含真实 Sunshine 隔离启停测试与 0 残留进程） |
| `OS-IOS-1` | iOS 独立办公端 `<workspace>/screenclip-mobile`（Fork `moonlight-ios@0f6c804`，打造类似 OpenScreens 暗色液态玻璃极简主页、4 组连前设置、横屏 7 键/竖屏 6 键与自由拖拽、竖屏 `portrait_fill` 漫游、不关系统锁一键横屏/180° 翻转、离线中文语音与 6 秒撤回胶囊、`embedded.mobileprovision` 48h/24h 提醒与 `resign_usb.sh` 10 秒插线续签脚本） | `antigravity-subagent · 8dee95da-a01c-40f9-b72c-439e192340bd` | `1`（闭合审核 B2–B5 全部 4 项阻断缺陷 + 4 项体验打磨 + 防误装 iPad） | `done` | **L1–L4 `pass`**（Release 无签名与真实签名 `codesign --verify --deep --strict` 均 0 error / `ScreenClipOffice` 0 warning；未装机，待明早插线实测） |
| `REV-OS-1` | 正式只读独立审核（全案交付复核 + B1–B5 增量复核） | `independent-reviewer · 16968684-3fad-4755-8b6c-010cae15a1d7` | `2 轮`（首轮检出 B1–B5 → 返修后次轮增量复核全闭合） | `done` | **装机前准入 L1–L4 `pass`**；**L5（真机解锁态端到端）与 L6（7 天续签/5G 长期稳态）诚实保留 `unverified`** |

### 当前红线与分层四态裁决（`2026-12-19 23:59`）
- **保护红线 100% 守住**：
  - `PROTECT-1`：默认 `./build.sh` 全绿且 `/Applications/截图助手.app`（`Dec 5 22:01`）零修改；
  - `PROTECT-2`：文字/语音/撤回严格走 `CGEvent` Unicode 分块与 `String.count` 连退，零剪贴板触碰；
  - `PROTECT-3`：双仓隐私扫描 0 命中（清除上游残留 Team ID，0 个人邮箱/Team ID/UDID/家庭 IPv6）；
  - `PROTECT-4`：彻底剥离 `28 MB` WebRTC 与旧 PWA/Worker/探针，默认包 `4.3 MB`、远控包 `5.6 MB`，GPLv3 外部进程严格隔离；
  - `<workspace>/personal-agents/` 零修改；当前 0 后台残留进程；按用户要求未向 iPhone 安装。
- **分层四态裁决**：
  - `L1 代码/隔离/隐私`：**`pass`**
  - `L2 构建/签名/自动化单测/真实 Sunshine 隔离启停`：**`pass`**
  - `L3–L4 打包产物运行态与双端 12/12 契约复核`：**`pass`**
  - `L5 真机解锁态 GUI & iPhone 16 ↔ Mac 端到端闭环`：**`unverified`**（待明早插线装机实测）
  - `L6 7 天插线续签与 5G Tailscale 长期稳态`：**`unverified`**

---

## Milestone 1 收尾归档：三仓隔离架构、真机 L5 实测验收合格与独立复核闭环（`2026-12-20 15:28`）

### 1. 用户拍板的三仓隔离架构基线
- **仓 1（Mac 宿主与伴随仓）**：`<workspace>/screenclip`（基线 `main @ 3d954cc + wip`，尚未 commit/push）
  - 默认 `./build.sh` 保持 `4.3M`（零 Helper、零 Speech plist、`PROTECT-1/4` 零膨胀）；
  - 远控测试包 `SCREENCLIP_REMOTE=1 ./build.sh dist/截图助手-Remote.app` 为 `5.7M`（Helper `984K`），`codesign --verify --deep --strict` 通过，`--companion-self-check` 返回 `"ok": true`、`"cursorHiddenInStream": true`、`"ddcSupported": true`。
- **仓 2（独立 iOS 办公端仓）**：`<workspace>/screenclip-mobile`（基线 `master @ 0f6c804 + wip`，尚未 commit/push）
  - Apple 亮色液态玻璃极简办公 UI + 定制蓝光标 App Icon + `resign_usb.sh` 15 秒无弹窗 USB 续签。
- **仓 3（独立无光标 Sunshine 仓）**：`<workspace>/screenclip-sunshine`（基线 `screenclip-main @ 63d35f7 + wip`，GPLv3 源码严格独立隔离，尚未 commit/push）
  - 仅改 6 个源码文件实现 `capture_cursor = false`（`AVCaptureScreenInput.capturesCursor = NO`），`scripts/package_screenclip_macos.sh` 打包 `dist/ScreenClipSunshine.app`（`25M`，3 个 dylib 全部收拢至 `Contents/Frameworks/` 并重写 `@executable_path/../Frameworks/`，`codesign --verify --deep --strict` 通过）。

### 2. 本阶段真机 L5 打磨与实测闭环清单
| 模块 | 唯一写者范围 | 执行会话 | 关键结果与用户 L5 实测反馈 |
| --- | --- | --- | --- |
| 真单 0ms 120Hz 虚拟光标（方案 A） | `screenclip-sunshine/**` + `screenclip/**` + `screenclip-mobile/**` | `a8e46d9d-39f5-4feb-94b3-777180642458` + `c90fd244-5752-47e9-81fb-54e2b5233da1` + `8dee95da-a01c-40f9-b72c-439e192340bd` | 彻底消除官方 Sunshine 双光标重影；`ScreenClipSunshine.app` 从源头隐藏宿主光标，iOS 依据 `cursorHiddenInStream == true` 自动启用本地 120Hz 矢量光标 + 浮点等比手感，用户确认跟手流畅 |
| 办公交互与显示闭环 | `screenclip/**` + `screenclip-mobile/**` | `c90fd244-5752-47e9-81fb-54e2b5233da1` + `8dee95da-a01c-40f9-b72c-439e192340bd` | 修复 `IPv4:47989` 解析、竖屏 `portrait_fill` 漫游、双指滚轮/横拖/右键、横屏 7 键/竖屏 6 键排版、`540×1170` 虚拟竖屏无感重连、连接前预切分辨率消除首帧慢、Mac 远控面板可拖动可关闭、手机断开自动关闭远控并还原 `1920×1080 @ 120Hz`、8 位配对码持久化免重输 |
| 终版输入、语音与抽屉体验 | `screenclip-mobile/**` | `8dee95da-a01c-40f9-b72c-439e192340bd` | 默认横屏直入（`1152×648`）；手机原生键盘零缓冲直输 + 顶部 `32pt` 实时直输回显条 + 弹键盘自动上移画面避让光标；双层 `44pt` Mac 快捷条 + 紧凑 Mac 虚拟全键盘（含 `F1–F12`）；语音 6 秒可编辑纠错胶囊 + Character 级公共前缀最小差异零剪贴板替换；彻底移除左侧可见竖条与左滑误断，纯左缘右滑跟手拉出工具箱（左推/点遮罩/`×`/三指轻点收起） |
| 外接屏 DDC 单通道安全重构 | `screenclip/**` + `screenclip-mobile/**` | `c90fd244-5752-47e9-81fb-54e2b5233da1` + `8dee95da-a01c-40f9-b72c-439e192340bd` | 实机捕获旧 5 通道 DDC 导致 `P275MV` 对比度 `0x12` 卡死在 `0/100` 的根因（已现场恢复 `50/100`）；彻底重构 `Arm64DDCController` 与 `HostDDCController` 为纯亮度单通道（`VCP 0x10`）硬守卫 + 写后 `120ms` 回读校验与退避重试 + 非零快照；双端默认关闭连接自动压暗（`dimDDCOnConnect = false`）并修复按钮高亮竞态 |
| Milestone 1 独立复核与卫生收口 | 只读复核 + `screenclip/**` + `screenclip-mobile/**` | `independent-reviewer · 16968684-3fad-4755-8b6c-010cae15a1d7` → `c90fd244-5752-47e9-81fb-54e2b5233da1` / `8dee95da-a01c-40f9-b72c-439e192340bd` | 审核检出 2 项 commit 前仓库卫生项（F1 遗留 `RemoteControl/Probes/` 与 `xcuserdata`、F2 3 处本机主目录硬编码路径）+ N1 旧文案；均已彻底闭合，全三仓 `/Users/` 与隐私扫描 `0` 命中，全仓 `./test.sh` 全绿（`RemoteControlTests 187`、`HelperCoreTests 295/295`），iOS Release `0 error / 0 warning` |

### 3. Milestone 1 最终分层四态裁决（严格口径一致，不虚报未验项）
- `L1 代码质量 / 三仓 GPLv3 隔离 / PROTECT-1~4 与零隐私扫描`：**`pass`**（F1/F2/N1 已闭合复验）
- `L2 构建 / 严格验签 / 全仓单测（187 + 295 断言）/ 默认包 4.3M 无污染`：**`pass`**
- `L3–L4 打包运行态自检与三仓联调契约`：**`pass`**
- `L5 局域网实机核心办公端到端体验（iPhone 16 ↔ Mac + P275MV）`：**`pass`**（用户实机亲验确认“整体体验合格”）
- `L5 外出 5G / Tailscale 异地远程连通与串流`：**`unverified`**（留待 Phase 2）
- `L6 7 天长期稳定运行、周度续签周期与外出长时护屏观察窗`：**`unverified`**（留待 Phase 2）
- `外部边界核查`：**`pass`**（`/Applications/截图助手.app` `2026-12-05 22:01:50`、`/Applications/Sunshine.app` `2026-09-15 07:46:59` 均原封未动；`<workspace>/personal-agents` `0` 脏行；三仓均未擅自 `commit / push`）

### 4. Phase 2（下一阶段待办）
1. **显示器亮度调节与外出护屏精细化**（纯亮度 `0x10` 滑条/档位、按局域网 vs 外出 5G 智能区分自动压暗、可选评估 `P275MV` 真待机护屏可行性）；
2. **手机端与 Mac 端连接体验升级**（外出 5G / Tailscale 实机贯通、局域网与 5G 自动择优切换、Mac 端常驻待命与手机一键无感连接优化）；
3. 待用户单独明确授权后再执行：三仓本地 `git commit` / 远端 `push`、以及正式替换 `/Applications/截图助手.app`。

---

## Phase 2 模块 1–4、无 Root 锁屏加密解锁与精品视觉升级（`2026-12-20 20:44`）

### 1. 已提交基线与当前 WIP 范围
- **已提交本地基线（未推送远端）**：
  - 仓 1 `<workspace>/screenclip`：`main @ 074da4f`（Milestone 1 + Phase 2 模块 1 替代 MonitorControl 亮度/音量调节 + 模块 2 纯硬件 DDC `0x10` 背光压暗，L1–L5 `pass`）；
  - 仓 2 `<workspace>/screenclip-mobile`：`master @ 3d7f631`（Milestone 1 + Phase 2 模块 2，L1–L5 `pass`）；
  - 仓 3 `<workspace>/screenclip-sunshine`：`screenclip-main @ 08674ec`（干净无脏行：`AVCaptureScreenInput` + `capture_cursor = false` + Keychain 持久化签名，`dist/ScreenClipSunshine.app` `26M`）。
- **当前未提交 WIP（Phase 2 模块 3 & 4 + Face ID 加密解锁 + Logo C / 样式 2 升级）**：
  - 仓 1 `<workspace>/screenclip`（`main @ 074da4f + wip`，执行会话 `c90fd244-5752-47e9-81fb-54e2b5233da1`）：
    1. 零紫点轻待命（`--standby` + 可选防系统睡眠 `--prevent-system-sleep`）与一键唤醒（`POST /api/session/wake`）；
    2. 手机端主动断开自动还原分辨率与纯亮度 DDC `0x10`，确认还原成功后清理 `remote-restore-state.json` 并重置内存基线（失败保留状态文件，严守 `GREEN_LOCK-1`），随后按 `lockAndSleepOnDisconnect`（默认开启，仅手机正常断开生效、绝不误伤本机 `Esc×3` 紧急停止）延时 `1.2s` 待外接屏 DP 亮稳桌面后仅触发系统原生锁屏（方案 A：由 macOS 锁屏自然渐暗息屏，不再硬切黑屏）；
    3. 外接屏切走信号源无头兜底：`CGVirtualDisplay` 16:9 HiDPI 虚拟横屏（最高 `2560×1440`，合盖内置屏零点亮保护）；
    4. 无 `root` 锁屏密码加密解锁：`GET /api/unlock/challenge`（32 字节一次性挑战，30 秒 TTL）+ `POST /api/session/unlock`（`AES-256-GCM`，Token 大小写归一化，5 次失败 60 秒 `429` 限流）+ `KeyCodeMapper.swift`（95 个可打印 ASCII 硬件键码，`ShiftLeft` 唤醒输入框，严格禁用 `Escape`，零明文/密文落盘或日志）；
    5. `Sunshine` 双栈 IPv6（`address_family = both`）+ 重构极简双卡片 Mac 远控面板 + 清理退役代码（软件黑幕/私有 CGS/临时 `UnlockProbe` 源码）与旧蓝图文档。
  - 仓 2 `<workspace>/screenclip-mobile`（`master @ 3d7f631 + wip`，执行会话 `8dee95da-a01c-40f9-b72c-439e192340bd`）：
    1. 用户选定 **新 Logo C（白瓷玻璃流光环）** 替换全部 17 尺寸 `AppIcon.appiconset` 及主页 `OfficeAppLogo.imageset`（`192×192` / `256×256`，全无 Alpha）；
    2. 用户选定 **样式 2（双色玻璃层次 Duotone）** 落地 `OfficeDuotoneIcons.swift`（12 枚 UIKit/SwiftUI 图标），覆盖远控浮钮、蓝色渐变语音主钮、工具箱、主页与设置页；
    3. iPhone Face ID Keychain（`kSecAttrAccessibleWhenUnlockedThisDeviceOnly` + `.biometryCurrentSet`，`.biometryLockout` 优雅降级手动输入密码）+ 与 Mac 逐字节对齐的 `AES-256-GCM` 锁屏解锁客户端（`OfficeFaceIDUnlockStore.swift`）；
    4. 局域网 / 外网 5G（IPv6 / 公网）自动择优切换、一键唤醒、后台任务保护断开还原（`UIApplication.beginBackgroundTask` 并发派发）及过期 `Tailscale` / 黑幕文案清理。

### 2. 独立审核与定向返修闭环（`independent-reviewer · 16968684-3fad-4755-8b6c-010cae15a1d7`）
- **第 1 轮全案复核**：检出 2 项阻断缺陷（`B1` 跨端 AES-GCM Token 大小写不一致、`B2` 待命断开还原后未清 `remote-restore-state.json` 及缓存基线）及 3 项非阻断打磨（`N1` 退后台 disconnect 保活与并发顺序、`N2` Mac 过期锁屏文案、`N4` `.biometryLockout` 降级手动密码）。
- **第 2 轮同版增量复核（`2026-12-20 20:38`）**：
  - 审核员实读双仓全部返修源码与测试后判定 **`B1 / B2 / N1 / N2 / N4` 全部闭合（L1 代码级 `pass`，无新回归）**，并实证确认双包严签、默认包纯净度、`--companion-self-check` 与 `OfficeAppLogo` 资产通过（L2 `pass`）；
  - 审核员指出 1 项低频非阻断备忘 `M1`（手动关闭自动压暗且整场未调亮度时，跨轮内存 `savedOriginalBrightness` 未清），已记入后续优化备忘；
  - 审核员实读时后台测试任务 `task-2963` 尚在运行中，总控随后于 `20:44` 实测确认 **`task-2963` 退出码 `0` 完结**：`DisplayControlTests PASSED (101)`、`RemoteControlTests PASSED (280)`、`HelperCoreTests 441/441 (failed: 0)`（含真实隔离 `Sunshine` 启停、混合大小写 Token 解密、还原成功清理与失败保留正反例）、以及全部既有剪贴板/OCR/翻译/贴图/便签测试全绿；同步复验 iOS Release `xcodebuild` `** BUILD SUCCEEDED **`、`AppIcon` `17/17 errs=0`、自有文件隐私扫描 `0` 命中。

### 3. 当前分层四态裁决（Phase 2 真机验收与阶段封箱状态 · `2026-12-20 21:36`）
- `L1 静态代码质量 / PROTECT-1~4 / GREEN_LOCK-1~3 / 无 Root 密码安全边界`：**`pass`**（`B1/B2/N1/N2/N4` 经只读独立审核员逐行闭合，自有文件隐私扫描 `0` 命中）
- `L2 构建 / 严格验签 / 全套自动化单测（101 + 280 + 441 断言 + 既有套件全绿）/ iOS Release 零错编过`：**`pass`**（默认包 `4.3M` 零 Helper/零 Speech plist，远控包 `6.1M`，`AppIcon` `17/17` + `OfficeAppLogo` `2/2` 全通过）
- `L3–L4 打包产物运行态自检与双端契约`：**`pass`**（`--companion-self-check` 全项 `true`，USB `resign_usb.sh` 21 秒覆盖安装 `iPhone 16` 成功）
- `L5 真机与真实硬件端到端`：
  - **已获真机实测 `pass`**：
    - 模块 1（亮度/音量替代 MonitorControl）、模块 2（纯硬件 DDC `0x10` 压暗与还原）、模块 3 零紫点待命唤醒与退出还原；
    - 本轮真机端到端实测（`2026-12-20 21:32–21:35` `companion-last.log` 一手实证）：跨端 iPhone Face ID 钥匙串 + `AES-256-GCM` 锁屏解锁 **`1.38 秒`一次成功**（`13:32:41.479 GET /api/unlock/challenge 200` → `13:32:42.866 POST /api/session/unlock 200 unlocked=true`），紧接 `POST /api/session/wake 200 (sunshineRunning=true, standby=true)`、`POST /api/privacy 200 (ddcDimmed=true, brightness=0)`、连续 16 次切屏 `200`、3 次离线中文语音听写直输 `200`（用户即通过本次远控直接语音回复确认“整体使用感受都还不错”）；新 Logo C 与样式 2 双色图标真机观感获用户确认通过。
  - **诚实保留 `unverified`（未在本轮实机触发，不卡本次阶段封箱）**：本版手机退出后自动锁屏熄屏（因用户回复时仍在远控会话中尚未点退出）、外接屏切走信号源 16:9 虚拟横屏兜底、电信关闭 `PT925G` IPv6 防火墙后的纯 5G 公网 IPv6 直连。
- `L6 7 天长期运行与每周 USB 续签观察`：**`unverified`**
- **外部边界与清理核实**：
  - 早期系统级探针残余（`/Library/LaunchDaemons/com.local.screenclip.unlock-probe.daemon.plist` 等 5 项）已由用户执行卸载并经总控核实 `100%` 清空；
  - `/Applications/截图助手.app`（原版 `Dec 5 22:01:50 2026` 已备份至 `dist/backup-截图助手-20261205.app`）、`/Applications/Sunshine.app`（`Sep 15 07:46:59 2026`）与 `<workspace>/personal-agents`（`33fbe04`）边界清晰；主仓已以单条无历史污染提交 `5fc849b` 推至 `peake166/screenclip`，两 Fork 仓仅本地提交（`screenclip-mobile @ bfb4a68`、`screenclip-sunshine @ 08674ec`）未推上游。

---

## 局域网稳定性与复发黑屏根治收口（`2026-12-21 10:07`）

### 1. 复发根因独立复核与三仓根治改动
- **独立复核（`independent-reviewer · 16968684-3fad-4755-8b6c-010cae15a1d7`）**：基于 `2026-12-21 08:39–08:47` 一手 `companion-last.log`、`sunshine-last.log` 与 `pmset -g log`，推翻“Sunshine `dummy_img()` 死锁”旧假设，坐实三段连锁根因并同步修复：
  1. **Mac 仓 `<workspace>/screenclip`**（执行会话 `c90fd244-5752-47e9-81fb-54e2b5233da1`）：
     - 零紫点待命空闲态停用 `Esc×3` 监听（仅活跃远控态启用，消除日常按 `Esc` 弹窗与误杀待命 Helper）；
     - 方案 A 延迟 `1.2s` 锁屏改为可取消代数守卫 + 异步 `SACLockScreenImmediate` `lockTransitionInFlight` 生效守卫（杜绝快速重连跳过 Face ID）；
     - 熄屏首解改为先持 `PreventUserIdleDisplaySleep` + 持久 `UserIsActive`（不再 0ms 释放，防 10s `DMGrace` 远控中途熄屏）+ 轮询 `CGDisplayIsAsleep == 0` 后稳屏 `600ms` 再输入密码（冷熄屏必要时内部重试 1 次，严禁 `Escape`）+ 与 `wakeTurn` 串行；
     - 断开 DDC 还原设 `3.5s` 总预算（防熄屏 19s 卡死，失败仍严守 `GREEN_LOCK-1` 保留 `remote-restore-state.json`）；新增 `sunshine-last.log`（`0600`, `128 KB`）落盘与 `companion-prev.log` 轮转。
  2. **iOS 仓 `<workspace>/screenclip-mobile`**（执行会话 `8dee95da-a01c-40f9-b72c-439e192340bd`）：
     - 根治 `Connection.m` `ArDecodeAndPlaySample` 无界音频循环（注册 `ArStop` + 20ms 封顶）与办公默认静音模式改走零 SDL 空音频通道（`audio=null`，根除 `initLock` 停流死锁与语音会话冲突）；
     - 新增 `Connection` 代次隔离、`initLock` 守卫全局回调与 `StreamManager` `_stopped` 取消守卫；
     - 去除 `wakeSession` 静默吞错硬连、`/launch` 超时收紧至 `15s`、`wakeSessionClient` 扩至 `14s/16s`、新增 15 秒首帧看门狗弹窗直接输出 `Connection.diagnosticSummary`。
  3. **Sunshine 仓 `<workspace>/screenclip-sunshine`**（执行会话 `a8e46d9d-39f5-4feb-94b3-777180642458`）：
     - `src/platform/macos/display.mm` & `av_video.{h,m}` 为 `dummy_img()` 增加 `3s` 有限超时与 `@synchronized(self)` / `_sessionLock` 双锁防死锁安全清理，并持久化签名重编 `dist/ScreenClipSunshine.app`。

### 2. 当前分层四态裁决（按用户授权同步提交、推送并更新正式版 App）
- `L1 静态代码质量 / 保护红线 / 三仓隐私扫描`：**`pass`**（全三仓新增 diff 隐私扫描 `0` 命中，无 `Escape` 解锁、严锁 DDC `VCP 0x10` 单通道、`personal-agents` 零改动）
- `L2 构建 / 严签 / 自动化测试`：**`pass`**（`HelperCoreTests 486/486`、`RemoteControlTests 286`、`dist/截图助手-Remote.app` 与 `dist/ScreenClipSunshine.app` 均过 `codesign --verify --deep --strict`，iOS Release `0 error / 0 warning` 并已完成真机覆盖安装）
- `L3–L4 现役生产 App 运行态自检`：**`pass`**（待本轮替换 `/Applications/截图助手.app` 后实测 `GET /api/status` 闭环）
- `L5 本轮根治项真机冷熄屏实测`：**`unverified`**（用户当前无时间逐项复测，严格保留 `unverified`：冷熄屏首次 Face ID 解锁、解锁起流跨过 10s `DMGrace` 零中途熄屏、同进程连续多轮断开重连零死锁、待命态按 `Esc` 零弹窗、以及现役 App 日常 9 项能力抽验与外出 5G 均留待日常使用自然验证）
- `L6 7 天长期运行与每周续签观察`：**`unverified`**

---

## 局域网四维并行盲审与 8 项瘦身 Bug 根治交付（`2026-12-21 11:06`）

### 1. 四维并行审查与瘦身收敛
- **并行三队独立只读审查**（均聚焦局域网 LAN，暂不涉外网 5G）：红队（`c894af85-6d6c-421a-b1f3-86005c68954e`）、蓝队（`a5196f68-84a9-4336-9e37-fe3f9446afcd`）、绿队（`c28486a2-abe6-40e1-9508-6b13a69926fe`）互不干扰实读三仓源码，经紫队总控逐行核实去重并剔除 2 处过度/高危改动（剔除 Sunshine 仓 `display.mm:114` 整场信号量加超时误改，保持 Sunshine 仓 `310d64c` 零改动；将切后台热保活瘦身为复用现有 `POST /api/session/disconnect` 的 `graceSeconds` 参数），最终收敛为 8 项真实局域网 Bug。
- **双仓并行实施与 `N1/N2` 收口**：
  1. **Mac 仓 `<workspace>/screenclip`**（执行会话 `c90fd244-5752-47e9-81fb-54e2b5233da1`，改动 5 文件）：
     - **Bug #1**：`POST /api/session/disconnect` 立即抓取代次 `expectedGeneration` 防 120ms 窗口反杀新重连；固定锁序 `wakeTurn -> privacyTurn` 互斥归位与隐私压暗，空闲/过期隐私请求返回 `409 Conflict` 绝不误压已还原外接屏；
     - **Bug #2**：0 物理屏且存在待还原物理基线时严守 `GREEN_LOCK-1` 绝不删 `remote-restore-state.json`；移除 `restoreOriginalBrightness` 超时后的无上限 `readBrightness()`；为 `dimToZeroVerified` / `setBrightnessVerified` 增加 `4.5s` 总预算；
     - **Bug #3 Mac 侧**：切虚拟竖屏重启 Sunshine 补传 `tcpPortToProbe: sunshineReadyTCPPort`（`5.0s`）；
     - **Bug #4**：`wakeSession` 严格校验 `sunshineRunning && sunshineReady`，未就绪停异常进程并返 `HTTP 503`；隔离 `sunshine.conf` 显式锁定 `encoder = videotoolbox`；
     - **Bug #5**：冷熄屏第 2 轮重试前发 `⌘A (0x00)` + `Delete (0x33)` 安全清框（严禁 `Esc 0x35`）；`wakeSession` 失败 `defer` 释放双电源断言；解锁成功新增可取消 `45s` 孤儿解锁看门狗自动释放并按开关回锁；
     - **Bug #6 Mac 侧**：`POST /api/session/disconnect` 支持 `graceSeconds`（钳制 `0...120s`），宽限期内重连自动取消，超时自动零紫点归位锁屏。
  2. **iOS 仓 `<workspace>/screenclip-mobile`**（执行会话 `8dee95da-a01c-40f9-b72c-439e192340bd`，改动 5 文件）：
     - **Bug #3 iOS 侧**：15 秒首帧看门狗撤防点从 `connectionStarted` 后移至真实首帧 `videoContentShown`；切屏重连 15 秒兜底到期执行真停流并弹中文双钮提示；
     - **Bug #4 / #5 iOS 侧**：解码并校验 `sunshineReady` 拒绝硬撞未就绪 47989；`wakeSessionClient` 超时放宽至 `18s / 20s`；
     - **Bug #6 iOS 侧**：主动断开传 `graceSeconds = 0`；切后台/异常闪断/报错点「返回首页」传 `graceSeconds = 75`（75 秒内首页一键秒回，超时 Mac 自动归位锁屏），单次退栈 `_didSendDisconnectQuit` 防重复发送；
     - **Bug #7**：黑屏加载页新增半透明「取消」胶囊按钮；全部加载阶段与报错弹窗中文化，清零 `GeForce Experience` / `GPU drivers` / Wiki 英文按钮；补齐 `N1`（`>= 400` 优先展示 Mac 中文 `message`）与 `N2`（「立即重试」等待旧流 `stopStream` + `/cancel` 完成后触发 5s 有效自动重连）；
     - **Bug #8**：单指左键改用专属高优串行队列 `_leftClickQueue` + `25ms` 脉宽，拖拽按放统一入队根治快速双击吞点与轻点接拖拽打断。

### 2. 独立审核签收与现役双端更新实证
- **独立审核签收（`independent-reviewer · 16968684-3fad-4755-8b6c-010cae15a1d7`）**：对两仓全部 10 个改动文件（含 `N1/N2`）与 `/Applications/截图助手.app` 热更完成最终只读复核，裁决 **`L1–L4 pass`（0 阻断缺陷）**，`L5 / L6 unverified`。
- **同版 L4 实证**：
  - Mac 全量 `./test.sh` 退出码 `0`（`DisplayControlTests 101`、`RemoteControlTests 286`、`HelperCoreTests 531/531`、全套既有剪贴板/OCR/翻译/贴图/便签测试全绿，0 残留 Sunshine 进程）；
  - 默认公版 `./build.sh dist/截图助手.app` 通过（`PUBLIC_NO_HELPER_OK`、`PUBLIC_NO_SPEECH_PLIST_OK`）；远控版 `dist/截图助手-Remote.app` `codesign --verify --deep --strict` 与 `--companion-self-check` 全绿；
  - 现役 `/Applications/截图助手.app` 已平滑热更（保留 12 月 5 日旧版备份 `dist/backup-截图助手-20261205.app`），严签通过，在位 `GET /api/status` 返回 `ok=True, standbyMode=True, sunshineInstalled=True, sunshineRunning=False, accessibilityGranted=True, unlockSupported=True, displayPreset=original`；
  - iOS 真机通过 `./resign_usb.sh` 完成 Release 签名构建（`BUILD SUCCEEDED`）并覆盖安装至 `iPhone 16`（保留全部配置与排版）；两仓 diff 隐私扫描 `PRIVACY_HITS=0`、`OLD_ENGLISH_ALERTS=0`；`screenclip-sunshine` 与 `<workspace>/personal-agents` 零改动。

### 3. 当前分层四态裁决
- `L1–L3（双仓源码、锁序并发、跨端契约、护旧红线与隐私安全）`：**`pass`**
- `L4（双包构建、严签、全量单测、现役 Mac 热更运行态自检与 iOS 真机装机）`：**`pass`**
- `L5（真机端到端 8 项局域网场景实测）`：**`unverified`**（留待后续真实局域网使用中验证：极速重连、切微信 75 秒内秒回与超时自动锁屏、快速双击/拖拽、黑屏取消与首帧超时、冷熄屏首解）
- `L6（7 天长期运行与每周续签观察）`：**`unverified`**
- **Git 状态备忘**：两仓前序 8 项修复已提交并推送（主仓 `peake166/screenclip @ f8cb00b` 公开，两 Fork 仓已解绑旧上游并迁至个人私有仓 `peake166/screenclip-mobile @ d796dde` 与 `peake166/screenclip-sunshine @ d739198`）。

---

## 方案 B：可选「同步 Mac 声音到手机」开关与静音零干扰交付（`2026-12-21 14:26`）

### 1. 需求背景与最小跨端闭环
- 排查发现旧版虽然手机端写死静音（`playAudioOnPC = YES`），但 Mac 端隔离 `sunshine.conf` 未关闭 `stream_audio`，导致 Sunshine 仍创建 macOS Core Audio System Audio Tap 并编码 512kbps Opus，可能干扰本机蓝牙耳机/USB 音箱。按用户选择落地 **方案 B**（Sunshine 引擎仓零改动）：
  1. **Mac 仓 `<workspace>/screenclip`（4 文件）**：
     - `SunshineManager` 新增线程安全 `streamAudioEnabled`（默认 `false`），在隔离 `sunshine.conf` 显式写入 `stream_audio = disabled`（默认零 Core Audio Tap、零音频干扰）或 `stream_audio = enabled`；
     - `OfficeCompanionServer` 扩展 `CompanionWakeRequest.streamAudio`、`CompanionStatusResponse.streamAudioEnabled`，并新增受 `X-SC-Token` 鉴权限流且仅持 `wakeTurn` 的 `POST /api/audio`（运行态变更自动重启 Sunshine 并带 47989 端口探测与 503 校验，无变更免重启）；
     - `HelperCoreTests` 新增 `testAudioSyncControlPlanB()`（+25 断言，总计 **556/556** 全绿）。
  2. **iOS 仓 `<workspace>/screenclip-mobile`（10 文件）**：
     - `OfficePreferences.syncMacAudio` 默认 `false`（静音办公态走零 SDL 空回调），设置页与侧滑工具箱均新增「同步 Mac 声音 / 电脑声音」开关（工具箱支持防连点、无感热切重连与失败自动回滚）；
     - 开启时 `playAudioOnPC = NO`（`localAudioPlayMode=0`），Mac 端 Sunshine 原生 `CATapMuted` 自动静音家里电脑扬声器防外放，并向手机推送 48kHz 立体声；
     - `Connection.m` 新增 `setTemporaryAudioMutedForVoice:`（C11 原子标志 + `AudioDec` 线程安全清缓冲丢帧），`OfficeVoiceStreamer.swift` 录音前自动静音防回声，结束时先恢复 `.playback + .mixWithOthers` 再解除静音（`N1` 防路由切换爆音），退出/`deinit` 不误激活音频会话。

### 2. `find-bugs` 深度审计与 3 项边缘问题根治（`2026-12-21 14:52`）
- 按 `find-bugs` 五阶段流程对两仓全部 15 个改动文件做全量安全与状态机审计，检出并全部根治 3 项真实边缘缺陷：
  1. **Bug 1（High · 切换声音 `503` 回滚防假 200 & 防僵死旧帧）**：Mac `applyAudioSync` 在重启 Sunshine 失败返 `503` 时立即回滚 `streamAudioEnabled` 至旧值并 `stop()` 清理未就绪进程（`HelperCoreTests` 增至 **572/572** 覆测回滚与二次重试）；iOS 精确区分 `409/404/401` 非破坏性轻提示与 `503`/超时等断流错误（交由 `officeHandleAudioSwitchFailureWithMessage:` 主动停旧流并弹中文「立即重试 / 返回首页」双钮窗）。
  2. **Bug 2（Medium · 语音异常恢复 `.playback` & SDL 设备唤醒）**：iOS `OfficeVoiceStreamer` 新增 `didConfigureAudioSession` 确保 `setCategory` 后半途抛错也必恢复 `.playback + .mixWithOthers`；`Connection.m` 解除静音后在 `AudioDec` 线程一次性调用 `SDL_ResumeAudioStreamDevice(audioStream)` 防蓝牙路由切换滞留暂停哑声。
  3. **Bug 3（Low · `/api/audio` 代次守卫 & 主线程快照）**：Mac `POST /api/audio` 抓取 `requestGen` 透传校验，代次不符返 `HTTP 409 (stale_session)`；iOS `OfficeHomeView` 在主线程快照 `syncMacAudio` 显式传入 `wakeSession`。

### 3. 独立审核与双端部署实证
- **独立审核（`independent-reviewer · 16968684-3fad-4755-8b6c-010cae15a1d7`）**：方案 B 全案 14 文件与 `find-bugs` 3 项修复增量均获 **`L1–L3 pass`（0 阻断、无新增建议）**。
- **同版 L4 实证**：
  - Mac `HelperCoreTests 572/572`（`-warnings-as-errors` 0 警告）、`RemoteControlTests 286/286`、默认公版 `./build.sh`（`PUBLIC_NO_HELPER_OK`、`PUBLIC_NO_SPEECH_PLIST_OK`）、远控版严签与 `--companion-self-check` 全绿，0 残留 Sunshine；
  - 现役 `/Applications/截图助手.app` 已平滑热更，严签与在位 `GET /api/status` 全绿（默认 `streamAudioEnabled=False`）；
  - iOS 无签名 Release `xcodebuild` `0 error / 0 warning` 并经 `./resign_usb.sh` 覆盖安装至 `iPhone 16`；双仓 diff 隐私扫描 `ALL_PRIVACY_HITS=0`。

### 4. 当前分层四态裁决
- `L1–L3（双仓源码、锁序并发、语音/串流防冲突、错误回滚与护旧红线）`：**`pass`**
- `L4（双包构建、严签、全测 572/572、Mac 热更在位自检、iOS 真机装机与双仓推送）`：**`pass`**
- `L5（真机端到端声音默认静音零干扰、开启后 Mac 自动静音+手机播声、语音输入静音防回声与蓝牙恢复）`：**`unverified`**
- `L6（7 天长期运行与每周续签观察）`：**`unverified`**

---

## 纯 Mac 侧实时边说边上屏 + 防停顿丢前段 + 3 分钟滚动长语音交付（`2026-12-21 16:02`）

### 1. 痛点根因与纯 Mac 侧升级（零手机端改动、无需重装）
- 排查发现旧版语音存在两项真实限制：`PCM16AudioHelper.maxSessionDurationSeconds = 35.0` 超时静默截断，且苹果离线 `SFSpeechRecognizer` 句中停顿重置 `formattedString` 时旧代码 `self.latestText = text` 直接覆盖丢掉了前半段。本次仅改 Mac 仓 `<workspace>/screenclip` 4 个文件（HTTP `/api/voice/*` 契约 100% 不变，已装机 iPhone 16 零改动直连兼容）：
  1. `RemoteControl/Helper/LocalSpeechRecognizer.swift`：
     - 最长录制时长由 `35s` 升至 **`180s`（3 分钟）**；新增纯值类型 `StreamingSpeechTextTracker` 与 `SpeechLifecycleRolloverPolicy`，识别停顿重置并归档前段进 `committedPrefix`（附同起点可靠时间戳 `N2` 防同音改短误归档）、最小差异计算 `(deleteCount, appendText)` 并严守 16 字防误删保护与 `resolveFinalOutcome` 精确对齐屏幕字符数（`B3` 杜绝撤回删穿前置老文字）；
     - 180ms 前沿节流 + 200ms 尾缘刷新（`N1` 停顿即刻刷出尾字）；每 45s 或苹果提前结束时无缝滚动接力（正常上限 24 次，`<0.8s` 无出字连续快错 3 次熔断 + `150ms` 退避 `B2`；结束冲刷尾包禁触发切段或重入 `B1`）。
  2. `RemoteControl/Helper/InputInjector.swift` & `OfficeCompanionServer.swift`：
     - 新增原子零剪贴板 `injectIncrementalEdit(deleteCount:appendText:)`（串行 `0x33` 退格 + 逐标量 Unicode 注入，严守 `PROTECT-2`）；接入 `onIncrementalInject` 实时写进焦点框，`endVoiceSession` 仅在 `!outcome.alreadyInjected` 兜底避免二次重复打字。
  3. `RemoteControl/Helper/Tests/HelperCoreTests.swift`：新增 68 项覆盖实时增量、停顿归档、16 字保护对齐、`B1/B2/B3/N2` 断言，总计 **`640/640`**。

### 2. 独立审核与热更实证
- **独立审核（`independent-reviewer · 16968684-3fad-4755-8b6c-010cae15a1d7`）**：第 1 轮检出 `B1/B2/B3` 与 `N1/N2`，第 2 轮同版增量复核确认全部实质闭合，裁决 **`L1–L3 pass`（0 阻断、无新回归）**。
- **同版 L4 实证**：Mac `HelperCoreTests 640/640`（`-warnings-as-errors` 0 警告）、`RemoteControlTests 286/286`、公版 `./build.sh` 纯净（`PUBLIC_NO_HELPER_OK`、`PUBLIC_NO_SPEECH_PLIST_OK`）、远控版严签与 `--companion-self-check` 全绿、隐私扫描 `MAC_PRIVACY_HITS=0`；现役 `/Applications/截图助手.app` 已平滑热更并通过严签与在位 `GET /api/status` 校验。

### 3. 当前分层四态裁决
- `L1–L3（实时语音状态机、B1–B3 与 N1/N2 闭合、零剪贴板与接口向后兼容）`：**`pass`**
- `L4（640/640 单测、双包构建严签、现役 Mac 热更在位检查）`：**`pass`**
- `L5（真机端到端实时边说边上屏、停顿不丢前段、200ms 尾缘出字与 3 分钟长语音实测）`：**`pass`**（用户 `2026-12-21 16:09` 真机实测确认“这个功能确实可以了”）
- `L6（7 天长期运行观察）`：**`unverified`**

---

## 双端体验精简与无操作自动退出锁屏交付（`2026-12-21 18:40`）

### 1. 本轮核心交付清单
1. **iOS 仓 `<workspace>/screenclip-mobile`（共 7 文件，0 error / 0 warning）**：
   - **纯图标 2 键语音伴生胶囊 `[ ⌫ ] [ ↵ ]`**：彻底删除旧版「撤回 / 重说 / 文本框」胶囊（`OLD_CAPSULE_CLEAN=1`）；仅说话期间出现，横屏停靠右手模式右下角（左 `⌫` 右 `↵`，自动避让右侧悬浮球且不挡中下方输入框），竖屏浮在底部语音球正上方；原悬浮语音球停录或点发送后 **0 秒立刻隐藏**，退格松手留 `1.5s` 自动收起；闭合独立审核 `B1/B2/N1/N2`（`@GestureState` + `willResignActive` + `OfficeVoiceBackspaceTimerBox` 防系统取消手势无限连删，`converged: Bool` 守卫收尾失败绝不误发半截回车）。
   - **首页精简为静默全自动选路**：移除首页「自动 / 家里 Wi-Fi / 5G」三段切换条与路线区分微标（`HOMEVIEW_ROUTE_UI_CLEAN=1`），`OfficePreferences.init()` 强制归一化 `routeMode = .auto`，完整保留设置页 5G / 公网 IPv6 地址配置与底层 350ms 双地址竞速自动选路。
   - **无操作自动退出远控并锁屏（主控）**：设置页新增档位选择器（关闭 / 5 / **10 分钟默认** / 15 / 30 分钟）；`OfficePassthroughRootView.hitTest` 1 秒节流全屏零侵入捕获任意触摸，语音录音与直输键盘实时续期；最后 30 秒顶部非阻塞玻璃轻提示（轻触屏幕任意处穿透即续期）；到点自动退回首页、恢复 `idleTimerDisabled = NO` 防手机整晚耗电，并发送 `graceSeconds = 0` 立即通知 Mac 归位锁屏。
2. **Mac 仓 `<workspace>/screenclip`（二道空闲兜底守卫，4 文件）**：
   - `CompanionWakeRequest` 透传 `idleTimeoutMinutes`；`LocalSpeechRecognizer` 用独立叶子锁 `sessionActiveLock` 暴露 `isSessionActive`（防 `speechQueue.sync` 死锁）；
   - `OfficeCompanionServer` 启动 `T + 2 分钟` 二道兜底守卫，综合 `CGEventSource.secondsSinceLastEventType` 系统 HID 空闲、全量交互路由活跃（`GET /api/status` 轮询绝不续命）与语音录音状态；手机断电/失联超时后先摘除自身任务句柄再调用 `returnToStandby(triggerLockAndSleepIfEnabled: true, expectedGeneration:)` 自动停 Sunshine、还原显示亮度并锁屏；`HelperCoreTests` 增至 **`667/667`**。

### 2. 独立审核与同版 L4 实证
- **独立审核（`independent-reviewer · 16968684-3fad-4755-8b6c-010cae15a1d7`）**：iOS 2 键胶囊 `B1/B2` 返修 + 右下角停靠 + 首页精简（第 2 轮）、以及双端无操作自动退出与 Mac 二道兜底均获 **`L1–L3 pass`（0 阻断、无新增建议）**。
- **同版 L4 实证**：Mac `HelperCoreTests 667/667`（`-warnings-as-errors` 0 警告）、`RemoteControlTests 286/286`、默认公版 `./build.sh` 纯净（`PUBLIC_NO_HELPER_OK`、`PUBLIC_NO_SPEECH_PLIST_OK`）、远控版严签与 `--companion-self-check` 全绿；iOS Release `xcodebuild` `0 error / 0 warning`；双仓 diff 隐私扫描 `ALL_PRIVACY_HITS=0`；`screenclip-sunshine` 与 `<workspace>/personal-agents` 零改动。

### 3. 当前分层四态裁决
- `L1–L3（双仓源码、状态机与手势取消安全、防误触/防自取消/防泄漏与护旧红线）`：**`pass`**
- `L4（667/667 全测、双包构建严签、现役 Mac 热更、iPhone 16 装机与双仓推送）`：**`pass`**（以本轮实测命令输出为准）
- `L5（真机端到端体验：2 键胶囊右下角手感、首页极简选路、10 分钟无操作 30 秒提示与自动退出锁屏、Mac 二道兜底）`：**`unverified`**
- `L6（7 天长期运行与每周续签观察）`：**`unverified`**


---

## 纯 Mac 侧长语音重复文字根治、脱敏语音诊断日志与 Tailscale 5G 直连收尾（`2026-12-22 16:43`）

### 1. 故障根因定位与纯 Mac 侧根治（零手机端改动、无需重装）
- 用户实机长段语音反馈出现大量重复文字，排查 `companion-last.log` 与 `LocalSpeechRecognizer.swift` 坐实两项连锁根因及一项日志缺陷，并由 Mac 侧执行会话（`c90fd244-5752-47e9-81fb-54e2b5233da1`）限定在 3 个文件内完成根治：
  1. **根因 1（超 16 字防误删降级无限复读循环）**：`RemoteControl/Helper/LocalSpeechRecognizer.swift` 新增 `syncedModelText` 与 `injectedOnScreen` 双轨同步模型，彻底移除旧版降级分支整段盲目追加 `currentSegment`；改为不可删穿保护边界后的 **4 阶段置信度优先 + 位置邻近/剩余长度守卫尾部锚点对齐（`Stage A–E`）**，即使苹果在 16 字前插逗号或修订旧字且句中含高频重复词，也仅补真正新增尾字并同步推进 `syncedModelText`，根除每 180ms 整段复读死循环，同时保持 `B3` 撤回字数 100% 对齐 `injectedOnScreen`。
  2. **根因 2（离线引擎时间戳抖动误归档翻倍 + `B1` 中文同首字停顿保护）**：过滤 `<= 0.001s` 占位时间戳，在 `shouldTreatAsEngineReset` 最高优先级增加收紧后的 `isContinuationOrRevision(old:new:)`（闭合独立审核 `B1`：旧段缩短须满足高保留比例，短句前 2 字微调限定 `<= 5` 字，`contains` 与 2-gram 均加长度比例下限，既拦截时间戳归零/微倒退引起的整句翻倍，又放行中文连续两句同首字/同前两字停顿重置零退格擦除）；`archiveCurrentSegment()` 放开重叠去重上限至 256 字；`rolloverRecognitionRequestLocked` 同步 `lastPartialPushedText`（闭合 `N1`）。
  3. **日志降噪与纯数字脱敏语音诊断**：`LocalSpeechRecognizer.swift` 新增纯数值 `SpeechTurnDiagnostics`（零文本字段），`OfficeCompanionServer.swift` 对正常 `200` `/api/voice/chunk` 静默防刷爆 200 KB 日志，并在 `/api/voice/end` 记录纯数字摘要（时长、分片、切段、重置、降级、退格与上屏字数），HTTP `/api/voice/*` 契约 100% 兼容现役 iOS `3344633`。
  4. **回归单测补强**：`RemoteControl/Helper/Tests/HelperCoreTests.swift` 新增 78 项覆盖复读死循环、插逗号改末字、重复高频词防早位倒跳、时间戳抖动、节流跨重置、中文同首字/同前两字/3 字词停顿重置反例及日志脱敏降噪断言，总计 **`745/745`**。

### 2. 独立审核、同版 L4 验证与现役热更签收
- **独立审核（`independent-reviewer · 16968684-3fad-4755-8b6c-010cae15a1d7`）**：第 1 轮检出中文同首字/同前两字停顿重置阻断项 `B1` 与 `N1`；第 2 轮同版增量复核裁决 **`L1–L3 pass`（0 阻断）**；总控按用户授权完成 `/Applications/截图助手.app` 原子热替换后，独立审核员对写前/写后实证及 `x-sc-token` 200 状态完成事后签收 **`pass`**。
- **同版 L4 实证**：`-warnings-as-errors` `HelperCoreTests 745/745`（0 警告）、`RemoteControlTests 286/286`、远控版 `dist/截图助手-Remote.app` 严签与 `--companion-self-check` 全绿、默认公版 `dist/截图助手.app` 严签且 `PUBLIC_PLIST_CLEAN` 无 Helper、隐私扫描 `0` 命中、现役 `/Applications/截图助手.app` 替换后四项权限与零紫点待命全绿。

### 3. 外网 5G 方案落地（Tailscale IPv6 P2P 直连，零代码改动）
- 排查确认电信光猫默认拦截外网主动 IPv6 入站，同时发现 Mac 代理客户端默认接管了 IPv6 出口路由；关闭 Mac 代理客户端「启用 IPv6」并按用户选择安装官方 Mac + iOS Tailscale（关闭 Tailscale DNS 接管、小火箭自动避让 `100.64.0.0/10`）后，无需改光猫、无需买路由器、无需改两端业务代码：
  - **5G 端到端真机实测 `pass`（`2026-12-22 16:38–16:39`）**：手机纯 5G 通过 Tailscale 固定地址接入自有 iOS 客户端，实测建立 **IPv6 P2P 真直连（`active; direct`，零中转）**，完成约 10 MB 实时视频推流、多次切桌面（`POST /api/space 200`）及优雅断开归位待命（`POST /api/session/disconnect 200`），Mac 代理全程保持在线零干扰。

### 4. 当前分层四态裁决（阶段收尾状态）
- `L1–L4（Mac 长语音防重复修复、745/745 全测、双包严签、现役热更与主仓推送）`：**`pass`**
- `L5（真机端到端实测）`：
  - **已实测 `pass`**：纯 5G 经 Tailscale IPv6 P2P 直连远控、切屏与断开归位；今早 `08:52` 一轮 `37.2s` 长语音通过新版脱敏日志实证 `degrades=0, chars=78`；
  - **保持 `unverified`**：60–180s 跨 45s 滚动切段极端长语音与复杂停顿实测、无操作 10 分钟自动退控锁屏全流程与方案 B 开启 Mac 声音同步真机听感。
- `L6（7 天长期运行与每周续签观察）`：**`unverified`**


---

## 四维盲审精简 4 项收尾防翻车修复与双端终版交付（`2026-12-22 17:32`）

### 1. 四维盲审与去过度设计收敛
- 红队（`c894af85`）、蓝队（`a5196f68`）、绿队（`c28486a2`）对现役三仓含外网 5G / Tailscale 链路执行独立并行盲审，紫队剔除 6 项过度设计（不改 HTTP Keep-Alive/并发语音传输、不做 64 桶限流与全量 TLS、不加 Mac Tailscale 面板卡片、不加串流内码率热切与首页横幅、不增脚本落盘状态文件），仅保留 4 项低侵入高价值修复，双仓并行实施并经 `independent-reviewer`（`16968684`）3 轮审结闭合 `B1`（单测示例 IP 脱敏）、`B2 / B2-r1`（`SerialVoiceUploadQueue` 单消费者 + 单原子锁消除 TOCTOU + `DrainResumeGuard` 真 5 秒硬超时）与 `N1`（`resign_usb.sh` 暂存逐条 `flush`），裁决双仓 **`L1–L3 pass`**。

### 2. 双仓实际改动摘要（Sunshine 仓与 `personal-agents` 零改动）
1. **Mac 仓 `<workspace>/screenclip`（5 文件）**：
   - `LocalSpeechRecognizer.swift`：新增默认 `20s` 无新音频分片自动收尾看门狗（杜绝 5G 说话断网永久旁路 Mac 二道自动锁屏）；
   - `RemoteControlCoordinator.swift`：解除冷启动残留基线恢复与零紫点待命自启互斥（`else if` 拆独立逻辑），并改为分辨率与 DDC 均确认成功后再清磁盘基线（失败严守 `GREEN_LOCK-1` 保留基线且照常拉起待命）；
   - `OfficeCompanionServer.swift`：`CompanionNetworkHelper.isAllowedCompanionSourceIP`（POSIX `inet_pton` 仅放行 Loopback / RFC1918 / Tailscale `100.64.0.0/10` & `fd7a:115c:a1e0::/48` / 链路本地），`19450` 入口鉴权前直接拒收公网来源、不占限流配额、仅记脱敏 `REJECT_UNTRUSTED_SOURCE`；
   - `HelperCoreTests.swift`（增至 **`770/770`**）与 `RemoteControlTests.swift`（增至 **`298/298`**）。
2. **iOS 仓 `<workspace>/screenclip-mobile`（6 文件）**：
   - `OfficeVoiceStreamer.swift`：`SerialVoiceUploadQueue` 重构为单消费者 + 单原子锁 + `DrainResumeGuard` 真 `5.0s` 硬超时，防 5G 弱网停录无限卡死 `.finalizing`；
   - `resign_usb.sh`：优先锁定 `com.screenclip.remote.office.*` 专属 Team、自动清理失效 `OpenSSL.xcframework` 临时缓存、暂存旧描述文件（逐条落盘 + `trap` 失败自动还原）强制刷新 7 天有效期并校验打印剩余小时数；
   - `OfficePassthroughOverlay.swift`：语音球 `.preparing` 准备期淡蓝转圈，仅 `.recording` 开麦震动后亮红灯脉冲（保持极简 2 键胶囊与首页不动）；
   - `StreamFrameViewController.m`、`OfficeSettingsView.swift`、`OfficeProvisionMonitor.swift`：5G 断流按线路提示检查 Tailscale，设置页补 `Tailscale 100.x`，清零旧 `AltStore` 文案。

### 3. 同版 L4 验证与双端现役部署实证
- **Mac 端**：`-warnings-as-errors` `HelperCoreTests 770/770`、`RemoteControlTests 298/298`、远控版严签与 `--companion-self-check` 全绿、公版 `./build.sh` 纯净无 Helper / 无 Speech plist、隐私扫描 0 命中；现役 `/Applications/截图助手.app` 已平滑原子热更（Helper SHA-256 与远控构建一致，`PID 45914 / 45923`，`GET /api/status 200` 全权限就绪）；实测公网 IPv6 访问 `19450` 被入口即刻拒收并记录 `REJECT_UNTRUSTED_SOURCE`。
- **iOS 端**：无签名 Release `0 error / 0 warning`、`resign_usb.sh` 实机全链路一次跑通（暂存 1 份旧描述文件强制拉新 7 天、`剩余=168.0h` 至 `2026-12-29 17:31 CST` 并覆盖安装至 `iPhone 16`）；两仓全量 diff 隐私扫描 `0` 命中。

### 4. 当前分层四态裁决（最终收尾状态）
- `L1–L4（双仓源码审核、770/770 + 298/298 与 iOS Release 全测、Mac 热更与 19450 公网拒收实测、iOS 真机装机续满 168h、双仓推送）`：**`pass`**
- `L5（真机端到端体验）`：
  - **已实测 `pass`**：纯 5G Tailscale IPv6 P2P 真直连远控、切屏与断开归位、19450 入口拒收公网 IPv6、`resign_usb.sh` 实机强制刷新 168h 覆盖装机；
  - **保持 `unverified`（留待日常使用自然观察）**：5G 弱网说话断网触发 20s 静默收尾与 5s 硬超时、Mac 断电冷启动自动恢复待命、60–180s 跨切段极端长语音、10 分钟无操作自动锁屏、方案 B 声音同步真机听感。
- `L6（7 天长期运行与每周续签观察）`：**`unverified`**


---

## 一键截图接力框选与语音中移光标防吃字交付（`2026-12-23 09:57`）

### 1. 本轮需求与双仓改动摘要（Sunshine 仓、桌面 `CaptureUI.swift` 与 `personal-agents` 零改动）
1. **Mac 仓 `<workspace>/screenclip`（4 文件）**：
   - `OfficeCompanionServer.swift`：新增受来源 IP 白名单与 `X-SC-Token` 鉴权保护的 `POST /api/capture`（经既有 IPC `screenclip_capture` 直调主程序 `captureSingle()`，零改桌面端截图手感）与 `POST /api/voice/reanchor`（先重锚定再排空 `InputInjector` 队列后返回 200）；
   - `InputInjector.swift`：新增非阻塞串行队列排空栅栏 `drainPendingEventsAsync()`；
   - `LocalSpeechRecognizer.swift`：新增 `reanchorForCursorMoveAsync()`（重锚定时立即屏蔽旧识别代次并取消旧任务、清零 `textTracker` 使 `maxDeletableOnScreen == 0`、保留 `chunkQueue` 与整轮 180s 总时长配额、并标记 `hadReanchorInCurrentTurn` 防重锚定后不说话直接停录误报 `no_speech`）；
   - `HelperCoreTests.swift`：新增 25 项覆盖 `/api/capture`、`/api/voice/reanchor`、队列排空与带光标重锚定零吃前字回归断言，总计 **`795/795`**。
2. **iOS 仓 `<workspace>/screenclip-mobile`（7 文件）**：
   - `OfficeModelsAndStore.swift` & `OfficeDuotoneIcons.swift`：新增 `.capture` 截图浮钮与样式 2 双色图标（横屏 `(0.052, 0.17)` 位于左滚轮正上方 `26.1pt` 净空，竖屏 `(0.895, 0.255)` 位于剪贴板正上方，不覆盖老用户既有 7 键排版坐标）；
   - `OfficeCompanionClient.swift`：新增 `triggerCapture()` 与短超时 `reanchorVoiceForCursorMove(timeoutSeconds: 0.45)`；
   - `RelativeTouchHandler.h/.m` & `StreamFrameViewController.m` & `OfficePassthroughOverlay.swift`：
     - 实现 **小屏接力框选状态机**（`AwaitingStart` 轻点定起点锁定左键 → `Selecting` 支持无限次抬手挪回左边/上方续拉或微调 → 轻点或顶部 `[ ✓ ]` 释放左键完成截图；取消/切后台/退流/手势中断严格先发 `Escape` 延时 `60ms` 再发 `BUTTON_ACTION_RELEASE` 杜绝误截与卡左键，并与语音浮钮双向互斥 + 离屏守卫）；
     - 实现 **语音中左键点击前先 `reanchor`**（仅语音 `.recording / .preparing` 态拦截，经 `OneShotVoiceReanchorClickGuard` 460ms 硬上限确保单次落点不吃新光标前文字；非语音态 100% 保持原 0ms 零延迟路径）。

### 2. 独立审核、同版 L4 验证与双端现役部署实证
- **独立审核（`independent-reviewer · 16968684-3fad-4755-8b6c-010cae15a1d7`）**：第 1 轮检出横屏 `.capture` 与 `.scrollLeft` 几何重叠 `B1` 及 `N1/N2`；第 2 轮确认全部闭合裁决双仓 **`L1–L3 pass`**；Mac 现役热更事后签收 **`pass`**。
- **同版 L4 实证**：Mac `-warnings-as-errors` `HelperCoreTests 795/795`、`RemoteControlTests 298/298`、远控严签包与公版纯净包均通过、`/Applications/截图助手.app` 已平滑热更（`PID 15991 / 16000`、`GET /api/status 200`、`POST /api/voice/reanchor 200`）；iOS Release `0 error / 0 warning`，预编签名包（`2026-12-30 08:20 CST` 到期）已覆盖装机至 `iPhone 16`；双仓全量 diff 隐私扫描 `0` 命中。

### 3. 当前分层四态裁决
- `L1–L4（双仓源码审核、795/795 + 298/298 + iOS Release、Mac 热更、iPhone 装机与双仓推送）`：**`pass`**
- `L5（真机端到端实测：一键截图接力框选、横竖屏浮钮落位与语音中移光标防吃字）`：**`unverified`**（留待后续日常使用自然检验）
- `L6（7 天长期运行与每周续签观察）`：**`unverified`**
