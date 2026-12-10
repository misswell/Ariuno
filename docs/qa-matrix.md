# Ariuno 测试矩阵与验收记录

- 版本：0.1.0（Build 1）
- 最近自动化执行：2026-12-10（Web PiP 聚焦回归）；全量结果仍引用 2026-12-09
- 环境：Xcode 27.2 / iOS 27.2 SDK / iPhone 17 Pro 模拟器（iOS 26.3.1）
- 状态图例：
  - ✅ **PASS**：当前环境已自动化验证
  - ◐ **PARTIAL**：代码/单元测试已验证，真实设备/真实游戏未验证
  - ⬜ **UNVERIFIED**：缺少真机、账号、游戏会话或后台证据
  - ⛔ **BLOCKED / NOT FEASIBLE**：公开 API 或授权条件不满足，不能实现或不能声称成功

> 重要：自动测试通过不等于《云·星穹铁道》支持 PiP 或后台挂机。真机 T05 已 FAIL（15 分钟空闲断线 -1022），不得交付“可后台挂机”结论。
>
> 验证过程：2026-11-16 先按用户指示完成模拟器验证（[simulator-verification.md](simulator-verification.md)），随后在 iPhone 15 Pro 真机完成 T01/T02/T03/T09；真机 T04/T05 在约 15 分钟无输入后被服务器以 -1022 断开，记录为 FAIL。用户已明确接受“浏览器 + 诊断原型”缩小范围（[scope-acceptance.md](scope-acceptance.md)）；T04/T05 保持 FAIL。详见 [real-device-verification.md](real-device-verification.md)。

## 1. 自动化测试结果

命令：

```bash
xcodegen generate
xcodebuild \
  -project Ariuno.xcodeproj \
  -scheme Ariuno \
  -configuration Debug \
  -destination 'platform=iOS Simulator,id=4F2CA7A5-367C-4D1F-B6E1-AC0D8766DC69' \
  -derivedDataPath build/DerivedData \
  test
```

结果（2026-12-09 更新）：

```text
Executed 361 tests, with 5 skipped and 16 failures (10 unexpected)
```

16 条失败全部来自 `CredentialAutofillTests` / `CredentialStoreTests` 的 Keychain `-34018`（11 个测试），在干净 `HEAD` 同样复现，与本功能无关。

| 测试套件 | 数量 | 覆盖重点 |
|---|---:|---|
| BrowserNavigationTests | 11 | 通用 HTTP/HTTPS 站内导航、本地测试页、外部系统 scheme、危险 scheme、TLS 分类 |
| BrowserPrivacyTests | 3 | 普通/隐私 WebView 数据隔离、隐私关闭不入最近关闭 |
| BrowserSessionTests | 7 | M1 配置、UA 不伪造、探测脚本全 frame 注入、设置开关、通用会话 |
| BrowserTabManagerTests | 7 | 多标签创建/切换/关闭/事件转发、10 标签生命周期 |
| BookmarkStoreTests | 7 | 书签持久化、去重、删除、URL 匹配、批量删除 |
| DiagnosticsStoreTests | 8 | 容量、脱敏写入、严重级、导出 JSON/文本/临时文件 |
| GameSessionStateTests | 16 | 加载、PiP 开关、前后台、网络、停滞、崩溃、恢复、退出、三层验证 |
| HistoryStoreTests | 4 | 历史持久化、搜索、文件/空白跳过、上限/删除/清空 |
| LocalHTTPServerTests | 7 | 回环、MIME、Range、404、路径穿越、双端口、解析器 |
| LoginPopupIntegrationTests | 1 | target=_blank/window.open 转标签、关闭弹窗标签不刷新主页面 |
| MediaProbeIntegrationTests | 7 | 本地视频快照/事件、Canvas、跨域 iframe、控件禁用、UTF-8 文本 |
| MediaProbeTests | 14 | 快照/事件解码、origin 清洗、聚合分类、上限、PiP 原因映射、脚本资源 |
| PrivacyRedactorTests | 10 | URL/Cookie/Authorization/token/邮箱/手机/JWT/UUID/长密钥/元数据 |
| RecentlyClosedStoreTests | 3 | 最近关闭记录/跳过空白/恢复/清空 |
| SessionMonitorTests | 9 | 加载、媒体、前后台、网络、失败、恢复计数、诊断快照 |
| SessionPersistenceTests | 2 | T09：跨 BrowserSession 的 WebKit Cookie 持久化；T11：SwiftUI host 重建后同一 WebView/JS 状态 |
| SessionRecoveryTests | 12 | 无自动重载、用户确认、冷却、上限、窗口清理 |
| URLInputParserTests | 10 | 地址栏解析、域名/IP/IP:端口、HTTPS 补全、搜索回退、危险 scheme 拒绝 |
| BrowserFeatureTests | 8 | PiP 跨标签绑定/来源保护、书签文件夹排序、搜索引擎、10 标签生命周期、共享下载队列 |
| DownloadManagerTests | 13 | 文件名清洗、目标路径冲突编号、暂停/恢复/取消回退状态、分享与续传标记、新条目置顶 |
| AppCoordinatorStartPageTests | 6 | 起始页数据支撑：恢复最近关闭标签并路由到浏览器、无快照无操作、新建标签路由、最近关闭经协调器暴露 |
| WebPictureInPictureTests | 6 | 平台/配置/探测门控、enter/leave 状态、M4 不可行 |
| TabSessionStoreTests | 5 | 标签持久化：版本校验、去重、空白过滤、上限、清空 |
| BrowserTabPersistenceTests | 8 | 冷启动恢复、ID 稳定、恢复页仅激活时加载、隐私不落盘、批量关闭 |
| MediaSchedulingTests | 7 | 仅活动+PiP来源轮询、切后台全停、PiP全局状态、后台不停止 PiP |
| PiPSourceCloseTests | 6 | 关闭来源需确认、先停PiP后销毁、超时兜底、批量关闭、协调器释放 |
| TabThumbnailCacheTests | 4 | Caches PNG、过期、删除/清空、不写 UserDefaults |
| BrowserContainerTests | 2 | WebView 容器切换不重建/不重载、10 标签稳定实例 |
| BrowserPerformanceTests | 3 | 标签创建/切换/关闭耗时、10标签 footprint、历史写入 |
| WebPiPFramePipelineTests | 15 | 帧尺寸/上限、BGRA 采样、逐样本立即显示、无自定义时间基、主机时钟 PTS、连续换帧、显示层像素变化、最新帧背压与新鲜度、像素签名、原地恢复、停止后恢复无效、恢复期单帧放行 |
| WebPageRuntimeMonitorTests | 8 | 全 frame 心跳、聚合、脱敏/上限、真实心跳间隔、reset、探针不伪造可见性 |
| WebPagePictureInPictureSessionTests | 13 | 平台/窗口/页面门控、资源释放、进程终止、后台计时、零视口、导航不重建 WebView、停止时结算后台计时、启动竞态取消、快照请求 `afterScreenUpdates` |
| InactiveSchedulingPolicyTests | 6 | 启动参数、策略映射、新配置生效 |
| SchedulingExperimentTests | 7 | 后台结论判定、样本过短、帧增量、PiP 摘要、导出无占位 |
| CloudSessionLabIntegrationTests | 3 | 真实 WKWebView：心跳、WS tick/ack、Canvas 帧、排队→游戏、同一 WebView、不伪造可见性、`takeSnapshot` 跟随动画 Canvas |
| WebSocketRuntimeTests | 6 | RFC 6455 握手/版本/掩码/计数/ping-pong |
| AriunoUITests（XCUITest） | 见下方最新执行记录 | 起始页入口、新标签、标签面板、地址栏导航、重启恢复、控制栏/悬浮球、多账户、桌面版、记住密码；设备专用本地视频 PiP 在模拟器跳过 |
| **合计** | **361（含 5 skipped，11 个 Keychain 测试失败）** | |

### 1.1 XCUITest 最新执行（2026-12-09，iPhone 17 Pro 模拟器）

- 最终全量运行：**24 项，2 跳过，0 失败（422.827 秒）**。
- 本轮曾出现“桌面版网站”菜单行贴底导致 toggle 未生效、悬浮球用例偶发点击超时；已将 PiP 操作
  收进“画中画”子菜单、桌面版开关恢复到菜单首行，两项单独复跑与全量均通过。
- 设备专用 `AppReviewDemoUITests` 与本地视频 PiP 用例在模拟器跳过；真机 UI 结果仍为 **UNVERIFIED**。

构建日志与测试日志：`build/test-final.log`、`build/release-final.log`（本地生成，不含凭证）。

### 1.2 2026-12-10 Web PiP 聚焦回归

在 iPhone 17 Pro 模拟器（iOS 26.3.1）执行：

```bash
xcodebuild test -project Ariuno.xcodeproj -scheme Ariuno \
  -destination 'platform=iOS Simulator,id=4F2CA7A5-367C-4D1F-B6E1-AC0D8766DC69' \
  -only-testing:AriunoTests/WebPiPFramePipelineTests \
  -only-testing:AriunoTests/WebPagePictureInPictureSessionTests \
  -only-testing:AriunoTests/CloudSessionLabIntegrationTests
```

结果：**31 项，0 失败**。其中 `WebPiPFramePipelineTests` 15 项、
`WebPagePictureInPictureSessionTests` 13 项、`CloudSessionLabIntegrationTests` 3 项。
集成测试使用真实 `WKWebView`，连续 `takeSnapshot` 的 PNG 不同，证明快照跟随动画 Canvas。

「更多」菜单单独执行 `BrowserUITests/testMoreMenuRestoresAllEntriesAndFitsWithoutScrolling`：
**1 项，0 失败**；截图确认悬浮菜单按内容高度展开（非全屏），桌面版开关与 12 个入口全部可见、无滚动条，底部「退出会话」可点击。

构建 31 已归档并上传 TestFlight：`1.3.0 (31)`，状态 `VALID`，加密声明 `false`，
已授权内部组。真机系统 PiP、后台连续性与云游戏排队→游戏仍未验证。

同一环境另跑会话与账户隔离回归：

```bash
xcodebuild test -project Ariuno.xcodeproj -scheme Ariuno \
  -destination 'platform=iOS Simulator,id=4F2CA7A5-367C-4D1F-B6E1-AC0D8766DC69' \
  -only-testing:AriunoTests/SessionPersistenceTests \
  -only-testing:AriunoTests/BrowserContainerTests \
  -only-testing:AriunoTests/BrowserProfileIsolationTests
```

结果：**13 项，0 失败**，覆盖 SwiftUI host 重建后同一 WebView/JS 状态、
容器切换不重建/不重载、账户数据空间隔离与 Cookie/localStorage 保持。

## 2. T01–T12 验收矩阵

| 编号 | 测试 | 自动化/代码证据 | 当前状态 | 真机通过条件 |
|---|---|---|---|---|
| T01 | 普通网页视频进入 PiP | 真机 iPhone 15 Pro：页面内 PiP → 浮窗出现；后台 5 分钟保持；时间码 6.125→19.667（12 秒间隔）持续推进 | ✅ PASS（真机本地视频，2026-11-16） | 真机点击页面内 PiP 控件，浮窗出现，播放 5 分钟时间码/画面持续变化 |
| T02 | 官方云游戏登录 | 真机 iPhone 15 Pro：官方登录面板 → 用户自行登录 → 进入云游戏；无 WKWebView 拒绝提示 | ✅ PASS（真机，单设备/单次） | 真机通过官方网页完成登录并进入云游戏，无被拒绝的 WKWebView 检测 |
| T03 | 游戏实时画面 PiP | 真机游戏自动战斗中进入 PiP；切到 Settings 后浮窗仍显示实时战斗画面，t0→1min 战斗伤害/状态推进；约 15 分钟因服务器空闲断开 | ✅ PASS（单次约 5 分钟实时 PiP；长期会话见 T04/T05 FAIL） | 游戏画面非截图、时间码/动画持续、进入 PiP 后不立即断线 |
| T04 | 后台 1/5/15/30 分钟 | 真机第 1 次运行：1/5 分钟 PiP 保持、战斗推进；约 15 分钟游戏提示“连接中断/长时间未操作/错误码 -1022”，PiP 结束；30 分钟未达到 | ❌ **FAIL** | 每个时长记录 PiP、画面变化、返回后真实游戏状态；至少 30 分钟 3 次 |
| T05 | 自动战斗 | 真机第 1 次：自动战斗从进行中推进到胜利/结算；随后服务器空闲断开（-1022）；仅 1 次且会话未持续 | ❌ **FAIL**（1/3，且会话不持续） | 至少 3 次实际观察战斗推进且云会话持续；不能只看视频 |
| T06 | 网页不可 PiP | `PiPFailureReason` 映射单测；能力检测页显示具体原因；工具栏禁用按钮并显示原因 | ✅ PASS（模拟器/UI） | 真机无可用视频/不支持时同样显示原因，无虚假成功 |
| T07 | 网络断开恢复 | `RecoveryPolicy`/`WebContentRecovery` 单测：所有非用户触发都不自动重载；60 秒冷却、3 次上限 | ◐ PARTIAL | 真机断网/恢复：不无限重试，提示断线，手动恢复可继续或安全重登 |
| T08 | WebContent 崩溃 | 状态机 `processTerminated → failed`；浏览器不自动 reload；恢复提示 | ◐ PARTIAL | 真机触发 WebContent 崩溃：不崩溃/不死锁，提示需要恢复，用户确认后可恢复 |
| T09 | Cookie 保持 | 真机重装/重启后仍为已登录状态，直接显示“进入游戏”；`SessionPersistenceTests` 另验证跨 BrowserSession Cookie 持久化 | ✅ PASS（真机，App 升级/重启级别） | 重启 App 后官方登录状态按服务器策略保留；仅显式清除网站数据才退出 |
| T10 | 隐私与安全 | 脱敏单测、TLS 错误分类/拒绝弃用 TLS、无凭证日志、权限拒绝、隐私清单 | ✅ PASS（代码/自动化） | 真机复测无账号/密码/token 泄露；不忽略证书错误 |
| T11 | PiP 点击返回 | 真机本地视频：PiP 后切后台并返回，仍为同一页面/WebView，presentationMode=picture-in-picture；游戏内返回待 30 分钟结束；`SessionPersistenceTests` 验证 host 重建 | ◐ PARTIAL | 从 PiP 小窗返回：同一 WebView、无无故刷新、可继续操作 |
| T12 | 资源使用 | 前台 3 秒低频轮询 + 事件驱动；后台停止；无忙轮询 | ◐ PARTIAL | Instruments/真机长时间运行无内存线性增长、无持续高 CPU |
| T13 | 整页 PiP（系统浮窗） | 原 WebView `takeSnapshot` → `CVPixelBufferPool` → `CMSampleBuffer` → `AVSampleBufferDisplayLayer` → `AVPictureInPictureController`；单元/集成测试通过；模拟器不支持 PiP | ⬜ **UNVERIFIED（真机）** | 真机浮窗出现、画面随页面更新、停止后资源释放 |
| T14 | 三种 PiP 模式与统一会话 | `PiPMode` 三档、自动回退、`PiPManager` 互斥/来源保护；`MediaSchedulingTests`/`PiPSourceCloseTests` | ◐ PARTIAL | 真机逐模式验证，视频/整页不争抢 |
| T15 | 调度策略 A/B | `SchedulingExperimentView`、策略解析/生效单测；无真机数据 | ⬜ **UNVERIFIED（真机）** | 每组 3 次，导出 JSON 对照心跳/帧/WS/内存 |
| T16 | 云游戏排队→游戏 | 本地 `cloud-session-lab.html` 集成测试通过；真实站点未测 | ◐ PARTIAL | 真机官方页面排队→进入游戏，同一 WebView、不刷新 |

## 3. 真机矩阵（部分已填）

### 3.1 设备

| 设备 | 型号标识 | iOS | 角色 | 备注 |
|---|---|---|---|---|
| 当前主力 iPhone 15 Pro | iPhone16,1 | 27.2.1 | 主验证 | 2026-11-16；Wi-Fi（私有网络）+ 5G；VPN 已连接 |
| 较低主要版本设备 | | | 兼容性 | 至少一个较低主要版本 |
| iPad（可选） | | | 布局/弹窗 | 非任务硬性要求 |

### 3.2 场景矩阵

每个设备至少执行：

| 场景 | 预期 | 记录 |
|---|---|---|
| Wi-Fi 播放/登录 | 页面与媒体正常 | |
| 蜂窝网络播放/登录 | 受运营商/延迟影响时如实提示 | |
| 切后台 1/5/15/30 分钟 | PiP 与媒体状态按实际记录 | |
| 锁屏/息屏 | 记录 PiP/音频/返回状态 | |
| 来电/音频中断 | 记录是否恢复、是否重连 | |
| 耳机插入/拔出/蓝牙切换 | 音频路由与播放状态 | |
| 低电量模式 | 记录系统限制/暂停 | |
| 内存压力（打开多个 App） | WebContent 是否终止、恢复提示 | |
| 关闭 PiP 小窗 | 游戏会话保留，不刷新 | |
| 旋转/横竖屏 | 网页输入坐标、工具栏、安全区 | |
| 动态岛/刘海机型 | 工具栏不被遮挡、游戏可操作 | |
| 弱网/断网/恢复 | 不无限重试，提示，手动恢复 | |
| 起始页：最近访问 | 显示最近浏览的网页（隐私标签不计入），点击可打开 | |
| 标签页面板：最近关闭 | 显示最近关闭条目，可恢复；首页不再展示该栏目 | |
| 起始页：新建标签页/书签/历史/下载入口 | 四个快捷入口均可用 | |
| 下载：进度与暂停 | 下载中显示进度；暂停后状态为“已暂停” | |
| 下载：继续（断点续传） | 暂停后可继续并完成；服务器不支持续传时如实提示 | |
| 下载：分享 | 完成的文件可经系统分享面板分享 | |
| 下载：取消 | 取消后状态为“已取消” | |

## 4. 30 分钟场景记录（至少 3 次）

每次运行都必须有“游戏实际进度变化证据”，不能只看视频仍显示。

| 运行 | 日期/设备/iOS | 网络 | 开始进度指标 | 5 分钟 | 15 分钟 | 30 分钟 | PiP 仍显示 | 媒体时间码/动画变化 | 音频 | 返回后同 WebView | 返回后游戏真实进度 | 服务器提示 | 录屏/截图 | 结论 |
|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|
| #1 | 2026-11-16 / iPhone 15 Pro / iOS 27.2.1 | Wi-Fi + 5G + VPN | 自动战斗进行中 | PiP 保持、战斗推进 | **断线**：连接中断/长时间未操作/错误码 -1022 | **锁屏、无 PiP**（15 分钟已断开） | 否 | 是（t0→5min） | 中断 | 是（同一页面，无重载） | 战斗从进行到胜利结算，随后会话被服务器中断 | “因为您长时间未操作游戏，已中断连接 错误码：-1022” | [真机报告](real-device-verification.md) / 脱敏截图 | **FAIL** |
| #2 | 未执行 | — | — | — | — | — | — | — | — | — | — | — | — | 因 T04/T05 已出现服务器空闲断开，按任务书不伪造成功；未重复规避 |
| #3 | 未执行 | — | — | — | — | — | — | — | — | — | — | — | — | 同上 |

### 4.1 判定细则

- **PiP 仍显示**：系统浮窗未消失。
- **媒体时间码/动画变化**：截图/录屏在 5/15/30 分钟节点可见不同时间码或场景变化；不能用同一帧。
- **返回后同 WebView**：无重新加载白屏、无重复登录页、无会话重建。
- **返回后游戏真实进度**：战斗波次、角色血量、任务进度、体力/关卡状态等有可量化变化。
- **服务器提示**：断线、超时、重连、会话结束等原文（脱敏）。
- 任何一项缺失 → 该次记为 FAIL/UNVERIFIED，不能作为挂机证据。

## 5. T05 自动战斗记录（至少 3 次）

| 运行 | 开始时间 | 战斗/波次/进度（开始） | 检查时间 | 战斗/波次/进度（检查） | 无输入下推进 | 云会话持续 | 是否自动下一轮（不要求） | 证据 | 结论 |
|---|---|---|---|---|---|---|---|---|---|
| #1 | | | | | | | | | |
| #2 | | | | | | | | | |
| #3 | | | | | | | | | |

说明：本项目不要求游戏自动开始下一轮战斗，也不制作自动点击脚本；只观察游戏原有自动战斗在无输入/后台时是否按服务器策略继续。

**结论：T04/T05 FAIL。** 服务器在约 15 分钟无输入后主动断开（-1022），这是云服务空闲策略；任务书明确禁止绕过。因此只能交付浏览器 + 诊断原型，不得宣称后台挂机。详见 [real-device-verification.md](real-device-verification.md) 与 [known-limitations.md](known-limitations.md)。

## 6. 会话/登录/重连专项

| 检查 | 方法 | 当前自动证据 | 真机结果 |
|---|---|---|---|
| SwiftUI 重建不丢会话 | 首页 ↔ 浏览器、旋转、PiP 开关、前后台 | 多标签架构 + `SessionPersistenceTests`（host 重建后 JS 标记仍存在） | |
| 不重复登录 | 返回前台、PiP 返回、关闭/打开工具栏 | 不 reload；`SessionPersistenceTests` 验证 WebKit Cookie 跨实例持久化；官方登录待真机 | |
| 不恶意重连/重复计费 | 断网恢复、崩溃、停滞 | `SessionRecoveryTests` 验证无自动 reload、冷却/上限 | |
| 退出会话保留登录 | 菜单“退出会话”后重进 | `endSession()` 只加载 about:blank，不清理网站数据 | |
| 清除网站数据退出登录 | 设置确认对话框 | 显式 `removeData(allWebsiteDataTypes)` | |
| PiP 关闭不结束游戏 | 关闭系统浮窗 | 状态机 `pipStopped → ready` | |

## 7. 失败/阻断处理

1. T02/T03/T05 未通过：只能交付浏览器与诊断原型；在 [known-limitations.md](known-limitations.md) 逐项解释失败原因。
2. 官方页面不兼容 WKWebView / 无媒体 / 媒体不可 PiP / 后台被挂起：在 UI 与文档标记 `不支持/待验证/无法后台维持`，不得伪造状态。
3. 任何自动重连造成的重复云游戏计费：立即记录并调整恢复策略，默认仍保持“仅用户确认”。
4. 测试证据含账号/令牌：立即删除，重新以脱敏方式采集。

## 8. 通过条件与签字

- 自动化：当前为 361 项、5 跳过、16 条已知 Keychain `-34018` 失败记录（11 个测试）；Web PiP
  相关套件全部通过。旧版“222/222”为历史基线，不是当前结果。XCUITest 结果以最新独立运行为准。
- 真机：T01/T02/T03/T09 PASS（T03 为单次约 5 分钟实时 PiP）；T04/T05 **FAIL**（15 分钟空闲断线 -1022）。T06–T08/T10–T12 部分待补。
- 30 分钟：第 1 次在 15 分钟失败；#2/#3 未执行。不得把 T04/T05 记为通过。
- 结论：交付范围降级为浏览器 + 诊断原型；后台挂机不可交付。
- 隐私：导出日志抽查无凭证；不忽略证书错误。
- 审核：完成 [app-review-risk.md](app-review-risk.md) 的发布前确认。

| 角色 | 姓名 | 日期 | 结论/签字 |
|---|---|---|---|
| 开发 | | | |
| QA | | | |
| 产品/合规 | | | |

当前签字状态：**未签字**（真机与账号验证缺失）。
