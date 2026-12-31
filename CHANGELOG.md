# Changelog

## v3.3.0 - 2026-12-31
- **修复 Mac 拔掉 HDMI 开会后重插“画面停在 Windows、键鼠在 Mac”脑裂问题**：
  - **零轮询原生事件监听**：`mac-log-server.py` 集成 `DisplayReclaimWatcher`，通过 macOS CoreGraphics `CGDisplayRegisterReconfigurationCallback` + `CFNotificationCenter`（`com.apple.screenIsUnlocked`）+ `signal.set_wakeup_fd` 运行在主 `CFRunLoop`（0 新增进程、0% 空闲 CPU、0 轮询唤醒）。
  - **双向焦点跟踪与防误切保护**：启用 Deskflow 原生 `core/enableEnterCommand`（`on-enter-mac.sh`）配合 `exitCommand`（`switch-to-win.sh`）原子维护 `~/Library/Deskflow/state/focus.json`，并校验 `CGDisplayIsAsleep == 0` 拦截后台 DarkWake，确保正在使用 Windows 时绝不误抢画面；同时为 Win→Mac 切回增加 1.8s 后台 `enter_fallback` 双保险。
  - **新增 `~/Library/Deskflow/switch-to-mac.sh`**：支持通过非活动 HDMI 口直接调用 `m1ddc` 把显示器从 Win 拉回 Mac（适配 DELL 等显示器 2.2s 锁相回读、先读防闪烁、1 次重试与结构化日志 `~/Library/Deskflow/logs/switch-to-mac.log`），也可随时手动调用。

## v3.2.0 - 2026-12-31
- **Mac 端极简低占用架构（常驻内存 141 MB → 26 MB，降幅 81%）**：
  - **Apple Silicon 默认零常驻 `m1ddc v1.3.4`**：通过官方源码 SHA-256 校验本地编译 71KB 二进制至 `~/Library/Deskflow/bin/m1ddc`，替代 81MB 常驻 BetterDisplay 完成 DDC 切屏（~140ms 响应、0 后台内存/CPU/唤醒）；支持 `uuid=` → `serial=` → 默认外接屏多级回退，Intel 或 `--ddc-tool betterdisplay` 自动回退 BetterDisplay。
  - **无头 `launchd` 托管 `deskflow-core` (`com.macwinkvm.deskflow`)**：以 `ProcessType=Interactive` 直接托管核心进程，免常驻 28MB Qt6 `Deskflow.app` GUI，自动移出 BetterDisplay / Deskflow GUI 登录项；保留 `--gui-mode` 可随时切回窗口模式。
  - **消除防息屏锁与日志降噪**：`Deskflow.conf` 关闭 `preventSleep=false`（消除 `PreventUserIdleDisplaySleep` 长时电源锁）、将日志级别调为 `Warning`、设置 `gui/logExpanded=false` 与 `gui/startCoreWithGui=false`（无头模式下手动开 GUI 不抢端口）。
  - **零 fork 局域网探测与能效核调度**：`mac-log-server.py` 改用纯 Python UDP 探测 + macOS `libc.getifaddrs` 零子进程 fork 发现全部真实局域网 IPv4（自动排除 Clash/Mihomo TUN `198.18.0.0/15`），网卡轮询间隔由 30s 放宽至 180s（每天减少 ~5,000 次子进程 fork），`launchd` 配置 `ProcessType=Background` 与 `Nice=10`。
  - **增强 `--check` 与 `--uninstall`**：健康检查新增物理内存占用、电源锁检查、`m1ddc` 实时 VCP 0x60 读数与 `com.macwinkvm.deskflow` 检查；`--uninstall` 同步清理两项 `launchd` 服务与 `m1ddc`。

## v3.1.0 - 2026-12-30
- **局域网免拷贝热更新**：
  - Mac 端 `mac-log-server.py` 新增白名单鉴权接口 `GET /bundle/manifest.json` 与 `GET /bundle/file/<path>`，动态下发最新脚本与 `win-bootstrap.json`。
  - 新增 `win-templates/update-from-mac.ps1` 与桌面快捷入口 `一键热更新-KVM.bat`，全量 SHA-256 + PowerShell AST 语法校验，纯模板更新 2 秒无感热替换、核心脚本更新静默 `-NonInteractive` 重应用。
  - Mac 端 `setup-mac.sh` 新增 `--win-cmd` 输出单行免拷贝初始化命令。
- **双端完整开机自启**：
  - Windows 端 `setup-win.ps1` 支持从 `Deskflow` 服务反查自定义安装目录，配置服务 `Automatic` + 异常自动重启恢复，注册 `HKCU\...\Run\Deskflow` 配合 `autoHide=true` 静默常驻托盘。
  - Mac 端 `setup-mac.sh` 自动将 `BetterDisplay` 与 `Deskflow` 加入 macOS 登录项并启用 `autoHide=true`。

## v3.0.0 - 2026-12-30
- **安全与可靠性全面重构**：
  - Mac 日志收集器接入 `launchd` (`com.macwinkvm.logserver`)，取消 `0.0.0.0` 监听，改用随机 48 位 Token 全端点鉴权、私有网段限制、线程锁与原子文件写入。
  - Windows 端消除嵌套 here-string，拆分为 `win-templates/` 独立模板；修复双 UTF-8 BOM；增加提权前后 SID 一致性校验。
  - Windows 端确立 `C:\ProgramData\Deskflow\Deskflow.conf` 唯一真实配置源，自动备份并清理 `%APPDATA%` 与 `systemprofile` 残留配置；预写入 Mac TLS 指纹解决 Service 模式看不到 TLS 弹窗。
  - `ControlMyMonitor.exe` 与 `switch-to-mac.vbs` 迁入受严格 ACL 保护的 `C:\ProgramData\MacWinKVM\bin`，通过 GUI 子系统 `wscript.exe` 无黑框执行 DDC 前读 + `/SetValueIfNeeded` + 回读校验 + 失败重试与结构化日志。
  - 官方下载包补齐 SHA-256、签名校验与 `msiexec` 退出码校验；新增 `--check` / `--repair` / `--dry-run` / `--uninstall` 与统一清单 `kvm-manifest.json`。

## v2.0.0 - 2026-12-29
- Windows 端切换至 Deskflow v1.27.0 官方 MSI Service 提权模式（`processMode=0` + `elevate=true`），解决 UAC 弹窗鼠标卡死。
- 引入局域网双端诊断日志收集器与桌面一键上报入口。

## v1.0.0 - 2026-12-29
- 初始版本：Deskflow + BetterDisplay + ControlMyMonitor 单屏软 KVM 一键部署脚本，支持按 macOS 版本自动选择 BetterDisplay 4.3.7 / 5.4.2 与 `Control + Option + 1/2` 键鼠画面联动切换。
