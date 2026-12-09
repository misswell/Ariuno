# 真机验证记录（iPhone 15 Pro）

- 日期：2026-11-16
- 设备：iPhone 15 Pro（iPhone16,1），iOS 27.2.1
- 构建：Debug，Apple Development 签名，`Ariuno` 0.1.0（Build 1）
- 网络：Wi-Fi（私有网络）+ 5G 蜂窝；系统设置显示 VPN 已连接
- 测试账号：用户自有授权账号；助手未读取、未记录账号/密码/验证码
- 数据脱敏：本文档只使用已裁剪/去标识的截图；原始设备截图包含账号/UID，仅保存在本地 `artifacts/`（已被 `.gitignore` 排除），不进入交付。

## 1. 结果摘要

| 项目 | 结果 | 证据/说明 |
|---|---|---|
| T01 普通网页视频 PiP | **PASS（真机）** | 本地测试视频进入系统 PiP；后台 5 分钟 PiP 保持，画面时间码持续推进 |
| T02 官方云游戏登录 | **PASS（真机）** | 用户通过官方网页完成登录并进入云游戏；无 WKWebView 拒绝提示 |
| T09 Cookie/登录保持 | **PASS（真机）** | 重装/重启 App 后仍为已登录状态，直接显示“进入游戏”，未要求重新登录 |
| T03 游戏实时画面 PiP | **PASS（单次，约 5 分钟）** | 游戏自动战斗时 PiP 浮窗出现；切到 Settings 后仍显示实时战斗画面，伤害/状态推进 |
| T04 后台 1/5/15/30 分钟 | **FAIL** | 第 1 次运行：1/5 分钟 PiP 保持且战斗推进；约 15 分钟时游戏自身提示“连接中断/长时间未操作游戏/错误码 -1022”，PiP 结束；30 分钟节点设备锁屏、无 PiP |
| T05 自动战斗持续 | **FAIL** | 第 1 次自动战斗从进行推进到胜利结算，但随后服务器空闲断线；未完成 3 次且无法证明 30 分钟会话持续 |
| T11 PiP 返回 App | **PASS（本地视频） / PARTIAL（游戏）** | 本地视频返回后同一页面/WebView；游戏 PiP 关闭后页面保留，但服务器已按空闲策略断开；30 分钟锁屏后无法继续游戏操作 |
| T06–T08/T10/T12 | 见下方 | 真机部分待补；自动化已覆盖代码层 |

## 2. 环境与过程

1. 使用 Xcode 27.2 + Apple Development 身份构建并安装到 iPhone 15 Pro。
2. 官方入口在 App 的 WKWebView 中显示登录面板；用户自行完成登录（助手未接触凭证）。
3. 用户进入云游戏，页面显示游戏画面；修正了“媒体已就绪但加载遮罩仍不消失”的 UI bug 后重新安装。
4. 重装后官方登录状态仍保留，直接显示“进入游戏”，无需重新登录。
5. 本地视频 PiP 测试完成后，切到官方游戏，使用游戏自带自动战斗并进入 PiP。

## 3. T01 普通网页视频 PiP（真机）

| 步骤 | 结果 |
|---|---|
| 本地 `native-video.html` 播放 | 480×270、readyState 4、播放中 |
| 页面内 PiP 按钮 | 可见；点击后系统 PiP 浮窗出现 |
| 后台 5 分钟 | PiP 保持；22:26 时间码 16.667 → 22:31 17.833；22:32 前后两次间隔 12 秒截图为 6.125 → 19.667，确认持续前进（60 秒循环素材，已用短间隔排除“冻结在同一秒”的歧义） |
| 返回 Ariuno | 同一测试页、同一 WebView，`presentationMode = picture-in-picture`，页面未刷新 |
| 5 分钟不冻结 | **PASS**（本地 HTML5 video） |

截图：

- [本地视频测试页（真机）](images/device/local-video-real-device.png)
- [PiP 前台](images/device/pip-foreground-real-device.png)
- [后台复现 A](images/device/pip-advance-a-real-device.png) / [后台复现 B](images/device/pip-advance-b-real-device.png)
- [返回 App](images/device/pip-returned-app-real-device.png)

## 4. T02 官方登录与游戏进入（真机）

- 官方入口在 WKWebView 中显示登录面板：[official-entry-real-device.png](images/device/official-entry-real-device.png)。
- 用户完成官方登录并进入云游戏；用户明确回复“已进入游戏画面/已进入游戏”。
- 未出现“请在 App 内打开/浏览器不支持/设备不支持”等拒绝提示。
- 结论：T02 **PASS（单设备、单次）**；仍建议在较低 iOS 版本和不同网络下复测。

## 5. T09 登录保持（真机）

- 修正加载遮罩后重新构建、安装、启动 App；
- 官方页面直接显示“进入游戏”与免费时长，未显示登录表单；
- 说明 Cookie/网站数据在 App 升级/重启后保留，服务器接受既有登录状态；
- 结论：T09 **PASS（真机、App 升级/重启级别）**。截图已裁掉账号 ID 区域：[login-persisted-real-device.png](images/device/login-persisted-real-device.png)。

> 注：截图仅保留游戏入口与免费时长区域，已裁掉“通行证 ID”等账号标识；原始截图不入库。

## 6. T03/T04/T05 游戏 PiP 与自动战斗（第 1 次运行，已失败）

第 1 次运行：

| 时间 | 状态/证据 |
|---|---|
| 22:41 | 游戏内自动战斗进行中，点击页面内 PiP；切到系统 Settings 后 PiP 浮窗可见，战斗伤害数字/敌人状态在画面中 |
| 22:42（1 分钟） | PiP 仍显示；中央战斗区域截图与 t0 不同，战斗继续 |
| 22:46（5 分钟） | PiP 仍显示；自动战斗已结束并进入胜利/结算画面（中央裁剪可见角色与胜利画面），说明战斗有实际推进；未自动进入下一轮（任务不要求）。 |
| 22:56（15 分钟） | **FAIL**：游戏自身弹出“连接中断 / 因为您长时间未操作游戏，已中断连接 / 错误码：-1022”；PiP 结束，返回 Ariuno 后显示同一页面的断线提示。 |
| 23:12（30 分钟） | **FAIL**：设备已进入锁屏，屏幕无 PiP；会话已在 15 分钟断开，30 分钟节点不具备“持续运行”证据。未继续用输入/脚本规避服务器空闲超时。 |
| 3 次运行 | 1 次已完成并失败；另外 2 次未执行。按任务书要求，T04/T05 不能判定通过。 |

已脱敏的中央战斗截图（无 UID/账号名/HUD/Settings）：

- [t0](images/device/game-pip-battle-t0.png)
- [1 分钟](images/device/game-pip-battle-t1min.png)
- [5 分钟（胜利/结算）](images/device/game-pip-battle-t5min.png)
- [15 分钟：服务器空闲断开 -1022](images/device/idle-disconnect-15min.png)
- [30 分钟：设备锁屏，无 PiP](images/device/idle-locked-30min.png)

> 说明：只裁剪战斗中央区域，避免发布账号 UID、通行证 ID、家庭共享等个人信息。完整原始截图只在本机 `artifacts/device/`。

## 7. T11 PiP 返回（本地视频场景）

- 进入 PiP 后切后台、返回 App；页面仍是同一 WebView，`presentationMode = picture-in-picture`，视频当前时间继续；
- 未发生页面重建/重新登录；
- 游戏内 PiP 结束后页面保留，但服务器已按空闲策略断开；30 分钟锁屏后无法继续操作；
- 结论：本地视频场景 **PASS**；游戏场景待补。

## 7.5 关键失败结论（T04/T05）

- 失败现象：游戏网页自身显示**“连接中断 / 因为您长时间未操作游戏，已中断连接 / 错误码：-1022”**；PiP 浮窗结束。
- 这是云游戏服务器的空闲策略，不是 App 的 WebView 崩溃或页面刷新；Ariuno 没有也不应通过自动点击、伪造输入或私有 API 绕过。
- 因此：
  - **T03**：单次游戏实时 PiP 可判 PASS（浮窗非截图、战斗画面更新），但不等于会话可持续；
  - **T04**：**FAIL**（15 分钟空闲断线，未到 30 分钟）；
  - **T05**：**FAIL**（1 次战斗推进后会话断开；无 3 次持续证据）。
- 不得宣传“后台挂机成功”；只能交付浏览器 + 诊断原型，并在 [known-limitations.md](known-limitations.md) 说明失败原因。

## 8. 当前限制

- 仅一台 iPhone 15 Pro / iOS 27.2.1；较低主要版本、iPad、蜂窝切换、锁屏/来电/耳机/低电量/内存压力尚未执行。
- T04/T05 已因服务器空闲超时失败；不得宣称后台挂机成功。
- T12 真机内存/CPU/耗电未用 Instruments 量化。
- 原始截图含账号标识，未脱敏版本不得分享/提交。

## 9. 后续可选（不改变失败结论）

1. T04/T05 已因服务器空闲超时失败；不再重复用非输入方式尝试绕过。
2. 若产品希望验证“有周期性用户输入”的 30 分钟场景，可由用户每几分钟回到游戏操作一次；该场景不是“后台挂机”，需单独记录。
3. 保持当前结论：浏览器 + 诊断原型可交付；后台挂机不可交付。

## 10. Web PiP Engine 真机验证（2026-12-09，未执行）

- 设备：iPhone 15 Pro（`00008130-000E782A26B8001C`）
- 状态：`xcrun devicectl list devices` 显示 `unavailable`（锁定/离线），无法安装或启动。
- 因此以下项目保持 **UNVERIFIED**，不得引用为 PASS：
  - 整页 PiP 系统浮窗出现/停止；
  - 后台 1/5/15/30 分钟的心跳、帧、WebSocket、内存；
  - `inactiveSchedulingPolicy` 三档 A/B；
  - 真实云游戏“排队 → 游戏”；
  - 切换标签、账户切换后整页 PiP 是否持续；
  - 高帧率页面下 `takeSnapshot` 的 CPU/发热。

复测步骤见 [web-pip-engine.md](web-pip-engine.md) 第 6 节；结果请写入本文件并附诊断 JSON（脱敏）。
