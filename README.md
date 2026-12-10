# Airpip

Airpip 是一个 iOS 原生（Swift + SwiftUI + WKWebView）现代浏览器原型，支持多标签、书签、历史、隐私浏览和任意网址访问；云游戏画中画只是内置的可选媒体能力。登录、游玩和云游戏会话都发生在官方网页内；App 默认不接收、不保存账号密码或令牌，可选的本机“记住密码”仅在用户明确开启后把凭据保存在本机 Keychain（不上传、不同步、可随时删除），也不宣称已经实现或验证“后台挂机”。

> **发布状态（2026-12-10）**
> - App Store Connect App 记录：`Airpip`（App ID `6835947153`，Bundle ID `com.misswell.Ariuno`，SKU `ARIUNO-IOS-001`）。
> - TestFlight：`1.2.0 (26)` 已上线；`1.3.0 (28)`、`1.3.0 (29)`、`1.3.0 (30)`、**`1.3.0 (31)`** 均已上传并处理完成（`VALID`），build 31 已授权「内部测试」组；build 31 将整页 PiP 恢复为主机时钟 timebase 持续出帧，后台快照改为抓取当前已提交画面，并把「更多」菜单改为固定布局 Sheet（build ID `f68fd58f-81a6-4bb6-b0d4-31310ef6d34f`）。
> - App Store：**`1.2.0 (26)` 已通过审核并上线**（`READY_FOR_DISTRIBUTION`，submission `2dc57929-5a3a-4487-8932-2286af9cb855`）；上一个线上版本为 `1.1`。
> - 下一版本源码 `1.3.0 (27)`：多账户入口移入「更多」菜单；多账户改为 StoreKit 一次性解锁（美国 US$0.99 / 中国大陆 ¥6.00）。**App 版本与 IAP 已于 2026-12-07 一起提交 App Review，状态 `WAITING_FOR_REVIEW`**（submission `5b07e32d-8534-47d7-bbc1-da268fbf5ad4`）。
> - App Store 版本元数据、分类、年龄分级、免费价格、175 地区供应（含中国大陆）、审核联系人/备注和 3 张 iPhone + 1 张 iPad 截图已填写；`1.2.0` 的描述与“本次更新”已加入多账户和可选本机记住密码说明。
> - App 隐私已发布“未收集数据”。
>
> **当前状态（2026-11-17）**
> - 源码、工程配置、测试页与开发文档已实现；Debug/Release 构建、Release Archive 与 IPA 导出成功。
> - 当前自动化测试为 **361 项（5 跳过）**；其中 11 个 Keychain `-34018` 测试在干净 `HEAD` 同样失败，与本功能无关。build 31 聚焦回归 **44/44 通过**（管线 14、会话 13、调度策略 6、云会话集成 3、WebSocket 6、UI 2）。旧版“233 项全部通过”为历史基线。
> - XCUITest 现有 24 项：模拟器全量运行 2 项设备专用测试跳过、0 失败（2026-12-09）。真机 UI 仍未验证。
> - 历史 Release IPA **0.70 MB**（723,820 字节）为重构基线；Web PiP 版本已重新归档/导出，体积与 SHA-256 见 [web-pip-engine.md](docs/web-pip-engine.md)。无第三方依赖、无内嵌浏览器引擎/动态库。
> - 重构后的 Airpip 已在 iPhone 15 Pro 真机启动并显示起始页（系统画中画显示“支持”）。
> - 真机 Debug 启动已用 Instruments `App Launch` 实测：进程→首帧 **258.5 ms**，进程→Foreground Active **280.1 ms**（[证据摘要](docs/evidence/device-launch-2026-11-17.txt)）。
> - 云游戏 PiP 的场景 A–J（切标签后 PiP 持续、后台、关闭来源）仍未执行：需要测试者用自己账号登录并手动点击网页内 PiP 按钮；设备在采集后断开，相关项保持 **UNVERIFIED**。
> - 历史真机证据（重构前构建）：本地视频 PiP 5 分钟（T01 PASS）、官方登录并进入云游戏（T02 PASS）、登录跨升级保持（T09 PASS）、游戏自动战斗实时 PiP（T03 PASS，单次约 5 分钟）。
> - **T04/T05 FAIL**：后台无输入约 15 分钟后，游戏自身提示“长时间未操作游戏，已中断连接，错误码 -1022”，PiP 结束。App 没有也不应绕过服务器空闲超时。
> - 因此，本仓库**不能**作为“可后台挂机”的交付结论，只能交付浏览器 + 画中画能力探测 + 会话诊断原型。
> - 按任务书第 6 节：T05 未通过，不交付“可后台挂机”结论；本仓库按“浏览器和诊断原型”交付，并在 [known-limitations.md](docs/known-limitations.md) 解释失败原因。
> - **用户已于 2026-11-16 明确接受该缩小交付范围**（[接受记录](docs/scope-acceptance.md)）；T04/T05 保持 FAIL，不宣称后台挂机。
> - M4 原生媒体管线标记为 **Not Feasible**：缺少官方授权、文档化的独立实时媒体流与输入/会话一致性保证。

![Airpip 首页](docs/images/home.png)

浏览器壳（地址栏、标题、HTTP 不安全提示、标签数量角标）：

![Airpip 浏览器壳](docs/images/browser-shell.png)

深色模式：

![Airpip 首页（深色）](docs/images/home-dark.png)

## 它做什么

- 用多个独立 `WKWebView` 标签页浏览任意网址；地址栏支持网址/域名/IP/IP:端口/搜索关键词，自动补全 HTTPS。起始页默认不提供任何常用网站；用户可在 设置 → 常用网站 中自行添加、删除、排序、修改网址，并从系统 SF Symbols 选择图标。其余站点不写死；书签和历史由用户管理。
- 提供书签（文件夹/排序/持久化）、历史（搜索/删除/清空）、前进/后退、刷新/停止、分享、主页、标签切换等 Safari 式基础浏览功能。
- 新标签显示浏览器首页；空白标签不会自动打开任何云游戏站点。
- 标签页支持卡片预览（缩略图存 Caches）、数量角标、滑动/批量关闭、关闭其他/全部、最近关闭恢复。
- 支持本地多浏览器账户（Profile）：每个账户独立 Cookie、localStorage、IndexedDB、标签页、历史、书签与最近关闭记录；默认账户沿用升级前的 `.default()` 数据空间和旧文件路径，新账户使用独立 UUID 数据存储。切换账户不重建 WebView、不打断 PiP，删除账户会清理对应数据空间。多账户为一次性付费解锁（美国 US$0.99 / 中国大陆 ¥6.00），默认账户始终免费；账户入口在底部「更多」菜单和主页 Header。详见 [浏览器多账户说明](docs/browser-profiles.md)。
- Safari 式非全屏布局：网页铺满全屏，底部玻璃控制栏浮在网页上方；内容初始避开顶部/底部安全区，滚动时可以滑到状态栏和底栏下方。
- 底部控制栏始终单行，地址在胶囊内原地编辑；向下滚动时收缩，向上滑动或点地址栏时恢复原尺寸。
- 底部栏拆成独立的液态玻璃块：返回圆钮、地址胶囊、标签方块、更多圆钮；多账户入口并入「更多」菜单。更多菜单是从底部控制栏上方展开的悬浮卡片，高度按内容自适应（屏幕不足时可滚动），不使用全屏 Sheet；桌面版、全屏、画中画、添加书签、分享、前进、标签页、书签、历史、下载、主页、浏览器账户、退出会话全部在首层直接可见。
- 支持 Safari 式“请求桌面版网站”：桌面 User-Agent + WebKit 桌面内容模式，可选 CSS 布局宽度（1024/1280/1440/1920）。所选宽度会在首次加载时按屏幕可视宽度自动等比适配（fit-to-width），支持双指缩放与横竖屏重新适配；可在设置或页面菜单切换，当前标签立即重载。
- 可选“记住密码”（默认关闭）：用户确认保存后，网页登录账号/密码仅写入本机 Keychain（不上传、不同步、私密标签不参与），再次访问时需确认才填充；设置中可查看站点、删除单条或清空。详见 [记住密码说明](docs/remember-password.md)。
- 地址输入会按历史记录和书签实时匹配，在输入框下方/上方给出建议；选择后直接打开。
- 标签页列表顶部提供“返回主页”；画中画能力检测和会话诊断从首页移入设置，减少首页噪音。
- 普通标签使用系统持久化网站数据：Cookie、localStorage、IndexedDB 和 HTTP 缓存会在 App 重启及正常升级后保留，登录不需要重做。只有卸载 App、系统卸载未使用的 App，或用户在设置中明确“清除网站数据”才会删除。
- 底部控制栏可一键收起为**液态玻璃悬浮球**：可拖动、松手吸附四边；3 秒无操作自动半收进边缘并变淡；横竖屏/PiP 布局变化后保持原吸附边，点击恢复工具栏；大小可在设置中调整（40–80 pt），位置和吸附边会记住。
- PiP 只保留**网页内一个可拖动的 PIP 按钮**：按住可拖到任意位置，位置按站点记住；轻点进入画中画。界面上不再有第二个 PiP 悬浮球。
- 设置中可分别调整全屏时网页的上/下/左/右安全边距（0–80 pt），避免圆角、刘海或动态岛挡住网页按钮。

![悬浮球模式](docs/images/floating-ball.png)
- 标签元数据（URL/标题/上次活动标签）版本化持久化；冷启动只恢复元数据，首次激活时才加载页面，避免一次启动 20 个请求。
- 真机登录、Cookie、网页输入由官方网页自身处理；系统移动端 User-Agent 保持不变。
- 页面加载后向每个 frame 注入只读媒体探测脚本，观测 `video`、`canvas`、`iframe`、`readyState`、PiP 能力与媒体事件；不采集媒体 URL。支持 open shadow DOM 内的视频（Web Component 播放器）。
- 优先使用网页 HTML5 PiP；当原生 `evaluateJavaScript` 缺少用户激活时，提供页面内轻量 PiP 控件并如实提示。
- 支持三种画中画模式：**自动**（先试网页视频 PiP，真实失败后回退整页）、**原生视频**（仅 HTML5 视频 PiP）、**整个网页**（把原 WebView 视口实时转成视频帧）。整页 PiP 使用 `WKWebView.takeSnapshot` → `CVPixelBufferPool` → `CMSampleBuffer` → `AVSampleBufferDisplayLayer` → `AVPictureInPictureController`；快照请求 `afterScreenUpdates = true`，不安装自定义 `controlTimebase`，每帧使用主机时钟 PTS 并带 `DisplayImmediately`，不创建第二个 WebView、不刷新页面、不切换账户数据空间。详见 [Web PiP Engine 实施报告](docs/web-pip-engine.md)。
- 整页 PiP 期间持续观测页面心跳、最大心跳间隔、WebSocket 连接/收发计数、网络状态与 WebContent 终止；帧新鲜度不足会进入 `stale` 并限频恢复，不会用历史帧假装实时。
- 提供 Debug A/B 实验（`-CFOpenSchedulingExperiment`）对照 `WKPreferences.inactiveSchedulingPolicy` 的 `suspend/throttle/none`，并把实测后台时长、心跳增量、帧增量、WS、内存导出为 JSON。策略实验不代表 iOS 后台执行资格，也不证明服务器会话持续。
- 用独立状态机区分：PiP 浮窗是否显示、媒体是否仍有播放观测、服务器端会话是否持续（后者始终显示 UNVERIFIED）。
- 统一媒体轮询调度：只有活动标签与 PiP 来源标签持有探测定时器（最多 2 个），进入后台全部停止；事件驱动为主，3 秒低频刷新仅作兜底。
- PiP 全局生命周期：来源标签与当前选中标签解耦；关闭来源标签时先请求系统停止 PiP，收到离开事件（或 1.5 秒兜底）后才销毁 WebView；音频会话按全局 PiP 状态保持，不因切换标签被误关。
- 诊断日志在内存中生成，导出前脱敏；无账号密码、Cookie 值或完整带 token URL。
- 离线测试页：原生视频、仅 Canvas、跨域 iframe、登录弹窗样例；Debug 构建可启动仅回环的本地 HTTP 服务。
- 云游戏小窗 PiP 仍保留，但不再绑定特定站点；只要当前网页视频支持 HTML5 PiP 即可使用。

## 它不做什么

- 不自动开始下一轮战斗、不做自动点击脚本、不绕过服务器空闲超时。
- 不使用私有 API、静音音频保活、位置/VoIP 伪后台，也不用历史截图循环冒充实时画面。
- 不忽略证书错误，不读取或打印 HttpOnly/登录令牌。
- 不承诺 PiP 浮窗可直接操作游戏（必须点小窗回到 App）。
- 不在官方页面之外收集账号密码，不接入自建服务器/第三方转码。
- 不把“PiP 出现”“最后一帧仍在”或“JS 心跳”当作服务器会话持续的证明。

## 环境要求

- macOS + Xcode 27.2（已在 Xcode 27.2 / iOS 27.2 SDK 验证构建）
- iOS 17.0+（工程 Deployment Target；真机建议覆盖当前 iOS 与至少一个较低主要版本）
- [XcodeGen](https://github.com/yonaskolb/XcodeGen) 2.46+（`project.yml` 是工程源文件）
- 真机验证需要真实 iPhone；云游戏验证需要用户自己的官方账号。本仓库**不提供**测试账号或凭证。

## 构建

```bash
cd Ariuno
xcodegen generate
open Ariuno.xcodeproj
```

命令行构建（模拟器，示例设备名以 `xcodebuild -showdestinations` 为准）：

```bash
xcodebuild \
  -project Ariuno.xcodeproj \
  -scheme Ariuno \
  -configuration Debug \
  -destination 'platform=iOS Simulator,name=iPhone 17 Pro,OS=26.3.1' \
  -derivedDataPath build/DerivedData \
  CODE_SIGNING_ALLOWED=NO \
  build
```

真机构建需在 Xcode 中设置自己的 Development Team；本地测试服务器、调试启动参数与测试页实验室只在 Debug 构建中暴露/启用。

## 测试

```bash
xcodebuild \
  -project Ariuno.xcodeproj \
  -scheme Ariuno \
  -configuration Debug \
  -destination 'platform=iOS Simulator,name=iPhone 17 Pro,OS=26.3.1' \
  -derivedDataPath build/DerivedData \
  test
```

最近一次结果（2026-12-09，iPhone 17 Pro / iOS 26.3.1 模拟器）：

```text
Executed 361 tests, with 5 skipped and 16 failures (10 unexpected)

# UI 测试（另运行）
xcodebuild ... -scheme AriunoUITests test
Executed 24 tests, with 2 skipped and 0 failures (0 unexpected)
** TEST SUCCEEDED **
```

16 条单元测试失败全部来自
`CredentialAutofillTests` / `CredentialStoreTests` 的 Keychain `-34018`（11 个测试），
在干净 `HEAD` 同样复现，与本功能无关；其余测试（含全部 Web PiP 套件）通过。

测试包含：本地 HTTP 服务（Range/CORS/404/路径穿越）、WKWebView 媒体探测、跨域 iframe 独立上报、Canvas 分类、登录弹窗承载、PopUp 关闭不刷新主页面、跨 BrowserSession Cookie 持久化、SwiftUI host 重建后同一 WebView/页面状态、状态机、PiP 错误映射、恢复策略、隐私脱敏、诊断导出；整页 PiP 的像素管线、背压、恢复、心跳间隔、WebSocket 计数、排队→游戏与同一 WebView。

## 手动测试页

在 App 内打开 **设置 → 测试页实验室**（Debug 构建），或使用 Debug 启动参数：

- `-CFOpenTestLab`：打开测试页实验室
- `-CFOpenSchedulingExperiment`：打开调度策略 A/B 实验（可加 `-CFSchedulePolicy suspend|throttle|none -CFSchedulePagePiP 1|0` 自动开始）
- `-CFOpenLocalGame`：把离线视频页加载进真实 BrowserView 外壳
- `-CFOpenDiagnostics` / `-CFOpenSettings` / `-CFOpenCapability`：打开对应调试界面
- `-CFOpenBrowser`：进入浏览器界面（空白页）

测试页由 App 内置回环服务器提供：

- `native-video.html`：合成视频 + 页面内 PiP 按钮 + 媒体事件 HUD（正例）
- `canvas-only.html`：仅 Canvas（PiP 反例）
- `nested-iframe.html?child=...`：不同端口的跨域 iframe（每 frame 独立探测）
- `login-popup.html` / `popup-target.html`：`window.open` / `target=_blank` 登录弹窗样例
- `cloud-session-lab.html`：通用“排队 → 游戏”页（Canvas 动画 + 真实 WebSocket tick/ack），用于整页 PiP 与后台连续性测试

在 Safari 中手动测试时，可在 `CloudFloat/TestPages` 目录用 `python3 -m http.server`（另一起一个端口做跨域）加载这些页面。详见 [docs/qa-matrix.md](docs/qa-matrix.md)。

## 目录

```text
CloudFloat/
├── project.yml                     # XcodeGen 工程源文件
├── Ariuno.xcodeproj            # 生成的 Xcode 工程
├── CloudFloat/                     # Swift 源码目录（保持历史路径）
│   ├── AriunoApp.swift             # App / RootView / Toast
│   ├── App/                        # AppCoordinator、设置、FeatureFlags
│   ├── Browser/                    # BrowserSession、TabManager、TabSessionStore、PiPManager、下载、导航
│   ├── Media/                      # MediaProbe.js、MediaDetector、PiP 协调器、M4 接口
│   ├── Session/                    # 状态机、SessionMonitor、恢复策略、网络/音频
│   ├── Diagnostics/                # 事件、脱敏、内存日志、导出
│   ├── UI/                         # 起始页 / 浏览器壳 / 标签 / 书签 / 历史 / 下载 / 诊断 / 设置
│   ├── Developer/                  # 回环测试服务器、测试页实验室
│   ├── TestPages/                  # 离线 HTML/视频测试资源
│   └── Tests/                      # 361 项自动化测试（5 跳过；11 个 Keychain 用例在模拟器因 -34018 失败，HEAD 同样复现）
├── docs/                           # 可行性、架构、QA、限制、报告、隐私与审核风险
└── artifacts/                      # 构建/截图原始证据（非源码）
```

## 文档

- [M0 可行性报告（含真机手工验证步骤与记录模板）](docs/feasibility.md)
- [架构说明](docs/architecture.md)
- [Web PiP Engine 实施报告（整页画中画 / A/B 实验 / 真机步骤）](docs/web-pip-engine.md)
- [测试矩阵与 30 分钟记录模板](docs/qa-matrix.md)
- [已知限制与 UNVERIFIED 清单](docs/known-limitations.md)
- [实施报告（构建/测试/交付物映射）](docs/implementation-report.md)
- [重构验收报告（体积/依赖/性能/真机状态）](docs/acceptance-report.md)
- [第三方依赖与开源参考说明](THIRD_PARTY.md)
- [创建 App Store 记录并推送 TestFlight](docs/app-store-testflight.md)
- [隐私说明](docs/privacy.md)
- [后台音频能力使用说明](docs/background-audio.md)
- [App Review / 服务条款风险清单](docs/app-review-risk.md)
- [真机验证记录（iPhone 15 Pro）](docs/real-device-verification.md)
- [交付范围状态（已明确接受缩小范围）](docs/scope-status.md)
- [范围接受记录](docs/scope-acceptance.md)
- [模拟器验证记录（用户指示模式）](docs/simulator-verification.md)
- [真机手工验证记录模板](docs/manual-verification-template.md)

## 隐私与安全摘要

- 登录完全在官方网页内完成；App 默认不接收、不保存账号密码或令牌。用户可选开启本机“记住密码”（Keychain、默认关闭、不上传不同步、可随时删除）。
- Cookie 由 WKWebView 默认持久化存储管理；App 只显示域名级 Cookie 网站记录数，不读取 Cookie 名称/值或 HttpOnly 内容。
- 诊断只在内存中，导出前脱敏 URL 路径/查询串、Cookie/Authorization、token、JWT、邮箱、手机号、UUID 与长密钥；不自动上传。
- 证书校验使用系统默认处理；拒绝已弃用 TLS；不忽略证书错误。
- 后台模式仅声明 `audio`，并且只在真实媒体播放或 PiP 可见时配置 `AVAudioSession`；不播放静音音频。
- 本地测试服务器只绑定 `127.0.0.1`，只读取 `TestPages`，仅 Debug/开发者工具使用，不承载官方游戏会话。

Airpip 是非官方浏览器工具，不使用游戏官方 Logo 冒充官方客户端。上架前请自行确认米哈游服务条款、品牌/内容授权、App Review 2.5.4 等合规要求。

## 重要结论

本项目完成了“极简浏览器 + 媒体探测 + PiP 能力反馈 + 状态机 + 诊断/恢复”的可构建实现。重构后的真机安装成功，但设备锁定导致新架构 PiP 矩阵未能在本轮执行，报告中标记 UNVERIFIED。

重构前构建在真实 iPhone 15 Pro 上验证了：

- 本地网页视频 PiP 5 分钟、后台播放持续（T01）；
- 官方账号登录并进入云游戏（T02）；
- 登录跨 App 升级/重启保持（T09）；
- 游戏自动战斗进入实时系统 PiP（T03，单次约 5 分钟）；
- **后台无输入约 15 分钟后服务器主动断开（-1022）**，T04/T05 FAIL。

因此：

- 不得宣称后台挂机成功；
- 不得把“画中画浮窗出现”或“视频最后一帧”当作服务器会话持续；
- 不得用自动点击/伪造输入/私有 API 绕过服务器空闲超时；
- T04/T05 未通过，按任务书只能交付浏览器与诊断原型，并逐项记录失败原因。
