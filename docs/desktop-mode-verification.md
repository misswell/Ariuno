# 桌面版网页与 1080P 视口适配修复记录

日期：2026-12-02
构建：Debug 验证 1.1（build 24 + 本次修改）；TestFlight Release 1.1.1（build 25）
验证设备：iPhone 17 Pro 模拟器（iOS 26.3.1）+ 物理 iPhone 15 Pro（真机竖屏/横屏/移动版截图与测量见第 4、8 节）

## 1. 结论

桌面版网站现在以所选 CSS 布局宽度排版，并在首次加载时自动按屏幕可视宽度等比适配（fit-to-width），不会再出现“页面缩到左上角、右侧大面积空白”的情况。切换、重新加载、横竖屏、双指缩放、菜单开关、多标签、新窗口、登录表单/验证码、PiP 与媒体探测均已验证。

注意：1920 px 是 **CSS 布局宽度**，不是屏幕分辨率，也没有固定 1080 CSS px 的可视高度；普通网页仍可纵向滚动。

## 2. 根因

1. **错误的视口组合**：旧实现写入 `width=1920, initial-scale=1, maximum-scale=5`。WKWebView 会把布局宽度设为 1920 CSS px，但视觉缩放保持 1:1，只显示左上角视口切片；页面不会自动缩放到屏幕宽度。
2. **WebKit 自带 shrink-to-fit 被最小缩放限制**：只写 `width=1920` 时，WebKit 的 fit 缩放被限制在 0.25，1920 px 布局在 402 pt 宽的 iPhone 上仍会横向溢出（需要 0.2094）。
3. **媒体探测脚本清空全部 UserScript**：`MediaDetector.installUserScript()` 调用 `userContentController.removeAllUserScripts()`，会在切换“网页内 PiP 按钮”后把桌面视口脚本一并删掉；下一次加载退回移动版布局。
4. **运行时内容模式写在副本上**：`webView.configuration.defaultWebpagePreferences.preferredContentMode` 修改的是配置副本，运行时切换不可靠。

## 3. 修复内容

- `CloudFloat/Browser/BrowserSession.swift`
  - 删除 `width=…, initial-scale=1` 组合与按次追加的 setter 脚本。
  - 新增唯一的桌面视口 UserScript：`initial-scale = 实际可视 CSS 宽度 / 布局宽度`，并同步写入 `minimum-scale`，首次加载即 fit-to-width。
  - 缩放值只在“设备可视宽度变化”（旋转、窗口尺寸变化）时重新计算；用户双指缩放不会触发重算，因此原生缩放可正常使用。
  - 统一 UserScript 注册表 `installUserScripts()`：先清空，再统一注册 MediaProbe +（可选）桌面脚本，桌面脚本始终只有一份。
  - `preferredContentMode` 在创建 WKWebView **之前**配置到 configuration。
- `CloudFloat/Media/MediaDetector.swift`
  - 不再在有会话注册表时调用 `removeAllUserScripts()`，改为通知会话重新注册；独立调试页面仍可自行安装。
- `CloudFloat/Browser/BrowserNavigationDelegate.swift`
  - 使用 `decidePolicyFor:navigationAction:preferences:` 回调，每次导航都按会话状态设置 `.desktop` / `.mobile` 内容模式，与桌面 UA 保持一致。
- `CloudFloat/UI/SettingsView.swift`、`CloudFloat/App/AppSettings.swift`
  - 设置项更名为“CSS 布局宽度”，选项标注 `CSS px`，并显示“宽度适配：自动适配（fit-to-width）”；关闭桌面模式后隐藏宽度设置。
- `CloudFloat/TestPages/desktop-mode.html`
  - 扩充为可自动断言的诊断页：UA、innerWidth/innerHeight、devicePixelRatio、visualViewport 宽高/scale、scrollWidth、当前 viewport meta，以及登录表单 + Canvas 验证码。
- 新增测试
  - `CloudFloat/Tests/DesktopModeTests.swift`（12 个单元/集成测试）
  - `CloudFloat/UITests/DesktopModeUITests.swift`（3 个真实 UI 流程测试）
- DEBUG 启动参数（仅用于截图/冒烟测试）
  - `-CFOpenDesktopPage`、`-CFDesktopSite`、`-CFMobileSite`、`-CFDesktopWidth <px>`

## 4. 实测数据

WKWebView 390 pt 宽、1920 CSS px 布局（单元测试实测）：

| 指标 | 旧实现 | 新实现 |
| --- | --- | --- |
| `document.documentElement.clientWidth` | 1920 | 1920 |
| `visualViewport.scale` | 1.0 | 0.2046875 |
| `scrollView.zoomScale` | 1.0 | 0.2046875 |
| `scrollView.contentSize.width` | 1920 | 393（等于可视宽度） |
| viewport meta | `width=1920, initial-scale=1, …` | `width=1920, initial-scale=0.2046…, minimum-scale=0.2046…, maximum-scale=5` |

在 iPhone 17 Pro（402 pt 宽）上的 app 实机渲染：`visualViewport.scale = 0.20937499403953552`，与 `402 / 1920` 完全一致；页面 `innerHeight = 3477`，证明没有固定 1080 高度。

物理 iPhone 15 Pro（393 pt 宽，iOS 27.2.1）实测：

| 场景 | documentElement.clientWidth | innerWidth / visualViewport.width | visualViewport.scale | viewport meta |
| --- | --- | --- | --- | --- |
| 竖屏桌面 1920 | 1920 | 1920 | 0.20467306673526764（= 393 / 1920） | `width=1920, initial-scale=0.204673…, minimum-scale=0.204673…, maximum-scale=5` |
| 横屏桌面 1920 | 1920 | 1920 | 0.3822704255580902（= 734 / 1920，横屏左右安全区后可视宽度） | `width=1920, initial-scale=0.382270…, minimum-scale=0.382270…, maximum-scale=5` |
| 移动模式 | 393 | 393 | 1 | `width=device-width, initial-scale=1` |

竖屏 `innerHeight = 3464`、横屏 `innerHeight = 808`，均为真实可视 CSS 高度，没有固定 1080 高度；两种方向均满足 `contentSize.width == 可视宽度`。

## 5. 测试记录

### 单元/集成测试（AriunoTests）

```
Executed 245 tests, with 0 failures
```

`DesktopModeTests` 覆盖：

1. 1024 / 1280 / 1440 / 1920 四种 CSS 宽度的首次加载 fit-to-width。
2. 重新加载后保持桌面布局与 fit。
3. 移动模式保持 `width=device-width`、原生 UA、缩放 1。
4. 关闭桌面模式后恢复移动版布局与 UA。
5. 桌面脚本恰好注册一份，切换/改宽度不累积；关闭后只剩 MediaProbe。
6. 切换网页内 PiP 按钮偏好后重新加载，桌面视口脚本仍在（回归根因 3）。
7. 竖屏 → 横屏 → 竖屏自动重新适配（zoom 0.2047 ↔ 0.4323）。
8. 双指放大到约 3 倍后内容仍可交互，缩小到 fit 以下会被钳制回 fit；提交按钮在其布局坐标可命中。
9. 不设置固定 1080 CSS px 高度，普通网页允许纵向滚动。
10. 桌面模式下的登录表单、验证码 Canvas、提交逻辑正常。
11. 多标签与 `window.open` 注入配置路径继承桌面模式；关闭后新标签继承移动模式。
12. 桌面模式下 MediaProbe 仍然初始化且仅一份。

### UI 测试（AriunoUITests/DesktopModeUITests）

```
Executed 3 tests, with 0 failures
```

- `testDesktopPageFitsRotatesAndZooms`：首屏 fit → 横屏重新 fit → 双指放大 → 转回竖屏后布局宽度仍为 1920；底部工具栏保持可用。
- `testDesktopModeTogglesFromMenuAndRestoresMobileLayout`：从“更多操作 → 桌面版网站”打开桌面模式，页面立即重载为 1920 布局；再次关闭后恢复 `width=device-width`。
- `testDesktopSettingsExposeCSSWidthAndAutoFit`：设置页显示“CSS 布局宽度 / 1920 CSS px / 自动适配（fit-to-width）”。

完整 UI 回归（`AriunoUITests`，含原有浏览器 UI 测试）：

```
Executed 17 tests, with 2 tests skipped and 0 failures
```

2 个跳过项是需要真机系统 PiP 的测试（模拟器不支持系统 PiP），与本次桌面视口修改无关。原有的地址建议测试依赖已存在的浏览历史；在全新安装且无历史时会失败，先访问一次历史后即通过，属于原有测试的前置状态问题。


## 6. 截图证据

均位于 `docs/evidence/desktop-mode/`：

| 文件 | 内容 |
| --- | --- |
| `01-mobile-portrait.png` | 移动模式：`width=device-width`，页面铺满宽度 |
| `02-desktop-1920-portrait-fit.png` | 桌面 1920 首屏：整页布局完整缩放到屏幕宽度 |
| `03-desktop-1920-landscape-fit.png` | 横屏后自动重新适配 |
| `04-desktop-1920-pinched.png` | 横屏双指放大后的页面（visualViewport.scale ≈ 1.008） |
| `05-desktop-portrait-after-pinch-rotation.png` | 放大后转回竖屏仍保持 1920 布局 |
| `06-menu-desktop-on.png` | 页面菜单中的桌面版网站状态 |
| `07-menu-desktop-toggled-on.png` | 菜单切换桌面模式后 |
| `08-mobile-after-toggle-off.png` | 关闭桌面模式后恢复移动版 |
| `09-settings-css-layout-width.png` | 设置页 CSS 布局宽度与自动适配说明 |
| `10-iphone-desktop-1920-portrait.png` | **物理 iPhone 15 Pro**：桌面 1920 竖屏首屏 fit（scale 0.204673…） |
| `11-iphone-desktop-1920-landscape.png` | **物理 iPhone 15 Pro**：横屏自动重新适配（scale 0.382270…） |
| `12-iphone-mobile-portrait.png` | **物理 iPhone 15 Pro**：移动模式 `width=device-width` |

01–09 为 iPhone 17 Pro 模拟器截图，10–12 为物理 iPhone 15 Pro 通过 `devicectl` 采集的真机截图。

## 7. 复现命令

```bash
# 单元/集成
xcodebuild test -project Ariuno.xcodeproj -scheme Ariuno \
  -destination 'platform=iOS Simulator,id=4F2CA7A5-367C-4D1F-B6E1-AC0D8766DC69' \
  -derivedDataPath /tmp/AriunoProbeDD

# UI + 截图附件
xcodebuild test -project Ariuno.xcodeproj -scheme AriunoUITests \
  -destination 'platform=iOS Simulator,id=4F2CA7A5-367C-4D1F-B6E1-AC0D8766DC69' \
  -derivedDataPath /tmp/AriunoProbeDD \
  -only-testing:AriunoUITests/DesktopModeUITests \
  -resultBundlePath /tmp/DesktopModeUI.xcresult
xcrun xcresulttool export attachments \
  --path /tmp/DesktopModeUI.xcresult --output-path /tmp/attachments

# 模拟器手动渲染
xcrun simctl launch --terminate-running-process <UDID> com.misswell.Ariuno \
  -CFOpenDesktopPage -CFDesktopSite -CFDesktopWidth 1920
```

## 8. 物理 iPhone 真机验证

设备：iPhone 15 Pro（UDID `00008130-000E782A26B8001C`，已配对并通过本地网络连接，iOS 27.2.1）。
QA 包：`com.misswell.AriunoDesktopQA`（独立 bundle id，不覆盖设备上原有的 Airpip 正式包）。

过程：01:02–07:33 设备一直处于锁屏，`devicectl` 的 60+ 次启动尝试均返回 `Locked`（iOS 不允许远程解锁）。07:37 设备解锁后立即重新执行第 8 节命令：

```bash
xcrun devicectl device process launch --device 00008130-000E782A26B8001C \
  --terminate-existing com.misswell.AriunoDesktopQA -- \
  -CFOpenDesktopPage -CFDesktopSite -CFDesktopWidth 1920
xcrun devicectl device capture screenshot \
  --device 00008130-000E782A26B8001C \
  --destination docs/evidence/desktop-mode/10-iphone-desktop-1920-portrait.png
xcrun devicectl device orientation set --device 00008130-000E782A26B8001C landscapeLeft
xcrun devicectl device capture screenshot \
  --device 00008130-000E782A26B8001C \
  --destination docs/evidence/desktop-mode/11-iphone-desktop-1920-landscape.png
xcrun devicectl device orientation set --device 00008130-000E782A26B8001C portrait
```

真机结果：

- **竖屏 1920**：页面完整铺满可视宽度，`visualViewport.scale = 0.20467306673526764`（= 393/1920），meta 为 `width=1920, initial-scale=0.204673…, minimum-scale=0.204673…, maximum-scale=5`，没有左上角缩小或右侧灰空白。
- **横屏 1920**：自动重新适配，`visualViewport.scale = 0.3822704255580902`（= 横屏安全区后 734/1920），页面仍完整铺满可视宽度。
- **移动模式**：`width=device-width`，`innerWidth = 393`，`visualViewport.scale = 1`，恢复原生移动排版。
- 登录表单与 Canvas 验证码在真机页面中正常渲染；真机截图见 `10`–`12`。
- 物理真机截图必须在人脸/密码解锁后产生；`devicectl` 无远程解锁能力。

此外，本次已把带修复的 **Release** 构建（1.1，build 24，`com.misswell.Ariuno`）通过 `devicectl` 安装到该 iPhone（安装返回 `App installed`；安装后设备于 07:43 断开本地网络，未再远程启动正式包验证）。回到本地网络后可直接打开 Airpip 复测目标站点；`com.misswell.AriunoDesktopQA` 仍保留，用于加载本地桌面测试页。

TestFlight：`1.1.1` / build `25` 已于 2026-12-02 上传并处理完成（`VALID`，`usesNonExemptEncryption=false`），已加入内部组「内部测试」并启用自动通知；该构建包含本次桌面版 fit-to-width 修复。


## 9. 未覆盖边界

- 用户提供的企业站点 `sjxk.cscec3b-ilti.com` 在本机 DNS 中不可解析（NXDOMAIN，需要其内网/VPN），因此本次用本地桌面版测试页完成渲染验收；接入该内网后请按同样步骤复测该站点。
- 横竖屏切换在用户已双指放大的状态下会保留用户的缩放级别（与 Safari 行为一致）；处于默认 fit 状态时横竖屏会重新计算 fit 缩放，已由单元与 UI 测试覆盖。
