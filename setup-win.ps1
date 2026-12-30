#Requires -Version 5.1
<#
Mac + Windows 单屏软 KVM 全合一部署脚本（Windows 客户端 v3）
核心修复与能力：
  1. 管理员提权前后严格校验用户 SID 一致，杜绝切换管理员凭据导致桌面快捷方式/日志落错账号
  2. 官方 Deskflow v1.27.0 MSI 下载带 SHA-256 + Authenticode 校验 + msiexec ExitCode 检查；ControlMyMonitor 带哈希/PE 校验
  3. 仅以 C:\ProgramData\Deskflow\Deskflow.conf 为唯一真实配置源（自动备份并清理 %APPDATA% 与 systemprofile 残留配置）
  4. ControlMyMonitor 与切屏脚本部署在受严格 ACL 保护的 C:\ProgramData\MacWinKVM\bin（SYSTEM/Administrators 满权，Users 仅读执行）
  5. 通过 wscript.exe 无黑框调用 switch-to-mac.vbs（利用 Deskflow startDetachedAsSessionUser 在用户会话执行 DDC + 回读校验 + 重试 + 日志）
  6. 自动读取 win-bootstrap.json（含 Mac IP/.local、随机日志 Token、Mac TLS 指纹），预写入 C:\ProgramData\Deskflow\tls\trusted-servers 避免 Service 模式看不到 TLS 弹窗
  7. 独立模板文件（无嵌套 here-string），严格校验名称/IP/端口/VCP/指纹，实测 TCP 连通性，结果分 OK/WARN/FAIL 汇总
用法：
  .\setup-win.ps1              # 交互部署 / 更新
  .\setup-win.ps1 -Check       # 只读健康检查
  .\setup-win.ps1 -DryRun      # 预演将要执行的步骤
  .\setup-win.ps1 -Uninstall   # 卸载托管脚本、快捷方式与防火墙规则
#>
param(
    [switch]$Check,
    [switch]$DryRun,
    [switch]$Uninstall,
    [switch]$NonInteractive,
    [switch]$AllowNewerCmm,
    [string]$ExpectedUserSid = ""
)

$ErrorActionPreference = "Stop"
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

$DESKFLOW_VER = "1.27.0"
$IS_ARM64 = ($env:PROCESSOR_ARCHITECTURE -eq "ARM64")
if ($IS_ARM64) {
    $DESKFLOW_MSI_URL = "https://github.com/deskflow/deskflow/releases/download/v$DESKFLOW_VER/deskflow-$DESKFLOW_VER-win-arm64.msi"
    $DESKFLOW_MSI_SHA256 = "7a8632193d8fb4814bd93526995b209afbbb9f293468cfc50ca1bddaa3cb752b"
} else {
    $DESKFLOW_MSI_URL = "https://github.com/deskflow/deskflow/releases/download/v$DESKFLOW_VER/deskflow-$DESKFLOW_VER-win-x64.msi"
    $DESKFLOW_MSI_SHA256 = "0ca5668c4731f5477d0b189bdb11196a2ca51281985d9d8c0757bf7f3b782d64"
}

$CMM_ZIP_URL    = "https://www.nirsoft.net/utils/controlmymonitor.zip"
$CMM_EXE_SHA256 = "7fae063759d9e8e38254c119c57cbf3b5f9c2c5c43e3a29dad8bdcaf6ddab4c3" # NirSoft ControlMyMonitor v1.43

$KVM_ROOT       = "C:\ProgramData\MacWinKVM"
$KVM_BIN        = Join-Path $KVM_ROOT "bin"
$KVM_BUNDLE     = Join-Path $KVM_ROOT "bundle"
$KVM_BACKUP     = Join-Path $KVM_ROOT "backups"
$CMM_EXE        = Join-Path $KVM_BIN "ControlMyMonitor.exe"
$SWITCH_VBS     = Join-Path $KVM_BIN "switch-to-mac.vbs"
$SHIPPER_PS1    = Join-Path $KVM_BIN "send-logs-to-mac.ps1"
$UPDATER_PS1    = Join-Path $KVM_BIN "update-from-mac.ps1"
$KVM_INI        = Join-Path $KVM_BIN "kvm-config.ini"
$KVM_JSON       = Join-Path $KVM_BIN "kvm-config.json"

$SYS_CONF_DIR   = "C:\ProgramData\Deskflow"
$SYS_CONF       = Join-Path $SYS_CONF_DIR "Deskflow.conf"
$SYS_TLS_DIR    = Join-Path $SYS_CONF_DIR "tls"
$TRUSTED_SRV    = Join-Path $SYS_TLS_DIR "trusted-servers"
$USER_CONF      = Join-Path $env:APPDATA "Deskflow\Deskflow.conf"
$SYSTEMPROF_CONF = "C:\Windows\System32\config\systemprofile\AppData\Roaming\Deskflow\Deskflow.conf"

$TEMPLATE_DIR   = Join-Path $PSScriptRoot "win-templates"
$TPL_VBS        = Join-Path $TEMPLATE_DIR "switch-to-mac.vbs"
$TPL_SHIPPER    = Join-Path $TEMPLATE_DIR "send-logs-to-mac.ps1"
$TPL_UPDATER    = Join-Path $TEMPLATE_DIR "update-from-mac.ps1"
$BOOTSTRAP_FILE = Join-Path $PSScriptRoot "win-bootstrap.json"

$script:OkList   = New-Object System.Collections.Generic.List[string]
$script:WarnList = New-Object System.Collections.Generic.List[string]
$script:FailList = New-Object System.Collections.Generic.List[string]

function Log-Info { param([string]$Msg) Write-Host "[INFO] $Msg" -ForegroundColor Cyan }
function Log-Ok   { param([string]$Msg) Write-Host "[OK]   $Msg" -ForegroundColor Green; [void]$script:OkList.Add($Msg) }
function Log-Warn { param([string]$Msg) Write-Host "[WARN] $Msg" -ForegroundColor Yellow; [void]$script:WarnList.Add($Msg) }
function Log-Fail { param([string]$Msg) Write-Host "[FAIL] $Msg" -ForegroundColor Red; [void]$script:FailList.Add($Msg) }

function Test-ComputerName {
    param([string]$Val)
    return ($Val -match '^[A-Za-z0-9][A-Za-z0-9._-]{0,62}$')
}

function Test-HostOrIp {
    param([string]$Val)
    if ([string]::IsNullOrWhiteSpace($Val)) { return $false }
    $ipObj = $null
    if ([System.Net.IPAddress]::TryParse($Val, [ref]$ipObj)) {
        return ($ipObj.AddressFamily -eq [System.Net.Sockets.AddressFamily]::InterNetwork)
    }
    return ($Val -match '^(?=.{1,253}$)[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?(?:\.[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?)*$')
}

function Test-VcpValue {
    param([string]$Val)
    if ($Val -notmatch '^[0-9]{1,3}$') { return $false }
    $n = [int]$Val
    return ($n -ge 1 -and $n -le 255)
}

function Test-PortValue {
    param([string]$Val)
    if ($Val -notmatch '^[0-9]{4,5}$') { return $false }
    $n = [int]$Val
    return ($n -ge 1024 -and $n -le 65535)
}

function Test-TlsFingerprint {
    param([string]$Val)
    if ([string]::IsNullOrWhiteSpace($Val)) { return $true }
    return ($Val -match '^v2:sha256:[0-9a-f]{64}$')
}

function Test-TcpOpen {
    param([string]$TargetHost, [int]$TargetPort, [int]$TimeoutMs = 2500)
    $client = New-Object System.Net.Sockets.TcpClient
    try {
        $iar = $client.BeginConnect($TargetHost, $TargetPort, $null, $null)
        if ($iar.AsyncWaitHandle.WaitOne($TimeoutMs, $false)) {
            $client.EndConnect($iar)
            return $true
        }
        return $false
    } catch {
        return $false
    } finally {
        $client.Close()
    }
}

function Get-DeskflowInstallDir {
    # 优先从已注册的 Deskflow 系统服务 PathName 反查真实安装目录（兼容自定义盘符/路径，如 D:\Tools\Deskflow\）
    try {
        $svcWmi = Get-CimInstance Win32_Service -Filter "Name='Deskflow'" -ErrorAction SilentlyContinue
        if ($svcWmi -and $svcWmi.PathName) {
            $rawPath = $svcWmi.PathName.Trim()
            if ($rawPath -match '^"([^"]+)"') {
                $exePath = $Matches[1]
            } else {
                $exePath = ($rawPath -split '\s+')[0]
            }
            if ($exePath -and (Test-Path $exePath)) {
                $dir = Split-Path -Path $exePath -Parent
                if (Test-Path (Join-Path $dir "deskflow.exe")) {
                    return $dir
                }
            }
        }
    } catch {}

    foreach ($cand in @("$env:ProgramFiles\Deskflow", "${env:ProgramFiles(x86)}\Deskflow")) {
        if (Test-Path (Join-Path $cand "deskflow.exe")) {
            return $cand
        }
    }
    return $null
}

function Invoke-HiddenExe {
    param([string]$FilePath, [string]$Arguments, [bool]$NoWindow = $true)
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $FilePath
    $psi.Arguments = $Arguments
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $NoWindow
    $proc = [System.Diagnostics.Process]::Start($psi)
    $proc.WaitForExit()
    return [int]$proc.ExitCode
}

function Set-AdminOnlyAcl {
    param([string]$TargetPath, [bool]$UsersCanExecute = $true)
    $isDir = Test-Path $TargetPath -PathType Container
    $inherit = if ($isDir) { "(OI)(CI)" } else { "" }
    $sysPerm  = "*S-1-5-18:${inherit}F"
    $admPerm  = "*S-1-5-32-544:${inherit}F"
    $userPerm = if ($UsersCanExecute) { "*S-1-5-32-545:${inherit}RX" } else { "*S-1-5-32-545:${inherit}R" }
    $icaclsOut = & icacls.exe $TargetPath /inheritance:r /grant:r $sysPerm /grant:r $admPerm /grant:r $userPerm 2>&1
    if ($LASTEXITCODE -ne 0) {
        throw "设置 ACL 失败 ($TargetPath): $($icaclsOut -join ' ')"
    }
}

function Backup-AndOptionRemove {
    param([string]$SourcePath, [bool]$RemoveOriginal = $false)
    if (-not (Test-Path $SourcePath)) { return }
    New-Item -ItemType Directory -Force -Path $KVM_BACKUP | Out-Null
    $safeName = (Split-Path $SourcePath -Leaf)
    $tag = (Get-Date -Format "yyyyMMddHHmmss") + "-" + ([guid]::NewGuid().ToString("N").Substring(0, 6))
    $dst = Join-Path $KVM_BACKUP "$safeName.bak.$tag"
    Copy-Item -Path $SourcePath -Destination $dst -Force
    if ($RemoveOriginal) {
        Remove-Item -Path $SourcePath -Force
        Log-Ok "已备份并清理重复配置: $SourcePath -> $dst"
    } else {
        Log-Ok "已备份: $SourcePath -> $dst"
    }
}

function Invoke-HealthCheck {
    Write-Host ""
    Write-Host "=========================================================" -ForegroundColor Cyan
    Write-Host "   Mac + Win 单屏软 KVM 健康检查（Windows 端 v3）        " -ForegroundColor Cyan
    Write-Host "=========================================================" -ForegroundColor Cyan

    $ident = [Security.Principal.WindowsIdentity]::GetCurrent()
    Log-Info "当前用户: $($ident.Name) | SID=$($ident.User.Value)"

    if (Test-Path $KVM_JSON) {
        $cfg = Get-Content $KVM_JSON -Raw -Encoding UTF8 | ConvertFrom-Json
        Log-Ok "配置文件存在: $KVM_JSON (Mac=$($cfg.mac_host), Win=$($cfg.win_name), Monitor=$($cfg.monitor_target), MacDDC=$($cfg.mac_ddc))"
        if (Test-TcpOpen -TargetHost $cfg.mac_host -TargetPort 24800) {
            Log-Ok "Mac Deskflow 24800 端口 TCP 连通"
        } else {
            Log-Warn "Mac Deskflow $($cfg.mac_host):24800 暂不可达"
        }
        if (Test-TcpOpen -TargetHost $cfg.mac_host -TargetPort ([int]$cfg.log_port)) {
            Log-Ok "Mac 日志服务 $($cfg.mac_host):$($cfg.log_port) TCP 连通"
        } else {
            Log-Warn "Mac 日志服务 $($cfg.mac_host):$($cfg.log_port) 暂不可达"
        }
    } else {
        Log-Fail "缺少 $KVM_JSON"
    }

    if (Test-Path $SYS_CONF) {
        Log-Ok "唯一系统配置存在: $SYS_CONF"
    } else {
        Log-Fail "缺少系统配置: $SYS_CONF"
    }
    foreach ($dup in @($USER_CONF, $SYSTEMPROF_CONF)) {
        if (Test-Path $dup) {
            Log-Warn "检测到残留重复配置（可能导致 GUI 与 Service 读不同文件）: $dup"
        }
    }
    if (Test-Path $TRUSTED_SRV) {
        Log-Ok "TLS 服务端信任库存在: $TRUSTED_SRV"
    } else {
        Log-Warn "TLS 服务端信任库尚未建立: $TRUSTED_SRV"
    }

    $svc = Get-CimInstance Win32_Service -Filter "Name='Deskflow'" -ErrorAction SilentlyContinue
    if ($svc) {
        if ($svc.State -eq "Running") {
            Log-Ok "Deskflow 服务运行中 (StartMode=$($svc.StartMode), Account=$($svc.StartName))"
        } else {
            Log-Fail "Deskflow 服务未运行 (State=$($svc.State))"
        }
        if ($svc.StartMode -ne "Auto") {
            Log-Warn "Deskflow 服务启动类型不是 Auto（当前: $($svc.StartMode)），重启后不会自启"
        }
    } else {
        Log-Fail "未安装 Deskflow 系统服务"
    }

    $runKey = "HKCU:\Software\Microsoft\Windows\CurrentVersion\Run"
    $autoGui = (Get-ItemProperty -Path $runKey -Name "Deskflow" -ErrorAction SilentlyContinue).Deskflow
    if ($autoGui) {
        Log-Ok "Deskflow GUI 开机自启已注册: $autoGui"
    } else {
        Log-Warn "未检测到 Deskflow GUI 开机自启注册表项 ($runKey\Deskflow)"
    }

    $core = Get-CimInstance Win32_Process -Filter "Name='deskflow-core.exe'" -ErrorAction SilentlyContinue
    if ($core) {
        foreach ($p in $core) {
            Log-Ok "deskflow-core 运行中: PID=$($p.ProcessId) Session=$($p.SessionId) Cmd=$($p.CommandLine)"
        }
    } else {
        Log-Warn "未检测到 deskflow-core.exe 进程"
    }

    if (Test-Path $CMM_EXE) {
        $monTarget = if ($cfg -and $cfg.monitor_target) { [string]$cfg.monitor_target } else { "Primary" }
        $v = Invoke-HiddenExe -FilePath $CMM_EXE -Arguments "/GetValue `"$monTarget`" 60"
        if ($v -gt 0) {
            Log-Ok "ControlMyMonitor DDC 读数正常: monitor=$monTarget VCP60=$v (lowByte=$($v -band 255))"
        } else {
            Log-Warn "ControlMyMonitor 读取 VCP 60 返回 0（请确认显示器已开启 DDC/CI）"
        }
    } else {
        Log-Fail "缺少 $CMM_EXE"
    }

    Write-Host "`n检查汇总：成功 $($script:OkList.Count) 项，警告 $($script:WarnList.Count) 项，失败 $($script:FailList.Count) 项。"
    if ($script:FailList.Count -gt 0) { exit 1 } else { exit 0 }
}

if ($Check) {
    Invoke-HealthCheck
}

# 非 Check / DryRun 模式下先校验模板完整性，再申请同用户管理员提权
if (-not $Uninstall) {
    if (-not (Test-Path $TPL_VBS) -or -not (Test-Path $TPL_SHIPPER) -or -not (Test-Path $TPL_UPDATER)) {
        Write-Host "[FAIL] 缺少 win-templates 模板目录（$TPL_VBS / $TPL_SHIPPER / $TPL_UPDATER）！" -ForegroundColor Red
        Write-Host "[INFO] 请将整个 mac-win-kvm 文件夹（包含 win-templates 子目录）一起复制到 Windows，或使用 Mac 端热更新一键命令。" -ForegroundColor Yellow
        if (-not $NonInteractive) { pause }
        exit 1
    }
}

$curIdentity = [Security.Principal.WindowsIdentity]::GetCurrent()
$curSid = $curIdentity.User.Value
$isAdmin = ([Security.Principal.WindowsPrincipal]$curIdentity).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)

if (-not $DryRun -and -not $isAdmin) {
    Write-Host "[INFO] 正在请求管理员权限以完成全自动部署（请使用当前同一账号点击【是】）..." -ForegroundColor Yellow
    $argParts = @(
        "-NoProfile",
        "-ExecutionPolicy", "Bypass",
        "-File", "`"$PSCommandPath`"",
        "-ExpectedUserSid", "`"$curSid`""
    )
    if ($Uninstall)      { $argParts += "-Uninstall" }
    if ($NonInteractive) { $argParts += "-NonInteractive" }
    if ($AllowNewerCmm)  { $argParts += "-AllowNewerCmm" }
    Start-Process powershell.exe -Verb RunAs -ArgumentList ($argParts -join " ")
    exit 0
}

# 提权后用户身份一致性守卫（P1 #8）
if (-not $DryRun) {
    if ($curSid -eq "S-1-5-18") {
        Write-Host "[FAIL] 禁止直接在 SYSTEM (S-1-5-18) 会话中运行部署脚本，请在普通交互登录桌面运行。" -ForegroundColor Red
        exit 1
    }
    if (-not [string]::IsNullOrWhiteSpace($ExpectedUserSid) -and ($curSid -ne $ExpectedUserSid)) {
        Write-Host "[FAIL] 检测到 UAC 提权切换了不同的 Windows 账户！" -ForegroundColor Red
        Write-Host "       原交互用户 SID : $ExpectedUserSid" -ForegroundColor Yellow
        Write-Host "       当前提权后 SID : $curSid ($($curIdentity.Name))" -ForegroundColor Yellow
        Write-Host "       为避免桌面快捷方式、日志与配置落到错误用户目录，已中止部署。" -ForegroundColor Yellow
        Write-Host "       请使用管理员账号本身登录桌面，或将该账号加入 Administrators 组后重试。" -ForegroundColor Cyan
        pause
        exit 1
    }
}

if ($Uninstall) {
    Write-Host "`n[INFO] 开始卸载 Windows 端托管组件..." -ForegroundColor Cyan
    if ($DryRun) {
        Log-Info "[DRY-RUN] 将删除 $KVM_BIN、桌面快捷方式、防火墙规则 MacWinKVM-*，并关闭 Deskflow exitCommand"
        exit 0
    }
    $desktop = [Environment]::GetFolderPath("Desktop")
    foreach ($f in @((Join-Path $desktop "一键上报日志到Mac.bat"), (Join-Path $desktop "一键热更新-KVM.bat"), (Join-Path $desktop "切回Mac屏幕.lnk"))) {
        if (Test-Path $f) { Remove-Item $f -Force; Log-Ok "已删除快捷方式: $f" }
    }
    try {
        Get-NetFirewallRule -DisplayName "MacWinKVM-*" -ErrorAction SilentlyContinue | Remove-NetFirewallRule -ErrorAction Stop
        Log-Ok "已清理 MacWinKVM-* 防火墙规则"
    } catch {
        Log-Warn "清理防火墙规则出现告警: $($_.Exception.Message)"
    }
    if (Test-Path $SYS_CONF) {
        Backup-AndOptionRemove -SourcePath $SYS_CONF -RemoveOriginal $false
        $lines = Get-Content $SYS_CONF | Where-Object { $_ -notmatch '^(enableExitCommand|exitCommand)=' }
        [System.IO.File]::WriteAllText($SYS_CONF, ($lines -join "`r`n") + "`r`n", (New-Object System.Text.UTF8Encoding($false)))
        Log-Ok "已从 $SYS_CONF 移除 exitCommand"
    }
    if (Test-Path $KVM_BIN) {
        Remove-Item $KVM_BIN -Recurse -Force
        Log-Ok "已删除托管二进制目录: $KVM_BIN"
    }
    if (Test-Path $KVM_BUNDLE) {
        Remove-Item $KVM_BUNDLE -Recurse -Force
        Log-Ok "已删除热更新缓存目录: $KVM_BUNDLE"
    }
    try {
        $runKey = "HKCU:\Software\Microsoft\Windows\CurrentVersion\Run"
        if (Get-ItemProperty -Path $runKey -Name "Deskflow" -ErrorAction SilentlyContinue) {
            Remove-ItemProperty -Path $runKey -Name "Deskflow" -ErrorAction Stop
            Log-Ok "已移除 Deskflow GUI 开机自启项"
        }
    } catch {
        Log-Warn "移除开机自启项告警: $($_.Exception.Message)"
    }
    Write-Host "`n卸载完成（Deskflow 主程序与备份保留在 $KVM_BACKUP）。" -ForegroundColor Green
    pause
    exit 0
}

Write-Host ""
Write-Host "=========================================================" -ForegroundColor Cyan
Write-Host "   Mac + Win 单屏软 KVM 全合一部署（Windows 客户端 v3）  " -ForegroundColor Cyan
Write-Host "=========================================================" -ForegroundColor Cyan
if ($DryRun) {
    Write-Host "   [DRY-RUN 预演模式：不会修改系统或下载安装]" -ForegroundColor Yellow
}
Write-Host ""

# 1. 读取已存在的 kvm-config.json 与最新 win-bootstrap.json（bootstrap 覆盖 IP/Token/指纹，保留本地 monitor_target）
$prevCfg = $null
if (Test-Path $KVM_JSON) {
    try {
        $prevCfg = Get-Content $KVM_JSON -Raw -Encoding UTF8 | ConvertFrom-Json
        Log-Ok "已加载现有配置: $KVM_JSON"
    } catch {
        Log-Warn "读取已有 kvm-config.json 失败: $($_.Exception.Message)"
    }
}

$boot = $null
if (Test-Path $BOOTSTRAP_FILE) {
    try {
        $boot = Get-Content $BOOTSTRAP_FILE -Raw -Encoding UTF8 | ConvertFrom-Json
        Log-Ok "已自动加载 Mac 端引导配置: $BOOTSTRAP_FILE"
    } catch {
        Log-Warn "读取 win-bootstrap.json 失败（将使用本地配置或手动输入）: $($_.Exception.Message)"
    }
}

$defaultMacHost  = ""
$defaultMacMdns  = ""
$defaultWinName  = "win-pc"
$defaultMacDdc   = "17"
$defaultWinDdc   = "15"
$defaultLogPort  = "24899"
$defaultLogToken = ""
$defaultTlsFp    = ""
$savedMonitor    = ""

if ($prevCfg) {
    if ($prevCfg.mac_host)       { $defaultMacHost  = [string]$prevCfg.mac_host }
    if ($prevCfg.mac_hostname)   { $defaultMacMdns  = [string]$prevCfg.mac_hostname }
    if ($prevCfg.win_name)       { $defaultWinName  = [string]$prevCfg.win_name }
    if ($prevCfg.mac_ddc)        { $defaultMacDdc   = [string]$prevCfg.mac_ddc }
    if ($prevCfg.win_ddc)        { $defaultWinDdc   = [string]$prevCfg.win_ddc }
    if ($prevCfg.log_port)       { $defaultLogPort  = [string]$prevCfg.log_port }
    if ($prevCfg.log_token)      { $defaultLogToken = [string]$prevCfg.log_token }
    if ($prevCfg.monitor_target) { $savedMonitor    = [string]$prevCfg.monitor_target }
}

if ($boot) {
    if ($boot.mac_ip)              { $defaultMacHost  = [string]$boot.mac_ip }
    elseif ($boot.mac_host)        { $defaultMacHost  = [string]$boot.mac_host }
    if ($boot.mac_hostname)        { $defaultMacMdns  = [string]$boot.mac_hostname }
    if ($boot.win_name)            { $defaultWinName  = [string]$boot.win_name }
    if ($boot.mac_ddc)             { $defaultMacDdc   = [string]$boot.mac_ddc }
    if ($boot.win_ddc)             { $defaultWinDdc   = [string]$boot.win_ddc }
    if ($boot.log_port)            { $defaultLogPort  = [string]$boot.log_port }
    if ($boot.log_token)           { $defaultLogToken = [string]$boot.log_token }
    if ($boot.mac_tls_fingerprint) { $defaultTlsFp    = [string]$boot.mac_tls_fingerprint }
}

# 2. 确认参数（-NonInteractive 静默沿用默认值；交互模式支持修改）+ 严格校验
if ($NonInteractive) {
    $MAC_HOST   = $defaultMacHost.Trim()
    $WIN_NAME   = $defaultWinName.Trim()
    $MAC_DDC    = $defaultMacDdc.Trim()
    $LOG_PORT   = if (Test-PortValue $defaultLogPort) { [int]$defaultLogPort } else { 24899 }
    $LOG_TOKEN  = $defaultLogToken.Trim()
    $MAC_TLS_FP = $defaultTlsFp.Trim().ToLower()
    if (-not (Test-HostOrIp $MAC_HOST))   { throw "静默模式缺少合法 MacHost: '$MAC_HOST'" }
    if (-not (Test-ComputerName $WIN_NAME)) { throw "静默模式 WinName 不合法: '$WIN_NAME'" }
    if (-not (Test-VcpValue $MAC_DDC))    { throw "静默模式 MAC_DDC 不合法: '$MAC_DDC'" }
    if (-not (Test-TlsFingerprint $MAC_TLS_FP)) { Log-Warn "TLS 指纹格式异常，已忽略"; $MAC_TLS_FP = "" }
    Log-Info "静默热更新参数: MacHost=$MAC_HOST | WinName=$WIN_NAME | MacDDC=$MAC_DDC | LogPort=$LOG_PORT"
} else {
    while ($true) {
        $promptMac = if ($defaultMacHost) { "1) Mac 局域网 IP 或主机名（直接回车默认 $defaultMacHost）" } else { "1) Mac 局域网 IP 或主机名（例如 192.168.x.x 或 MacBook.local）" }
        $MAC_HOST = Read-Host $promptMac
        if ([string]::IsNullOrWhiteSpace($MAC_HOST)) { $MAC_HOST = $defaultMacHost }
        $MAC_HOST = $MAC_HOST.Trim()
        if (Test-HostOrIp $MAC_HOST) { break }
        Write-Host "[WARN] 请输入合法的 IPv4 地址或主机名（如 192.168.1.10 或 mymac.local）。" -ForegroundColor Yellow
    }

    while ($true) {
        $WIN_NAME = Read-Host "2) 本机名称（直接回车默认 $defaultWinName，须与 Mac 端一致，仅限字母/数字/._-）"
        if ([string]::IsNullOrWhiteSpace($WIN_NAME)) { $WIN_NAME = $defaultWinName }
        $WIN_NAME = $WIN_NAME.Trim()
        if (Test-ComputerName $WIN_NAME) { break }
        Write-Host "[WARN] 名称不合法：必须以字母或数字开头，仅允许 A-Z a-z 0-9 . _ -（最多 63 字符）。" -ForegroundColor Yellow
    }

    Write-Host ""
    Write-Host "3) Mac 插在显示器的哪个视频口？（用于 Win -> Mac 切屏）"
    Write-Host "   [1] HDMI 1  (17)"
    Write-Host "   [2] HDMI 2  (18)"
    Write-Host "   [3] USB-C   (27)"
    Write-Host "   [4] DP 1    (15)"
    Write-Host "   [5] DP 2    (16)"
    Write-Host "   [6] 手动输入自定义编号"
    $choice = Read-Host "请选择 [1-6，直接回车保留默认 $defaultMacDdc]"
    switch ($choice.Trim()) {
        ""  { $MAC_DDC = $defaultMacDdc }
        "1" { $MAC_DDC = "17" }
        "2" { $MAC_DDC = "18" }
        "3" { $MAC_DDC = "27" }
        "4" { $MAC_DDC = "15" }
        "5" { $MAC_DDC = "16" }
        "6" {
            while ($true) {
                $MAC_DDC = Read-Host "请输入 Mac 接口的 VCP 60 编号 (1-255，默认 $defaultMacDdc)"
                if ([string]::IsNullOrWhiteSpace($MAC_DDC)) { $MAC_DDC = $defaultMacDdc }
                $MAC_DDC = $MAC_DDC.Trim()
                if (Test-VcpValue $MAC_DDC) { break }
                Write-Host "[WARN] VCP 60 编号必须是 1-255 的整数。" -ForegroundColor Yellow
            }
        }
        default { $MAC_DDC = $defaultMacDdc }
    }
    if (-not (Test-VcpValue $MAC_DDC)) { throw "MAC_DDC 不合法: $MAC_DDC" }

    $LOG_PORT = if (Test-PortValue $defaultLogPort) { [int]$defaultLogPort } else { 24899 }
    $LOG_TOKEN = $defaultLogToken
    if ([string]::IsNullOrWhiteSpace($LOG_TOKEN)) {
        $LOG_TOKEN = (Read-Host "4) Mac 日志服务随机 Token（可在 Mac 端 setup-mac.sh 输出中看到，留空则跳过日志上传）").Trim()
    }

    $MAC_TLS_FP = $defaultTlsFp
    if ([string]::IsNullOrWhiteSpace($MAC_TLS_FP)) {
        while ($true) {
            $MAC_TLS_FP = (Read-Host "5) [推荐] Mac Deskflow TLS 指纹 v2:sha256:...（预写入信任库防 Service 弹窗不可见，直接回车跳过）").Trim().ToLower()
            if (Test-TlsFingerprint $MAC_TLS_FP) { break }
            Write-Host "[WARN] TLS 指纹格式应为 v2:sha256:<64位小写十六进制>，或直接回车跳过。" -ForegroundColor Yellow
        }
    } elseif (-not (Test-TlsFingerprint $MAC_TLS_FP)) {
        Log-Warn "引导文件中的 TLS 指纹格式异常，已忽略: $MAC_TLS_FP"
        $MAC_TLS_FP = ""
    } else {
        Log-Ok "已自动载入 Mac TLS 证书指纹（将预写入信任库，免 Service 弹窗卡配对）。"
    }
}

# 3. 实测 Mac 端 TCP 24800 与日志端口连通性（若 IP 不可达且有 .local 主机名则自动尝试切换）
Write-Host ""
Log-Info "正在检测 Mac 服务端连通性 ($MAC_HOST)..."
if (Test-TcpOpen -TargetHost $MAC_HOST -TargetPort 24800) {
    Log-Ok "TCP ${MAC_HOST}:24800 连通正常"
} elseif (-not [string]::IsNullOrWhiteSpace($defaultMacMdns) -and $defaultMacMdns -ne $MAC_HOST -and (Test-TcpOpen -TargetHost $defaultMacMdns -TargetPort 24800)) {
    Log-Warn "IP ${MAC_HOST}:24800 暂不可达，但 mDNS 主机名 ${defaultMacMdns}:24800 连通！将自动改用 $defaultMacMdns"
    $MAC_HOST = $defaultMacMdns
} else {
    Log-Warn "当前未能连上 ${MAC_HOST}:24800（请确认 Mac 端 Deskflow 已启动且在同一局域网；将继续完成部署）"
}

if (Test-TcpOpen -TargetHost $MAC_HOST -TargetPort $LOG_PORT) {
    Log-Ok "Mac 日志服务 ${MAC_HOST}:${LOG_PORT} 连通正常"
} else {
    Log-Warn "Mac 日志服务 ${MAC_HOST}:${LOG_PORT} 当前不可达（请确认 Mac 端已执行 setup-mac.sh v3 启动 launchd 服务）"
}

if ($DryRun) {
    Log-Info "[DRY-RUN] 计划安装目录: $KVM_BIN (严格管理员 ACL)"
    Log-Info "[DRY-RUN] 计划唯一配置源: $SYS_CONF (备份并清理 $USER_CONF 与 $SYSTEMPROF_CONF)"
    Log-Info "[DRY-RUN] 计划参数: MacHost=$MAC_HOST, WinName=$WIN_NAME, MacDDC=$MAC_DDC, LogPort=$LOG_PORT, HasTlsFp=$([bool]$MAC_TLS_FP)"
    exit 0
}

# 4. 准备受严格 ACL 保护的 C:\ProgramData\MacWinKVM\bin 并下载校验 ControlMyMonitor
New-Item -ItemType Directory -Force -Path $KVM_ROOT, $KVM_BIN, $KVM_BACKUP | Out-Null
Set-AdminOnlyAcl -TargetPath $KVM_ROOT -UsersCanExecute $true

if (-not (Test-Path $CMM_EXE)) {
    Log-Info "正在下载 ControlMyMonitor（约 75KB）..."
    $zipPath = Join-Path $env:TEMP ("controlmymonitor-" + $PID + ".zip")
    $extractTmp = Join-Path $env:TEMP ("cmm-extract-" + $PID)
    try {
        Invoke-WebRequest -Uri $CMM_ZIP_URL -OutFile $zipPath -UseBasicParsing
        if (Test-Path $extractTmp) { Remove-Item $extractTmp -Recurse -Force }
        Expand-Archive -Path $zipPath -DestinationPath $extractTmp -Force
        $tmpExe = Join-Path $extractTmp "ControlMyMonitor.exe"
        if (-not (Test-Path $tmpExe)) {
            throw "压缩包中未找到 ControlMyMonitor.exe"
        }

        # 校验 PE 魔数与版本信息
        $headBytes = [System.IO.File]::ReadAllBytes($tmpExe)
        if ($headBytes.Length -lt 1024 -or $headBytes[0] -ne 0x4D -or $headBytes[1] -ne 0x5A) {
            throw "ControlMyMonitor.exe 不是有效的 Windows PE 可执行文件"
        }
        $verInfo = (Get-Item $tmpExe).VersionInfo
        if ($verInfo.ProductName -notmatch "ControlMyMonitor") {
            throw "文件版本信息校验失败（ProductName=$($verInfo.ProductName)）"
        }

        $actualCmmSha = (Get-FileHash -Path $tmpExe -Algorithm SHA256).Hash.ToLower()
        if ($actualCmmSha -ne $CMM_EXE_SHA256) {
            if ($AllowNewerCmm) {
                Log-Warn "ControlMyMonitor.exe 版本可能已上游更新（Version=$($verInfo.FileVersion), SHA256=$actualCmmSha），因指定 -AllowNewerCmm 继续安装。"
            } else {
                Write-Host "[WARN] ControlMyMonitor.exe SHA-256 与预期 v1.43 不一致（可能 NirSoft 发布了新版）。" -ForegroundColor Yellow
                Write-Host "       期望: $CMM_EXE_SHA256"
                Write-Host "       实际: $actualCmmSha (Version=$($verInfo.FileVersion), Company=$($verInfo.CompanyName))"
                $confirmNew = Read-Host "是否信任并继续安装该版本？输入 YES 确认，其他任意键中止"
                if ($confirmNew.Trim() -ne "YES") {
                    throw "用户中止：ControlMyMonitor.exe 哈希未通过确认。"
                }
            }
        } else {
            Log-Ok "ControlMyMonitor.exe v1.43 SHA-256 完整性校验通过。"
        }

        Copy-Item -Path $tmpExe -Destination $CMM_EXE -Force
    } finally {
        Remove-Item $zipPath -Force -ErrorAction SilentlyContinue
        Remove-Item $extractTmp -Recurse -Force -ErrorAction SilentlyContinue
    }
    Log-Ok "ControlMyMonitor 已安装到受保护目录: $CMM_EXE"
} else {
    Log-Ok "已存在 $CMM_EXE，跳过下载。"
}

# 5. 使用 /smonitors + /GetValue 准确识别目标显示器与当前 VCP 60（不再硬匹配 CSV ^60,）
$MONITOR_TARGET = "Primary"
try {
    $monTxt = Join-Path $env:TEMP ("cmm_monitors_" + $PID + ".txt")
    [void](Invoke-HiddenExe -FilePath $CMM_EXE -Arguments "/smonitors `"$monTxt`"")
    $monitors = @()
    if (Test-Path $monTxt) {
        $rawMon = Get-Content $monTxt -Raw -ErrorAction SilentlyContinue
        Remove-Item $monTxt -Force -ErrorAction SilentlyContinue
        $blocks = $rawMon -split "(\r?\n){2,}" | Where-Object { $_ -match "Monitor Device Name|Short Monitor ID" }
        foreach ($b in $blocks) {
            $mName  = if ($b -match 'Monitor Name\s*:\s*"?([^"\r\n]+)"?') { $Matches[1].Trim() } else { "" }
            $mShort = if ($b -match 'Short Monitor ID\s*:\s*"?([^"\r\n]+)"?') { $Matches[1].Trim() } else { "" }
            $mDev   = if ($b -match 'Monitor Device Name\s*:\s*"?([^"\r\n]+)"?') { $Matches[1].Trim() } else { "" }
            $mSer   = if ($b -match 'Serial Number\s*:\s*"?([^"\r\n]+)"?') { $Matches[1].Trim() } else { "" }
            if ($mShort -or $mDev) {
                $monitors += [PSCustomObject]@{
                    Name    = $mName
                    ShortId = $mShort
                    Device  = $mDev
                    Serial  = $mSer
                }
            }
        }
    }

    if ($monitors.Count -eq 1) {
        if ($monitors[0].ShortId) { $MONITOR_TARGET = $monitors[0].ShortId }
        Log-Ok "识别到单显示器: Name=$($monitors[0].Name) Serial=$($monitors[0].Serial) Target=$MONITOR_TARGET"
    } elseif ($monitors.Count -gt 1) {
        if ($NonInteractive) {
            if (-not [string]::IsNullOrWhiteSpace($savedMonitor)) {
                $MONITOR_TARGET = $savedMonitor
            } else {
                $MONITOR_TARGET = if ($monitors[0].ShortId) { $monitors[0].ShortId } else { $monitors[0].Device }
            }
            Log-Ok "静默模式沿用多屏目标显示器: $MONITOR_TARGET"
        } else {
            Write-Host "`n检测到多台显示器，请选择要切换信号源的目标显示器：" -ForegroundColor Cyan
            for ($i = 0; $i -lt $monitors.Count; $i++) {
                $m = $monitors[$i]
                Write-Host "   [$($i + 1)] $($m.Name) | Serial=$($m.Serial) | ID=$($m.ShortId) | Dev=$($m.Device)"
            }
            Write-Host "   [0] 使用 Primary（默认主屏）"
            $mChoice = Read-Host "请选择 [0-$($monitors.Count)，默认 1]"
            if ([string]::IsNullOrWhiteSpace($mChoice)) { $mChoice = "1" }
            if ($mChoice -match '^[0-9]+$') {
                $idx = [int]$mChoice
                if ($idx -ge 1 -and $idx -le $monitors.Count) {
                    $picked = $monitors[$idx - 1]
                    $MONITOR_TARGET = if ($picked.ShortId) { $picked.ShortId } else { $picked.Device }
                }
            }
            Log-Ok "已锁定多屏目标显示器: $MONITOR_TARGET"
        }
    } else {
        Log-Info "未解析到多显示器列表，将使用 Primary。"
    }

    $curVcp = Invoke-HiddenExe -FilePath $CMM_EXE -Arguments "/GetValue `"$MONITOR_TARGET`" 60"
    if ($curVcp -gt 0) {
        $low = $curVcp -band 255
        Log-Ok "当前显示器 VCP 60 实时读数: raw=$curVcp (lowByte=$low)"
        if ($low -ne [int]$MAC_DDC) { $defaultWinDdc = [string]$low }
    } else {
        Log-Warn "ControlMyMonitor /GetValue 返回 0（请确保显示器 OSD 已开启 DDC/CI，继续部署）"
    }
} catch {
    Log-Warn "探测显示器列表或 VCP 60 时发生异常（将回退 Primary 继续）: $($_.Exception.Message)"
}

# 6. 停止旧 Deskflow 进程与服务；若未安装官方 MSI 则下载 + SHA-256 + 签名 + ExitCode 校验安装
Write-Host ""
Log-Info "正在停止现有 Deskflow 服务与进程..."
$svcExisting = Get-Service -Name "Deskflow" -ErrorAction SilentlyContinue
if ($svcExisting -and $svcExisting.Status -ne "Stopped") {
    try {
        Stop-Service -Name "Deskflow" -Force -ErrorAction Stop
    } catch {
        Log-Warn "停止 Deskflow 服务返回告警: $($_.Exception.Message)"
    }
}
Get-Process -Name "deskflow", "deskflow-core", "deskflow-daemon" -ErrorAction SilentlyContinue |
    ForEach-Object {
        try { Stop-Process -Id $_.Id -Force -ErrorAction Stop } catch {}
    }
Start-Sleep -Seconds 1

$existingDfDir = Get-DeskflowInstallDir
$msiInstalledExe = if ($existingDfDir) { Join-Path $existingDfDir "deskflow.exe" } else { $null }

if (-not $svcExisting -or -not $msiInstalledExe) {
    Log-Info "正在下载 Deskflow v$DESKFLOW_VER 官方 MSI..."
    $msiPath = Join-Path $env:TEMP ("deskflow-$DESKFLOW_VER-" + $PID + ".msi")
    $msiLog  = Join-Path $env:TEMP ("deskflow-install-" + $PID + ".log")
    try {
        Invoke-WebRequest -Uri $DESKFLOW_MSI_URL -OutFile $msiPath -UseBasicParsing
        $actualSha = (Get-FileHash -Path $msiPath -Algorithm SHA256).Hash.ToLower()
        if ($actualSha -ne $DESKFLOW_MSI_SHA256) {
            throw "Deskflow MSI SHA-256 校验失败！期望: $DESKFLOW_MSI_SHA256，实际: $actualSha"
        }
        Log-Ok "Deskflow v$DESKFLOW_VER MSI SHA-256 校验通过。"

        $sig = Get-AuthenticodeSignature -FilePath $msiPath
        if ($sig.Status -eq "Valid") {
            Log-Ok "Deskflow MSI Authenticode 签名有效 ($($sig.SignerCertificate.Subject))"
        } else {
            Log-Warn "Deskflow MSI Authenticode 状态为 $($sig.Status)（但官方 Release SHA-256 已匹配，继续安装）"
        }

        Log-Info "正在静默安装 Deskflow MSI（含提权服务）..."
        $msiExit = Invoke-HiddenExe -FilePath "msiexec.exe" -Arguments "/i `"$msiPath`" /passive /norestart /l*v `"$msiLog`"" -NoWindow $false
        if ($msiExit -ne 0 -and $msiExit -ne 3010) {
            throw "Deskflow MSI 安装失败，ExitCode=$msiExit，详见日志: $msiLog"
        }
        if ($msiExit -eq 3010) {
            Log-Warn "Deskflow MSI 安装成功但提示需要重启生效 (ExitCode=3010)"
        } else {
            Log-Ok "Deskflow v$DESKFLOW_VER 官方 MSI 安装成功 (ExitCode=0)。"
        }
    } finally {
        Remove-Item $msiPath -Force -ErrorAction SilentlyContinue
    }

    # 停一下刚装好自动拉起的服务，待唯一配置写入后再启动
    $svcAfter = Get-Service -Name "Deskflow" -ErrorAction SilentlyContinue
    if ($svcAfter -and $svcAfter.Status -ne "Stopped") {
        Stop-Service -Name "Deskflow" -Force -ErrorAction SilentlyContinue
    }
    Get-Process -Name "deskflow", "deskflow-core", "deskflow-daemon" -ErrorAction SilentlyContinue |
        Stop-Process -Force -ErrorAction SilentlyContinue
    Start-Sleep -Seconds 1
} else {
    Log-Ok "已安装 Deskflow 官方服务版 ($msiInstalledExe)，跳过重装。"
}

# 7. 部署独立模板文件与配置文件到受严格 ACL 保护的 C:\ProgramData\MacWinKVM\bin
Copy-Item -Path $TPL_VBS     -Destination $SWITCH_VBS  -Force
Copy-Item -Path $TPL_SHIPPER -Destination $SHIPPER_PS1 -Force
Copy-Item -Path $TPL_UPDATER -Destination $UPDATER_PS1 -Force

# 校验部署后的 PowerShell 模板语法无误
foreach ($psCheck in @($SHIPPER_PS1, $UPDATER_PS1)) {
    $parseTokens = $null
    $parseErrors = $null
    [void][System.Management.Automation.Language.Parser]::ParseFile($psCheck, [ref]$parseTokens, [ref]$parseErrors)
    if ($parseErrors -and $parseErrors.Count -gt 0) {
        throw "$(Split-Path $psCheck -Leaf) 语法校验失败: $($parseErrors[0].Message)"
    }
}
Log-Ok "独立模板已部署并通过 PowerShell 语法校验。"

# 同步当前脚本快照到 C:\ProgramData\MacWinKVM\bundle\ 作为后续热更新的 SHA-256 基线
$bundleTplDir = Join-Path $KVM_BUNDLE "win-templates"
New-Item -ItemType Directory -Force -Path $KVM_BUNDLE, $bundleTplDir | Out-Null
$curSrcNorm = [System.IO.Path]::GetFullPath($PSScriptRoot).TrimEnd('\')
$bundleNorm = [System.IO.Path]::GetFullPath($KVM_BUNDLE).TrimEnd('\')
if ($curSrcNorm -ne $bundleNorm) {
    Copy-Item -Path $PSCommandPath -Destination (Join-Path $KVM_BUNDLE "setup-win.ps1") -Force
    Copy-Item -Path $TPL_VBS       -Destination (Join-Path $bundleTplDir "switch-to-mac.vbs") -Force
    Copy-Item -Path $TPL_SHIPPER   -Destination (Join-Path $bundleTplDir "send-logs-to-mac.ps1") -Force
    Copy-Item -Path $TPL_UPDATER   -Destination (Join-Path $bundleTplDir "update-from-mac.ps1") -Force
    if (Test-Path $BOOTSTRAP_FILE) {
        Copy-Item -Path $BOOTSTRAP_FILE -Destination (Join-Path $KVM_BUNDLE "win-bootstrap.json") -Force
    }
    Set-AdminOnlyAcl -TargetPath $KVM_BUNDLE -UsersCanExecute $true
}

$utf8NoBom = New-Object System.Text.UTF8Encoding($false)
$iniText = @(
    "# MacWinKVM v3 Windows Switch Config (managed by setup-win.ps1)"
    "cmm_exe=$CMM_EXE"
    "monitor_target=$MONITOR_TARGET"
    "mac_ddc=$MAC_DDC"
    "win_ddc=$defaultWinDdc"
) -join "`r`n"
[System.IO.File]::WriteAllText($KVM_INI, $iniText + "`r`n", $utf8NoBom)

$jsonObj = [ordered]@{
    schema_version  = 3
    updated_at      = (Get-Date).ToString("yyyy-MM-ddTHH:mm:ssK")
    mac_host        = $MAC_HOST
    mac_hostname    = $defaultMacMdns
    win_name        = $WIN_NAME
    mac_ddc         = [int]$MAC_DDC
    win_ddc         = [int]$defaultWinDdc
    monitor_target  = $MONITOR_TARGET
    cmm_exe         = $CMM_EXE
    switch_script   = $SWITCH_VBS
    log_port        = [int]$LOG_PORT
    log_token       = $LOG_TOKEN
    deskflow_conf   = $SYS_CONF
}
[System.IO.File]::WriteAllText($KVM_JSON, ($jsonObj | ConvertTo-Json -Depth 4) + "`r`n", $utf8NoBom)

# 再次加固 C:\ProgramData\MacWinKVM\bin ACL（普通用户仅读/执行，杜绝提权篡改）
Set-AdminOnlyAcl -TargetPath $KVM_BIN -UsersCanExecute $true
Log-Ok "已加固 $KVM_BIN 目录 ACL（仅 SYSTEM/Administrators 可写，Users 仅读执行）。"

# 8. 建立唯一真实配置源 C:\ProgramData\Deskflow\Deskflow.conf，清理重复配置路径（P0 #3）
New-Item -ItemType Directory -Force -Path $SYS_CONF_DIR, $SYS_TLS_DIR | Out-Null

# 备份当前系统配置，并备份 + 移除会遮蔽系统配置的 %APPDATA% / systemprofile / portable 配置
Backup-AndOptionRemove -SourcePath $SYS_CONF -RemoveOriginal $false
Backup-AndOptionRemove -SourcePath $USER_CONF -RemoveOriginal $true
Backup-AndOptionRemove -SourcePath $SYSTEMPROF_CONF -RemoveOriginal $true

$dfInstallDir = Get-DeskflowInstallDir
if ($dfInstallDir) {
    $portableConf = Join-Path $dfInstallDir "settings\Deskflow.conf"
    if (Test-Path $portableConf) {
        Backup-AndOptionRemove -SourcePath $portableConf -RemoveOriginal $true
    }
}

# 注意：Qt QSettings::IniFormat 中 \\ 会被解码为单个 \；且路径无空格，彻底避免引号被 IniFormat 吞掉空格的问题
$EXIT_CMD_INI = 'C:\\Windows\\System32\\wscript.exe //B //NoLogo C:\\ProgramData\\MacWinKVM\\bin\\switch-to-mac.vbs'

$confContent = @"
[client]
remoteHost=$MAC_HOST

[core]
computerName=$WIN_NAME
coreMode=1
enableExitCommand=true
exitCommand=$EXIT_CMD_INI
port=24800
processMode=0

[daemon]
configFile=C:/ProgramData/Deskflow/Deskflow.conf
elevate=true
logFile=C:/ProgramData/Deskflow/deskflow-daemon.log
logLevel=Info

[gui]
autoHide=true
closeToTray=true
startCoreWithGui=true

[log]
file=C:/ProgramData/Deskflow/deskflow.log
level=Info
toFile=true
"@

[System.IO.File]::WriteAllText($SYS_CONF, $confContent + "`r`n", $utf8NoBom)
# 仅允许 SYSTEM/Administrators 修改 Deskflow.conf（防止普通用户篡改 exitCommand），普通用户可读
Set-AdminOnlyAcl -TargetPath $SYS_CONF -UsersCanExecute $false
Log-Ok "已写入唯一真实配置源 $SYS_CONF（已启用 daemon/configFile + elevate=true + 只读保护）。"

# 9. 预写入 Mac TLS 指纹到 C:\ProgramData\Deskflow\tls\trusted-servers（解决 Service 模式看不到 TLS 弹窗）
if (-not [string]::IsNullOrWhiteSpace($MAC_TLS_FP)) {
    $existingLines = @()
    if (Test-Path $TRUSTED_SRV) {
        $existingLines = @(Get-Content $TRUSTED_SRV -ErrorAction SilentlyContinue | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    }
    if ($existingLines -notcontains $MAC_TLS_FP) {
        $existingLines += $MAC_TLS_FP
        [System.IO.File]::WriteAllText($TRUSTED_SRV, ($existingLines -join "`n") + "`n", $utf8NoBom)
        Log-Ok "已将 Mac TLS 指纹预写入 $TRUSTED_SRV（无需等待 Service TLS 弹窗）。"
    } else {
        Log-Ok "Mac TLS 指纹已存在于 $TRUSTED_SRV。"
    }
} else {
    Log-Warn "未提供 Mac TLS 指纹：若 Service 模式下看不到 TLS 信任弹窗，请把 Mac 的 win-bootstrap.json 拷到本目录后重跑脚本。"
}

# 10. 配置 Windows 防火墙放行（不再静默吞错）
if ($dfInstallDir) {
    foreach ($bin in @("deskflow.exe", "deskflow-core.exe", "deskflow-daemon.exe")) {
        $full = Join-Path $dfInstallDir $bin
        if (Test-Path $full) {
            $ruleName = "MacWinKVM-$bin"
            try {
                if (-not (Get-NetFirewallRule -DisplayName $ruleName -ErrorAction SilentlyContinue)) {
                    New-NetFirewallRule -DisplayName $ruleName -Direction Inbound -Program $full -Action Allow -Profile Private,Domain -ErrorAction Stop | Out-Null
                    Log-Ok "已添加防火墙放行规则: $ruleName"
                }
            } catch {
                Log-Warn "添加防火墙规则失败 ($ruleName): $($_.Exception.Message)"
            }
        }
    }
} else {
    Log-Warn "未找到 Deskflow 安装目录，跳过防火墙规则配置。"
}

# 11. 创建桌面工具入口：【一键热更新-KVM.bat】、【一键上报日志到Mac.bat】与【切回Mac屏幕.lnk (Ctrl+Alt+M)】
$desktopDir = [Environment]::GetFolderPath("Desktop")
try {
    $updaterBat = Join-Path $desktopDir "一键热更新-KVM.bat"
    $updBatBody = "@echo off`r`nchcp 65001 >nul`r`npowershell -NoProfile -ExecutionPolicy Bypass -File `"$UPDATER_PS1`" %*`r`npause`r`n"
    [System.IO.File]::WriteAllText($updaterBat, $updBatBody, $utf8NoBom)
    Log-Ok "已在桌面生成: $updaterBat（后续更新只需双击，不再需要拷贝文件夹）"
} catch {
    Log-Warn "生成桌面热更新入口失败: $($_.Exception.Message)"
}

try {
    $shipperBat = Join-Path $desktopDir "一键上报日志到Mac.bat"
    $batBody = "@echo off`r`nchcp 65001 >nul`r`npowershell -NoProfile -ExecutionPolicy Bypass -File `"$SHIPPER_PS1`"`r`npause`r`n"
    [System.IO.File]::WriteAllText($shipperBat, $batBody, $utf8NoBom)
    Log-Ok "已在桌面生成: $shipperBat"
} catch {
    Log-Warn "生成桌面日志上报入口失败: $($_.Exception.Message)"
}

try {
    $lnkPath = Join-Path $desktopDir "切回Mac屏幕.lnk"
    $wsh = New-Object -ComObject WScript.Shell
    $sc = $wsh.CreateShortcut($lnkPath)
    $sc.TargetPath  = "$env:SystemRoot\System32\wscript.exe"
    $sc.Arguments   = "//B //NoLogo `"$SWITCH_VBS`""
    $sc.Hotkey      = "CTRL+ALT+M"
    $sc.Description = "通过 DDC/CI 将目标显示器切换回 Mac 信号源（带回读校验与日志）"
    $sc.Save()
    Log-Ok "已在桌面创建兜底快捷键: 切回Mac屏幕.lnk (Ctrl+Alt+M)"
} catch {
    Log-Warn "创建桌面切屏快捷方式失败: $($_.Exception.Message)"
}

# 12. 配置开机自启 + 故障自恢复，启动 Deskflow 系统提权服务与 GUI，并实测核验
$svc = Get-Service -Name "Deskflow" -ErrorAction SilentlyContinue
if (-not $svc) {
    Log-Fail "安装后仍未找到 Deskflow 系统服务！"
} else {
    try {
        Set-Service -Name "Deskflow" -StartupType Automatic
        # 配置服务异常退出自动拉起（5s / 5s / 10s）
        $scOut = & sc.exe failure Deskflow reset= 86400 actions= restart/5000/restart/5000/restart/10000 2>&1
        if ($LASTEXITCODE -eq 0) {
            Log-Ok "已配置 Deskflow 服务开机自启 (Automatic) 及异常自动重启恢复。"
        } else {
            Log-Warn "设置服务失败恢复策略返回告警: $($scOut -join ' ')"
        }
        Start-Service -Name "Deskflow"
        Start-Sleep -Seconds 2
        $svcWmi = Get-CimInstance Win32_Service -Filter "Name='Deskflow'"
        if ($svcWmi.State -eq "Running") {
            Log-Ok "Deskflow 服务已启动: State=$($svcWmi.State) | StartMode=$($svcWmi.StartMode) | Account=$($svcWmi.StartName) | Path=$($svcWmi.PathName)"
        } else {
            Log-Fail "Deskflow 服务启动后状态异常: $($svcWmi.State)"
        }
    } catch {
        Log-Fail "启动 Deskflow 服务失败: $($_.Exception.Message)"
    }
}

$dfInstallDirNow = Get-DeskflowInstallDir
$dfExe = if ($dfInstallDirNow) { Join-Path $dfInstallDirNow "deskflow.exe" } else { $null }
if ($dfExe -and (Test-Path $dfExe)) {
    # 注册当前用户登录自启（结合 Deskflow.conf 中 autoHide=true 静默启动到系统托盘）
    try {
        $runKey = "HKCU:\Software\Microsoft\Windows\CurrentVersion\Run"
        if (-not (Test-Path $runKey)) { New-Item -Path $runKey -Force | Out-Null }
        Set-ItemProperty -Path $runKey -Name "Deskflow" -Value "`"$dfExe`"" -Type String -ErrorAction Stop
        Log-Ok "已注册 Deskflow GUI 登录静默自启: $runKey\Deskflow -> `"$dfExe`""
    } catch {
        Log-Warn "注册 Deskflow GUI 登录自启失败: $($_.Exception.Message)"
    }
    Start-Process -FilePath $dfExe
    Log-Ok "已启动 Deskflow GUI: $dfExe"
} else {
    Log-Fail "未找到 deskflow.exe，无法启动或注册 GUI 开机自启"
}

Start-Sleep -Seconds 3

# 核验实际运行的 deskflow-core.exe 配置源、SessionId 与运行账户
$coreProcs = @(Get-CimInstance Win32_Process -Filter "Name='deskflow-core.exe'" -ErrorAction SilentlyContinue)
if ($coreProcs.Count -gt 0) {
    foreach ($cp in $coreProcs) {
        $ownStr = "?"
        try {
            $o = Invoke-CimMethod -InputObject $cp -MethodName GetOwner -ErrorAction SilentlyContinue
            if ($o -and $o.User) { $ownStr = "$($o.Domain)\$($o.User)" }
        } catch {}
        Log-Ok "核心进程校验: PID=$($cp.ProcessId) Session=$($cp.SessionId) Owner=$ownStr Cmd=$($cp.CommandLine)"
        if ($cp.CommandLine -notmatch "ProgramData[/\\]Deskflow[/\\]Deskflow\.conf") {
            Log-Warn "核心进程未使用 C:\ProgramData\Deskflow\Deskflow.conf，请查看日志确认原因！"
        }
    }
} else {
    Log-Warn "3 秒内未检测到 deskflow-core.exe，请查看 C:\ProgramData\Deskflow\deskflow-daemon.log"
}

# 检查连接/TLS 状态摘要
$dfLogFile = "C:\ProgramData\Deskflow\deskflow.log"
if (Test-Path $dfLogFile) {
    $tailLines = @(Get-Content $dfLogFile -Tail 25 -ErrorAction SilentlyContinue)
    $tailStr = $tailLines -join "`n"
    if ($tailStr -match "connected to server") {
        Log-Ok "Deskflow 客户端日志显示：已成功连接到 Mac 服务端！"
    } elseif ($tailStr -match "fingerprint|untrusted|certificate") {
        Log-Warn "Deskflow 日志提示等待 TLS 证书信任：请在 Mac/Win 弹窗点击【信任 / Accept】。"
    } elseif ($tailStr -match "Timed out|failed to connect") {
        Log-Warn "Deskflow 日志显示连接 Mac 超时（请确认 Mac 端 Deskflow 在运行且 IP/主机名 $MAC_HOST 正确）。"
    }
}

# 13. 尝试向 Mac 上报首次部署诊断快照（明确反馈成功或失败原因，绝不静默吞错）
if (-not [string]::IsNullOrWhiteSpace($LOG_TOKEN)) {
    Log-Info "正在向 Mac 日志服务上报首次部署诊断快照..."
    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $SHIPPER_PS1
    if ($LASTEXITCODE -eq 0) {
        Log-Ok "首次部署诊断快照已成功送达 Mac。"
    } else {
        Log-Warn "首次诊断快照上报失败（已保存桌面离线报告 win-kvm-diag.txt，不影响 KVM 主功能）。"
    }
} else {
    Log-Warn "未配置日志 Token，跳过自动上报。"
}

# 14. 汇总输出
Write-Host ""
Write-Host "=========================================================" -ForegroundColor Cyan
if ($script:FailList.Count -eq 0) {
    Write-Host "  Windows 端部署完成！成功: $($script:OkList.Count) | 警告: $($script:WarnList.Count) | 失败: 0" -ForegroundColor Green
} else {
    Write-Host "  Windows 端部署结束，但存在阻断错误！成功: $($script:OkList.Count) | 警告: $($script:WarnList.Count) | 失败: $($script:FailList.Count)" -ForegroundColor Red
}
Write-Host "=========================================================" -ForegroundColor Cyan
if ($script:WarnList.Count -gt 0) {
    Write-Host "警告摘要：" -ForegroundColor Yellow
    foreach ($w in $script:WarnList) { Write-Host "  • $w" -ForegroundColor Yellow }
}
if ($script:FailList.Count -gt 0) {
    Write-Host "失败摘要：" -ForegroundColor Red
    foreach ($f in $script:FailList) { Write-Host "  • $f" -ForegroundColor Red }
}
Write-Host ""
Write-Host "日常操作与自启说明：" -ForegroundColor Cyan
Write-Host "  • 开机自启   : Deskflow 服务（锁屏即生效）与托盘 GUI 已设为自动启动；ControlMyMonitor 为按需后台调用，无需手动打开"
Write-Host "  • Mac -> Win : 在 Mac 键盘按 Control + Option + 2"
Write-Host "  • Win -> Mac : 在 Mac 键盘按 Control + Option + 1（兜底：Win 桌面快捷方式 Ctrl+Alt+M）"
Write-Host "  • 拔掉 Win 鼠标无指针：Win 设置 -> 辅助功能 -> 鼠标 -> 开启【鼠标键】"
Write-Host "  • 后续热更新 : 双击桌面【一键热更新-KVM.bat】（直接经局域网从 Mac 拉取并校验最新脚本，免再拷贝文件夹）"
Write-Host "  • 随时排障上报：双击桌面【一键上报日志到Mac.bat】"
Write-Host "  • 只读自检：powershell -NoProfile -ExecutionPolicy Bypass -File `"$PSCommandPath`" -Check"
Write-Host ""
if (-not $NonInteractive) { pause }
if ($script:FailList.Count -gt 0) { exit 1 } else { exit 0 }
