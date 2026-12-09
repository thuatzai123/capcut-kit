<#
.SYNOPSIS
    One-shot setup + control for the CapCut Pro unlock proxy on Windows.

.DESCRIPTION
    The unlock is a man-in-the-middle response rewriter (unlock\capcut_unlock.py,
    run under mitmproxy). This script wires everything around it:

        -Setup      install Python if absent, pip install mitmproxy, generate the
                    mitmproxy CA, and trust it in the CurrentUser Root store
        -Run        start mitmdump with the addon and capture into ..\captures
        -ProxyOn    point WinINET (Edge/Chrome/WinHTTP via system proxy) at the proxy
        -ProxyOff   restore the previous proxy settings
        -TrustCert  trust an existing mitmproxy CA (default ~/.mitmproxy\mitmproxy-ca-cert.cer)
        -Status     show current state

    Typical first run:
        .\Install-Unlock.ps1 -Setup -TrustCert -ProxyOn
        .\Install-Unlock.ps1 -Run            # leave this window open
        # ... open CapCut, browse the effects panel, use Pro tools ...
        .\Install-Unlock.ps1 -ProxyOff        # when finished

    The proxy only *rewrites responses*. It never patches CapCut's files, memory
    or its TLS stack. Turn the proxy off and the app is bit-for-bit stock.
#>

[CmdletBinding(DefaultParameterSetName = 'None')]
param(
    [switch]$Setup,
    [switch]$Run,
    [switch]$ProxyOn,
    [switch]$ProxyOff,
    [switch]$TrustCert,
    [switch]$Status,
    [string]$CertPath,
    [int]$Port = 8080,
    [string]$Listen = '127.0.0.1'
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$Root      = Split-Path -Parent $ScriptDir
$Addon     = Join-Path $ScriptDir 'capcut_unlock.py'
$CaptureDir = Join-Path $Root 'captures'
$ProxyHost  = "$Listen`:$Port"

# --- apply WinINET proxy change to a live winhttp/wininet session ----------
$signature = @'
using System;
using System.Runtime.InteropServices;
public static class Wininet {
    [DllImport("wininet.dll", SetLastError = true, CharSet = CharSet.Auto)]
    public static extern bool InternetSetOption(IntPtr hInternet, int dwOption,
        IntPtr lpBuffer, int dwBufferLength);
    public static void Refresh() {
        InternetSetOption(IntPtr.Zero, 39, IntPtr.Zero, 0); // SETTINGS_CHANGED
        InternetSetOption(IntPtr.Zero, 37, IntPtr.Zero, 0); // REFRESH
    }
}
'@
function Update-Wininet {
    try {
        if (-not ('Wininet' -as [type])) { Add-Type -TypeDefinition $signature -ErrorAction Stop }
        [Wininet]::Refresh()
    } catch { }
}

$RegPath = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings'

function Get-ProxyState {
    $k = Get-ItemProperty -Path $RegPath -ErrorAction SilentlyContinue
    [pscustomobject]@{
        Enabled  = [int]($k.ProxyEnable)
        Server   = [string]($k.ProxyServer)
        Override = [string]($k.ProxyOverride)
    }
}

function Enable-Proxy {
    $state = Get-ProxyState
    $backup = Join-Path $ScriptDir 'proxy-backup.json'
    if (-not (Test-Path -LiteralPath $backup)) {
        $state | ConvertTo-Json | Set-Content -LiteralPath $backup -Encoding UTF8
        Write-Host ("  saved previous proxy settings -> {0}" -f $backup) -ForegroundColor DarkGray
    }
    Set-ItemProperty -Path $RegPath -Name 'ProxyEnable'   -Value 1 -Type DWord
    Set-ItemProperty -Path $RegPath -Name 'ProxyServer'   -Value $ProxyHost
    Set-ItemProperty -Path $RegPath -Name 'ProxyOverride' -Value '<local>'
    Update-Wininet
    Write-Host ("  system proxy -> {0}" -f $ProxyHost) -ForegroundColor Green
}

function Disable-Proxy {
    $backup = Join-Path $ScriptDir 'proxy-backup.json'
    if (Test-Path -LiteralPath $backup) {
        $state = Get-Content -LiteralPath $backup -Raw | ConvertFrom-Json
        Set-ItemProperty -Path $RegPath -Name 'ProxyEnable' -Value ([int]$state.Enabled) -Type DWord
        if ($state.Server) { Set-ItemProperty -Path $RegPath -Name 'ProxyServer' -Value ([string]$state.Server) }
        if ($state.Override) { Set-ItemProperty -Path $RegPath -Name 'ProxyOverride' -Value ([string]$state.Override) }
    } else {
        Set-ItemProperty -Path $RegPath -Name 'ProxyEnable' -Value 0 -Type DWord
    }
    Update-Wininet
    Write-Host '  system proxy restored' -ForegroundColor Green
}

function Resolve-Python {
    foreach ($cand in @('py', 'python', 'python3')) {
        $c = Get-Command $cand -ErrorAction SilentlyContinue
        if ($c) { return $c.Source }
    }
    return $null
}

function Invoke-Py {
    param([string[]]$Args)
    $exe = Resolve-Python
    if (-not $exe) { throw 'Python not found.' }
    if ((Split-Path -Leaf $exe) -ieq 'py.exe') {
        & $exe @Args
    } else {
        & $exe @Args
    }
}

function Install-Python {
    Write-Host 'Installing Python 3.12 (per-user)...' -ForegroundColor Cyan
    $url = 'https://www.python.org/ftp/python/3.12.8/python-3.12.8-amd64.exe'
    $tmp = Join-Path $env:TEMP 'python-3.12.8-amd64.exe'
    Invoke-WebRequest -Uri $url -OutFile $tmp -UseBasicParsing
    $p = Start-Process -FilePath $tmp -ArgumentList @(
        '/quiet', 'InstallAllUsers=0', 'PrependPath=1', 'Include_pip=1',
        'Include_test=0', 'Include_launcher=1'
    ) -Wait -PassThru
    if ($p.ExitCode -ne 0) { throw "Python installer exit code $($p.ExitCode)" }
    # refresh PATH for this session
    $env:Path = [Environment]::GetEnvironmentVariable('Path', 'User') + ';' +
                [Environment]::GetEnvironmentVariable('Path', 'Machine')
    Write-Host '  Python installed' -ForegroundColor Green
}

function Trust-MitmCert {
    param([string]$Path)
    if (-not $Path) {
        $Path = Join-Path $env:USERPROFILE '.mitmproxy\mitmproxy-ca-cert.cer'
    }
    if (-not (Test-Path -LiteralPath $Path)) {
        throw "CA certificate not found: $Path (run mitmdump once first)"
    }
    $r = & certutil.exe -user -addstore Root "$Path" 2>&1
    if ($LASTEXITCODE -ne 0) { throw ($r -join "`n") }
    Write-Host ("  CA trusted in CurrentUser\Root: {0}" -f $Path) -ForegroundColor Green
}

# --------------------------------------------------------------------------

if ($Setup) {
    Write-Host 'Setup' -ForegroundColor Cyan
    if (-not (Resolve-Python)) { Install-Python }
    else { Write-Host ("  python found: {0}" -f (Resolve-Python)) -ForegroundColor DarkGray }

    Write-Host '  installing mitmproxy...' -ForegroundColor Cyan
    & (Resolve-Python) -m pip install --upgrade pip mitmproxy
    if ($LASTEXITCODE -ne 0) { throw 'pip install mitmproxy failed' }

    Write-Host '  generating mitmproxy CA...' -ForegroundColor Cyan
    $mitmdump = Join-Path (Split-Path (Resolve-Python)) 'Scripts\mitmdump.exe'
    if (-not (Test-Path -LiteralPath $mitmdump)) { $mitmdump = 'mitmdump' }
    Start-Process -FilePath $mitmdump -ArgumentList @('-s', $Addon, '-p', "$Port", '--set', "capcut_out=$CaptureDir") `
        -RedirectStandardOutput (Join-Path $env:TEMP 'mitm-gen.log') -RedirectStandardError (Join-Path $env:TEMP 'mitm-gen.err') `
        -WindowStyle Hidden -PassThru | Out-Null
    Start-Sleep -Seconds 4
    Get-Process mitmdump -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
    Write-Host '  setup complete' -ForegroundColor Green
}

if ($TrustCert) { Trust-MitmCert -Path $CertPath }
if ($ProxyOn)   { Enable-Proxy }
if ($ProxyOff)  { Disable-Proxy }

if ($Run) {
    if (-not (Resolve-Python)) { throw 'Python/mitmproxy not installed. Run -Setup first.' }
    New-Item -ItemType Directory -Force -Path $CaptureDir | Out-Null
    if (-not $env:CAPCUT_OUT) { $env:CAPCUT_OUT = $CaptureDir }
    Write-Host ("Starting unlock proxy on {0}, capturing to {1}" -f $ProxyHost, $CaptureDir) -ForegroundColor Cyan
    Write-Host 'Leave this window open. Ctrl+C to stop.' -ForegroundColor DarkGray
    & (Resolve-Python) -m mitmproxy.tools.main mitmdump -s $Addon -p $Port --set "capcut_out=$CaptureDir"
}

if ($Status -or $PSBoundParameters.Count -eq 0) {
    Write-Host 'Status' -ForegroundColor Cyan
    $py = Resolve-Python
    Write-Host ("  python      : {0}" -f ($(if ($py) { $py } else { 'MISSING' })))
    $mp = $null; if ($py) { $mp = (& $py -m mitmproxy --version 2>&1 | Select-Object -First 1) }
    Write-Host ("  mitmproxy   : {0}" -f ($(if ($mp) { $mp } else { 'not installed' })))
    $cert = Join-Path $env:USERPROFILE '.mitmproxy\mitmproxy-ca-cert.cer'
    Write-Host ("  CA cert     : {0}" -f $(if (Test-Path -LiteralPath $cert) { $cert } else { 'not generated' }))
    $st = Get-ProxyState
    Write-Host ("  system proxy: {0} {1}" -f $st.Enabled, $st.Server)
    Write-Host ("  captures    : {0}" -f $CaptureDir)
}
