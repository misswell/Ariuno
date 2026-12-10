# Airpip：创建 App Store 记录并推送 TestFlight

本机已配置好 App Store Connect API 密钥和分发证书。以下命令不需要 App 专用密码，
也不需要重复询问凭据。**`.p8`、证书私钥、Apple ID 密码不得打印、提交或外发。**

## 快速发版流程（2026-12-07 已验证 build 27）

以下流程已实际用于 `1.2.0 (26)` 与 `1.3.0 (27)`，TestFlight 处理结果均为 `VALID`。
**每次上传后必须显式授权「内部测试」组并核验，不能只依赖内部组的自动可见设置。**
不要把 `.p8`、证书私钥或 Apple ID 密码打印、提交或外发。

### 1. 递增版本

编辑 `project.yml`：

```yaml
MARKETING_VERSION: "1.3.0"
CURRENT_PROJECT_VERSION: "31"
```

修改 `project.yml` 后同步修改 `Ariuno.xcodeproj/project.pbxproj` 中两处
`CURRENT_PROJECT_VERSION`。本仓库的共享 scheme 与 workspace 数据不在 `project.yml` 中，
**不要运行 `xcodegen generate`**，否则会删除：

- `Ariuno.xcodeproj/xcshareddata/xcschemes/Ariuno.xcscheme`
- `Ariuno.xcodeproj/xcshareddata/xcschemes/AriunoUITests.xcscheme`
- `Ariuno.xcodeproj/project.xcworkspace/contents.xcworkspacedata`

```bash
cd /Users/guofeng/Code/solo/CloudFloat
rg -n "CURRENT_PROJECT_VERSION" project.yml Ariuno.xcodeproj/project.pbxproj
```

### 2. 归档 Release

使用文档第 0 节的 Team ID，手动 App Store 签名。归档目录放到 `/tmp`，
不要放在工作区 `build/`（可能被清理）：

```bash
TEAM_ID="<第 0 节的 Team ID>"
VERSION=1.3.0
BUILD=30
mkdir -p /tmp/AriunoArchive

xcodebuild -project Ariuno.xcodeproj \
  -scheme Ariuno \
  -configuration Release \
  -destination 'generic/platform=iOS' \
  -archivePath "/tmp/AriunoArchive/Ariuno-TF-${BUILD}.xcarchive" \
  -derivedDataPath /tmp/AriunoArchive/DeviceDerivedData \
  DEVELOPMENT_TEAM="$TEAM_ID" \
  CODE_SIGN_STYLE=Manual \
  CODE_SIGN_IDENTITY="Apple Distribution: Guofeng Liu ($TEAM_ID)" \
  PROVISIONING_PROFILE_SPECIFIER="Ariuno AppStore" \
  -allowProvisioningUpdates archive
```

成功标志：`** ARCHIVE SUCCEEDED **`。

### 3. 上传 TestFlight

必须同时传入归档和 `scripts/ExportOptions-appstore.plist`：

```bash
~/.appstoreconnect/upload-testflight.sh \
  "/tmp/AriunoArchive/Ariuno-TF-${BUILD}.xcarchive" \
  scripts/ExportOptions-appstore.plist
```

成功标志必须同时出现：

```text
Upload succeeded
** EXPORT SUCCEEDED **
```

### 4. 等待处理、确认合规并授权内部团队

```bash
asc builds wait --app 6835947153 --build-number "$BUILD" --platform IOS
asc builds list --app 6835947153 --platform IOS --output table | head
```

要求：`processingState = VALID`、`usesNonExemptEncryption = false`。

处理完成后，**必须显式把新 build 授权给「内部测试」组**：

```bash
asc builds add-groups \
  --app 6835947153 \
  --build-number "$BUILD" \
  --platform IOS \
  --group "7b5d82a6-8d28-4a24-9779-f83e999b29f0"

asc testflight groups builds list \
  --group-id 7b5d82a6-8d28-4a24-9779-f83e999b29f0 \
  --output table | head
```

成功标准：

- `add-groups` 返回 `Successfully added 1 group(s)` 或 `action: added`；
- `groups builds list` 能看到本次 build（版本号、build number、`VALID`）；
- 组内测试员仍可访问，当前测试员 `misswell@foxmail.com` 状态为 `INSTALLED`。

内部组虽然可能是 App Store Connect 的 internal group，但本项目的「内部测试」组
`hasAccessToAllBuilds=false`，所以必须每次显式授权；不能只以 `Upload succeeded`
作为交付。外部测试才需要 Beta App Review。

### 5. 提交 GitHub

```bash
git add -A
git commit -m "Release ${VERSION} (${BUILD})"
git push origin main
```

发版后同步更新 `README.md` 与本文档第 0 节的“最新 build”。

### 常见坑

- `build/` 归档可能被工作区清理，使用 `/tmp/AriunoArchive`。
- 只传归档不传 `ExportOptions-appstore.plist` 会卡在签名/版本分析。
- 每次上传必须使用新的 build number（当前 build 31）。
- 上传前确认归档内 `CFBundleShortVersionString`、`CFBundleVersion` 和
  `ITSAppUsesNonExemptEncryption=false`。
- 上传成功后不要立即结束：必须执行第 4 节的 `add-groups` 授权并核对
  `groups builds list`，否则内部组可能看不到本次 build。

## 0. 当前状态（2026-12-07）

| 项目 | 状态 |
|---|---|
| App Store Connect API | `asc` 7.0.0，默认 profile `rork-admin`，Admin key `5KDZSQND5Q` |
| Team ID | `U8U443D7ZL`（Guofeng Liu） |
| 显式 App ID | 已创建：`com.misswell.Ariuno`，资源 ID `PJQF7UQ8T2` |
| App Store 描述文件 | 已创建并安装：`Ariuno AppStore`（ID `U3V2UYVTYQ`，有效期至 2027-09-06） |
| 分发证书 | `Apple Distribution: Guofeng Liu (U8U443D7ZL)`，证书资源 ID `J4Z29X3RMS` |
| App Store Connect App 记录 | **已更新**：Airpip，App ID `6835947153`，Bundle ID `com.misswell.Ariuno`，SKU `ARIUNO-IOS-001`，主要语言简体中文 |
| App Store 版本 | 线上：**iOS `1.2.0 (26)` 已通过审核并上线**（`READY_FOR_DISTRIBUTION`）；下一版本 **`1.3.0 (27)` 已提交审核，状态 `WAITING_FOR_REVIEW`**，version ID `01a90a1d-a0d1-422f-872a-7115e5675540` |
| 下一版本源码 | `1.3.0 (27)`：多账户入口移入「更多」菜单；多账户改为 StoreKit 一次性解锁。build 27 已上传 TestFlight，App 版本与 IAP 已于 2026-12-07 一起提交审核（submission `5b07e32d-8534-47d7-bbc1-da268fbf5ad4`） |
| 多账户 IAP | IAP ID `6843209129`，Product ID `com.misswell.Ariuno.profiles.unlock`，非消耗型，状态 **`WAITING_FOR_REVIEW`**；美国 **US$0.99**、中国大陆 **¥6.00**，175 地区；中英文本地化、审核截图、价格计划、审核备注已填；IAP 版本 `d9d99493-4843-4a49-8b59-863e65ee208d` 已加入同一审核提交 |
| TestFlight 构建 | build `1`–`31` 均已上传并处理完成；**build 31**（`1.3.0`）状态 `VALID`，加密声明 `false`，build ID `f68fd58f-81a6-4bb6-b0d4-31310ef6d34f` |
| TestFlight 内部组 | 已创建「内部测试」（group ID `7b5d82a6-8d28-4a24-9779-f83e999b29f0`，`hasAccessToAllBuilds=false`）；`misswell@foxmail.com` 已加入；build 28/29/30/31 已显式授权，组内列表已核验包含 build 31 |
| App Store 元数据 | 已填：副标题、描述、关键词、支持/营销/隐私 URL；分类 工具 + 效率；免费；175 个地区（含中国大陆，CHN 状态 AVAILABLE）；内容权利声明；审核联系人/备注；`1.3.0` 描述、关键词、推广文本与“本次更新”已改为一次性多账户解锁说明 |
| App Store 截图 | 已上传 3 张 iPhone 6.5" + 1 张 iPad 13" 截图 |
| 年龄分级 | 已声明“无限制网页访问”；最终分级以 App Store Connect 计算为准 |
| App 隐私 | 已发布“未收集数据” |
| App Review | **已重新提交**：2026-11-20，submission `32e8a0b7-5d87-4d17-ab9b-a2920b130e61`，build `1.0 (21)`，状态 `WAITING_FOR_REVIEW`；已附 139 秒真机录屏 `Ariuno-1.0-build15-review.mp4`；Notes 已说明该录屏拍摄于 build 15，build 16–21 仅修复 PiP 按钮安全区、全屏状态栏、恢复原版悬浮球外观和长页面顶部安全区 |
| App Review（1.2.0） | 2026-12-03 提交，2026-12-04 审核通过；submission `2dc57929-5a3a-4487-8932-2286af9cb855`，build `26`，已手动发布，版本状态 `READY_FOR_DISTRIBUTION` |
| App Review（1.3.0） | **2026-12-07 提交**，submission `5b07e32d-8534-47d7-bbc1-da268fbf5ad4`，build `27`，App 版本与 IAP 版本同时加入，状态 `WAITING_FOR_REVIEW`；审核备注已更新为 1.3.0 付费多账户说明 |
| 发布方式 | `1.3.0` 使用 `releaseType=MANUAL`；审核通过后需执行 `asc versions release --version-id 01a90a1d-a0d1-422f-872a-7115e5675540 --confirm` 或网页手动发布 |
| Apple 网页会话 | 通过本机 Chrome 已登录（`asc web auth status` 的 CLI 会话仍未登录，不影响 API 上传） |

## 0.1 内购：多账户解锁（1.3.0）

这次 1.3.0 新增一次性非消耗型内购，默认账户仍免费。商品已经在 App Store Connect 创建，
并已于 **2026-12-07 随 1.3.0 (27) 一起提交审核**；App 与 IAP 当前均为 `WAITING_FOR_REVIEW`。

## 0.2 Web PiP Engine（build 28–30）

`1.3.0 (28)` 是整页画中画首个 TestFlight 构建；`1.3.0 (29)` 修复网页 PiP 首帧后冻结的问题；
`1.3.0 (30)` 增加可见视口 rect，避免 WebKit 返回错误区域；
`1.3.0 (31)` 恢复主机时钟 timebase 持续出帧、后台快照抓取当前已提交画面，并将「更多」菜单改为固定布局 Sheet。
并固定「更多」菜单行集合。两者都用于验证整页画中画、三种 PiP 模式与后台调度实验。
它不替代正在审核的 `1.3.0 (27)` App Store 版本，也不代表真机后台挂机已验证。

| 项目 | 状态 |
|---|---|
| 版本源 | `1.3.0` / build `30` |
| 自动化 | build 31 聚焦回归 44/44 PASS（管线 14、会话 13、调度 6、集成 3、WebSocket 6、UI 2）；全量 361 项（5 跳过，已知 Keychain `-34018` 失败） |
| XCUITest | 24 项，2 项设备专用测试跳过，0 失败（模拟器） |
| 真机验收 | 系统 PiP、后台连续性、`.none` 收益、真实云游戏排队→游戏、内存/CPU 均为 **UNVERIFIED** |
| TestFlight 上传 | build 28/29/30/31 均已完成：`VALID`，加密声明 `false`，已授权内部组；build 31 归档、导出、上传与组内可见性均已核验 |
| 源码提交 | `main` @ `1496935`（Web PiP）与 `8cb0410`（多账户 StoreKit 解锁） |

| 字段 | 值 |
|---|---|
| IAP ID | `6843209129` |
| Product ID | `com.misswell.Ariuno.profiles.unlock` |
| IAP 版本 ID | `d9d99493-4843-4a49-8b59-863e65ee208d` |
| 类型 | `NON_CONSUMABLE` |
| Reference name | `Browser Profiles Unlock` |
| 本地化 | `zh-Hans` 浏览器多账户；`en-US` Browser Profiles |
| 美国 | `0.99 USD` |
| 中国大陆 | `6.00 CNY`（手动价格点 `10016`，Apple 自动等化价是 ¥8） |
| 销售范围 | 175 个地区，`availableInNewTerritories=true` |
| 审核备注 | 说明默认账户免费、恢复购买入口在付费墙 |
| 审核截图 | 1290×2796 付费墙截图，`COMPLETE` |
| 当前状态 | `WAITING_FOR_REVIEW`（已加入 submission `5b07e32d-8534-47d7-bbc1-da268fbf5ad4`） |

复现/核对命令：

```bash
asc iap list --app 6835947153 --output table
asc iap view --id 6843209129 --output json
asc iap pricing summary --iap-id 6843209129 --output table
asc iap pricing schedules automatic-prices --schedule-id 6843209129 --resolved --paginate --output json
asc iap versions list --iap-id 6843209129 --output table
```

1.3.0 提交记录：

1. **已完成**：创建 iOS `1.3.0` 版本（ID `01a90a1d-a0d1-422f-872a-7115e5675540`），绑定 build `27`。
2. **已完成**：IAP 版本加入同一 review submission（submission `5b07e32d-8534-47d7-bbc1-da268fbf5ad4`）。
3. **已完成**：更新 App 描述、“本次更新”、关键词与审核备注，写明一次性解锁、默认账户免费、恢复购买。
4. **已完成**：提交 App + IAP 审核，状态 `WAITING_FOR_REVIEW`。
5. **待审核通过**：`releaseType=MANUAL`，需手动发布：`asc versions release --version-id 01a90a1d-a0d1-422f-872a-7115e5675540 --confirm`。

> **历史审核（2026-11-20）**：当时 App Store 版本 1.0 使用 build `15`，包含单行分块玻璃控制栏、
> Safari 式全屏滚动/底部安全区、桌面版渲染宽度、可编辑常用网站和单一网页内 PiP 按钮。
> 该说明仅作历史记录；当前审核为 `1.3.0 (27)`。

## 1. 创建 App Store Connect App 记录

Apple 的公开 API **不支持创建 App 记录**（`asc apps create` 已被移除）；`asc web apps create`
需要 Apple 网页登录（Apple ID + 密码 + 2FA）。密码只能由账号持有人输入，Agent 不读取、不代填。

App 记录已通过 Chrome 中已登录的 App Store Connect 网页创建；Release archive 已通过
`~/.appstoreconnect/upload-testflight.sh` 上传。

### 方式 A：网页创建（推荐，最少步骤）

打开 <https://appstoreconnect.apple.com> → 我的 App → `+` → 新建 App：

| 字段 | 值 |
|---|---|
| 平台 | iOS |
| 名称 | `Airpip` |
| 主要语言 | 简体中文 |
| Bundle ID | `com.misswell.Ariuno`（已注册，下拉可选） |
| SKU | `ARIUNO-IOS-001` |
| 用户访问权限 | 完全访问 |

创建后记下 App ID（10 位数字），后续上传会用到。

### 方式 B：命令行创建（需要先登录网页会话）

在**你自己的终端**执行并输入密码/2FA（不要在聊天中发送密码）：

```bash
asc web auth login --apple-id "<你的 Apple ID>" --public-provider-id U8U443D7ZL
asc web auth status                     # 期望 authenticated:true

asc web apps create \
  --name "Airpip" \
  --bundle-id "com.misswell.Ariuno" \
  --sku "ARIUNO-IOS-001" \
  --primary-locale "zh-Hans" \
  --platform IOS \
  --version "0.1.0"
```

如果名称已被占用，`--auto-rename`（默认开启）会加后缀；需要精确名称时先在网页确认。
当前 App Store 搜索未发现同名 `Ariuno`。

## 2. 上传前准备

1. **递增 build 号**（每次上传都要新 build；首次可用 1）：
   ```bash
   # project.yml
   CURRENT_PROJECT_VERSION: "2"
   xcodegen generate
   ```
   或 `agvtool new-version -all 2`。版本号 `MARKETING_VERSION` 当前为 `0.1.0`。
2. 确认 `Info.plist` 含：
   ```xml
   <key>ITSAppUsesNonExemptEncryption</key><false/>
   ```
   已有；缺失会导致 TestFlight “Missing Compliance”。
3. 本仓库提供手动签名导出配置：`scripts/ExportOptions-appstore.plist`
   （profile `Ariuno AppStore`、证书 `Apple Distribution: Guofeng Liu`）。

## 3. Archive + 导出上传

```bash
cd /Users/guofeng/Code/solo/CloudFloat

xcodebuild -project Ariuno.xcodeproj \
  -scheme Ariuno \
  -configuration Release \
  -destination 'generic/platform=iOS' \
  -archivePath build/Ariuno-TF-2.xcarchive \
  -derivedDataPath build/DeviceDerivedData \
  DEVELOPMENT_TEAM=U8U443D7ZL \
  CODE_SIGN_STYLE=Manual \
  CODE_SIGN_IDENTITY="Apple Distribution: Guofeng Liu (U8U443D7ZL)" \
  PROVISIONING_PROFILE_SPECIFIER="Ariuno AppStore" \
  -allowProvisioningUpdates archive

~/.appstoreconnect/upload-testflight.sh \
  build/Ariuno-TF-2.xcarchive \
  scripts/ExportOptions-appstore.plist
```

成功标志（必须同时出现）：

```text
Upload succeeded
** EXPORT SUCCEEDED **
```

> 注意：不要只传归档路径。本项目使用手动 App Store 描述文件；必须把
> `scripts/ExportOptions-appstore.plist` 作为第二个参数，否则可能走自动/云端签名并在
> `IDEDistributionAnalyzeVersionStep` 卡住。

## 4. 等待处理并设置合规

```bash
# 查 App ID
asc apps list --bundle-id com.misswell.Ariuno --output table

# 等待构建处理完成（把 APP_ID 换成上一步的 10 位数字）
asc builds wait --app APP_ID --build-number 2 --platform IOS

# 显式设置导出合规（Info.plist 已声明，但 ASC 构建属性仍建议确认）
asc builds update --app APP_ID --latest --platform IOS --uses-non-exempt-encryption=false
```

`processingState` 从 `PROCESSING` 变为 `VALID` 后，构建才可用于 TestFlight。

## 5. TestFlight 分发

- **内部测试组**的 `hasAccessToAllBuilds` 当前为 `false`；每次 build `VALID` 后必须执行
  第 4 节的 `asc builds add-groups` 显式授权，并核验组内 build 列表。2026-12-07
  对 build `27` 的显式授权实际成功。
- 外部测试者/公开链接需要创建组并显式分配 build，且首次需要 Beta App Review。

```bash
# 查看组
asc testflight groups list --app APP_ID --output table

# 如无内部组，可创建一个（按需）
asc testflight groups create --app APP_ID --name "Internal" --internal

# 外部组才需要：
# asc builds add-groups --build-id BUILD_ID --groups GROUP_ID
```

在 App Store Connect → TestFlight 中添加测试者邮箱即可开始内测。

## 6. 常见问题

| 现象 | 原因/处理 |
|---|---|
| `Error Downloading App Information` | App Store Connect 还没有对应 bundle ID 的 App 记录；先做 §1 |
| `Cloud signing permission error` | API 密钥不能做 Xcode 云端签名；使用本仓库的手动 plist 与已安装描述文件 |
| TestFlight 显示 Missing Compliance | build 的 `usesNonExemptEncryption` 为 null；执行 §4 的 `builds update` |
| 上传成功但 TestFlight 看不到 | 处理中（`PROCESSING`）或没有测试组；等 `VALID` 并检查内部测试组 |
| 重复 build 号上传被拒 | 递增 `CURRENT_PROJECT_VERSION` 后重新 archive |
| 描述文件过期/失效 | `asc profiles create` 重新生成，下载到 `~/Library/Developer/Xcode/UserData/Provisioning Profiles/` |

## 7. 与 Codex 规则的关系

`~/.codex/AGENTS.md` 规定 TestFlight/App Store 上传由 `luna_worker`（`gpt-6-luna`）执行。
当前 ZCode 会话没有配置该 worker/model；本文件只提供可复现流程与已完成的准备步骤，
不把“已上传”当作已完成，除非真实出现 `Upload succeeded`。
