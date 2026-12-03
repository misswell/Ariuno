# 记住密码（可选，本机 Keychain）

Airpip 原来的隐私口径是“不接收、不保存账号密码”。本功能是**默认关闭的可选能力**：只有用户在设置中主动开启“记住密码”，并在网页提交登录表单时确认“保存到本机”，才会把该站点的账号/密码写入 iOS Keychain；再次打开同一站点的登录页时，仍需用户确认“填充”才会读取。密码不上传、不同步 iCloud，私密标签完全不参与。

## 使用方式

1. 设置 → 密码 → 打开“记住密码”。
2. 在网页登录表单中输入账号密码并提交（点“登录”）。
3. 弹出“保存登录信息？”时选择“保存到本机”。
4. 下次打开同一站点的登录页，弹出“填充已保存的密码？”时选择“填充”。
5. 设置 → 密码 → 已保存的密码：查看站点/账号，左滑删除单条或“清除全部”。

截图：

- [设置页：记住密码开关与已保存的密码入口](../docs/evidence/credential-store/settings-remember-password-toggle.png)
- [已保存的密码空状态](../docs/evidence/credential-store/saved-passwords-empty.png)

## 存储与安全模型

- 存储位置：iOS Keychain，`kSecClassGenericPassword`，service `com.misswell.Ariuno.web-passwords`，每个 host 一条。
- 可访问性：`kSecAttrAccessibleWhenUnlockedThisDeviceOnly`；不同步 iCloud Keychain，不迁移到其他设备。
- 作用域：按**当前顶层页面的 host** 存储和使用；页面上报的 host 不被信任（原生从 `webView.url` 取 host）。
- 协议：仅 HTTPS 站点；纯 HTTP 只允许 `127.0.0.1` / `localhost` 的回环测试页。
- 触发点：主框架里出现密码输入框时询问是否填充；表单 `submit` 事件时询问是否保存。
- 原生提示只显示真实 host + 账号，**不显示密码**；密码只在用户点“保存/填充”后短暂存在于内存，用于写入 Keychain 或填入表单。
- 私密标签：不注入凭据脚本、不注册消息处理、不读写 Keychain。
- 日志：凭据相关的保存/填充逻辑不写诊断、不打印；`PrivacyRedactor` 仍作为纵深防御覆盖 `password` 等键。
- 清除：设置里的“已保存的密码”可删除单条/全部；“清除网站数据”只清 WebKit 数据，不会删除 Keychain 条目。
- 卸载 App 后 Keychain 条目可能仍保留（iOS 行为）；需要在重装后于设置中删除，或抹掉设备。

## 明确不做的

- 不自动登录、不自动填充、不导出 token；每次保存/填充都要用户确认。
- 不保存验证码、短信码、OAuth token 或 Cookie 值。
- 不跨 host 复用凭据；子域与主域按各自 host 分开。
- 不支持 iframe 内的登录表单（脚本仅注入主框架）。
- 对不触发标准 `submit` 事件、纯 AJAX/SPA 的登录按钮可能不会弹“保存”提示（填充仍可用）。

## 测试

```bash
xcodebuild test -project Ariuno.xcodeproj -scheme Ariuno \
  -destination 'platform=iOS Simulator,id=4F2CA7A5-367C-4D1F-B6E1-AC0D8766DC69' \
  -derivedDataPath /tmp/AriunoProbeDD \
  -only-testing:AriunoTests/CredentialStoreTests \
  -only-testing:AriunoTests/CredentialAutofillTests
```

覆盖：

- Keychain 保存/读取/覆盖/删除/清空；host 规范化；空账号/空密码拒绝；摘要不包含密码。
- 已保存凭据只在用户确认后填充；拒绝时字段保持为空。
- 表单提交后确认保存，重新加载后再次确认填充。
- 关闭“记住密码”时不弹窗、不填充。
- 私密标签不读取、不保存。
- 不同 host 不能拿到彼此的凭据。
- 未注入凭据脚本的会话（无 store）保持原有脚本数量。

UI 测试 `AriunoUITests/CredentialSettingsUITests` 覆盖设置入口、默认关闭和已保存密码空状态。

## 版本与发布

该功能默认关闭，不改变未开启用户的现有行为。隐私说明、README 与 App Review 备注已同步改为“默认不保存；可选本机 Keychain 记住密码”。是否提交 TestFlight / App Store 由用户决定。
