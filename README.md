# Mac + Windows 单屏软 KVM 一键部署套件（v3.3）

一套让 **Mac + Windows 主机共用 1 台外接显示器 + 1 套键鼠** 的纯软件 KVM 自动化部署与运维套件——无需额外购买硬件 KVM 切换器，在 Mac 键盘按一个快捷键即可**同步切换显示器信号源与键鼠控制权**。

核心组合：**Deskflow v1.27.0**（Mac 端默认 `launchd` 无头核心免 GUI 常驻 + Win 端 Service 提权防 UAC 弹窗卡死）+ **`m1ddc` v1.3.4**（Apple Silicon 默认 71KB 零常驻 DDC 切源，约 140ms 切换；Intel/可选回退 BetterDisplay）+ **ControlMyMonitor**（Win 端按需无黑框 DDC 切源）+ **局域网零 fork 热更新与双端诊断日志服务**。

> **Mac 端极简低占用与防脑裂（v3.3）**：仅保留 2 个轻量 `launchd` 服务（`deskflow-core` ~12MB + `mac-log-server` ~15MB，合计约 **27MB**），彻底免除 BetterDisplay 与 Deskflow Qt6 GUI 常驻，关闭 `preventSleep` 消除防息屏锁；新增**零轮询 HDMI 拔线重插/解锁自动拉回 Mac 画面**（配合 Deskflow 双向焦点跟踪与 DarkWake 拦截，开会回来插上线 1~2 秒自动恢复，不误抢 Windows 画面）。

---

## 一、前置硬件与环境要求

部署前请先核对以下硬件接线与系统条件（尤其是 **DDC/CI**）：

| 类别 | 要求说明 | 常见避坑点 |
|---|---|---|
| **共享显示器** | 至少具备 **2 个独立视频输入口**（如 HDMI 1 + DP 1 / USB-C），且支持 **DDC/CI（VCP `0x60` 输入源切换）** | 必须在显示器物理按键 **OSD 菜单中开启 `DDC/CI`**（例如 Dell：`其他 → DDC/CI → 开启`；LG：`常规 → DDC/CI`）。部分电视或老旧便携屏不支持 VCP `0x60`。 |
| **视频线连接** | Mac 与 Windows **各用一根独立视频线**接入同一台显示器的不同端口（如 Mac → HDMI 1，Win → DP 1） | 1. 尽量**直连**；DisplayLink 虚拟显卡坞与部分廉价多口拓展坞会阻断 DDC/CI。<br>2. **M2/M3/M4 Mac** 内建 HDMI 及 USB-C 转 DP/HDMI 通常支持 DDC；部分 **M1** 机型内建 HDMI 不支持 DDC，改用雷雳/USB-C 转 DP/HDMI 即可。 |
| **一套键鼠** | 键盘、鼠标（蓝牙或 2.4G 接收器）**全部连接在 Mac 端**（Mac 作为 Deskflow 服务端） | Windows 端**无需插物理键鼠**；若拔掉 Win 物理鼠标后光标箭头消失，进 Win「设置 → 辅助功能 → 鼠标」打开 **鼠标键** 即可常显指针。 |
| **局域网** | Mac 与 Windows 位于**同一局域网**（推荐有线或 5GHz Wi-Fi 降低键鼠延迟） | 局域网需放行 TCP **`24800`**（Deskflow 键鼠通信）与 **`24899`**（热更新 + 双端日志收集，仅限私有网段 + 随机 Token 访问）。 |
| **Mac 系统** | macOS 13.2+（Apple Silicon / Intel 均可），需可用 `python3` | Apple Silicon 有 `clang`/`make` 时默认编译 71KB 零常驻 `m1ddc v1.3.4`（免常驻 BetterDisplay）；Intel 或无编译工具时自动按 macOS 版本选用 BetterDisplay（`< 26` 用 `4.3.7`，`>= 26` 用 `5.4.2`）。首次运行需给 Deskflow 授予「辅助功能」和「输入监控」权限。 |
| **Windows 系统** | Windows 10 / 11（x64 / ARM64），PowerShell 5.1+ | 部署账号需具备本地管理员权限（UAC 弹窗时用**当前同一登录账号**点「是」）。 |

---

## 二、工作原理与流程图

### 1. 硬件接线与双端架构图

```mermaid
flowchart LR
    KB["一套键盘 + 鼠标"] --> MAC["Mac 主机 (Deskflow Server)"]
    MAC -- "视频线 A (如 HDMI 1 / VCP 17)<br/>+ m1ddc 零常驻 / BetterDisplay DDC" --> MON["共享外接显示器<br/>(需在 OSD 开启 DDC/CI)"]
    WIN["Windows 主机 (Deskflow Client Service)"] -- "视频线 B (如 DP 1 / VCP 15)<br/>+ ControlMyMonitor DDC 控制" --> MON
    MAC <-- "局域网 TCP 24800 (TLS 加密)<br/>键鼠焦点 / 剪贴板" --> WIN
    MAC <-- "局域网 TCP 24899 (随机 Token)<br/>热更新拉取 / 双端诊断日志" --> WIN
```

### 2. 一键切换画面 + 键鼠流程（Mac ↔ Windows）

```mermaid
sequenceDiagram
    autonumber
    participant User as 用户 (Mac 键盘)
    participant MacDF as Mac deskflow-core (launchd)
    participant MacBD as m1ddc / BetterDisplay (switch-to-win.sh)
    participant Mon as 共享显示器 (VCP 0x60)
    participant WinDF as Win Deskflow Service (支持 UAC)
    participant WinCMM as ControlMyMonitor (switch-to-mac.vbs)

    Note over User,WinCMM: 场景 A：从 Mac 切换到 Windows
    User->>MacDF: 按下 Control + Option + 2
    MacDF->>WinDF: 交接键鼠控制焦点到 Windows
    MacDF->>MacBD: 自动触发 exitCommand
    MacBD->>Mon: 读取当前 VCP 60 → 发送切源指令 (如 15 = DP 1) → 回读校验
    Mon-->>User: 画面切至 Windows，键鼠实时控制 Win（含管理员 UAC 弹窗）

    Note over User,WinCMM: 场景 B：从 Windows 切回 Mac
    User->>MacDF: 按下 Control + Option + 1
    MacDF->>WinDF: 通知离开 Windows，收回键鼠焦点到 Mac
    WinDF->>WinCMM: 降权至交互会话无黑框触发 exitCommand (wscript.exe)
    WinCMM->>Mon: /GetValue 60 → /SetValueIfNeeded (如 17 = HDMI 1) → 回读校验/重试
    Mon-->>User: 画面切回 Mac，键鼠恢复控制 Mac
```

### 3. 首次部署与后续免拷贝热更新流程

```mermaid
flowchart TD
    S1["1. Mac 端运行 bash setup-mac.sh"] --> S2["SHA-256 校验安装 Deskflow + m1ddc<br/>合并 Deskflow.conf（关闭防息屏锁）"]
    S2 --> S3["启动 launchd 无头核心 (24800) + 零 fork 日志服务 (24899)<br/>生成随机 Token 与 Mac TLS 指纹"]
    S3 --> S4["2. Mac 运行 bash setup-mac.sh --win-cmd<br/>复制单行命令到 Windows PowerShell"]
    S4 --> S5["Windows 自动拉取脚本与 win-bootstrap.json<br/>全量 SHA-256 + PS 语法校验"]
    S5 --> S6["安装 Deskflow MSI 服务版 + 加固 ACL<br/>预写 TLS 信任指纹 + 配置开机自启"]
    S6 --> S7["部署完成：Win 桌面生成【一键热更新-KVM.bat】"]

    S7 --> U1["后续 Mac 端修改脚本后<br/>在 Win 桌面双击【一键热更新-KVM.bat】"]
    U1 --> U2{"对比 Mac 清单 SHA-256"}
    U2 -- "全部一致" --> U3["1 秒提示已是最新，直接退出"]
    U2 -- "仅模板脚本变动" --> U4["2 秒无感热替换<br/>不重启 Deskflow"]
    U2 -- "核心脚本或 IP/TLS 变动" --> U5["-NonInteractive 静默重应用<br/>自动沿用当前配置并上报自检"]
```

---

## 三、目录结构

- `setup-mac.sh`：Mac 服务端部署与运维脚本（支持 `--check` / `--repair` / `--win-cmd` / `--dry-run` / `--uninstall`）
- `mac-log-server.py`：Mac 端加固服务（由 `setup-mac.sh` 安装为 `launchd` 服务 `com.macwinkvm.logserver`，同时承担局域网热更新分发与双端日志接收）
- `setup-win.ps1` + `一键部署-Windows端.bat`：Windows 客户端全合一部署脚本（支持 `-Check` / `-DryRun` / `-NonInteractive` / `-Uninstall`）
- `win-templates/`：Windows 端独立模板（离线拷贝时请随整个文件夹一起复制）
  - `switch-to-mac.vbs`：无黑框 DDC 切屏封装（前读、`/SetValueIfNeeded`、回读校验、失败重试、结构化日志）
  - `send-logs-to-mac.ps1`：双端排障上报工具（核查全部配置源、服务账户、进程 SessionId、TLS 信任库与 VCP 60 实时读数）
  - `update-from-mac.ps1`：局域网一键热更新工具（支持 IP 变化自动回退 `.local` mDNS、SHA-256 + AST 语法校验）
- `win-bootstrap.json`（运行 `setup-mac.sh` 后在本地自动生成，已被 `.gitignore` 忽略）：包含本机局域网 IP、`.local` 主机名、随机日志 Token 与 **Mac TLS 证书指纹**。

---

## 四、快速部署步骤

### 1. Mac 端（先执行）
```bash
git clone https://github.com/huakaiwuyeshu/mac-win-kvm.git
cd mac-win-kvm
bash setup-mac.sh
```
脚本会自动完成：
1. Apple Silicon 上下载并校验官方源码（SHA-256）编译安装 71KB 零常驻 `m1ddc v1.3.4`（Intel 或指定 `--ddc-tool betterdisplay` 时自动按 macOS 版本校验安装 BetterDisplay `4.3.7` / `5.4.2`），并校验安装 Deskflow `1.27.0`；
2. 备份并**非破坏性合并** `~/Library/Deskflow/Deskflow.conf`，关闭 `preventSleep`（消除长期防息屏锁）并将日志级别降噪为 `Warning`；
3. 安装并启动 `launchd` 无头键鼠核心 `com.macwinkvm.deskflow`（`ProcessType=Interactive`，开机自启 + 异常自动拉起，免常驻 Qt6 GUI）与低开销 `com.macwinkvm.logserver`（`ProcessType=Background` + `Nice=10`，零 fork 动态绑定 `127.0.0.1` 与全部真实局域网 IP，排除 Clash/TUN `198.18.0.0/15`）；
4. 退出并从登录项移除不再需要常驻的 BetterDisplay / Deskflow GUI（保留 `/Applications/*.app` 供按需使用），写入统一清单 `~/Library/Deskflow/kvm-manifest.json`（`0600`），并生成本机 `win-bootstrap.json`。

首次安装需手动确认 2 处：
- **系统设置 → 隐私与安全性 → 辅助功能 & 输入监控**：勾选 `Deskflow`（全新 Mac 首次运行若未弹出授权窗，可先跑一次 `bash setup-mac.sh --gui-mode` 完成授权后再切回无头模式）；
- **显示器 OSD 菜单**：开启 `DDC/CI`；若开启了 macOS 应用防火墙，放行 `Deskflow` / `deskflow-core` 与 `python3`（端口 `24800` / `24899`）。

### 2. Windows 端（免拷贝安装 & 后续一键热更新）
- **首次（免拷贝推荐）**：在 Mac 终端运行：
  ```bash
  bash setup-mac.sh --win-cmd
  ```
  将输出的单行 PowerShell 命令复制到 Windows PowerShell 回车即可自动拉取并完成部署（离线环境也可拷贝整个文件夹后双击 `一键部署-Windows端.bat`）。
- **后续更新（真·热更新）**：直接双击 Windows 桌面的 **`一键热更新-KVM.bat`**，自动同步最新脚本并校验生效。

Windows 端脚本会自动完成：
1. 同账号管理员提权（校验提权前后用户 SID 一致，杜绝切账号落错桌面/配置）；
2. 下载并校验 Deskflow v1.27.0 官方 MSI（SHA-256 + Authenticode + `msiexec` 退出码）与 ControlMyMonitor；
3. 将工具与脚本部署至受严格 ACL 保护的 `C:\ProgramData\MacWinKVM\bin`（仅 `SYSTEM` / `Administrators` 可写，`Users` 仅读执行）；
4. 备份并清理 `%APPDATA%` 与 `systemprofile` 残留配置，确立只读加固的 **`C:\ProgramData\Deskflow\Deskflow.conf`** 为唯一真实配置源；
5. 自动将 Mac TLS 指纹预写入 `C:\ProgramData\Deskflow\tls\trusted-servers`，配置 `Deskflow` 系统服务**开机自启 + 异常自动重启恢复**，并将 `deskflow.exe` 写入 `HKCU\...\Run` 静默常驻托盘（兼容 `D:\Tools\Deskflow\` 等自定义安装目录）；`ControlMyMonitor` 为按需后台调用，无需手动打开；
6. 在桌面生成 **`一键热更新-KVM.bat`**、**`一键上报日志到Mac.bat`** 与兜底切屏快捷键 **`切回Mac屏幕.lnk`（`Ctrl+Alt+M`）**。

---

## 五、日常快捷键与常用运维命令

- **切到 Windows**：Mac 键盘按 `Control + Option + 2`（画面 + 键鼠同步切）
- **切回 Mac**：Mac 键盘按 `Control + Option + 1`（兜底：Win 上按 `Ctrl + Alt + M`）
- **Mac 常用命令**：
  ```bash
  bash setup-mac.sh --check                    # 统一只读健康检查（含内存、电源锁、m1ddc 读数）
  bash setup-mac.sh --repair                   # 无交互修复配置与服务（插好外接屏后可运行以锁定显示器 UUID）
  bash setup-mac.sh --win-cmd                  # 生成 Windows 免拷贝安装命令
  bash setup-mac.sh --gui-mode                 # 可选：切回 Deskflow GUI 窗口模式
  bash setup-mac.sh --ddc-tool betterdisplay   # 可选：切回 BetterDisplay 切屏
  bash setup-mac.sh --dry-run                  # 预演变更
  bash setup-mac.sh --uninstall                # 卸载托管脚本与全部 launchd 服务
  ```
- **Windows 常用命令**：
  ```powershell
  powershell -NoProfile -ExecutionPolicy Bypass -File .\setup-win.ps1 -Check
  powershell -NoProfile -ExecutionPolicy Bypass -File .\setup-win.ps1 -Uninstall
  ```
- **Mac 后台服务管理（launchd）**：
  ```bash
  launchctl print "gui/$(id -u)/com.macwinkvm.deskflow"        # 查看无头键鼠核心状态
  launchctl kickstart -k "gui/$(id -u)/com.macwinkvm.deskflow" # 重启无头键鼠核心
  launchctl print "gui/$(id -u)/com.macwinkvm.logserver"       # 查看日志/热更新服务状态
  launchctl kickstart -k "gui/$(id -u)/com.macwinkvm.logserver"# 重启日志/热更新服务
  ```
  合并诊断报告保存在 `~/Library/Deskflow/diagnostics/latest-report.txt`（`0600`）。

---

## 六、故障排查树

| 现象 | 排查方向与处理 |
|---|---|
| **键鼠已切，画面未切** | 1. 查看 Mac 日志 `~/Library/Deskflow/logs/switch-to-win.log` 或 Win 日志 `%LOCALAPPDATA%\MacWinKVM\switch-to-mac.log`。<br>2. 若读数为 `0` 或 `FAILED`，确认显示器 OSD 已开启 `DDC/CI`，并检查 VCP `0x60` 编号（常见：DP1=15, DP2=16, HDMI1=17, HDMI2=18, USB-C=27）。<br>3. Mac 接好外接屏后跑一次 `bash setup-mac.sh --repair` 锁定显示器 UUID。 |
| **画面已切，键鼠未切** | 1. 两端分别运行 `--check` / `-Check`，确认 `24800` 端口监听与 TCP 连通。<br>2. 检查 Mac `Deskflow` 是否已勾选「辅助功能」和「输入监控」。<br>3. 拔掉 Win 物理鼠标后若指针隐身，在 Win「设置 → 辅助功能 → 鼠标」开启 **鼠标键**。 |
| **Windows 重启后失效 / 配置漂移** | 双击 Win 桌面 `一键上报日志到Mac.bat`，查看报告中 `Deskflow Config Sources` 是否重新出现了 `%APPDATA%` 或 `systemprofile` 下的 `Deskflow.conf`，以及 `deskflow-core.exe` 是否带 `--settings "C:/ProgramData/Deskflow/Deskflow.conf"`；必要时双击 `一键热更新-KVM.bat`。 |
| **UAC 弹窗 / 安装程序界面鼠标卡死** | 1. 运行 `setup-win.ps1 -Check`，确认 `Deskflow` 服务为 `Running`，且 `C:\ProgramData\Deskflow\Deskflow.conf` 中 `processMode=0`、`elevate=true`。<br>2. 检查 `C:\ProgramData\Deskflow\deskflow-daemon.log` 是否有 Winlogon token 获取异常。 |
| **首次配对卡在 TLS 信任** | 使用 `bash setup-mac.sh --win-cmd` 免拷贝部署或确保 `win-bootstrap.json` 已带入 `C:\ProgramData\Deskflow\tls\trusted-servers`；同时留意 Mac 桌面是否弹出信任 Windows 客户端的确认框。 |
| **拔掉 Mac HDMI 去开会，回来插上线画面还停在 Win** | v3.3 已内置零轮询自动拉回机制（`CGDisplayRegisterReconfigurationCallback` + `com.apple.screenIsUnlocked` + Deskflow `enterCommand`/`exitCommand` 焦点跟踪）：插上线或解锁后约 1~2 秒自动通过 `m1ddc` 把显示器切回 Mac。若仍需手动拉回，可运行 `~/Library/Deskflow/switch-to-mac.sh` 或查看 `~/Library/Deskflow/logs/switch-to-mac.log`。 |
| **热更新或上报日志连接失败** | 1. Mac 上跑 `bash setup-mac.sh --check` 确认 `com.macwinkvm.logserver` 运行正常且 `/health` 返回 OK。<br>2. 确认防火墙放行端口 `24899` 且两端 `log_token` 一致。<br>3. 上报失败时 Win 桌面会自动生成离线快照 `win-kvm-diag.txt`。 |

---

## 七、License

[MIT](LICENSE)
