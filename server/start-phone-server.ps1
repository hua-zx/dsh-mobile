# 手机端 DSH 全家桶的一键启动（Windows PowerShell）。
#
# 链路：手机 → Tailscale Funnel(443) / 局域网(4010) → 网关代理(4020) → DSH Host(127.0.0.1:4010)
#
# 首次用之前要改的地方：
#   1. 见 README 的“手机专用 Host”一节，准备好 %USERPROFILE%\.dsh-phone 这个 DSH_HOME
#      （复制一份 credentials、建 web profile、写 cordis.patch.yml）。
#   2. 下面 -DshExe / -DshEntry 指向你电脑上的 DeepSeek Harness 安装位置。
#
# 用法：
#   .\start-phone-server.ps1 -DshExe "C:\path\DeepSeek Harness.exe" -DshEntry "C:\path\resources\app.asar\dsh\node_modules\@deepseek-ai\dsh\lib\bin.js"

param(
    [Parameter(Mandatory = $true)][string]$DshExe,
    [Parameter(Mandatory = $true)][string]$DshEntry,
    [string]$DshHome = "$env:USERPROFILE\.dsh-phone",
    [string]$Python = "python",
    [int]$HostPort = 4010,
    [int]$ProxyPort = 4020,
    [int]$LanPort = 4010
)

$ErrorActionPreference = 'Continue'
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$exe = $DshExe
$bin = $DshEntry

$ts = (Get-Command tailscale -ErrorAction SilentlyContinue | Select-Object -First 1).Source
if (-not $ts -and (Test-Path 'C:\Program Files\Tailscale\tailscale.exe')) { $ts = 'C:\Program Files\Tailscale\tailscale.exe' }
$tsIpn = Join-Path (Split-Path -Parent $ts) 'tailscale-ipn.exe'

function Get-LanIp {
    return (Get-NetIPAddress -AddressFamily IPv4 |
        Where-Object { $_.IPAddress -notlike '127.*' -and $_.IPAddress -notlike '169.254.*' } |
        Select-Object -First 1).IPAddress
}

$lan = Get-LanIp

# --- Tailscale ---
if ($ts) {
    if (-not (Get-Process tailscale-ipn -ErrorAction SilentlyContinue) -and (Test-Path $tsIpn)) {
        Start-Process $tsIpn
    }
}
$tsIp = $null
$fqdn = $null
for ($i = 0; $i -lt 30; $i++) {
    try { if ($ts) { $tsIp = (& $ts ip -4 2>$null | Select-Object -First 1).Trim() } } catch {}
    try {
        if ($ts) {
            $json = & $ts status --json 2>$null | ConvertFrom-Json
            if ($json.Self -and $json.Self.DNSName) { $fqdn = $json.Self.DNSName.TrimEnd('.') }
        }
    } catch {}
    if ($tsIp -and $fqdn) { break }
    Start-Sleep -Seconds 2
}
if (-not $fqdn) { Write-Warning 'Tailscale 未就绪：没有 Funnel 域名，只能在家里用局域网。' }

# --- DSH Host（只绑回环）---
$hostListening = Get-NetTCPConnection -LocalPort $HostPort -LocalAddress '127.0.0.1' -State Listen -ErrorAction SilentlyContinue
if (-not $hostListening) {
    $env:DSH_HOME = $DshHome
    $env:ELECTRON_RUN_AS_NODE = '1'
    $extra = @()
    if ($fqdn) { $extra += @('--trusted-host', $fqdn) }
    if ($lan) { $extra += @('--trusted-host', "${lan}:${HostPort}") }
    $argstr = "`"$bin`" --profile web --no-open --host 127.0.0.1 --port $HostPort " + ($extra -join ' ')
    $log = Join-Path $DshHome 'host.log'
    $err = Join-Path $DshHome 'host.err.log'
    Start-Process -FilePath $exe -ArgumentList $argstr -RedirectStandardOutput $log -RedirectStandardError $err -WindowStyle Hidden | Out-Null
}

$tokenQuery = $null
for ($i = 0; $i -lt 45; $i++) {
    Start-Sleep -Seconds 1
    $log = Join-Path $DshHome 'host.log'
    if (Test-Path $log) {
        $m = Select-String -Path $log -Pattern 'dsh web: (\S+)' | Select-Object -Last 1
        if ($m) {
            $raw = $m.Matches[0].Groups[1].Value
            $tokenQuery = ([System.Uri]$raw).Query.TrimStart('?')
            if ($tokenQuery) { break }
        }
    }
}

# --- 当前登录地址（/go 每次读它）---
if ($tokenQuery -and $fqdn) {
    $loginUrl = "https://$fqdn/?$tokenQuery"
    [System.IO.File]::WriteAllText((Join-Path $here 'login-url.txt'), $loginUrl, [System.Text.UTF8Encoding]::new($false))
}

# --- 局域网转发 0.0.0.0:LanPort -> 网关 4020 ---
$lanFwd = Get-NetTCPConnection -LocalPort $LanPort -State Listen -ErrorAction SilentlyContinue
if (-not $lanFwd) {
    $fwdScript = Join-Path $here 'lan-forward.py'
    $fwdLog = Join-Path $DshHome 'lan-forward.log'
    $fwdErr = Join-Path $DshHome 'lan-forward.err.log'
    $env:DSH_LAN_PORT = "$LanPort"
    $env:DSH_PROXY_PORT = "$ProxyPort"
    Start-Process -FilePath $Python -ArgumentList "`"$fwdScript`"" -WindowStyle Hidden -RedirectStandardOutput $fwdLog -RedirectStandardError $fwdErr | Out-Null
}

# --- 网关代理 127.0.0.1:ProxyPort ---
if ($fqdn) { $env:DSH_PUBLIC_HOST = $fqdn }
$env:DSH_PROXY_PORT = "$ProxyPort"
$env:DSH_HOST_PORT = "$HostPort"
$proxyUp = Get-NetTCPConnection -LocalPort $ProxyPort -State Listen -ErrorAction SilentlyContinue
if (-not $proxyUp) {
    $proxyScript = Join-Path $here 'dsh-gateway-proxy.py'
    $proxyLog = Join-Path $DshHome 'gateway.log'
    $proxyErr = Join-Path $DshHome 'gateway.err.log'
    Start-Process -FilePath $Python -ArgumentList "`"$proxyScript`"" -WindowStyle Hidden -RedirectStandardOutput $proxyLog -RedirectStandardError $proxyErr | Out-Null
    Start-Sleep -Seconds 2
}

# --- Funnel 指向网关 ---
if ($ts -and $tsIp) {
    & $ts funnel --bg $ProxyPort 2>&1 | Out-Null
}

if ($fqdn) {
    Write-Host "Entry: https://$fqdn/go"
    Write-Host "APK:   https://$fqdn/sidu.apk"
}
if ($lan) { Write-Host "LAN:   http://${lan}:${LanPort}/go" }
