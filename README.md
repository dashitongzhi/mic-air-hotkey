# MicAirHotkey

针对 **Insta360 Mic Air RX**（`VID: 0x10d6 / 4310`, `PID: 0x4803 / 18435`）的 macOS 原生轻量菜单栏工具（v4）。通过 `IOHIDManager` 独占拦截侧边按键发出的 `Consumer Page (0x0C) / Volume Increment (0xE9)` 信号，实现**多输入法自动识别**与零延迟**「智能上屏检测 + 说停即发」**工作流：

- **独立模式**：在菜单栏分别打开「麦克风侧键」和「鼠标侧键」，选择「说停即发」或「仅开关语音」。首次升级两者沿用原设置，之后分别保存。两个键可以交替使用，是否自动回车由结束录音的键决定。
- **自动管理默认输入（默认开启）**：菜单栏可开关「连接时自动设为默认输入」。插上 Mic Air 接收器时自动将其设为 macOS 默认输入（防止被蓝牙耳机抢走，输入法保持「自动/跟随系统」即可稳定使用 Mic Air）；拔掉接收器时自动恢复之前的默认输入设备（或回退到内置麦克风）。
- **鼠标侧键**默认绑定 4 号键。可在菜单栏「鼠标按键绑定」选择 3 号键、4 号键或关闭，设置自动保存。开启后会拦截所有鼠标对应编号的原操作。鼠标触发无需接收器，录音设备由输入法或系统选择。

- **多输入法自动识别与匹配（默认自动跟随）**：
  - **豆包输入法**（`com.bytedance.inputmethod.doubaoime`）→ 自动发送 **`Fn`**
  - **系统英文 `ABC`**（`com.apple.keylayout.ABC`）→ 自动归给豆包输入法，发送 **`Fn`**
  - **微信输入法**（`com.tencent.inputmethod.wetype`）→ 自动发送 **`Control`**
  - **Chatterfly**（`com.tencent.inputmethod.chatterfly`）→ 自动发送 **左 `Option`**（菜单栏支持手动固定为左/右 `Option`）
  - **Apple 自带拼音**（`com.apple.inputmethod.SCIM` / `TCIM`）→ 自动发送 **`F5`（Apple 听写）**
  - **其它非语音输入源智能沿用**：临时切换到其它未单独映射的输入源时，自动沿用最近一次匹配的语音输入法快捷键；
  - **切换输入法自动复位**：若在录音进行中手动切换到了另一款语音输入法，自动复位未完成的录音状态，避免切过去后的第 1 次按压误触旧输入法的停止逻辑；
  - **单次录音首尾锁定**：第 1 次按下开始录音时锁定该次对应的触发键，第 2 次结束时确保发送同一个键，防止切到英文时关不掉录音；
  - 顶部菜单栏也支持随时查看当前识别结果，或手动固定为某一个输入法（选项自动持久化）。
- **顶部菜单栏图标（不占 Dock）**：
  - 空闲时显示空心轮廓图标（`mic`），麦克风使用中时自动变为实心填充图标（`mic.fill`），未连接设备时显示 `mic.slash`（通过 CoreAudio 实时监听麦克风占用状态，侧边键触发或键盘/其他应用使用麦克风时均可同步联动）；
  - 实时显示设备连接、空闲 / 录音中 / 使用中状态、当前匹配输入法，以及未授权时的辅助功能 / 输入监控快捷入口；
  - 内置单实例互斥保护（`LSMultipleInstancesProhibited` + 启动进程检查），防止双开导致按键双倍触发；
  - 一键切换 **「说停即发模式（自动回车）」** 与 **「仅开关语音模式（不自动回车，适合写文档）」**（选项自动持久化）；
  - 内置 **「重置录音状态」**、**「开机自动启动」**（自动管理 `~/Library/LaunchAgents/com.kral.mic-air-hotkey.plist`，由 launchd 直接运行并在崩溃时自动拉起；配置不一致时启动自动修正）、**「打开运行日志」** 和 **「退出」**。
  - 若启动时未获「输入监控」权限，授权完成后每 3 秒自动热恢复独占拦截，无需手动重启。
- **说停即发模式流程**：
  - **第 1 次单击**：零延迟发送当前匹配的语音触发键开启语音输入；针对豆包输入法，发送前会确认 AX 焦点与选区状态，并对可编辑文本框（空输入框或无选区非空输入框）执行 `Space + Backspace` 唤醒脉冲（有选区时仅刷新 AX 焦点/选区），促使 Electron/WebView 重新激活 IME 会话；若豆包收尾仍退回剪贴板复制兜底，停止后会自动检测新剪贴板文本并在同一输入框内补发 `Cmd+V` 接管（`auto-send` 模式贴入稳定后继续自动发送，`toggle-only` 与外部停麦仅粘贴不发回车）。
  - **第 2 次单击**：零延迟发送同一触发键结束语音输入，以 **50ms** 间隔通过辅助功能实时监测聚焦输入框文本变化：
    - 检测到输入法完成整理落字（`AX: Text updated`）且连续稳定 **280ms** 无新变化后，发送 `Return`（长语音 ≥5 秒且刚吐出 ≤8 字时自动放宽至 **800ms** 防止半路截断）；
    - **兼容键盘与侧键混用**：被动监听当前输入法对应的键盘语音触发键（仅匹配单独短按，过滤组合键与长按；并保留 CoreAudio 兜底）。无论第 1 次按键盘、第 2 次按麦克风/鼠标侧键（直接进入停止流程，沿用真实说话时长与文本基线，按结束键自身模式决定是否自动回车，且不会误触发空输入框唤醒键），还是第 1 次按侧键、第 2 次按键盘（立即复位空闲，不误发回车），均可无缝衔接；
    - 发送 `Return` 后延迟 **400ms** 校验一次聚焦输入框，若发现非空且文本在发送瞬间又更新，自动补发 **1 次** `Return`（若检测到仅在换行输入框插入了换行符，则自动跳过补发，避免连敲两次回车）；
    - **焦点同一性防误发**：等待上屏或发后校验期间若切换到其他应用或焦点控件，自动取消本次自动回车，防止误发其他窗口草稿；
    - 支持 AX 读取但输入框全程保持为空（未说话）时，**自动跳过发送空 `Return`**；
    - 其它情况走动态兜底（支持 AX 时最长 `min(4500ms, max(1800ms, 说话秒数×350 + 1200))`；不支持 AX 时按说话时长 `1000ms / 1800ms / 2400ms`）。
- **断连 / 休眠 & 180 秒超时自动复位**：麦克风接收器拔出断连、Mac 进入休眠或开启语音超过 3 分钟未进行第 2 次单击时，状态自动复位为空闲。
- **150ms 硬件防抖**；**零外部依赖、非阻塞串行按键注入、不影响 Mac 内置键盘及其他外接键盘的音量+键**；日志仅记录文本长度变化（超过 1MB 自动截断保留尾部），不记录正文隐私内容。

> **硬件说明**：Insta360 Mic Air 侧边键的**双击（开/关降噪，绿灯常亮）**和**三击（开/关静音，红灯常亮）**由麦克风发射器固件内部处理，不会作为 HID 按键发往电脑。

## 文件说明

- `main.swift`：核心监听、多输入法识别、AX 上屏检测、菜单栏 UI 与按键注入源码
- `build.sh`：编译、签名并安装 `MicAirHotkey.app`（默认输出到 `~/Applications/MicAirHotkey.app`，可用 `APP_DIR` 覆盖）
- `~/Applications/MicAirHotkey.app`：编译后的菜单栏后台应用（`LSUIElement = true`），不再放在项目目录内
- `使用说明.md`：面向朋友的极简安装与使用指南
- `MicAirHotkey-macOS.zip`：旧版分享压缩包（已过期，未随后续版本更新；已被 `.gitignore` 忽略）
- `.gitignore`：忽略编译产物、zip 与 `.DS_Store`；项目已使用 Git 管理，便于回滚
- 运行日志：应用运行时自动追加写入 `~/Library/Logs/MicAirHotkey.log`
- 开机自启：`~/Library/LaunchAgents/com.kral.mic-air-hotkey.plist`

## 编译与运行

```sh
cd ~/Project/mic-air-hotkey
chmod +x build.sh
./build.sh
# 可选：指定其他签名证书或 ad-hoc 签名
# CODESIGN_IDENTITY="-" ./build.sh
# 可选：输出到其他位置（注意同步修改开机自启路径）
# APP_DIR="/Applications/MicAirHotkey.app" ./build.sh
```

`build.sh` 默认使用本机 `Apple Development` 证书对 `MicAirHotkey.app` 进行整体 Bundle 签名并校验完整性（可通过环境变量 `CODESIGN_IDENTITY` 覆盖）。

### 开机自启与崩溃自动拉起

开机自启由 launchd 直接运行可执行文件（不经过 `/usr/bin/open`），配置为：

- `RunAtLoad = true`：登录时自动启动；
- `KeepAlive = { SuccessfulExit = false }`：仅在异常退出（崩溃、被强杀）时自动拉起，`ThrottleInterval = 10` 秒；菜单栏「退出」和单实例保护退出均为正常退出，不会被重启；
- 菜单栏「开机自动启动」写入的也是同一份配置，App 启动时若发现配置不一致会自动修正（下次登录生效）。

重编译后重启运行中的实例：

```sh
./build.sh
launchctl kickstart -k gui/$(id -u)/com.kral.mic-air-hotkey
```

首次加载或修改自启配置后立即生效（否则下次登录生效）：

```sh
launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/com.kral.mic-air-hotkey.plist
# 卸载：launchctl bootout gui/$(id -u)/com.kral.mic-air-hotkey
```

也可以手动以独立 App 方式启动（切换模式、切换输入法与开机自启可直接在顶部菜单栏点选，无需重编译）：

```sh
open ~/Applications/MicAirHotkey.app
# 可选通过 --args 调整参数（不重置辅助功能权限）：
open ~/Applications/MicAirHotkey.app --args --settle-ms 280 --max-wait-ms 4500 --timeout-sec 180
```

快速自测注入按键：

```sh
~/Applications/MicAirHotkey.app/Contents/MacOS/MicAirHotkey --test-fn
~/Applications/MicAirHotkey.app/Contents/MacOS/MicAirHotkey --test-control
~/Applications/MicAirHotkey.app/Contents/MacOS/MicAirHotkey --test-option
~/Applications/MicAirHotkey.app/Contents/MacOS/MicAirHotkey --test-right-option
~/Applications/MicAirHotkey.app/Contents/MacOS/MicAirHotkey --test-dictation
~/Applications/MicAirHotkey.app/Contents/MacOS/MicAirHotkey --test-return
```

## 所需 macOS 权限

首次运行时（或首次从无签名切换为 `Apple Development` 签名时）需要在 **系统设置 → 隐私与安全性** 中勾选允许 `MicAirHotkey`。由于 `build.sh` 已默认使用本机 `Apple Development` 证书对 `MicAirHotkey.app` 进行整体签名，完成一次授权后，后续修改代码重新运行 `./build.sh` **不会再重置「辅助功能」和「输入监控」权限**：

1. **输入监控（Input Monitoring）**：用于 `IOHIDManagerOpen(..., kIOHIDOptionsTypeSeizeDevice)` 独占拦截 Mic Air 侧边键，防止同时触发系统音量增大。
2. **辅助功能（Accessibility）**：用于监测聚焦输入框文本上屏变化，并通过 `CGEvent.post(tap: .cghidEventTap)` 向系统注入 `Fn` / `Control` / `Option` / `F5`（听写）与 `Return` 按键。
