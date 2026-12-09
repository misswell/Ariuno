# Airpip 浏览器多账户（Browser Profiles）

**实现日期：** 2026-12-02
**范围：** 本地浏览器账户、WebKit 网站数据隔离、按账户的标签/历史/书签/最近关闭、跨账户 PiP 兼容、账户删除与数据清理。
**不在范围：** 云端/iCloud Profile 同步、账号密码托管、Profile 克隆、Cookie 导入导出、每账户 UA/指纹、多个系统 PiP。

> **结论：** 代码、自动化测试与模拟器验收已完成。真实 iPhone 上的“两个崩铁账号分别登录 → 重启 → 仍保持登录”尚未执行，标记 **UNVERIFIED**（见第 10 节）。本文不把模拟器结果当成真机结果。

## 1. 数据模型

新增 `CloudFloat/Browser/BrowserProfile.swift`：

```swift
struct BrowserProfile: Codable, Identifiable, Equatable {
    let id: UUID
    var name: String
    var iconName: String
    let createdAt: Date
    var lastUsedAt: Date
    let isDefault: Bool
}
```

- `id` 创建后不变；名称、图标、`lastUsedAt` 可变。
- 默认账户使用固定本地 UUID：`00000000-0000-4000-8000-000000000001`。
- 默认账户的 **WebKit 数据空间仍为 `WKWebsiteDataStore.default()`**；该 UUID 只用于元数据与未来按账户命名空间。
- 模型不保存密码、Cookie、Token 或任何云端账户信息。
- 元数据损坏/版本不识别时安全回退到默认账户，并把原文件改名为 `profiles-v1.corrupt.json`。

## 2. 本地存储布局

继续使用原有 `Application Support/Ariuno` 目录，未更名：

```text
Application Support/Ariuno/
├── profiles-v1.json                 # 账户元数据（JSONEncoder + ISO8601 + 原子写）
├── tabs-v1.json                     # 默认账户标签（原路径）
├── history-v1.json                  # 默认账户历史（原路径）
└── Profiles/
    ├── <profile-id-A>/
    │   ├── tabs-v1.json
    │   └── history-v1.json
    └── <profile-id-B>/
        ├── tabs-v1.json
        └── history-v1.json
```

UserDefaults：

| 数据 | 默认账户（沿用旧 Key） | 新账户 |
|---|---|---|
| 书签 | `cf.bookmarks.v2` | `cf.profile.<uuid>.bookmarks.v2` |
| 书签文件夹 | `cf.bookmarkFolders.v1` | `cf.profile.<uuid>.bookmarkFolders.v1` |
| 最近关闭 | `cf.recentlyClosedTabs.v1` | `cf.profile.<uuid>.recentlyClosedTabs.v1` |

`profiles-v1.json` 结构（实际由 `JSONEncoder` 生成）：

```json
{
  "version": 1,
  "activeProfileID": "00000000-0000-4000-8000-000000000001",
  "profiles": [
    {
      "id": "00000000-0000-4000-8000-000000000001",
      "name": "默认",
      "iconName": "person.crop.circle",
      "createdAt": "2026-12-02T12:00:00Z",
      "lastUsedAt": "2026-12-02T12:00:00Z",
      "isDefault": true
    }
  ]
}
```

## 3. Runtime 架构

`BrowserProfileManager` 为每个账户持有一个 `BrowserProfileRuntime`：

```text
BrowserProfileManager
├── profiles / activeProfileID
├── ProfileRuntime(默认)
│   ├── BrowserTabManager(profileID, .default())
│   ├── BrowserLibraryStore(bookmarks/history/recentlyClosed)
│   └── WKWebsiteDataStore.default()
├── ProfileRuntime(A)
│   ├── BrowserTabManager(profileID, WKWebsiteDataStore(forIdentifier: A))
│   └── ...
└── ProfileRuntime(B) ...
```

- 启动时创建默认账户 Runtime；若上次活动账户不是默认账户，也创建该账户 Runtime。
- 其他账户在第一次打开/切换时懒加载。
- 切换账户不销毁、不重建任何 Runtime 或 WebView；切回时页面、滚动位置和 JS 状态保持。
- 同一账户的普通标签共用一个 `WKWebsiteDataStore`；隐私标签共用该账户自己的 `WKWebsiteDataStore.nonPersistent()`，不同账户的隐私存储不共享。
- 所有账户共用一个 `DownloadManager`；`AppSettings`、常用网站、诊断、下载队列保持全局。

对外 API（节选）：

```swift
var activeProfile: BrowserProfile
var activeTabManager: BrowserTabManager
var activeLibrary: BrowserLibraryStore
var allSessions: [BrowserSession]
func createProfile(name:iconName:) throws -> BrowserProfile
func renameProfile(id:name:) throws
func updateProfileIcon(id:iconName:)
func switchProfile(id:) throws
func deleteProfile(id:) async throws
```

`AppCoordinator` 保留原有调用面：

```swift
var tabs: BrowserTabManager { profileManager.activeTabManager }
var library: BrowserLibraryStore { profileManager.activeLibrary }
var bookmarks: BookmarkStore { library.bookmarks }
var browser: BrowserSession { tabs.activeSession }
```

## 4. WebKit 隔离与默认账户兼容

- 默认账户：`WKWebsiteDataStore.default()`，不清空、不迁移、不新建 UUID Store、不改数据目录。
- 新账户：`WKWebsiteDataStore(forIdentifier: profile.id)`。
- 隔离由 WebKit 原生实现：HTTP Cookie、LocalStorage、SessionStorage、IndexedDB、HTTP Cache、Cache Storage、Service Worker 等随 data store 分开。没有手动复制 Cookie，也没有自建登录态层。
- `BrowserSession` 新增不可变 `profileID`；`CookieStore` 绑定该 WebView 实际的 `configuration.websiteDataStore`。
- `window.open` / `target="_blank"` / 登录弹窗：`createTabWithInjectedConfiguration` 会把 WebKit 提供的 configuration 的 `websiteDataStore` 固定为来源账户的 Store，并传递 `profileID` 与隐私标志，不会落回默认账户。
- 升级兼容：`BrowserProfileStore` 的默认账户沿用旧文件路径和旧 UserDefaults Key；`BrowserProfileMigrationTests` 验证旧标签、历史、书签、最近关闭均可读取，旧文件字节不变，默认 Store 中的 Cookie 不被清除。

## 5. 标签、媒体与 PiP

- 每个账户独立维护打开的标签、活动标签、最近关闭和标签恢复记录；新建标签归属当前账户。
- `BrowserTabHostView` 接收 `profileManager.allSessions`：所有账户的 WebView 保持挂载，非活动账户/标签透明且不可交互。这样切换账户不会把 PiP 来源 WebView 从视图层级移除。
- `updateMediaScheduling()` 遍历 `profileManager.allSessions`：只有当前账户的活动标签和全局 PiP 来源标签轮询；其他账户后台标签停止探测。进入后台时全部停止。
- PiPManager 仍为全局唯一。PiP 来源可属于任意账户；切换账户不会停止 PiP、不会重绑来源、不会重载来源页面。
- 关闭 PiP 来源标签时，根据 `session.profileID` 找到对应 `BrowserTabManager`，即使已切到其他账户也能完成 deferred close。
- 删除正在提供 PiP 的账户会被阻止，并提示先退出 PiP。

## 6. 设置同步

桌面模式、CSS 视口宽度、页面内 PiP 控件、本地测试页权限在修改时：

- 同步到所有已加载账户的 `BrowserTabManager`；
- 立即重载仅限当前账户的活动页面；
- 其他账户页面按原有延迟策略在下次导航生效；
- 同时更新 `BrowserProfileManager` 的 Runtime 模板，之后懒加载的新账户也继承最新设置。

## 7. 清理网站数据与删除账户

### 清除当前账户网站数据

设置页文案改为“清除当前账户的网站数据”。实现只清 `profileManager.activeRuntime.websiteDataStore`，不清其他账户；若 PiP 来源属于其他账户，不会停止该 PiP。

### 删除账户

1. 校验：非默认、至少保留一个账户、该账户非 PiP 来源。
2. 若删除当前账户，先切到默认账户。
3. `releaseSessions()` 释放标签与 WebView，并等待旧 WebView 实际释放（最多约 2 秒）。
4. 调用 `WKWebsiteDataStore.remove(forIdentifier:)`；每次 4 秒超时，失败自动重试 1 次（SwiftUI 可能短暂持有 WebView）。
5. 成功后删除 `Profiles/<uuid>/`、该账户的 UserDefaults Key、账户元数据。
6. WebKit 删除失败：保留账户元数据与本地数据，抛出可读错误，UI 显示“无法删除账户”，允许再次重试；不伪报成功。

## 8. UI 与付费解锁

新增 `CloudFloat/UI/BrowserProfilePickerView.swift`：

- 浏览器底部工具栏不再显示独立账户头像；账户入口移到地址栏右侧「更多」菜单的第一项，不占用工具栏宽度。
- 主页 Header 右侧保留账户头像/下拉入口；设置页顶部保留“浏览器账户”入口。
- 未解锁时，上述入口都会打开“浏览器账户”付费墙；已解锁时打开账户选择器。
- 账户列表展示图标、名称、当前使用勾选、最近使用时间；点击立即切换。
- 新建：名称输入 + 12 个预设 SF Symbol 图标；创建后自动切换并创建空白标签，不预置网站、不复制登录态。
- 编辑：重命名、改图标、删除。
- 删除二次确认，文案明确“Cookie、网站登录状态、标签页、历史记录和书签都会被删除，且无法恢复”；默认账户不显示删除。
- 若 PiP 在其他账户运行，账户列表底部提示来源账户；切换时 Toast 提示 PiP 不会中断。
- 使用原生 SwiftUI、系统颜色、现有液态玻璃体系；深/浅色随系统。

### 8.1 多账户一次性解锁

多账户是免费 App 内的一次性非消耗型购买（StoreKit 2）：

| 项目 | 值 |
|---|---|
| Product ID | `com.misswell.Ariuno.profiles.unlock` |
| App Store Connect IAP ID | `6843209129` |
| 类型 | Non-consumable（一次性购买，永久解锁） |
| 美国价格 | **US$0.99** |
| 中国大陆价格 | **¥6.00**（手动覆盖 Apple 自动等化价 ¥8.00） |
| 免费范围 | 默认账户浏览、标签、历史、书签等原有功能 |
| 解锁范围 | 创建、切换、重命名、删除多个浏览器账户 |

实现要点：

- `ProfileUnlockStore` 使用 `Product.products` 加载商品、`product.purchase()` 发起购买、
  `Transaction.currentEntitlements` 校验已有权益、`Transaction.updates` 监听 Ask to Buy 等
  应用外完成的交易；恢复购买调用 `AppStore.sync()` 后重新校验权益。
- 权益缓存在 `cf.browserProfiles.unlocked.v1`，离线启动时可用；StoreKit 可访问时以签名交易为准。
- 只有 `verified` 交易会被接受并 `finish()`；`unverified` 显示校验失败，不发放权益。
- 付费墙显示本地化价格、一次性买断说明、恢复购买和错误/待批准状态；默认账户始终免费。
- StoreKit 只在账户 UI 首次出现时启动查询和交易监听，不在 App 启动时发起，避免 SwiftUI
  在用户触摸手势期间刷新根视图。
- Debug-only：`-CFUnlockProfiles` 强制解锁用于 UI 测试；`-CFResetProfiles` 同时清理解锁缓存。
  Release 不包含这两个分支。
- 已存在的多个账户不会被删除；升级后切换需要购买或恢复购买。默认账户数据不变。

截图证据：

![主页账户入口](evidence/browser-profiles/home-profile-entry.png)
![账户选择器](evidence/browser-profiles/profile-picker.png)
![账户选择器（深色）](evidence/browser-profiles/profile-picker-dark.png)
![付费墙](evidence/browser-profiles/profile-unlock-paywall.png)

## 9. 自动化测试结果

环境：Mac / Xcode 27.2，iPhone 17 Pro 模拟器（iOS 26.3），Debug，默认签名。

```bash
xcodebuild test -project Ariuno.xcodeproj -scheme Ariuno \
  -destination 'platform=iOS Simulator,id=4F2CA7A5-367C-4D1F-B6E1-AC0D8766DC69' \
  -derivedDataPath /tmp/AriunoSignedBuild -only-testing:AriunoTests

xcodebuild test -project Ariuno.xcodeproj -scheme AriunoUITests \
  -destination 'platform=iOS Simulator,id=4F2CA7A5-367C-4D1F-B6E1-AC0D8766DC69' \
  -derivedDataPath /tmp/AriunoSignedBuild -only-testing:AriunoUITests

xcodebuild build -project Ariuno.xcodeproj -scheme Ariuno -configuration Release \
  -destination 'platform=iOS Simulator,id=4F2CA7A5-367C-4D1F-B6E1-AC0D8766DC69' \
  -derivedDataPath /tmp/AriunoReleaseBuild
```

| 项目 | 结果 |
|---|---|
| 完整单元测试 `AriunoTests` | **308 / 308 通过，0 失败** |
| 新增 Profile 专项测试 | **50 通过**（46 账户/隔离/迁移/标签/PiP + 4 解锁状态） |
| 完整 UI 测试 `AriunoUITests` | **24 执行 / 22 通过 / 2 既有设备专用跳过 / 0 失败** |
| 新增账户与付费 UI 测试 | **6 / 6 通过**（原有 4 项 + 未解锁付费墙 + 更多菜单入口） |
| Release 模拟器构建 | **BUILD SUCCEEDED** |

新增测试文件：

- `CloudFloat/Tests/BrowserProfileTests.swift`：创建/改名/图标/切换/删除、默认账户保护、PiP 阻止删除、删除失败重试、元数据重启恢复、损坏恢复、书签/历史/最近关闭隔离、共享下载队列。
- `CloudFloat/Tests/BrowserProfileIsolationTests.swift`：Store 身份、Cookie 隔离与定向清除、Store 重建后 Cookie 保留、localStorage/IndexedDB 写入隔离与定向清除、target=_blank 继承账户、隐私 Store 按账户分离。
- `CloudFloat/Tests/BrowserProfileMigrationTests.swift`：旧标签/历史/书签/最近关闭读取、旧文件不变、默认 Store Cookie 不清理、损坏元数据启动、默认 Runtime 事件绑定、活动账户重启恢复。
- `CloudFloat/Tests/BrowserProfileTabTests.swift`：标签隔离与 WebView 对象稳定、新标签归属、跨账户媒体轮询、跨账户 PiP 与 deferred close、删除 PiP 账户阻止、清理范围、按账户标签持久化与重启恢复、新账户继承最新桌面设置。
- `CloudFloat/UITests/BrowserProfileUITests.swift`：创建/切换/重命名/改图标、删除确认与成功、删除失败提示、重启后账户选择恢复、未解锁付费墙展示、浏览器「更多」菜单账户入口。删除失败用例通过 Debug-only 启动参数 `-CFSimulateProfileRemovalFailure` 注入 WebKit 删除失败；Release 构建不包含该分支。
- `CloudFloat/Tests/ProfileUnlockStoreTests.swift`：未购买默认锁定、缓存权益离线可用、强制锁定/解锁测试参数、Debug 绕过不写缓存。
- `CloudFloat/TestPages/profile-storage-probe.html`：仅本机回环使用的 Cookie/localStorage/IndexedDB 隔离测试页；不涉及真实账号。

说明：IndexedDB/localStorage 的集成测试使用绑定到**Profile Runtime 同一个 `WKWebsiteDataStore`** 的 WKWebView；Runtime 标签使用同一 Store 的身份由 `testNormalTabsShareOneStorePerProfileAndDifferAcrossProfiles` 单独断言。这样避免单元测试宿主对多 WebView 的 IndexedDB 异步回调产生的偶发挂起，同时仍直接验证 WebKit 数据空间隔离。真机上的实际网页登录仍以第 10 节为准。

## 10. 真机验收状态

**未执行，全部标记 UNVERIFIED。** 当前环境没有连接真实 iPhone，也没有可用的崩铁测试账号；任务书禁止伪造或代替用户登录。

待用户在真机执行：

1. 创建账户 A，打开崩铁云游戏官网，用账号 A 登录。
2. 创建账户 B，打开同一官网，用账号 B 登录。
3. 来回切换 A/B，确认各自仍是自己的账号。
4. 强制结束 Airpip，重启后再次切换 A/B，确认两套登录状态都保留。
5. 清除 A 的网站数据，确认 B 仍登录。
6. 删除 B，确认 B 的数据空间删除且 A 不受影响。

真机需额外观察：iOS 版本对 `WKWebsiteDataStore(forIdentifier:)` 的行为、删除账户时 WebKit 是否立即释放、多个账户后台 WebView 的内存曲线。多账户登录保持成功不等于多个云游戏可以同时后台挂机；本次不宣称后台挂机。

### 10.1 安装记录（2026-12-02）

| 项目 | 值 |
|---|---|
| 设备 | iPhone 15 Pro（设备名 BENG，UDID `00008130-000E782A26B8001C`） |
| 系统 | iOS 27.2.1（24B156） |
| 构建 | Debug `1.1.1 (25)`，含本次 Profile 实现 |
| 签名 | Automatic，Apple Development，开发描述文件包含 BENG UDID |
| 安装 | `devicectl device install app` 成功，bundle `com.misswell.Ariuno` |
| 启动 | `devicectl device process launch` 成功，App 在前台运行 |
| 数据 | 覆盖安装同一 bundle；启动后仍恢复原有默认账户标签/页面，未清空 `.default()` |

![真机安装后（BENG）](evidence/browser-profiles/real-device-installed.png)

### 10.2 13 步真机执行记录

截至 2026-12-03 00:15，用户尚未回报执行结果，以下状态均为“待执行”，不是 PASS。00:13 设备前台为其他 App；00:20 尝试运行只读账户截图 UI 测试时设备处于锁屏，Xcode 拒绝启动（“Unlock BENG to Continue”），未执行任何登录、清理或删除操作。用户完成后将按实际结果更新为 PASS/FAIL，失败项保持 FAIL 并记录现象。

> 设备只读观测（2026-12-03 00:10 左右）：存在默认账户与一个非默认账户「崩铁b」，未发现名为 A 的账户。仅检查文件结构：`崩铁b` 的 WebKit 数据空间已有 `Cookies.binarycookies`（9 KB）、LocalStorage（约 1.1 MB WAL）与 IndexedDB（76 KB）数据，说明该账户已加载过站点；未读取 Cookie 内容、密码、网页内容或登录身份，因此仍不能证明登录状态或重启后保持。

| # | 步骤 | 结果 | 备注 |
|---|---|---|---|
| 1 | 创建账户 A | 待执行 | |
| 2 | 打开崩铁云游戏官网 | 待执行 | |
| 3 | 使用账号 A 登录 | 待执行 | 账号密码由用户自行输入，Agent 不读取 |
| 4 | 创建账户 B | 待执行 | |
| 5 | 打开同一官网 | 待执行 | |
| 6 | 使用账号 B 登录 | 待执行 | |
| 7 | 切换 A，确认仍是账号 A | 待执行 | |
| 8 | 切换 B，确认仍是账号 B | 待执行 | |
| 9 | 强制结束 Airpip | 待执行 | |
| 10 | 重新启动 Airpip | 待执行 | |
| 11 | 再次切换 A/B，确认两套登录均保留 | 待执行 | |
| 12 | 清理 A 的网站数据，确认 B 仍登录 | 待执行 | |
| 13 | 删除 B，确认 B 数据空间删除且 A 不受影响 | 待执行 | |

## 11. 验收矩阵

| 编号 | 项目 | 状态 | 证据 |
|---|---|---|---|
| A01 | 默认账户保留现有数据/登录 | PASS（存储层） | 默认 Store 恒为 `.default()`；迁移测试读取旧数据且不清 Cookie |
| A02 | 新建多个本地账户 | PASS | Profile CRUD 单元测试 + UI 测试 |
| A03 | Cookie 隔离 | PASS | `testCookiesAreIsolatedAndClearIsScoped` |
| A04 | LocalStorage/IndexedDB 隔离 | PASS | `testLocalStorageAndIndexedDBAreIsolatedAndClearedPerProfile` |
| A05 | 登录持久化 | PASS（Store 重建）/ 真机 UNVERIFIED | Cookie 重建保留、账户选择重启恢复 UI 测试 |
| A06 | 标签隔离 | PASS | `testTabsAreIndependentAndWebViewsSurviveSwitching` |
| A07 | 切换不退出/不重登 | PASS（不重载、WebView 稳定） | 切换测试断言 `loadGeneration` 与 WebView 对象不变 |
| A08 | 书签/历史按账户独立 | PASS | `testLibraryDataIsIsolatedPerProfileAndDownloadsStayShared` |
| A09 | 隐私模式行为保持 | PASS | 既有隐私测试 + 每账户独立 nonPersistent Store 测试 |
| A10 | 切换账户不破坏 PiP | PASS | 跨账户 PiP / deferred close 测试 |
| A11 | 只清理当前账户 | PASS | 定向 Store 清除测试 + `clearWebsiteData` 范围测试 |
| A12 | 删除账户数据空间 | PASS（注入删除）/ 真机删除 UNVERIFIED | 删除成功、失败保留元数据、重试、UI 成功/失败 |
| A13 | 性能/无明显泄漏 | 部分验证 | 懒加载、单 Store、停止后台轮询、取消订阅；未做真机 Instruments 长跑，UNVERIFIED |
| A14 | 深浅主题/布局 | PASS | 浅色主页/工具栏/选择器截图 + 深色选择器截图，深色 UI 用例通过 |
| A15 | 原有功能回归 | PASS | 308 单元测试 + 24 UI 测试（2 跳过，0 失败） |
| A16 | 多账户付费解锁 | PASS（本地/UI）/ 购买沙盒 UNVERIFIED | StoreKit 商品与 175 地区价格已配置；付费墙、恢复购买入口、权益缓存与 Debug 解锁测试通过；真实购买/退款需在 TestFlight 沙盒确认 |

## 12. 已知问题与限制

1. **真机双账号登录未验证**：没有真实设备与用户账号，A05/A12 的真机部分保持 UNVERIFIED。
2. **内存**：多个账户的 WebView 会同时驻留以保持页面与 PiP 连续；V1 不承诺无上限多账户的内存成本。非活动账户停止媒体轮询，但不销毁页面。
3. **可选“记住密码”仍是全局功能**：Keychain 凭据不按 Profile 隔离（任务书将账号密码托管排除在本次范围外）。网站登录态本身由 WebKit Store 隔离。
4. **删除重试**：先等待旧 WebView 释放（最多约 2 秒），WebKit 删除每次最多等待 4 秒，失败重试 1 次；仍失败时保留账户并显示错误，需用户再次操作。极慢设备上删除可能耗时约 10 秒。
5. **后台账户弹窗**：由后台账户页面发起的 `window.open` 会创建在该账户；不会自动把可见账户切过去（页面仍保留）。
6. **最后一个账户保护**：默认账户永远存在且不可删除，因此正常状态不会出现“只剩非默认账户”；`lastProfile` 校验仍保留以防元数据异常。
7. **深色主题**：已用系统深色外观运行账户 UI 用例并归档选择器深色截图；其余页面沿用原有深色主题。
8. **IndexedDB 测试宿主**：见第 9 节说明；真机真实网页 IndexedDB 行为仍需随双账号验收一起确认。

## 13. 文件清单

新增：

- `CloudFloat/Browser/BrowserProfile.swift`
- `CloudFloat/Browser/BrowserProfileStore.swift`
- `CloudFloat/Browser/BrowserProfileManager.swift`
- `CloudFloat/Browser/ProfileUnlockStore.swift`
- `CloudFloat/UI/BrowserProfilePickerView.swift`
- `CloudFloat/UI/BrowserProfileUnlockView.swift`
- `CloudFloat/TestPages/profile-storage-probe.html`
- `CloudFloat/Tests/BrowserProfileTests.swift`
- `CloudFloat/Tests/BrowserProfileIsolationTests.swift`
- `CloudFloat/Tests/BrowserProfileMigrationTests.swift`
- `CloudFloat/Tests/BrowserProfileTabTests.swift`
- `CloudFloat/Tests/ProfileUnlockStoreTests.swift`
- `CloudFloat/UITests/BrowserProfileUITests.swift`
- `docs/browser-profiles.md`
- `docs/evidence/browser-profiles/*.png`

修改：

- `CloudFloat/Browser/BrowserSession.swift`（`profileID`）
- `CloudFloat/Browser/BrowserTabManager.swift`（per-profile Store、popup 继承、`releaseSessions`）
- `CloudFloat/Browser/RecentlyClosedStore.swift`（可注入 Key）
- `CloudFloat/Browser/BrowserLibraryStore.swift`（删除账户时取消待写入历史）
- `CloudFloat/App/AppCoordinator.swift`（ProfileManager、多 Runtime 事件/媒体/PiP/清理/设置同步、ProfileUnlockStore）
- `CloudFloat/UI/BrowserView.swift`（allSessions、账户入口移入「更多」菜单、profile sheet）
- `CloudFloat/UI/BrowserStartPageView.swift`（主页入口）
- `CloudFloat/UI/SettingsView.swift`（账户入口、按账户清理文案）
- `project.yml`（1.3.0 / build 27）
- `README.md`（功能说明与付费解锁状态）
- `Ariuno.xcodeproj/project.pbxproj`（XcodeGen 重新生成，纳入新文件/测试页）
