# MicAirHotkey

> Turn your **Insta360 Mic Air** side button (or a mouse side button) into a zero-latency voice dictation & auto-send hotkey on macOS.

[![Platform](https://img.shields.io/badge/platform-macOS-lightgrey.svg)](#requirements)
[![Swift](https://img.shields.io/badge/language-Swift-orange.svg)](#build--install)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](./LICENSE)

**MicAirHotkey** 是一款轻量、免外部运行时依赖的 macOS 原生菜单栏工具（Swift 单文件 + 静态内嵌 Apache-2.0 `liblc3`）。它同时支持 **蓝牙直连模式（无需插 Type-C 接收器！）** 与 **USB-C 接收器 HID 模式**，通过 `IOBluetooth` SPP 直连或 `IOHIDManager` 独占拦截 **影石 Insta360 Mic Air** 侧边单击信号（不影响 Mac 内置键盘及其他外接键盘的音量键），结合 **48 kHz LC3 实时音频桥接**、**多输入法自动识别**、**CoreAudio 麦克风状态联动** 与 **Accessibility 实时上屏检测**，打造顺滑的「**说停即发**」语音输入体验。

---

## 核心特性

### 1. 蓝牙直连（免 USB-C 接收器）+ USB 接收器 + 鼠标侧键三入口
- **蓝牙直连模式（默认开启，免接收器）**：
  - 在 macOS 系统蓝牙配对 **Insta360 Mic Air**（蓝灯模式）后，MicAirHotkey 通过 `IOBluetooth` 自动连接 Classic BT SPP（RFCOMM Ch 11），发送明文握手序列点亮**蓝灯常亮**；
  - 实时接收侧边**单击按键包**（`cmd=0x86`）触发语音听写与自动回车，实时同步**电量百分比**、`0xf3` 降噪/指示灯状态，并支持在菜单栏直接遥控**降噪模式（绿灯/蓝灯）**与**机身指示灯**；
  - 内嵌 Google Apache-2.0 `liblc3` 实时解码 Mic Air 推送的 **48 kHz / 10 ms LC3 高清音频流**（带 CRC-16/X-25 校验、PLC 丢包补偿与无锁环形缓冲区），通过 CoreAudio Output IOProc 低延迟桥接到 **`BlackHole 2ch`**（独立于扬声器输出，不抢外放），并自动将 `BlackHole 2ch` 设为系统默认输入，断连或退出时自动恢复原麦克风；
  - 插入 USB-C 接收器时自动礼让切回 USB 模式，拔出后自动恢复蓝牙直连。
- **USB 接收器麦克风侧键**：插上 Insta360 Mic Air RX（`VID: 0x10d6`, `PID: 0x4803`, `USB / Consumer Control 0x0C:0x01 / Volume Increment 0xE9`）时独占拦截侧边单击信号，基于硬件单调时钟 150ms 防抖。
- **鼠标侧键**（默认 4 号键，可在菜单栏切换 3 号键 / 4 号键 / 关闭）：无需插接收器也可触发语音输入；还可选配 **「启用多击手势」**（默认关闭以保持单击零延迟；开启后支持 **单击听写 / 双击发送 `Return` / 三击撤销 `⌘Z`**，并在连击被打断或超过 3 击时进入静默保护期，防止残余三击误触发发送）。
- **独立模式切换**：两个按键可分别设置为 **「说停即发（自动回车）」** 或 **「仅开关语音（不自动回车）」**，且可交叉混用——是否自动回车由**结束录音的那一下**决定。

### 2. 多输入法自动识别 + 自定义组合快捷键（兼容 Codex / ChatGPT 等）
默认自动跟随当前系统输入源，也可在菜单栏手动固定或录制自定义快捷键：

| 输入法 / 听写客户端 | 触发键 | 说明 |
|---|---|---|
| **豆包输入法** (`com.bytedance.inputmethod.doubaoime`) | `Fn` | 内置 Electron/WebView IME 唤醒与剪贴板兜底接管 |
| **系统英文 `ABC`** (`com.apple.keylayout.ABC`) | 沿用最近语音键（默认 `Fn`） | 切英文时保留当前语音输入法，首次默认归给豆包 |
| **微信输入法** (`com.tencent.inputmethod.wetype`) | 左 `Control` | 对应微信输入法语音快捷键 |
| **Chatterfly** (`com.tencent.inputmethod.chatterfly`) | 左 `Option` | 菜单栏可手动固定为左/右 `Option` |
| **Apple 自带拼音** (`SCIM` / `TCIM`) | `F5` | 对应系统 Apple 听写 |
| **自定义快捷键**（含 Codex / ChatGPT 桌面端默认 `⌃⌥D`） | 任意组合键 / 单修饰键 | 菜单栏「设置自定义快捷键…」原生弹窗录制，拒绝纯字母/数字防误输入，预构造完整对称按键序列 |

- **单次录音首尾锁定**：第 1 次按下锁住本次触发键，结束时一定发送同一个键。
- **中途切输入法自动复位**：录音未结束时切换到另一款语音输入法，自动复位状态避免错位。

### 3. 智能上屏检测 &「说停即发」工作流
- **第 1 次单击（开始）**：零延迟发送匹配触发键。针对豆包输入法，在可编辑文本框内发送前自动确认 AX 焦点与选区，并发送轻量唤醒脉冲，显著降低 Electron/WebView 输入框退回无焦点浮窗的概率。
- **第 2 次单击（结束）**：以 50ms 间隔实时监测聚焦输入框文本变化（AX IPC 显式限定 50ms 超时，防止无响应应用拖死主线程）：
  - 文字上屏并连续稳定 **280ms** 无新变化后自动发送 `Return`（长语音 ≥5s 且刚吐出 ≤8 字时自动放宽至 **800ms** 防止半路截断）；
  - **豆包剪贴板兜底接管**：若豆包收尾未上屏而退回复制到剪贴板，自动在同一可编辑输入框内补发 `Cmd+V` 贴入（`说停即发` 模式贴入稳定后继续发送，`仅开关语音` 与外部停麦仅粘贴不发回车）；
  - **键盘与侧键无缝混用**：被动监听键盘语音触发键（支持单修饰键与自定义组合键，过滤误触与长按并辅以 CoreAudio 校验），支持「键盘开始 → 侧键结束并发送」与「侧键开始 → 键盘结束自动复位」；
  - **多重输入安全护栏**：检测 `IsSecureEventInputEnabled()` 自动拦截密码框/安全输入注入；等待期间若检测到焦点切换、应用切换，或通过 `CGEventSource` 计数器检测到用户真实点击、滚轮、手动打字，立即取消自动回车；菜单展开/快捷键录制/锁屏期间禁发键；发送 `Return` 400ms 后校验一次，被吞键时补发 1 次（检测到换行插入或输入框清空则跳过）；全程未说话自动跳过空回车。

### 4. 自动默认输入管理 & 菜单栏状态联动
- **自动默认输入（默认开启）**：插上 Mic Air 接收器时自动将其设为 macOS 默认输入设备（防止被蓝牙耳机抢占），拔出时自动恢复原输入设备或内置麦克风；监听 `kAudioHardwarePropertyServiceRestarted`，`coreaudiod` 重启后自动重绑。
- **菜单栏图标联动（不占 Dock）**：空闲 `mic`、麦克风活跃 `mic.fill`、未连接 `mic.slash`、已暂停 `mic.badge.xmark`（通过 CoreAudio 实时同步）。
- **暂停监听 & 诊断摘要**：菜单栏支持一键「暂停监听」（持久化保存，释放 HID 独占与鼠标拦截，开会/录屏免退出）和「复制诊断摘要」（仅复制脱敏状态到本机剪贴板，不跨设备同步）。
- **稳定守护**：`flock` 内核文件锁单实例互斥、断连/休眠/息屏/锁屏/用户切换/180s 超时自动复位、输入监控授权后每 3 秒自动热恢复、`launchd` 开机自启与崩溃自动拉起。
- **隐私友好**：运行日志（`~/Library/Logs/MicAirHotkey.log`）仅记录事件与字数长度，不记录正文内容，超 1MB 自动滚动截断。

> **硬件说明**：Insta360 Mic Air 侧边键的**双击（开/关降噪，绿灯）**与**三击（开/关静音，红灯）**由麦克风发射器固件处理，不会上报为 HID 事件。

---

## 快速上手：蓝牙直连（免 USB-C 接收器）

1. **安装虚拟声卡**（仅蓝牙直连需要）：
   ```bash
   brew install --cask blackhole-2ch
   ```
2. **系统蓝牙配对一次**：将 Insta360 Mic Air 切到蓝灯模式（慢闪/快闪），在 macOS **系统设置 → 蓝牙** 中完成配对。
3. **授予权限**：打开 MicAirHotkey，在 **系统设置 → 隐私与安全性** 中授予 **辅助功能** 与 **蓝牙** 权限（若同时使用 USB-C 接收器，再勾选 **输入监控**）。授权后自动生效，无需重启；之后打开程序即自动连上蓝灯常亮。

---

## 环境要求

- macOS 13+（Apple Silicon / Intel 均可本机编译；蓝牙直连期间的跨进程录音状态检测需要 macOS 14.2+）
- Xcode Command Line Tools（提供 `swiftc`、`clang`、`ar` 与 `codesign`）
- （可选）使用**蓝牙直连 48 kHz 音频**时需安装免费开源的 [BlackHole 2ch](https://existential.audio/blackhole/)（`brew install --cask blackhole-2ch`）；使用 USB-C 接收器或仅用鼠标侧键时无需 BlackHole

---

## 编译与安装

```bash
git clone https://github.com/dashitongzhi/mic-air-hotkey.git
cd mic-air-hotkey
chmod +x build.sh
./build.sh
```

- 默认编译、签名并安装到 `~/Applications/MicAirHotkey.app`。
- `build.sh` 会优先自动选用本机 `Apple Development` 证书签名（后续重编译**不会重置 macOS 辅助功能/输入监控权限**）；若本机无开发者证书，会自动回退为 ad-hoc 签名（`-`）。
- 可通过环境变量自定义安装路径或签名身份：

```bash
# 指定自定义签名证书或 ad-hoc 签名
CODESIGN_IDENTITY="-" ./build.sh

# 在 Intel Mac 上显式构建 x86_64，默认使用当前机器架构
SWIFT_ARCH=x86_64 ./build.sh

# 调整最低 macOS 版本（默认 13.0）
MACOSX_DEPLOYMENT_TARGET=13.0 ./build.sh

# 安装到 /Applications
APP_DIR="/Applications/MicAirHotkey.app" ./build.sh
```

启动应用：

```bash
open ~/Applications/MicAirHotkey.app
```

---

## 首次运行权限配置

打开后顶部菜单栏会出现麦克风图标。请在 **系统设置 → 隐私与安全性** 中授予以下三项权限（授权后自动生效，无需重启）：

1. **蓝牙（Bluetooth）**（仅蓝牙直连模式）：连接已配对的 Insta360 Mic Air 并收发 SPP 指令与 LC3 音频流。
2. **输入监控（Input Monitoring）**（USB 接收器模式）：独占拦截 Insta360 Mic Air RX 侧边键，防止同时触发系统音量增大。
3. **辅助功能（Accessibility）**：读取聚焦输入框字数变化，并注入语音触发键、`Cmd+V` 与 `Return`。

普通用户快速上手步骤也可参考 [使用说明.md](./使用说明.md)。

---

## 进阶用法

### 命令行参数与按键自测

```bash
# 调整等待参数（毫秒 / 秒）
open ~/Applications/MicAirHotkey.app --args --settle-ms 280 --max-wait-ms 4500 --timeout-sec 180

# 测试单次按键注入
~/Applications/MicAirHotkey.app/Contents/MacOS/MicAirHotkey --test-fn
~/Applications/MicAirHotkey.app/Contents/MacOS/MicAirHotkey --test-control
~/Applications/MicAirHotkey.app/Contents/MacOS/MicAirHotkey --test-option
~/Applications/MicAirHotkey.app/Contents/MacOS/MicAirHotkey --test-right-option
~/Applications/MicAirHotkey.app/Contents/MacOS/MicAirHotkey --test-dictation
~/Applications/MicAirHotkey.app/Contents/MacOS/MicAirHotkey --test-custom
~/Applications/MicAirHotkey.app/Contents/MacOS/MicAirHotkey --test-return
~/Applications/MicAirHotkey.app/Contents/MacOS/MicAirHotkey --test-undo

# 不注入按键，只运行确定性的本地逻辑自测
MIC_AIR_HOTKEY_LOG_PATH=/tmp/MicAirHotkey-self-test.log \
  ~/Applications/MicAirHotkey.app/Contents/MacOS/MicAirHotkey --self-test
```

`--self-test` 会检查按键映射、自定义组合键校验与对称事件序列、用户操作打断守卫、鼠标多击状态机、单实例 `flock` 锁、鼠标按键配置归一化、空文本判断和换行检测，不要求真实硬件。`--test-*` 是实际事件注入冒烟测试，需要已授予辅助功能与事件注入权限。

### 开机自启与崩溃自动拉起

在菜单栏勾选 **「开机自动启动」** 即可自动写入 `~/Library/LaunchAgents/com.kral.mic-air-hotkey.plist`（配置 `RunAtLoad = true` 与 `KeepAlive.SuccessfulExit = false`，异常崩溃 10 秒内自动拉起，菜单栏「退出」不会重启）。

重编译后热重启：

```bash
./build.sh
launchctl kickstart -k gui/$(id -u)/com.kral.mic-air-hotkey
```

---

## 安全行为与排障说明

- 自动回车会在停止前后校验前台应用、AX 焦点与文本变化；在不支持 AX 文本暴露的应用（如终端）中，仅当前台应用未切换时按兜底延时发送。若 AX 焦点丢失、前台切换或文本为空，则主动取消自动回车，避免误发。
- 豆包剪贴板兜底只观察停止录音之后的剪贴板变化。录音期间用户复制的内容不会被自动粘贴；如果焦点离开原输入框，也会取消兜底。
- 连接时自动设为默认输入在 Mic Air 新连接或按下麦克风侧键时执行，期间用户手动切到其他麦克风不会被反复抢回；拔出或退出时若仍由本工具切换，会尝试恢复原输入设备。
- 菜单栏同时区分辅助功能、事件注入和输入监控状态。未获得事件注入权限时，应用会保留监听状态，但不会伪造按键。

## 项目结构

```text
.
├── main.swift                       # 核心源码（USB HID、蓝牙直连 SPP + LC3→BlackHole 桥接、多输入法、AX、CoreAudio、菜单栏 UI）
├── Vendor/liblc3/                   # 静态内嵌 Google Apache-2.0 liblc3 解码源码与无锁 SPSC 音频环形缓冲
├── build.sh                         # 编译 liblc3 与 main.swift、签名并打包为 MicAirHotkey.app
├── Distribution/
│   └── mic-air-hotkey.rb.in         # Homebrew 本地源码编译 Cask 模板（发布 Tag 后可填入版本与 SHA256 接入 Tap）
├── LICENSE                          # MIT 开源协议（Vendor/liblc3 遵循 Apache-2.0）
├── README.md                        # 项目文档
└── 使用说明.md                       # 面向终端用户的极简上手指南
```

---

## 社区与致谢

- 感谢 [LINUX DO](https://linux.do) 社区的支持与交流，欢迎各位佬友反馈问题、交流用法或提交 PR。

---

## License

本项目基于 [MIT License](./LICENSE) 开源。
