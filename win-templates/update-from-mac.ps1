#Requires -Version 5.1
<#
Mac + Windows 单屏软 KVM 局域网热更新工具（Windows 端 v3）
功能：
  1. 免拷贝文件夹：直接通过局域网从 Mac 端已运行的 launchd 服务 (端口 24899，随机 Token 鉴权) 拉取最新脚本与引导配置
  2. 全量 SHA-256 完整性校验 + PowerShell AST 语法预检，任一文件异常立即中止、不破坏线上配置
  3. 智能分级更新：
     - 仅模板脚本变更（switch-to-mac.vbs / send-logs-to-mac.ps1 / update-from-mac.ps1）：2 秒原地热替换，不重启 Deskflow
     - 核心脚本（setup-win.ps1）或配对信息（win-bootstrap.json）变更：自动以 -NonInteractive 静默重应用最新修复
用法：
  双击桌面【一键热更新-KVM.bat】即可；也支持：
  .\update-from-mac.ps1 -Force      # 强制重新拉取
  .\update-from-mac.ps1 -Full       # 强制重跑完整 setup-win.ps1
#>
param(
    [string]$MacHost = "",
    [int]$Port = 0,
    [string]$Token = "",
    [switch]$Force,
    [switch]$Full,
    [string]$ExpectedUserSid = ""
)

$ErrorActionPreference = "Stop"
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

$KVM_ROOT   = "C:\ProgramData\MacWinKVM"
$KVM_BIN    = Join-Path $KVM_ROOT "bin"
$KVM_BUNDLE = Join-Path $KVM_ROOT "bundle"
$KVM_JSON   = Join-Path $KVM_BIN "kvm-config.json"
$SYS_CONF   = "C:\ProgramData\Deskflow\Deskflow.conf"

function Log-Info { param([string]$m) Write-Host "[INFO] $m" -ForegroundColor Cyan }
function Log-Ok   { param([string]$m) Write-Host "[OK]   $m" -ForegroundColor Green }
function Log-Warn { param([string]$m) Write-Host "[WARN] $m" -ForegroundColor Yellow }
function Log-Fail { param([string]$m) Write-Host "[FAIL] $m" -ForegroundColor Red }

function Set-AdminOnlyAcl {
    param([string]$TargetPath)
    $isDir = Test-Path $TargetPath -PathType Container
    $inherit = if ($isDir) { "(OI)(CI)" } else { "" }
    $out = & icacls.exe $TargetPath /inheritance:r /grant:r "*S-1-5-18:${inherit}F" /grant:r "*S-1-5-32-544:${inherit}F" /grant:r "*S-1-5-32-545:${inherit}RX" 2>&1
    if ($LASTEXITCODE -ne 0) {
        throw "设置 ACL 失败 ($TargetPath): $($out -join ' ')"
    }
}

# 1. 读取连接信息（优先命令行参数，其次本地 kvm-config.json）
$cfg = $null
if (Test-Path $KVM_JSON) {
    try { $cfg = Get-Content $KVM_JSON -Raw -Encoding UTF8 | ConvertFrom-Json } catch {}
}

$fallbackHost = ""
if ([string]::IsNullOrWhiteSpace($MacHost) -and $cfg) {
    if ($cfg.mac_host) { $MacHost = [string]$cfg.mac_host }
    if ($cfg.mac_hostname) { $fallbackHost = [string]$cfg.mac_hostname }
}
if ($Port -le 0 -and $cfg -and $cfg.log_port) { $Port = [int]$cfg.log_port }
if ($Port -le 0) { $Port = 24899 }
if ([string]::IsNullOrWhiteSpace($Token) -and $cfg -and $cfg.log_token) { $Token = [string]$cfg.log_token }

if ([string]::IsNullOrWhiteSpace($MacHost) -or [string]::IsNullOrWhiteSpace($Token)) {
    Log-Fail "缺少 MacHost 或 Token，无法连接 Mac 热更新服务。"
    Log-Info "请在 Mac 上运行 bash setup-mac.sh --win-cmd 获取一键命令。"
    exit 1
}

function Get-ManifestFromHost {
    param([string]$TargetHost)
    $url = "http://${TargetHost}:${Port}/bundle/manifest.json"
    return Invoke-RestMethod -Uri $url -Method Get -Headers @{ "X-KVM-Token" = $Token } -TimeoutSec 6
}

Write-Host ""
Write-Host "=========================================================" -ForegroundColor Cyan
Write-Host "   Mac + Win 单屏软 KVM 局域网一键热更新（v3）           " -ForegroundColor Cyan
Write-Host "=========================================================" -ForegroundColor Cyan

# 2. 拉取 Mac 端最新清单（若 IP 变了自动尝试 .local mDNS 主机名）
$manifest = $null
$activeHost = $MacHost
try {
    Log-Info "正在检查 Mac 端最新版本 (${MacHost}:${Port})..."
    $manifest = Get-ManifestFromHost -TargetHost $MacHost
} catch {
    $firstErr = $_.Exception.Message
    if (-not [string]::IsNullOrWhiteSpace($fallbackHost) -and $fallbackHost -ne $MacHost) {
        Log-Warn "通过 $MacHost 连接失败 ($firstErr)，尝试 mDNS 主机名 $fallbackHost ..."
        try {
            $manifest = Get-ManifestFromHost -TargetHost $fallbackHost
            $activeHost = $fallbackHost
            Log-Ok "已通过 $fallbackHost 连上 Mac 服务端！"
        } catch {
            Log-Fail "无法连接 Mac 热更新服务 ($MacHost / $fallbackHost): $($_.Exception.Message)"
            exit 1
        }
    } else {
        Log-Fail "无法连接 Mac 热更新服务 (${MacHost}:${Port}): $firstErr"
        Log-Info "请确认 Mac 端 launchd 服务 com.macwinkvm.logserver 已运行（Mac 上执行 bash setup-mac.sh --check）。"
        exit 1
    }
}

if (-not $manifest -or -not $manifest.files) {
    Log-Fail "Mac 返回的更新清单格式无效。"
    exit 1
}

# 3. 对比本地缓存 SHA-256，识别变更范围
$changedFiles = New-Object System.Collections.Generic.List[string]
$allFiles = @($manifest.files.PSObject.Properties | ForEach-Object { $_.Name })

foreach ($rel in $allFiles) {
    $expectedSha = ([string]$manifest.files.$rel.sha256).ToLower()
    $localFile = Join-Path $KVM_BUNDLE ($rel -replace '/', '\')
    $localSha = ""
    if (Test-Path $localFile) {
        $localSha = (Get-FileHash -Path $localFile -Algorithm SHA256).Hash.ToLower()
    }
    if ($Force -or ($localSha -ne $expectedSha)) {
        [void]$changedFiles.Add($rel)
    }
}

$isFirstInstall = (-not (Test-Path $SYS_CONF)) -or (-not (Test-Path $KVM_JSON))
if ($changedFiles.Count -eq 0 -and -not $Full -and -not $isFirstInstall) {
    Log-Ok "当前 Windows 端已是最新版本（所有文件 SHA-256 一致），无需更新。"
    exit 0
}

Log-Info "检测到 $($changedFiles.Count) 个文件需要同步: $($changedFiles -join ', ')"

# 4. 校验并申请同用户管理员权限（仅在确实需要写入 ProgramData 时才弹窗提权）
$curIdent = [Security.Principal.WindowsIdentity]::GetCurrent()
$curSid = $curIdent.User.Value
$isAdmin = ([Security.Principal.WindowsPrincipal]$curIdent).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)

if (-not $isAdmin) {
    Log-Info "需要管理员权限写入受保护目录 $KVM_ROOT（请使用同一账号点击【是】）..."
    $argsList = @(
        "-NoProfile", "-ExecutionPolicy", "Bypass",
        "-File", "`"$PSCommandPath`"",
        "-MacHost", "`"$activeHost`"",
        "-Port", "$Port",
        "-Token", "`"$Token`"",
        "-ExpectedUserSid", "`"$curSid`""
    )
    if ($Force) { $argsList += "-Force" }
    if ($Full)  { $argsList += "-Full" }
    $p = Start-Process powershell.exe -Verb RunAs -ArgumentList ($argsList -join " ") -Wait -PassThru
    exit $(if ($null -ne $p.ExitCode) { $p.ExitCode } else { 0 })
}

if ($curSid -eq "S-1-5-18") {
    Log-Fail "禁止在 SYSTEM 会话中执行更新。"
    exit 1
}
if (-not [string]::IsNullOrWhiteSpace($ExpectedUserSid) -and ($curSid -ne $ExpectedUserSid)) {
    Log-Fail "提权前后用户 SID 不一致（原: $ExpectedUserSid，现: $curSid），已中止以防落错用户目录。"
    exit 1
}

# 5. 下载全部清单文件到临时暂存区并逐个校验 SHA-256 与 PS 语法
$stageDir = Join-Path $env:TEMP ("kvm-update-" + $PID + "-" + ([guid]::NewGuid().ToString("N").Substring(0, 6)))
New-Item -ItemType Directory -Force -Path $stageDir | Out-Null

try {
    foreach ($rel in $allFiles) {
        $expectedSha = ([string]$manifest.files.$rel.sha256).ToLower()
        $dstStage = Join-Path $stageDir ($rel -replace '/', '\')
        New-Item -ItemType Directory -Force -Path (Split-Path $dstStage -Parent) | Out-Null

        $dlUrl = "http://${activeHost}:${Port}/bundle/file/$rel"
        Invoke-WebRequest -Uri $dlUrl -OutFile $dstStage -Headers @{ "X-KVM-Token" = $Token } -UseBasicParsing -TimeoutSec 15

        $actualSha = (Get-FileHash -Path $dstStage -Algorithm SHA256).Hash.ToLower()
        if ($actualSha -ne $expectedSha) {
            throw "文件完整性校验失败 ($rel)！期望 SHA-256=$expectedSha，实际=$actualSha"
        }

        if ($rel.EndsWith(".ps1")) {
            $toks = $null; $errs = $null
            [void][System.Management.Automation.Language.Parser]::ParseFile($dstStage, [ref]$toks, [ref]$errs)
            if ($errs -and $errs.Count -gt 0) {
                throw "PowerShell 语法校验失败 ($rel): $($errs[0].Message)"
            }
        }
        Log-Ok "已拉取并校验: $rel (SHA-256 OK)"
    }

    # 6. 同步到本地安全缓存 C:\ProgramData\MacWinKVM\bundle\
    New-Item -ItemType Directory -Force -Path $KVM_ROOT, $KVM_BIN, $KVM_BUNDLE | Out-Null
    foreach ($rel in $allFiles) {
        $src = Join-Path $stageDir ($rel -replace '/', '\')
        $dst = Join-Path $KVM_BUNDLE ($rel -replace '/', '\')
        New-Item -ItemType Directory -Force -Path (Split-Path $dst -Parent) | Out-Null
        Copy-Item -Path $src -Destination $dst -Force
    }
    Set-AdminOnlyAcl -TargetPath $KVM_BUNDLE

    $needsFullApply = $Full -or $isFirstInstall -or ($changedFiles -contains "setup-win.ps1") -or ($changedFiles -contains "win-bootstrap.json")

    if (-not $needsFullApply) {
        # 纯模板变更：2 秒热替换，无需重启 Deskflow
        Log-Info "仅模板脚本有更新，执行无感热替换（不重启 Deskflow）..."
        foreach ($tpl in @("switch-to-mac.vbs", "send-logs-to-mac.ps1", "update-from-mac.ps1")) {
            $srcTpl = Join-Path $KVM_BUNDLE ("win-templates\" + $tpl)
            $dstBin = Join-Path $KVM_BIN $tpl
            if (Test-Path $srcTpl) {
                Copy-Item -Path $srcTpl -Destination $dstBin -Force
            }
        }
        Set-AdminOnlyAcl -TargetPath $KVM_BIN
        Log-Ok "热替换完成！已更新切屏/日志/更新脚本，Deskflow 保持不断连运行。"
        if (-not [string]::IsNullOrWhiteSpace($ExpectedUserSid)) { Write-Host ""; pause }
        exit 0
    }

    # 核心部署脚本或引导配置变更：调用 bundle 中的最新 setup-win.ps1
    $bundleSetup = Join-Path $KVM_BUNDLE "setup-win.ps1"
    if ($isFirstInstall) {
        Log-Info "首次安装：启动交互式部署（已从 Mac 自动预填全部参数，一路回车即可）..."
        & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $bundleSetup -ExpectedUserSid $curSid
        exit $LASTEXITCODE
    } else {
        Log-Info "核心脚本或配置已更新：静默应用最新配置（-NonInteractive，沿用当前显示器与参数）..."
        & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $bundleSetup -NonInteractive -ExpectedUserSid $curSid
        $rc = $LASTEXITCODE
        if (-not [string]::IsNullOrWhiteSpace($ExpectedUserSid)) { Write-Host ""; pause }
        exit $rc
    }
} finally {
    Remove-Item -Path $stageDir -Recurse -Force -ErrorAction SilentlyContinue
}
