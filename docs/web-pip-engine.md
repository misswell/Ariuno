# Web PiP Engine（整页画中画）实施报告

- 报告日期：2026-12-10
- 基线：`main` @ `181c8bd`（1.3.0 / 28），工作区含网页 PiP 实时刷新修复；本轮发布构建递增至 1.3.0 (31)
- 环境：Xcode 27.2（27B52）/ iOS 27.2 SDK；模拟器 iPhone 17 Pro（iPhone18,1），iOS 26.3.1
- 真机：iPhone 15 Pro（`00008130-000E782A26B8001C`）已配对，但 2026-12-10 连接状态为 `unavailable`（`CoreDeviceError 4016`），无法安装或启动 Runner；**真机 PiP 实时画面与后台连续性仍为 UNVERIFIED**
- 结论：修复了当前管线中两个高风险点——PiP 启动后清空 timebase / 使用 `DisplayImmediately`，以及后台等待不会到来的前台屏幕更新；并完成模拟器自动化验证。**系统 PiP 画面更新、后台连续性、云游戏排队→游戏、内存曲线在真机上均为 UNVERIFIED**，不得标记为已完成。

## 1. 实际修改的文件

新增：

| 文件 | 作用 |
|---|---|
| `CloudFloat/Media/WebPageRuntimeMonitor.swift` | 全 frame 心跳 / WebSocket / 网络 / 可见性 / 进程事件；真实最大心跳间隔 |
| `CloudFloat/Media/WebPiPFramePipeline.swift` | `CVPixelBufferPool` → `CMSampleBuffer` → `AVSampleBufferDisplayLayer`；背压、新鲜度、像素签名、原地恢复 |
| `CloudFloat/Media/WebPagePictureInPictureSession.swift` | 整页 PiP 会话、`takeSnapshot` 调度、`AVPictureInPictureController`、指标、生命周期、异常恢复 |
| `CloudFloat/Developer/SchedulingExperimentView.swift` | `inactiveSchedulingPolicy` A/B 实验与 JSON 导出；Debug 专用 |
| `CloudFloat/TestPages/cloud-session-lab.html` | 通用“排队 → 游戏”测试页（Canvas + WebSocket，无站点业务逻辑） |
| `CloudFloat/Tests/WebPageRuntimeMonitorTests.swift` | 心跳聚合、脱敏、上限、心跳间隔、探针脚本不伪造可见性 |
| `CloudFloat/Tests/WebPiPFramePipelineTests.swift` | 像素格式、采样、立即显示、无自定义时间基、连续换帧、显示层像素变化、背压、新鲜度、签名、恢复 |
| `CloudFloat/Tests/WebPagePictureInPictureSessionTests.swift` | 平台/窗口/页面门控、资源释放、进程终止、后台计时、零视口、快照新鲜度配置 |
| `CloudFloat/Tests/InactiveSchedulingPolicyTests.swift` | 启动参数解析、策略映射、新配置生效 |
| `CloudFloat/Tests/SchedulingExperimentTests.swift` | 实验结论判定、PiP 摘要、导出不含占位数据 |
| `CloudFloat/Tests/CloudSessionLabIntegrationTests.swift` | 真实 WKWebView：心跳、WebSocket tick/ack、Canvas 帧、排队→游戏、同一 WebView、快照跟随动画 |
| `CloudFloat/Tests/WebSocketRuntimeTests.swift` | 本地 RFC 6455 握手/掩码/计数 |

修改：

| 文件 | 改动 |
|---|---|
| `CloudFloat/Browser/BrowserSession.swift` | 创建并挂载 `WebPageRuntimeMonitor`；注入心跳脚本；可注入调度策略；导航/刷新/退出/终止时重置 |
| `CloudFloat/Browser/PiPManager.swift` | 整页会话表、`activePagePiPTabID`、与视频 PiP 互斥、统一 `systemPiPSourceTabID`、关闭/账户切换清理 |
| `CloudFloat/App/AppCoordinator.swift` | 三种模式路由、自动回退、整页指标/导出快照、进程终止转发、新建标签重置会话、`-CFOpenSchedulingExperiment` |
| `CloudFloat/App/FeatureFlags.swift` | `InactiveSchedulingExperiment`（suspend/throttle/none）与策略名 |
| `CloudFloat/App/AppSettings.swift` | `pipMode` 持久化 |
| `CloudFloat/Developer/LocalHTTPServer.swift` | 本地 `/runtime` WebSocket 服务（握手、ping/pong、tick、计数） |
| `CloudFloat/Developer/TestPageLabView.swift` | 云端会话测试页、整页 PiP 操作、指标展示、A/B 入口 |
| `CloudFloat/Diagnostics/ExportDiagnostics.swift` | `webPagePiP` 导出（JSON + 文本） |
| `CloudFloat/Media/MediaEvents.swift` | 相关事件/状态补充 |
| `CloudFloat/UI/BrowserView.swift`、`SettingsView.swift`、`DiagnosticsView.swift`、`AriunoApp.swift` | 模式选择、整页 PiP 按钮、指标、调试入口 |
| `project.yml` / `Ariuno.xcodeproj` | 新文件纳入目标（`xcodegen generate`） |
| `README.md`、`docs/architecture.md` 等 | 文档同步 |

工作区同时包含与本任务无关的多账户一次性解锁改动（`ProfileUnlockStore`、`BrowserProfileUnlockView`、相关测试与文档），已原样保留，未修改其行为。

## 2. 使用的系统 API（全部公开）

| API | 用途 |
|---|---|
| `WKWebView.takeSnapshot(with:completionHandler:)` | 抓取原 WebView 视口 |
| `WKSnapshotConfiguration` | 限定可见视口 rect、输出宽度与 `afterScreenUpdates = true` |
| `WKPreferences.inactiveSchedulingPolicy` | `suspend / throttle / none` A/B |
| `WKUserScript` + `WKScriptMessageHandler` | 全 frame 心跳 / WebSocket 计数桥 |
| `CVPixelBufferPoolCreate` / `CVPixelBufferPoolCreatePixelBuffer` | 固定尺寸 BGRA + IOSurface 复用 |
| `CGBitmapContext` / `CGContext.draw` | 等比绘制、黑边填充 |
| `CMVideoFormatDescriptionCreateForImageBuffer` | 像素缓冲格式描述 |
| `CMSampleBufferCreateReadyWithImageBuffer` | 生成带真实 PTS 的样本 |
| `CMClockGetHostTimeClock` | 每帧真实主机时钟 PTS |
| `CMTimebaseCreateWithSourceClock` / `CMTimebaseSetTime` / `CMTimebaseSetRate` | 对齐主机时钟并以 1.0 速率驱动 PiP 时间轴 |
| `AVSampleBufferDisplayLayer.requestMediaDataWhenReady` | 就绪后消费最新待显示帧 |
| `AVSampleBufferDisplayLayer` | 显示层、就绪/背压、flush |
| `AVPictureInPictureController.ContentSource(sampleBufferDisplayLayer:playbackDelegate:)` | 系统 PiP 内容源 |
| `AVPictureInPictureController` + delegate | 启动/停止/失败/恢复 UI |
| `task_info(TASK_VM_INFO)` | 当前/峰值物理内存 |
| `NWPathMonitor`（既有） | 系统网络状态 |
| `WKWebView` 进程终止回调（既有） | WebContent 终止监控 |

未使用：私有 API、静音音频、伪造视频、后台录屏、远程服务器、WebRTC 转码。

## 3. 行为与约束

1. **同一 WebView**：进入/退出整页 PiP 不创建第二个 `WKWebView`、不 reload、不改 `WKWebsiteDataStore`；账户、Cookie、标签、滚动位置保持不变。
2. **三种模式**：自动 / 原生视频 / 整个网页；自动模式仅在 HTML5 视频 PiP 真实失败后回退。
3. **单一系统 PiP**：整页与视频 PiP 互斥，由 `PiPManager` 统一管理。
4. **自适应帧率**：快照间隔 0.12–0.5 秒，按实测 fps 调整（>6 fps 用 0.1 秒，2–6 fps 用 0.2 秒，否则 0.5 秒），最长边 720 px。
5. **时间基、快照新鲜度与持续出帧**：显示层安装以 `CMClockGetHostTimeClock()` 为源时钟的 `controlTimebase`，把 timebase 对齐到当前主机时间并以速率 `1.0` 运行；每帧 PTS 使用同一主机时钟。系统 PiP 启动时 `synchronizeTimebase(reanchor:)` 恢复并重新启动该时间基，而不是清空它。样本不使用 `DisplayImmediately`，避免与运行中的 timebase 组合。`WKSnapshotConfiguration` 设置 `rect = (0,0,webView.bounds.size)`；前台使用 `afterScreenUpdates = true` 等待最新渲染，后台则使用当前已提交画面，避免等待一个不会再到来的显示更新。
6. **背压**：渲染器未就绪时只保留最新待显示帧并计数；就绪回调消费该帧，不堆积历史帧、不阻塞主线程。
7. **恢复**：截图卡住 ≥3 秒释放占位；画面过期触发限频原地 flush、清空旧帧证据并重新请求媒体数据；WebContent 终止则结束会话，要求页面恢复。
7. **不伪造证据**：心跳、WebSocket、帧签名、内存均为实测；浮窗出现不等于挂机成功；服务器会话仍为 UNVERIFIED。
8. **生命周期收尾**：停止、启动失败和 WebContent 终止共用同一条清理路径；若停止发生在后台，会立即结算后台计时，避免指标在会话结束后继续增长。
9. **跨标签退出与返回**：任意标签的“退出画中画”会停止当前系统 PiP 来源；从系统浮窗返回时按来源 tabID 激活原标签，不重建或刷新 WebView。

## 4. 构建与自动化

```bash
xcodebuild build-for-testing -project Ariuno.xcodeproj -scheme Ariuno \
  -destination 'platform=iOS Simulator,id=4F2CA7A5-367C-4D1F-B6E1-AC0D8766DC69' \
  -quiet
# => 编译成功（2026-12-10）

xcodebuild test-without-building -project Ariuno.xcodeproj -scheme Ariuno \
  -destination 'platform=iOS Simulator,id=4F2CA7A5-367C-4D1F-B6E1-AC0D8766DC69' \
  -only-testing:AriunoTests/WebPiPFramePipelineTests \
  -only-testing:AriunoTests/WebPagePictureInPictureSessionTests \
  -only-testing:AriunoTests/InactiveSchedulingPolicyTests \
  -only-testing:AriunoTests/CloudSessionLabIntegrationTests
# => 36/36 PASS
```

失败全部为 Keychain `-34018`（`CredentialAutofillTests` 6 项、`CredentialStoreTests` 5 项，共 11 个测试产生 16 条失败），在干净 `HEAD` 同样复现，与本功能无关。Web PiP 相关套件全部通过：

| 套件 | 数量 | 结果 |
|---|---:|---|
| `WebPiPFramePipelineTests` | 14 | PASS |
| `WebPageRuntimeMonitorTests` | 8 | PASS |
| `WebPagePictureInPictureSessionTests` | 13 | PASS |
| `InactiveSchedulingPolicyTests` | 6 | PASS |
| `SchedulingExperimentTests` | 7 | PASS |
| `CloudSessionLabIntegrationTests` | 3 | PASS |
| `WebSocketRuntimeTests` | 6 | PASS |
| `MediaSchedulingTests` / `PiPSourceCloseTests` / `BrowserFeatureTests` | 7 / 6 / 8 | PASS |
| `DiagnosticsStoreTests` | 8 | PASS |

集成测试的真实内容（非 Mock）：

- 真实 `WKWebView` 加载本地 `cloud-session-lab.html`，注入探针后收到真实心跳；
- 页面真实创建 WebSocket 连到本地 `/runtime`，收到 `tick`、发送 `ack`，原生计数增加；
- Canvas 每帧重绘，像素签名出现多个不同值；连续 `takeSnapshot` 的 PNG 不同，证明截图不是缓存帧；
- 排队阶段自动进入游戏阶段，全过程同一 `WKWebView` 实例，无 reload；
- 探针只读取 `document.visibilityState`，不写入、不伪造。

## 5. 模拟器手动验证

命令：`xcrun simctl launch booted com.misswell.Ariuno -CFOpenSchedulingExperiment`

模拟器 `AVPictureInPictureController.isPictureInPictureSupported() == false`，因此**系统 PiP 无法在模拟器验证**；实验页会如实显示“不支持”。可验证的是页面执行与管线：心跳计数、最大间隔、WebSocket 计数、Canvas 帧、调度策略回读。

## 6. 真机测试工具（需解锁设备）

### 6.1 安装

```bash
xcodebuild -project Ariuno.xcodeproj -scheme Ariuno -configuration Debug \
  -destination 'platform=iOS,id=<UDID>' -allowProvisioningUpdates build

# 或安装已导出的开发签名 IPA（需设备已解锁并信任本机）
xcrun devicectl device install app --device <UDID> \
  artifacts/Ariuno-1.3.0-27-webpip.ipa
```

本机已有 Apple Development 与 Apple Distribution 证书。真机 `BENG` 当前不可用，因此本轮导出
Apple Development 签名的可安装 IPA，但未执行真机安装、系统 PiP 与后台连续性验收。

本轮产物（Release Archive → development 导出，2026-12-09）：

| 项目 | 值 |
|---|---|
| 路径 | `artifacts/Ariuno-1.3.0-27-webpip.ipa` |
| 大小 | 4,072,241 字节（约 3.9 MiB） |
| SHA-256 | `dd7f81d8508782967f8ae876a7704feeaec2222284de6917bccf726e1a2b78b8` |
| 签名 | Apple Development: misswell@foxmail.com (W445UUCQV9) |
| Entitlements | `get-task-allow = true`（开发签名） |
| Bundle / 版本 | `com.misswell.Ariuno` / `1.3.0 (27)` |
| 架构 | `arm64` |
| 校验 | 解包后 `codesign --verify --deep --strict` 返回 0 |

该 IPA 未安装到真机，也未上传 TestFlight/App Store；不能据此声称真机可用。

### 6.2 调度策略 A/B

1. 启动：`-CFOpenSchedulingExperiment`（Debug）。
2. 可选自动开始：追加 `-CFSchedulePolicy suspend|throttle|none -CFSchedulePagePiP 1|0`。
3. 选择策略与是否启用整页 PiP，点“开始一轮实验”；6 秒预热后按 Home。
4. 保持 60 秒以上再回到 App；结果区显示后台时长、心跳增量、最大间隔、帧增量、WS、内存、PiP 启动结果。
5. “导出实验 JSON”分享结果文件。

建议组合（每组至少 3 次）：

| 组 | 策略 | 整页 PiP | 目的 |
|---|---|---|---|
| A | suspend | 关 | 基线：后台 JS 是否立即挂起 |
| B | throttle | 关 | 仅调度策略的影响 |
| C | none | 关 | 仅调度策略的影响 |
| D | none | 开 | 调度策略 + PiP 的组合 |
| E | throttle | 开 | 与 D 对照 |

判定只看实测：心跳增量 > 0 才说明 JS 执行；帧增量 > 0 才说明画面更新；两者都不能证明云服务器会话持续。

### 6.3 整页 PiP 与云会话

1. 打开 `设置 → 测试页实验室 → 排队 → 游戏`，等待心跳与 WS 计数出现。
2. 设置 PiP 模式为“整个网页”，点整页 PiP；确认系统浮窗出现。
3. 记录：浮窗画面是否随页面变化、切标签后是否持续、后台 1/5/15/30 分钟的心跳/帧/WS/内存。
4. 用真实云游戏页面重复：排队 → 进入游戏；不得写死站点逻辑，不刷新页面。
5. 导出诊断 JSON，核对 `webPagePiP` 字段。

### 6.4 工具脚本

`scripts/device-verification.sh <UDID> install|ui-tests|launch-trace|load-trace|all` 仍可用，但要求设备已解锁并信任本机。

## 7. 验收状态

| 项目 | 状态 | 说明 |
|---|---|---|
| 构建 | ✅ 已验证 | 模拟器 Debug，`BUILD SUCCEEDED` |
| 自动化（Web PiP 相关） | ✅ 通过 | build 31 聚焦回归 44/44（管线 14、会话 13、调度 6、云会话集成 3、WebSocket 6、UI 2） |
| 自动化（全量） | ◐ 361 项，5 跳过，11 个 Keychain 测试失败 | 干净 HEAD 同样失败，非本功能回归 |
| 自动化（XCUITest） | ✅ 24 项，2 跳过，0 失败 | 模拟器；设备专用用例跳过 |
| 整页 PiP 系统浮窗 | ⬜ UNVERIFIED | 模拟器不支持；真机 `unavailable` |
| 后台 JS/WebSocket 连续性 | ⬜ UNVERIFIED | 需真机 A/B |
| 云游戏排队→游戏 | ◐ 本地测试页通过 | 真实站点未验证 |
| 后台挂机 | ⛔ 不可宣称 | 服务器空闲策略与系统后台限制均未证明 |
| 真机内存/CPU | ⬜ UNVERIFIED | 仅有代码内 `task_info` 采样与模拟器数据 |
| 更多菜单稳定性 | ✅ 模拟器 UI 已验证 | 悬浮菜单按内容自适应高度，不再使用会重排/重置的 `Menu` 或全屏 Sheet；全部入口保持首层可见；UI 测试通过 |
| TestFlight | ✅ build 31 已分发 | `1.3.0 (31)`，`VALID`，内部测试组已显式授权；设备安装与实际 PiP 未验证 |

## 8. 尚未解决的问题

1. 系统 PiP 在真机上的可用性、后台存活时间、帧率与内存曲线未实测。
2. `inactiveSchedulingPolicy = .none` 是否能延缓 WebContent 在后台的挂起未实测；即便有效，也不代表 App 获得后台执行资格。
3. 云游戏服务器空闲超时（历史 `-1022`）不会因本功能改变。
4. 整页 PiP 不传输音频，页面音频在 PiP 中不会继续；这是有意为之，避免用音频保活。
5. 高帧率页面（视频、复杂 Canvas）下 `takeSnapshot` 的成本与发热需真机量化。
