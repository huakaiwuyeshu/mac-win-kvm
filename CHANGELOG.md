# Changelog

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
