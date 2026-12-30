#Requires -Version 5.1
<#
Mac + Windows 单屏软 KVM 远程诊断日志上报工具（Windows 端 v3 独立模板）
- 从 C:\ProgramData\MacWinKVM\bin\kvm-config.json 读取参数（无代码内联注入）
- 检查全部 4 个可能的 Deskflow.conf 路径、Service 账户/命令行、核心进程 SessionId/Owner、TLS 信任库、VCP 60 实时读数与切屏日志
- 上报失败时明确输出错误原因并保存桌面兜底文件，返回非 0 退出码
#>
param(
    [string]$ConfigPath = "C:\ProgramData\MacWinKVM\bin\kvm-config.json",
    [string]$MacHost = "",
    [int]$Port = 0,
    [string]$Token = ""
)

$ErrorActionPreference = "Continue"
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

$cfg = $null
if (Test-Path $ConfigPath) {
    try {
        $cfg = Get-Content $ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json
    } catch {
        Write-Host "[WARN] 读取配置文件失败 ($ConfigPath): $($_.Exception.Message)" -ForegroundColor Yellow
    }
}

if ([string]::IsNullOrWhiteSpace($MacHost) -and $cfg) {
    if ($cfg.mac_host) { $MacHost = [string]$cfg.mac_host }
    elseif ($cfg.mac_ip) { $MacHost = [string]$cfg.mac_ip }
}
if ($Port -le 0 -and $cfg -and $cfg.log_port) {
    $Port = [int]$cfg.log_port
}
if ($Port -le 0) { $Port = 24899 }

if ([string]::IsNullOrWhiteSpace($Token) -and $cfg -and $cfg.log_token) {
    $Token = [string]$cfg.log_token
}

$cmmExe = if ($cfg -and $cfg.cmm_exe) { [string]$cfg.cmm_exe } else { "C:\ProgramData\MacWinKVM\bin\ControlMyMonitor.exe" }
$monitorTarget = if ($cfg -and $cfg.monitor_target) { [string]$cfg.monitor_target } else { "Primary" }

function Test-TcpPort {
    param([string]$TargetHost, [int]$TargetPort, [int]$TimeoutMs = 2500)
    if ([string]::IsNullOrWhiteSpace($TargetHost)) { return "SKIP (no host)" }
    $client = New-Object System.Net.Sockets.TcpClient
    try {
        $iar = $client.BeginConnect($TargetHost, $TargetPort, $null, $null)
        if ($iar.AsyncWaitHandle.WaitOne($TimeoutMs, $false)) {
            $client.EndConnect($iar)
            return "OPEN"
        }
        return "TIMEOUT (${TimeoutMs}ms)"
    } catch {
        return "FAIL ($($_.Exception.Message))"
    } finally {
        $client.Close()
    }
}

$sb = New-Object System.Text.StringBuilder
[void]$sb.AppendLine("========== WINDOWS DIAGNOSTICS ($(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')) ==========")

try {
    $ident = [Security.Principal.WindowsIdentity]::GetCurrent()
    $isAdmin = ([Security.Principal.WindowsPrincipal]$ident).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    [void]$sb.AppendLine("Host: $env:COMPUTERNAME | User: $($ident.Name) | SID: $($ident.User.Value) | Elevated: $isAdmin")
} catch {
    [void]$sb.AppendLine("Host: $env:COMPUTERNAME | User: $env:USERNAME | IdentityErr: $($_.Exception.Message)")
}

[void]$sb.AppendLine("`n--- [Win] IPv4 & Mac TCP Reachability ---")
try {
    $ips = Get-NetIPAddress -AddressFamily IPv4 -ErrorAction Stop |
        Where-Object { $_.IPAddress -notlike "127.*" -and $_.IPAddress -notlike "169.254.*" } |
        ForEach-Object { "$($_.InterfaceAlias): $($_.IPAddress)" }
    [void]$sb.AppendLine(($ips -join "`n"))
} catch {
    [void]$sb.AppendLine("(IPv4 enum error: $($_.Exception.Message))")
}
[void]$sb.AppendLine("TCP ${MacHost}:24800 -> $(Test-TcpPort -TargetHost $MacHost -TargetPort 24800)")
[void]$sb.AppendLine("TCP ${MacHost}:${Port} -> $(Test-TcpPort -TargetHost $MacHost -TargetPort $Port)")

[void]$sb.AppendLine("`n--- [Win] Deskflow Service & Processes ---")
try {
    $svcWmi = Get-CimInstance Win32_Service -Filter "Name='Deskflow'" -ErrorAction SilentlyContinue
    if ($svcWmi) {
        [void]$sb.AppendLine("Service Deskflow: State=$($svcWmi.State) StartMode=$($svcWmi.StartMode) StartName=$($svcWmi.StartName) PathName=$($svcWmi.PathName)")
    } else {
        [void]$sb.AppendLine("Service Deskflow: (not installed)")
    }
    $runVal = (Get-ItemProperty -Path "HKCU:\Software\Microsoft\Windows\CurrentVersion\Run" -Name "Deskflow" -ErrorAction SilentlyContinue).Deskflow
    [void]$sb.AppendLine("HKCU Run\\Deskflow: $(if ($runVal) { $runVal } else { '(not set)' })")
} catch {
    [void]$sb.AppendLine("(service query error: $($_.Exception.Message))")
}

try {
    $procs = Get-CimInstance Win32_Process -Filter "Name LIKE '%deskflow%'" -ErrorAction SilentlyContinue
    if ($procs) {
        foreach ($p in $procs) {
            $ownerStr = "?"
            try {
                $own = Invoke-CimMethod -InputObject $p -MethodName GetOwner -ErrorAction SilentlyContinue
                if ($own -and $own.User) { $ownerStr = "$($own.Domain)\$($own.User)" }
            } catch {}
            [void]$sb.AppendLine("PID=$($p.ProcessId) Session=$($p.SessionId) Owner=$ownerStr Name=$($p.Name) Cmd=$($p.CommandLine)")
        }
    } else {
        [void]$sb.AppendLine("(no deskflow process)")
    }
} catch {
    [void]$sb.AppendLine("(process query error: $($_.Exception.Message))")
}

[void]$sb.AppendLine("`n--- [Win] UAC & MouseKeys ---")
try {
    $uac = Get-ItemProperty "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System" -ErrorAction Stop
    [void]$sb.AppendLine("EnableLUA=$($uac.EnableLUA) ConsentPromptBehaviorAdmin=$($uac.ConsentPromptBehaviorAdmin) PromptOnSecureDesktop=$($uac.PromptOnSecureDesktop)")
} catch {
    [void]$sb.AppendLine("(UAC read error: $($_.Exception.Message))")
}
try {
    $mk = Get-ItemProperty "HKCU:\Control Panel\Accessibility\MouseKeys" -ErrorAction Stop
    [void]$sb.AppendLine("MouseKeys Flags=$($mk.Flags)")
} catch {
    [void]$sb.AppendLine("(MouseKeys read error: $($_.Exception.Message))")
}

[void]$sb.AppendLine("`n--- [Win] Deskflow Config Sources (Single-Source Audit) ---")
$dfInstallDir = $null
try {
    $svcTmp = Get-CimInstance Win32_Service -Filter "Name='Deskflow'" -ErrorAction SilentlyContinue
    if ($svcTmp -and $svcTmp.PathName) {
        $rp = $svcTmp.PathName.Trim()
        $ep = if ($rp -match '^"([^"]+)"') { $Matches[1] } else { ($rp -split '\s+')[0] }
        if ($ep -and (Test-Path $ep)) { $dfInstallDir = Split-Path -Path $ep -Parent }
    }
} catch {}
if (-not $dfInstallDir) {
    $dfInstallDir = @(
        "$env:ProgramFiles\Deskflow",
        "${env:ProgramFiles(x86)}\Deskflow"
    ) | Where-Object { Test-Path $_ } | Select-Object -First 1
}

$confCandidates = @(
    "C:\ProgramData\Deskflow\Deskflow.conf",
    (Join-Path $env:APPDATA "Deskflow\Deskflow.conf"),
    "C:\Windows\System32\config\systemprofile\AppData\Roaming\Deskflow\Deskflow.conf"
)
if ($dfInstallDir) {
    $confCandidates += (Join-Path $dfInstallDir "settings\Deskflow.conf")
}

foreach ($cp in $confCandidates) {
    [void]$sb.AppendLine("[$cp]")
    if (Test-Path $cp) {
        try {
            [void]$sb.AppendLine((Get-Content $cp -Raw -ErrorAction Stop))
        } catch {
            [void]$sb.AppendLine("(exists, read error: $($_.Exception.Message))")
        }
    } else {
        [void]$sb.AppendLine("(not present)")
    }
}

[void]$sb.AppendLine("`n--- [Win] TLS Trusted Servers ---")
$trustDb = "C:\ProgramData\Deskflow\tls\trusted-servers"
if (Test-Path $trustDb) {
    try {
        [void]$sb.AppendLine((Get-Content $trustDb -Raw -ErrorAction Stop))
    } catch {
        [void]$sb.AppendLine("(read error: $($_.Exception.Message))")
    }
} else {
    [void]$sb.AppendLine("(not found: $trustDb)")
}

[void]$sb.AppendLine("`n--- [Win] Switch-to-Mac & Deskflow Logs (last 80 lines) ---")
$logPaths = @(
    (Join-Path $env:LOCALAPPDATA "MacWinKVM\switch-to-mac.log"),
    "C:\ProgramData\Deskflow\deskflow.log",
    "C:\ProgramData\Deskflow\deskflow-daemon.log"
)
foreach ($lp in $logPaths) {
    [void]$sb.AppendLine("[$lp]")
    if (Test-Path $lp) {
        try {
            [void]$sb.AppendLine(((Get-Content $lp -Tail 80 -ErrorAction Stop) -join "`n"))
        } catch {
            [void]$sb.AppendLine("(read error: $($_.Exception.Message))")
        }
    } else {
        [void]$sb.AppendLine("(not found)")
    }
}

[void]$sb.AppendLine("`n--- [Win] ControlMyMonitor Direct VCP 60 & Monitors ---")
if (Test-Path $cmmExe) {
    try {
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = $cmmExe
        $psi.Arguments = "/GetValue `"$monitorTarget`" 60"
        $psi.UseShellExecute = $false
        $psi.CreateNoWindow = $true
        $pGet = [System.Diagnostics.Process]::Start($psi)
        $pGet.WaitForExit()
        $v60 = [int]$pGet.ExitCode
        $lowByte = $v60 -band 255
        [void]$sb.AppendLine("MonitorTarget=$monitorTarget | /GetValue 60 => raw=$v60 (lowByte=$lowByte)")
    } catch {
        [void]$sb.AppendLine("(/GetValue error: $($_.Exception.Message))")
    }
    try {
        $monTxt = Join-Path $env:TEMP ("cmm_monitors_" + $PID + ".txt")
        $psiM = New-Object System.Diagnostics.ProcessStartInfo
        $psiM.FileName = $cmmExe
        $psiM.Arguments = "/smonitors `"$monTxt`""
        $psiM.UseShellExecute = $false
        $psiM.CreateNoWindow = $true
        $pMon = [System.Diagnostics.Process]::Start($psiM)
        $pMon.WaitForExit()
        if (Test-Path $monTxt) {
            [void]$sb.AppendLine((Get-Content $monTxt -Raw -ErrorAction SilentlyContinue))
            Remove-Item $monTxt -Force -ErrorAction SilentlyContinue
        }
    } catch {
        [void]$sb.AppendLine("(/smonitors error: $($_.Exception.Message))")
    }
} else {
    [void]$sb.AppendLine("(ControlMyMonitor not found at $cmmExe)")
}

$text = $sb.ToString()
$desktopDir = [Environment]::GetFolderPath("Desktop")
$fallback = Join-Path $desktopDir "win-kvm-diag.txt"

if ([string]::IsNullOrWhiteSpace($MacHost)) {
    [System.IO.File]::WriteAllText($fallback, $text, (New-Object System.Text.UTF8Encoding($false)))
    Write-Host "[FAIL] 未配置 MacHost，无法上传；已保存诊断文件到桌面: $fallback" -ForegroundColor Red
    exit 1
}

$url = "http://${MacHost}:${Port}/upload"
$headers = @{}
if (-not [string]::IsNullOrWhiteSpace($Token)) {
    $headers["X-KVM-Token"] = $Token
}

try {
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($text)
    $resp = Invoke-RestMethod -Uri $url -Method Post -Body $bytes -ContentType "text/plain; charset=utf-8" -Headers $headers -TimeoutSec 8
    Write-Host "[OK] 日志已成功发送到 Mac ($url) -> saved=$($resp.saved)" -ForegroundColor Green
    exit 0
} catch {
    $errMsg = $_.Exception.Message
    if ($_.Exception.Response) {
        try {
            $code = [int]$_.Exception.Response.StatusCode
            $errMsg = "HTTP $code - $errMsg"
        } catch {}
    }
    [System.IO.File]::WriteAllText($fallback, $text, (New-Object System.Text.UTF8Encoding($false)))
    Write-Host "[FAIL] 连接 Mac 日志服务失败 ($url): $errMsg" -ForegroundColor Red
    Write-Host "[INFO] 请确认 Mac 端已运行 setup-mac.sh（launchd 日志服务 com.macwinkvm.logserver 已启动）且同一局域网未拦截端口 $Port。" -ForegroundColor Yellow
    Write-Host "[INFO] 离线诊断快照已保存到桌面: $fallback" -ForegroundColor Cyan
    exit 1
}
