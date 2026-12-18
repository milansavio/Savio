<#
.SYNOPSIS
    Change-Language-4-Win-HomeSL.ps1 - Pure PowerShell GUI & CLI tool to install and switch
    display languages and keyboards on Windows 10/11 (including Home Single Language & OEM multi-language laptops).

.DESCRIPTION
    100% pure PowerShell implementation (zero .bat / .vbs dependencies):
    - Self-elevates cleanly via UAC (supports both local execution and 'irm ... | iex').
    - Modern responsive WinForms GUI (non-blocking background Runspace + live progress & logs) plus -NoGui CLI support.
    - Multi-tier fast installation: Windows Update (Add-WindowsCapability / Install-Language) -> Microsoft Store (winget)
      -> UUPDump API (429 retry/backoff + multi-connection range downloader).
    - Automated Windows 11 ESD -> CAB conversion using native DISM, built-in msdelta.dll/cabinet.dll (DCM/DCN/DCS),
      and makecab.exe with zero external tools required.
    - ASUS/MSI multi-OEM language conflict fix: validates/installs en-US base MUI before safely removing conflicting
      OEM language packs (e.g. th-TH, zh-CN), keeps InstallLanguage on base MUI (0409) for LIP languages (vi-VN),
      syncs Welcome Screen/system accounts, clears Settings cache across user profiles, and manages Savio-LangLock.

.EXAMPLE
    irm https://raw.githubusercontent.com/milansavio/Savio/main/Change-Language-4-Win-HomeSL.ps1 | iex
    .\Change-Language-4-Win-HomeSL.ps1 -Language vi-VN -Mode Full -NoGui
#>
[CmdletBinding()]
param(
    [string]$Language,
    [ValidateSet('Full', 'Display', 'Keyboard')]
    [string]$Mode = 'Full',
    [switch]$NoGui,
    [switch]$SkipOemCleanup,
    [switch]$SkipLangLock,
    [switch]$KeepCab,
    [switch]$DisableWuUnpause,
    [switch]$PreferUupDump,
    [switch]$DisableViQwerty
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

$script:RawUrl = 'https://raw.githubusercontent.com/milansavio/Savio/main/Change-Language-4-Win-HomeSL.ps1'
$script:WorkRoot = Join-Path $env:ProgramData 'Savio'
$script:StagingRoot = Join-Path $script:WorkRoot 'Work'
$script:LogDir = Join-Path $script:WorkRoot 'Logs'
$script:BackupDir = Join-Path $script:WorkRoot 'Backups'
$script:LogFile = Join-Path $script:LogDir 'ChangeLang.log'
$script:PauseBackupFile = Join-Path $script:WorkRoot 'wu_pause_backup.json'
$script:LangLockTaskName = 'Savio-LangLock'
$script:LangLockScript = Join-Path $script:WorkRoot 'LangLock.ps1'
$script:FinalizeTaskName = 'Savio-LangFinalize'
$script:FinalizeScript = Join-Path $script:WorkRoot 'LangFinalize.ps1'

# Ensure TLS 1.2 + TLS 1.3 (where supported)
try {
    $secProto = [Net.SecurityProtocolType]::Tls12
    if ([Enum]::IsDefined([Net.SecurityProtocolType], 'Tls13')) {
        $secProto = $secProto -bor [Net.SecurityProtocolType]::Tls13
    }
    [Net.ServicePointManager]::SecurityProtocol = $secProto
    [Net.ServicePointManager]::DefaultConnectionLimit = 16
    [Net.ServicePointManager]::Expect100Continue = $false
} catch { }

# ==============================================================================
# 1. SELF-ELEVATION (Single Clean UAC Prompt, Local + Remote 'irm | iex')
# ==============================================================================
function Test-IsAdmin {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    $p = New-Object Security.Principal.WindowsPrincipal($id)
    return $p.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

if (-not (Test-IsAdmin)) {
    Write-Host 'Change-Language: Dang yeu cau quyen Administrator (vui long chon Yes tren bang UAC)...'
    $selfPath = $PSCommandPath
    $psExe = Join-Path $PSHOME 'powershell.exe'
    if (-not (Test-Path $psExe)) { $psExe = 'powershell.exe' }

    $argList = @('-NoProfile', '-ExecutionPolicy', 'Bypass')
    if ($selfPath -and (Test-Path -LiteralPath $selfPath)) {
        $argList += @('-File', ('"' + $selfPath + '"'))
        if ($Language) { $argList += @('-Language', ('"' + $Language + '"')) }
        if ($Mode) { $argList += @('-Mode', $Mode) }
        if ($NoGui) { $argList += '-NoGui' }
        if ($SkipOemCleanup) { $argList += '-SkipOemCleanup' }
        if ($SkipLangLock) { $argList += '-SkipLangLock' }
        if ($KeepCab) { $argList += '-KeepCab' }
        if ($DisableWuUnpause) { $argList += '-DisableWuUnpause' }
        if ($PreferUupDump) { $argList += '-PreferUupDump' }
        if ($DisableViQwerty) { $argList += '-DisableViQwerty' }
    } else {
        $cmd = "irm '$script:RawUrl' | iex"
        $argList += @('-Command', ('"' + $cmd + '"'))
    }

    try {
        Start-Process -FilePath $psExe -Verb RunAs -ArgumentList $argList | Out-Null
    } catch {
        Write-Host '[LOI] Can quyen Administrator de chay tool. Hay mo PowerShell bang Run as Administrator roi thu lai.' -ForegroundColor Red
        Start-Sleep -Seconds 3
    }
    exit
}

# ==============================================================================
# 2. LANGUAGE CATALOG & SHARED HELPERS
# ==============================================================================
function T {
    param([string]$Text)
    if ([string]::IsNullOrEmpty($Text)) { return '' }
    return [System.Text.RegularExpressions.Regex]::Unescape($Text)
}

function Initialize-SavioFolders {
    foreach ($dir in @($script:WorkRoot, $script:StagingRoot, $script:LogDir, $script:BackupDir)) {
        if (-not (Test-Path -LiteralPath $dir)) {
            New-Item -ItemType Directory -Path $dir -Force | Out-Null
        }
    }
}

$script:LogWriteLock = New-Object object
function Write-AppLog {
    param(
        [string]$Message,
        [ValidateSet('INFO', 'WARN', 'ERROR', 'OK')]
        [string]$Level = 'INFO',
        [hashtable]$Sync = $null
    )
    $ts = (Get-Date).ToString('HH:mm:ss')
    $fullTs = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
    $line = "[$ts] [$Level] $Message"
    $fileLine = "[$fullTs] [$Level] $Message"

    [System.Threading.Monitor]::Enter($script:LogWriteLock)
    try {
        Initialize-SavioFolders
        [System.IO.File]::AppendAllText($script:LogFile, ($fileLine + "`r`n"), (New-Object System.Text.UTF8Encoding($false)))
    } catch { } finally {
        [System.Threading.Monitor]::Exit($script:LogWriteLock)
    }

    if ($null -ne $Sync -and $null -ne $Sync.LogQueue) {
        $Sync.LogQueue.Enqueue($line)
    } else {
        switch ($Level) {
            'ERROR' { Write-Host $line -ForegroundColor Red }
            'WARN'  { Write-Host $line -ForegroundColor Yellow }
            'OK'    { Write-Host $line -ForegroundColor Green }
            default { Write-Host $line }
        }
    }
}

function Set-UiProgress {
    param(
        [hashtable]$Sync,
        [string]$Status = '',
        [int]$Percent = -1,
        [int]$SoftMax = -1,
        [string]$Style = 'Continuous'
    )
    if ($null -eq $Sync) { return }
    if (-not [string]::IsNullOrEmpty($Status)) { $Sync.StatusText = $Status }
    if ($Percent -ge 0) {
        $clamped = [Math]::Min(100, [Math]::Max(0, $Percent))
        $Sync.ProgressPercent = $clamped
        if ($SoftMax -ge $clamped) {
            $Sync.SoftMaxPercent = [Math]::Min(99, $SoftMax)
        } else {
            $Sync.SoftMaxPercent = $clamped
        }
    } elseif ($SoftMax -ge 0) {
        $Sync.SoftMaxPercent = [Math]::Min(99, $SoftMax)
    }
    if ($Style) { $Sync.ProgressStyle = $Style }
}

function Test-CancelRequested {
    param([hashtable]$Sync = $null)
    if ($null -ne $Sync -and $Sync.CancelRequested) {
        throw 'Da huy tien trinh theo yeu cau nguoi dung.'
    }
}

$script:LanguageCatalog = @(
    @{ Tag = 'vi-VN'; NameAscii = 'Tieng Viet'; NameUi = 'Ti\u1ebfng Vi\u1ec7t (Vi\u1ec7t Nam)'; HexId = '042a'; StoreId = '9P0W68X0XZPT'; IsLip = $true;  BaseMui = 'en-US' }
    @{ Tag = 'en-US'; NameAscii = 'Tieng Anh - My'; NameUi = 'Ti\u1ebfng Anh - M\u1ef9 (English US)'; HexId = '0409'; StoreId = '9PDSCC711RVF'; IsLip = $false; BaseMui = 'en-US' }
    @{ Tag = 'en-GB'; NameAscii = 'Tieng Anh - Anh'; NameUi = 'Ti\u1ebfng Anh - Anh (English UK)'; HexId = '0809'; StoreId = '9NT52VQ39BVN'; IsLip = $false; BaseMui = 'en-GB' }
    @{ Tag = 'ja-JP'; NameAscii = 'Tieng Nhat Ban'; NameUi = 'Ti\u1ebfng Nh\u1eadt B\u1ea3n (Japanese)'; HexId = '0411'; StoreId = '9N1W692FV4S1'; IsLip = $false; BaseMui = 'ja-JP' }
    @{ Tag = 'ko-KR'; NameAscii = 'Tieng Han Quoc'; NameUi = 'Ti\u1ebfng H\u00e0n Qu\u1ed1c (Korean)'; HexId = '0412'; StoreId = '9N4TXPCVRNGF'; IsLip = $false; BaseMui = 'ko-KR' }
    @{ Tag = 'zh-CN'; NameAscii = 'Tieng Trung - Gian'; NameUi = 'Ti\u1ebfng Trung - Gi\u1ea3n th\u1ec3 (Simplified)'; HexId = '0804'; StoreId = '9NRMNT6GMZ70'; IsLip = $false; BaseMui = 'zh-CN' }
    @{ Tag = 'zh-TW'; NameAscii = 'Tieng Trung - Phon'; NameUi = 'Ti\u1ebfng Trung - Ph\u1ed3n th\u1ec3 (Traditional)'; HexId = '0404'; StoreId = '9PCJ4DHCQ1JQ'; IsLip = $false; BaseMui = 'zh-TW' }
    @{ Tag = 'th-TH'; NameAscii = 'Tieng Thai Lan'; NameUi = 'Ti\u1ebfng Th\u00e1i Lan (Thai)'; HexId = '041e'; StoreId = '9MSTWFRL0LR4'; IsLip = $false; BaseMui = 'th-TH' }
    @{ Tag = 'fr-FR'; NameAscii = 'Tieng Phap'; NameUi = 'Ti\u1ebfng Ph\u00e1p (French)'; HexId = '040c'; StoreId = '9NHMG4BJKMDG'; IsLip = $false; BaseMui = 'fr-FR' }
    @{ Tag = 'de-DE'; NameAscii = 'Tieng Duc'; NameUi = 'Ti\u1ebfng \u0110\u1ee9c (German)'; HexId = '0407'; StoreId = '9P6CT0SLW589'; IsLip = $false; BaseMui = 'de-DE' }
    @{ Tag = 'ru-RU'; NameAscii = 'Tieng Nga'; NameUi = 'Ti\u1ebfng Nga (Russian)'; HexId = '0419'; StoreId = '9NMJCX77QKPX'; IsLip = $false; BaseMui = 'ru-RU' }
    @{ Tag = 'es-ES'; NameAscii = 'Tieng Tay Ban Nha'; NameUi = 'Ti\u1ebfng T\u00e2y Ban Nha (Spanish)'; HexId = '0c0a'; StoreId = '9NWVGWLHPB1Z'; IsLip = $false; BaseMui = 'es-ES' }
    @{ Tag = 'pt-BR'; NameAscii = 'Tieng Bo Dao Nha'; NameUi = 'Ti\u1ebfng B\u1ed3 \u0110\u00e0o Nha (Brazil)'; HexId = '0416'; StoreId = '9P8LBDM4FW35'; IsLip = $false; BaseMui = 'pt-BR' }
    @{ Tag = 'it-IT'; NameAscii = 'Tieng Y'; NameUi = 'Ti\u1ebfng \u00dd (Italian)'; HexId = '0410'; StoreId = '9P8PQWNS6VJX'; IsLip = $false; BaseMui = 'it-IT' }
    @{ Tag = 'id-ID'; NameAscii = 'Tieng Indonesia'; NameUi = 'Ti\u1ebfng Indonesia'; HexId = '0421'; StoreId = '9P4X3N4SDK8P'; IsLip = $true;  BaseMui = 'en-US' }
    @{ Tag = 'hi-IN'; NameAscii = 'Tieng An Do'; NameUi = 'Ti\u1ebfng \u1ea4n \u0110\u1ed9 (Hindi)'; HexId = '0439'; StoreId = '9NZC3GRX8LD3'; IsLip = $true;  BaseMui = 'en-US' }
)

function Resolve-LanguageMeta {
    param([string]$Tag)
    $clean = ($Tag -replace '\s+', '').Trim()
    $hit = $script:LanguageCatalog | Where-Object { $_.Tag -ieq $clean } | Select-Object -First 1
    if ($hit) { return [PSCustomObject]$hit }

    # Dynamic lookup via .NET CultureInfo for custom language tags
    $ci = [System.Globalization.CultureInfo]::GetCultureInfo($clean)
    $hex = $ci.LCID.ToString('x4')
    $fullMuiKnown = @('ar-sa','bg-bg','cs-cz','da-dk','de-de','el-gr','en-gb','en-us','es-es','es-mx','et-ee','fi-fi','fr-ca','fr-fr','he-il','hr-hr','hu-hu','it-it','ja-jp','ko-kr','lt-lt','lv-lv','nb-no','nl-nl','pl-pl','pt-br','pt-pt','ro-ro','ru-ru','sk-sk','sl-si','sr-latn-rs','sv-se','th-th','tr-tr','uk-ua','zh-cn','zh-tw')
    $isLip = ($fullMuiKnown -notcontains $ci.Name.ToLowerInvariant())
    return [PSCustomObject]@{
        Tag       = $ci.Name
        NameAscii = $ci.EnglishName
        NameUi    = "$($ci.NativeName) ($($ci.Name))"
        HexId     = $hex
        StoreId   = $null
        IsLip     = $isLip
        BaseMui   = $(if ($isLip) { 'en-US' } else { $ci.Name })
    }
}

function Get-SystemArchNormalized {
    $raw = $env:PROCESSOR_ARCHITECTURE
    if ($env:PROCESSOR_ARCHITEW6432) { $raw = $env:PROCESSOR_ARCHITEW6432 }
    if ([Environment]::Is64BitOperatingSystem -and ($raw -eq 'x86' -or -not $raw)) {
        return 'amd64'
    }
    switch -Regex ($raw) {
        '^AMD64$' { return 'amd64' }
        '^ARM64$' { return 'arm64' }
        '^x86$'   { return 'x86' }
        default   { return $raw.ToLowerInvariant() }
    }
}

# ==============================================================================
# 3. EMBEDDED NATIVE C# MODULE (Fast Multi-Range Downloader + Native SxS Expand)
# ==============================================================================
$script:WcpSrcManifestGzipB64 = 'H4sIAAAAAAAEAM1a6XMayRX/vlX7P0xNsrWWKzAcEsYIdhcDtigL4zDIR6IUNcw00NEcbHePBEnlf8/ray4GCXn9YcsfxPTx+vfu97rd/XUX+MY9IhRHYc+sV2umgUI38nC47pk387eVtmlQ5oSe40ch6pl7RM1ff/nxh65DKQqW/t4AAiHtmTEJO9TdoMChlQC7JKLRilXcKOg4NKjeN00jcEK8QpR9yp3mIeoSvGViZIi2frQPUMhgAtOt7+w/OAHKT7jRdk/wesN65kD/NF64Z8ZEH2sMIrKNiMOJVo2+7xszvogaM0QRuUde1QQWDCNhYuwBZcz2RihOSwhVPuPQix5oxUxl1KqaxpZELqI0In3ibjBDLosJ7Nu1W6bhO+E6dtbwGaKYEcc3jWWMfW++38IYQT5yKAIS8dLH7nu0n0d3CMg268tVs33Rcrxm6xw1L5ITbeCXE4NfO9s0LIncQ1sUAmp3zwXlRrDYWfpinWkQRKOYuEgeOVNfVDKd2cz6WokpOblnSxBBv8eYAnN623F5VdMjTpKTE3it86ykXn6rjCzNknXAk5STlXImB1bYRxq25/vCABkOha18dNimZ/71BYmBuwBV6Z4yFDQbZ+ADgr8PmX04ABNjeouAXw0ZIwid3SaSpsiNCQhqqKw8Iursz7OPi7fj69FiOHrbv7meL+zh8DrDD8VrwATSGoer6GQfSzWV7M+cPJxNrtE98ntmVnC5k/Qo0LtvdDYO3cizO2LgSQSNDAIPCHfmxAnpKiIBVXT4aM/cMLbtWNbDw0P1oVmNyNpq1Go1q/baglV8yV9SQgekwKHXEQh1EzyG5wqwp6dXtcWmnAvjyGMsgB/iNdjGBLFN5D0Xfhbk08vpxmlctHLYMgg+OX6Mni0/xV2GRKLyVLvKSbhTqLiCCXgpIEc0iRZqaH+Sq9yaRvQQItIzGYmzseNRVxiOZ8c8wUrOfxagBxm5i3h0/LSKjHYhaLoOmNLTzqZXVu/rCb0AYg5Evg3eJnJzHYbABvaTZCoVBvaKqaaqUk11ILfhXDCFVMn/lYTE1kX9vLlcNl6hV47bXpoGgxgq45QNSdwHt+b520VvQcf0TRSxAWgBuzwvWc8EVLUhe+KSMP9knM6AkiRyh2tJaagGjZd6rGdezecfc+GAShJDhzkKtFiSrxh++8kWJjkDjn+61eZ56xHMod9yg/1bBfSHCInIIAoZiXyePUngiOAOeUmaVOlWURQRqEA8sI/Qkwz2zDtEQuQPxcJCaZPl4DFvyApGhOeU2UzgKkoscZYjRte1igYK9r7GlJE9qC0x2cyYcYeUJK/ej74uBtd92x7Zi9l0Or8dXNvjYeJXK8enWUfXRGTY0lzd8y9VkIzeLex/qCE+BwWOLNaucMh4/gc1chMpcdynQwlQ54CPRZMMi0oyB4LowoGUZdOhPjBTCbm8sFF2kzfOIrYhWuEQc/boUzaQLs3HxtFgPp0VeaKeBxY77diVeuWi0q5VXl+0arV2u31RaZ7X2xeNRuv8daXebtZrzXbt/Bx+XjQbrxutZr3SaLyqn79qn7fO3/3B/cPOxxf9y8H48l3/8vLyj9E6A0qXtV29WYMAwql95SPj6WA81fS/Fte86RfXyBH5PXv3hY/c8JHpeDAeT+WawbS4hiOvX1QalfrZcYO0vkmBJXXen0l3l2+/k+a0tPvZL6WxnCZKZG53XvRvAIndB+VCLTOs1estWPJ5+N3VURog/kwK+X7OxCnNEiXoL+0g6usmt/K5bsAz1CkRD6rOkpCZ7lbBOB96u34EhQr+jwCRJinVbBpu7MuGEoWVGztbazICtc+cd8S52CyGDezxvJ3k5iQRlTZ+1jECabGRyWTZ5uIQBM81Crti94A/3purm47Tb1ZUDbpCoo979j4MRQSJ+ZE5OUOrGDKqqamWQxGsJgSrQNCCYpt3IOdWrW3JbRllbEl0jz1EjHXMBfff/5lGAIYABRYvSWWNUVqsmUnxoMWWbgCP3QdLXrLlSsNo60YeKuRZOagP5XqWqqnysnEx/TiYDkcQFQaj8Sf+9+83I3tenYpNE7nnzMwUmkd2pIgeXaRMpV4vutEh9C5z6F2BFz50jJN5336f4J/DwlL02VUFzPkpjbQItIiq626cEMreAlI1argbrnWzBPRZquBEmaqQnurIk29TRIV7eFoXatWHiHgFBGrUAHu965m13ckY8geWEO8GzrZwmJDWxNkqcp/UZ77slztLYFRTVSmx1w7Sm6WPyKErIOmC50BcYkUf0MMGE9ooovJ4L4VDWZ+DN3duxiHLemAUMzm5o5045HdGyBvz21irSIrHEpcZbhTznJFQKCwrPTPE3AVsIZLyo6maOzjVkscWJKa5zttviYRUsMtvF2OGsjeORFuChDvi0360HvgOpdg1DV9ervE5nsGgk9QWfKhwQVukWM5ywQWEvcJfBTRpn8QP3XjXinZaYKFr6cCbZJ/ciq7QEFB7ToS/sOoNS28EzGJtcqHfqNbK4r6z3frYFcLQ13A9s4p2kDgh+/lLxwV2Xcj7USCujMWud0my0COqG723IU3RdFjaRgx98gQkeSQvKMg2YoWuPPs5HvKBNEth1VyDbAKoNPDWR/31GtpF0Elqnvyv3JlqECqaspuUwh2AAgUQVg7Qt0EY0vGfgugh5mBf3eXK1xnimYaMs4/hksEVYutqoQ5f+A5ZowVxHsTAidBT8H0G9ryMi/GmdImCFkZDWTuVufHjZJP5fEZIlPuY8WurVZVXWdHTDfBaph2DIsbAT+mn1N2Sy4B4y2/+kTeIgm0U5p3ucDIL9cj7yaLspi9feB6QTUicXO2VvbCUPFZp+znydvPylOu+gvRmcIq07MfetKSajgqwbCqJZYEDGENkb5GLV9j9hgcTUP2XwNcbc8GDxD5vNqBxQTtIabJULfgyDl0/9lDRnqPlv0FwWctMprYOA3MMlU/O1CWU+cvV++vJrf3Vno8mt4OYEGBT9UxA5lbfwN6+NP758l9g5pLKgR+VH8zNvogTmhLOX0YFUhSJ2Auy1feJ2lXkN0hnhdex8p6TbTJ9XGqevvzBDZ7IVp8n44EAxHNWw+IZI7mhzEO1xf6U+R31FAZ1GAwceW+pW18m13K/qTk+fDmWV9OMR1nGMxjdQgt9dGFWLwIKhhJAXJsmfgncdx67WebboF+C+OkKXSzB0Xnt5HWgiUdrRA5COZ8LnN2YmwbF96isnc0uxeHB0pJqtYAjZ3F51opMgwZhZvdsrin6PUbpZXhuDgKe6KmBz6nrxoRbZ7iElOAhyJzAkh6tpRGQqarT62zQ7g0OHXBPAYSXhGs0DkCVjL+Vi0A5Q+JJoFwQJdDkRIbXohg05EM4yyiC+B2eAuZQbnIo+1Qih4CM5/PrdihwoNB98bO497+eDvrXi0l/cDX+MDohLP18JqlRGeGhvLuholQUg/FSRX4VU8Zh8myfzwKpG2by9zG37QZQD3m5BxIlO5q5+M8tKpCDMf4qmvzHAfEfFBwS8JeK4efpbHgoC6UDWc6L8lD2LZnmKCPkH3/4PxESuo9qIwAA'

$script:NativeCSharpCode = @'
using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.IO;
using System.IO.Compression;
using System.Net;
using System.Runtime.InteropServices;
using System.Threading;
using System.Threading.Tasks;

namespace SavioLangNative {
    public static class SxsExpand {
        [StructLayout(LayoutKind.Sequential)]
        private struct DELTA_INPUT {
            public IntPtr lpStart;
            public UIntPtr uSize;
            [MarshalAs(UnmanagedType.Bool)]
            public bool Editable;
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct DELTA_OUTPUT {
            public IntPtr lpStart;
            public UIntPtr uSize;
        }

        [DllImport("msdelta.dll", SetLastError = true)]
        [return: MarshalAs(UnmanagedType.Bool)]
        private static extern bool ApplyDeltaB(ulong ApplyFlags, DELTA_INPUT Source, DELTA_INPUT Delta, out DELTA_OUTPUT lpTarget);

        [DllImport("msdelta.dll", SetLastError = true)]
        [return: MarshalAs(UnmanagedType.Bool)]
        private static extern bool DeltaFree(IntPtr lpMemory);

        [DllImport("cabinet.dll", SetLastError = true)]
        [return: MarshalAs(UnmanagedType.Bool)]
        private static extern bool CreateDecompressor(uint Algorithm, IntPtr AllocationRoutines, out IntPtr DecompressorHandle);

        [DllImport("cabinet.dll", SetLastError = true)]
        [return: MarshalAs(UnmanagedType.Bool)]
        private static extern bool Decompress(IntPtr DecompressorHandle, byte[] CompressedData, UIntPtr CompressedDataSize, byte[] UncompressedBuffer, UIntPtr UncompressedBufferSize, out UIntPtr UncompressedDataSize);

        [DllImport("cabinet.dll", SetLastError = true)]
        [return: MarshalAs(UnmanagedType.Bool)]
        private static extern bool CloseDecompressor(IntPtr DecompressorHandle);

        private const uint COMPRESS_ALGORITHM_LZMS = 5;
        private const uint COMPRESS_RAW = 1u << 29;

        public static byte[] GunzipBase64(string b64) {
            byte[] gz = Convert.FromBase64String(b64);
            using (var msIn = new MemoryStream(gz))
            using (var gs = new GZipStream(msIn, CompressionMode.Decompress))
            using (var msOut = new MemoryStream()) {
                gs.CopyTo(msOut);
                return msOut.ToArray();
            }
        }

        private static byte[] ApplyMsDelta(byte[] sourceBytes, byte[] deltaBytes, int deltaOffset) {
            int delLen = deltaBytes.Length - deltaOffset;
            if (delLen <= 0) throw new InvalidDataException("Delta buffer is empty");

            IntPtr pSrc = IntPtr.Zero;
            IntPtr pDel = Marshal.AllocHGlobal(delLen);
            try {
                if (sourceBytes != null && sourceBytes.Length > 0) {
                    pSrc = Marshal.AllocHGlobal(sourceBytes.Length);
                    Marshal.Copy(sourceBytes, 0, pSrc, sourceBytes.Length);
                }
                Marshal.Copy(deltaBytes, deltaOffset, pDel, delLen);

                var src = new DELTA_INPUT {
                    lpStart = pSrc,
                    uSize = sourceBytes != null ? (UIntPtr)sourceBytes.Length : UIntPtr.Zero,
                    Editable = false
                };
                var del = new DELTA_INPUT {
                    lpStart = pDel,
                    uSize = (UIntPtr)delLen,
                    Editable = false
                };
                DELTA_OUTPUT outp;
                if (!ApplyDeltaB(0, src, del, out outp)) {
                    throw new Win32Exception(Marshal.GetLastWin32Error());
                }
                try {
                    int outLen = checked((int)(ulong)outp.uSize);
                    byte[] result = new byte[outLen];
                    Marshal.Copy(outp.lpStart, result, 0, outLen);
                    return result;
                } finally {
                    DeltaFree(outp.lpStart);
                }
            } finally {
                if (pSrc != IntPtr.Zero) Marshal.FreeHGlobal(pSrc);
                Marshal.FreeHGlobal(pDel);
            }
        }

        private static byte[] ExpandDcs(byte[] data) {
            if (data.Length < 12) throw new InvalidDataException("Invalid DCS header");
            uint numBlocks = BitConverter.ToUInt32(data, 4);
            uint totalUncomp = BitConverter.ToUInt32(data, 8);
            if (numBlocks == 0 || totalUncomp == 0) throw new InvalidDataException("Empty DCS stream");

            IntPtr hDecomp;
            if (!CreateDecompressor(COMPRESS_RAW | COMPRESS_ALGORITHM_LZMS, IntPtr.Zero, out hDecomp)) {
                throw new Win32Exception(Marshal.GetLastWin32Error());
            }
            try {
                byte[] result = new byte[totalUncomp];
                int pos = 12;
                int outPos = 0;
                for (uint i = 0; i < numBlocks; i++) {
                    if (pos + 8 > data.Length) throw new InvalidDataException("Truncated DCS block");
                    uint blkSize = BitConverter.ToUInt32(data, pos);
                    uint uncompSize = BitConverter.ToUInt32(data, pos + 4);
                    if (blkSize < 4 || pos + 4 + blkSize > data.Length) throw new InvalidDataException("Corrupt DCS block size");
                    int compLen = (int)(blkSize - 4);
                    byte[] compSlice = new byte[compLen];
                    Buffer.BlockCopy(data, pos + 8, compSlice, 0, compLen);
                    byte[] uncompSlice = new byte[uncompSize];
                    UIntPtr written;
                    if (!Decompress(hDecomp, compSlice, (UIntPtr)compLen, uncompSlice, (UIntPtr)uncompSize, out written)) {
                        throw new Win32Exception(Marshal.GetLastWin32Error());
                    }
                    int w = checked((int)(ulong)written);
                    if (outPos + w > result.Length) throw new InvalidDataException("DCS output overflow");
                    Buffer.BlockCopy(uncompSlice, 0, result, outPos, w);
                    outPos += w;
                    pos += (int)(blkSize + 4);
                }
                return result;
            } finally {
                CloseDecompressor(hDecomp);
            }
        }

        public static int ExpandManifestDirectory(string directoryPath, string wcpBase64Gzip) {
            return ExpandManifestDirectory(directoryPath, wcpBase64Gzip, null, null);
        }

        public static int ExpandManifestDirectory(string directoryPath, string wcpBase64Gzip, Action<int, int> progressCallback, Func<bool> shouldCancel) {
            byte[] wcpSrc = GunzipBase64(wcpBase64Gzip);
            string[] manifests = Directory.GetFiles(directoryPath, "*.manifest", SearchOption.AllDirectories);
            int total = manifests.Length;
            int expandedCount = 0;
            for (int idx = 0; idx < total; idx++) {
                if (shouldCancel != null && (idx % 50 == 0) && shouldCancel()) {
                    throw new OperationCanceledException("Manifest expansion cancelled");
                }
                string path = manifests[idx];
                byte[] raw = File.ReadAllBytes(path);
                if (raw.Length >= 4) {
                    byte[] output = null;
                    // DCM\x01 = 44 43 4D 01
                    if (raw[0] == 0x44 && raw[1] == 0x43 && raw[2] == 0x4D && raw[3] == 0x01) {
                        output = ApplyMsDelta(wcpSrc, raw, 4);
                    }
                    // DCN\x01 = 44 43 4E 01
                    else if (raw[0] == 0x44 && raw[1] == 0x43 && raw[2] == 0x4E && raw[3] == 0x01) {
                        output = ApplyMsDelta(null, raw, 4);
                    }
                    // DCS\x01 = 44 43 53 01
                    else if (raw[0] == 0x44 && raw[1] == 0x43 && raw[2] == 0x53 && raw[3] == 0x01) {
                        output = ExpandDcs(raw);
                    }

                    if (output != null && output.Length > 0) {
                        File.WriteAllBytes(path, output);
                        expandedCount++;
                    }
                }
                if (progressCallback != null && (((idx + 1) % 120 == 0) || (idx + 1 == total))) {
                    progressCallback(idx + 1, total);
                }
            }
            return expandedCount;
        }
    }

    public static class FastDownloader {
        private static HttpWebRequest CreateRequest(string url, string method) {
            var req = (HttpWebRequest)WebRequest.Create(url);
            req.Method = method;
            req.UserAgent = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) SavioLangTool/2.0";
            req.AllowAutoRedirect = true;
            req.Timeout = 30000;
            req.ReadWriteTimeout = 30000;
            return req;
        }

        public static void DownloadFile(string url, string destPath, int connections, Action<long, long, double> progressCallback, Func<bool> shouldCancel) {
            long totalBytes = -1;
            bool supportsRanges = false;
            string effectiveUrl = url;

            try {
                var headReq = CreateRequest(url, "HEAD");
                using (var resp = (HttpWebResponse)headReq.GetResponse()) {
                    effectiveUrl = resp.ResponseUri.AbsoluteUri;
                    totalBytes = resp.ContentLength;
                    string ar = resp.Headers["Accept-Ranges"];
                    if (!string.IsNullOrEmpty(ar) && ar.IndexOf("bytes", StringComparison.OrdinalIgnoreCase) >= 0) {
                        supportsRanges = true;
                    }
                }
            } catch {
                // Fallback if HEAD is blocked or fails
            }

            string dir = Path.GetDirectoryName(destPath);
            if (!string.IsNullOrEmpty(dir) && !Directory.Exists(dir)) Directory.CreateDirectory(dir);

            if (supportsRanges && totalBytes >= (2L * 1024L * 1024L) && connections > 1) {
                DownloadMultiPart(effectiveUrl, destPath, totalBytes, Math.Min(connections, 6), progressCallback, shouldCancel);
            } else {
                DownloadSingleStream(effectiveUrl, destPath, totalBytes, progressCallback, shouldCancel);
            }
        }

        private static void DownloadSingleStream(string url, string destPath, long knownTotal, Action<long, long, double> progressCallback, Func<bool> shouldCancel) {
            var req = CreateRequest(url, "GET");
            using (var resp = (HttpWebResponse)req.GetResponse())
            using (var inStream = resp.GetResponseStream())
            using (var outStream = new FileStream(destPath, FileMode.Create, FileAccess.Write, FileShare.None, 65536)) {
                long total = resp.ContentLength > 0 ? resp.ContentLength : knownTotal;
                byte[] buf = new byte[65536];
                long downloaded = 0;
                var sw = System.Diagnostics.Stopwatch.StartNew();
                long lastReportMs = 0;
                int read;
                while ((read = inStream.Read(buf, 0, buf.Length)) > 0) {
                    if (shouldCancel != null && shouldCancel()) throw new OperationCanceledException("Download cancelled");
                    outStream.Write(buf, 0, read);
                    downloaded += read;
                    long elapsed = sw.ElapsedMilliseconds;
                    if (progressCallback != null && (elapsed - lastReportMs >= 200 || (total > 0 && downloaded == total))) {
                        double mbps = elapsed > 0 ? (downloaded / 1048576.0) / (elapsed / 1000.0) : 0.0;
                        progressCallback(downloaded, total, mbps);
                        lastReportMs = elapsed;
                    }
                }
                if (progressCallback != null) {
                    double mbps = sw.Elapsed.TotalSeconds > 0 ? (downloaded / 1048576.0) / sw.Elapsed.TotalSeconds : 0.0;
                    progressCallback(downloaded, total > 0 ? total : downloaded, mbps);
                }
            }
        }

        private static void DownloadMultiPart(string url, string destPath, long totalBytes, int parts, Action<long, long, double> progressCallback, Func<bool> shouldCancel) {
            long chunkSize = totalBytes / parts;
            string[] partFiles = new string[parts];
            long downloaded = 0;
            var sw = System.Diagnostics.Stopwatch.StartNew();
            Exception firstErr = null;
            using (var cts = new CancellationTokenSource()) {
                var tasks = new Task[parts];
                for (int i = 0; i < parts; i++) {
                    int idx = i;
                    long start = idx * chunkSize;
                    long end = (idx == parts - 1) ? (totalBytes - 1) : ((idx + 1) * chunkSize - 1);
                    partFiles[idx] = destPath + ".part" + idx;

                    tasks[idx] = Task.Run(() => {
                        try {
                            var req = CreateRequest(url, "GET");
                            req.AddRange(start, end);
                            using (var resp = (HttpWebResponse)req.GetResponse())
                            using (var inStream = resp.GetResponseStream())
                            using (var fs = new FileStream(partFiles[idx], FileMode.Create, FileAccess.Write, FileShare.None, 65536)) {
                                byte[] buf = new byte[65536];
                                int read;
                                while ((read = inStream.Read(buf, 0, buf.Length)) > 0) {
                                    if (cts.IsCancellationRequested) {
                                        throw new OperationCanceledException("Download cancelled");
                                    }
                                    fs.Write(buf, 0, read);
                                    Interlocked.Add(ref downloaded, read);
                                }
                            }
                        } catch (Exception ex) {
                            Interlocked.CompareExchange(ref firstErr, ex, null);
                            cts.Cancel();
                        }
                    });
                }

                while (!Task.WaitAll(tasks, 200)) {
                    if (shouldCancel != null && shouldCancel()) cts.Cancel();
                    if (progressCallback != null) {
                        long d = Interlocked.Read(ref downloaded);
                        double mbps = sw.Elapsed.TotalSeconds > 0 ? (d / 1048576.0) / sw.Elapsed.TotalSeconds : 0.0;
                        progressCallback(d, totalBytes, mbps);
                    }
                }

                if (cts.IsCancellationRequested && firstErr == null) {
                    firstErr = new OperationCanceledException("Download cancelled");
                }
            }

            if (firstErr != null) {
                CleanupParts(partFiles);
                throw firstErr;
            }

            if (progressCallback != null) {
                double mbps = sw.Elapsed.TotalSeconds > 0 ? (totalBytes / 1048576.0) / sw.Elapsed.TotalSeconds : 0.0;
                progressCallback(totalBytes, totalBytes, mbps);
            }

            // Merge part files cleanly
            try {
                using (var dest = new FileStream(destPath, FileMode.Create, FileAccess.Write, FileShare.None, 131072)) {
                    byte[] buf = new byte[131072];
                    for (int i = 0; i < parts; i++) {
                        using (var pf = new FileStream(partFiles[i], FileMode.Open, FileAccess.Read, FileShare.Read, 131072)) {
                            int r;
                            while ((r = pf.Read(buf, 0, buf.Length)) > 0) {
                                dest.Write(buf, 0, r);
                            }
                        }
                    }
                }
            } finally {
                CleanupParts(partFiles);
            }
        }

        private static void CleanupParts(string[] partFiles) {
            foreach (string pf in partFiles) {
                try { if (!string.IsNullOrEmpty(pf) && File.Exists(pf)) File.Delete(pf); } catch { }
            }
        }
    }

    public class ProcessRunResult {
        public int ExitCode;
        public string StdOut;
        public string StdErr;
    }

    public static class ProcessRunner {
        private static readonly System.Text.RegularExpressions.Regex PctRegex =
            new System.Text.RegularExpressions.Regex(@"(?<![0-9.])(100(?:\.0+)?|[0-9]{1,2}(?:\.[0-9]+)?)\s*%", System.Text.RegularExpressions.RegexOptions.Compiled);

        public static ProcessRunResult Run(string filePath, string arguments, int timeoutMs, Action<double> percentCallback, Func<bool> shouldCancel) {
            var psi = new System.Diagnostics.ProcessStartInfo();
            psi.FileName = filePath;
            psi.Arguments = arguments ?? "";
            psi.UseShellExecute = false;
            psi.CreateNoWindow = true;
            psi.RedirectStandardOutput = true;
            psi.RedirectStandardError = true;

            var outSb = new System.Text.StringBuilder();
            var errSb = new System.Text.StringBuilder();
            object outLock = new object();
            object errLock = new object();
            int latestPctTenth = -1;

            using (var proc = new System.Diagnostics.Process()) {
                proc.StartInfo = psi;
                proc.OutputDataReceived += (s, e) => {
                    if (e.Data == null) return;
                    lock (outLock) { outSb.AppendLine(e.Data); }
                    if (percentCallback != null && e.Data.IndexOf('%') >= 0) {
                        var m = PctRegex.Match(e.Data);
                        if (m.Success) {
                            double val;
                            if (double.TryParse(m.Groups[1].Value, System.Globalization.NumberStyles.Float, System.Globalization.CultureInfo.InvariantCulture, out val)) {
                                if (val >= 0.0 && val <= 100.0) {
                                    Interlocked.Exchange(ref latestPctTenth, (int)Math.Round(val * 10.0));
                                }
                            }
                        }
                    }
                };
                proc.ErrorDataReceived += (s, e) => {
                    if (e.Data == null) return;
                    lock (errLock) { errSb.AppendLine(e.Data); }
                };

                proc.Start();
                proc.BeginOutputReadLine();
                proc.BeginErrorReadLine();

                var sw = System.Diagnostics.Stopwatch.StartNew();
                int lastReported = -1;
                while (!proc.WaitForExit(150)) {
                    if (shouldCancel != null && shouldCancel()) {
                        try { proc.Kill(); } catch { }
                        throw new OperationCanceledException("Da huy tien trinh theo yeu cau nguoi dung.");
                    }
                    if (timeoutMs > 0 && sw.ElapsedMilliseconds >= timeoutMs) {
                        try { proc.Kill(); } catch { }
                        throw new TimeoutException("Tien trinh " + filePath + " qua thoi gian cho (" + (timeoutMs / 1000) + "s)");
                    }
                    if (percentCallback != null) {
                        int cur = Volatile.Read(ref latestPctTenth);
                        if (cur > lastReported) {
                            lastReported = cur;
                            percentCallback(cur / 10.0);
                        }
                    }
                }
                proc.WaitForExit();
                if (percentCallback != null) {
                    int cur = Volatile.Read(ref latestPctTenth);
                    if (cur > lastReported) percentCallback(cur / 10.0);
                }

                var res = new ProcessRunResult();
                res.ExitCode = proc.ExitCode;
                lock (outLock) { res.StdOut = outSb.ToString().Trim(); }
                lock (errLock) { res.StdErr = errSb.ToString().Trim(); }
                return res;
            }
        }
    }
}
'@

function Ensure-NativeModuleLoaded {
    if (-not ('SavioLangNative.ProcessRunner' -as [type])) {
        Add-Type -TypeDefinition $script:NativeCSharpCode -ErrorAction Stop
    }
}

# ==============================================================================
# 4. SYSTEM INSPECTION & WINDOWS UPDATE PAUSE GUARD
# ==============================================================================
function Get-SystemLanguageState {
    param([switch]$Fast)
    $cv = Get-ItemProperty -Path 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion' -ErrorAction SilentlyContinue
    $editionId = [string]$cv.EditionID
    $productName = [string]$cv.ProductName
    $buildNum = [string]$cv.CurrentBuildNumber
    $ubr = [string]$cv.UBR
    $displayVer = [string]$cv.DisplayVersion
    if (-not $displayVer) { $displayVer = [string]$cv.ReleaseId }
    $arch = Get-SystemArchNormalized

    $nls = Get-ItemProperty -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\Nls\Language' -ErrorAction SilentlyContinue
    $sysPref = ''
    try {
        if (Get-Command Get-SystemPreferredUILanguage -ErrorAction SilentlyContinue) {
            $sysPref = [string](Get-SystemPreferredUILanguage)
        }
    } catch { }
    $winUiOvr = ''
    try { $winUiOvr = [string](Get-WinUILanguageOverride) } catch { }
    $userList = @()
    try { $userList = @(Get-WinUserLanguageList | ForEach-Object { $_.LanguageTag }) } catch { }

    $muiPacks = @()
    if ($Fast) {
        try {
            $cbsRoot = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\Packages'
            $cbsKeys = Get-ChildItem -Path $cbsRoot -ErrorAction SilentlyContinue | Where-Object {
                $_.PSChildName -like 'Microsoft-Windows-Client-LanguagePack-Package~*'
            }
            foreach ($ck in $cbsKeys) {
                $cp = Get-ItemProperty -Path $ck.PSPath -Name 'CurrentState' -ErrorAction SilentlyContinue
                # 112 (0x70) = Installed, 128 (0x80) = InstallPending
                if ($cp -and ($cp.CurrentState -eq 112 -or $cp.CurrentState -eq 128)) {
                    if ($ck.PSChildName -match '~([a-z]{2,3}(?:-[A-Za-z0-9]+)+)~') {
                        $muiPacks += $Matches[1]
                    }
                }
            }
        } catch { }
    } else {
        try {
            $pkgs = Get-WindowsPackage -Online -ErrorAction Stop | Where-Object {
                $_.PackageName -match 'Client-LanguagePack-Package' -and $_.PackageState -in @('Installed', 'InstallPending')
            }
            foreach ($p in $pkgs) {
                if ($p.PackageName -match '~([a-z]{2,3}(?:-[A-Za-z0-9]+)+)~') {
                    $muiPacks += $Matches[1]
                } elseif ($p.PackageName -match '-([a-z]{2,3}-[a-zA-Z]{2,4})\b') {
                    $muiPacks += $Matches[1]
                }
            }
        } catch { }
    }
    if ($muiPacks.Count -eq 0) {
        try {
            $muiKeys = Get-ChildItem -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\MUI\UILanguages' -ErrorAction SilentlyContinue
            foreach ($k in $muiKeys) {
                $prop = Get-ItemProperty -Path $k.PSPath -ErrorAction SilentlyContinue
                # Type bit 0x100 = full MUI vs LIP (0x94 = 148 = LIP, 0x111 = 273 = MUI)
                if (($prop.Type -band 0x100) -ne 0 -or $k.PSChildName -ieq 'en-US') {
                    $muiPacks += $k.PSChildName
                }
            }
        } catch { }
    }
    $muiPacks = @($muiPacks | ForEach-Object {
        try { ([System.Globalization.CultureInfo]::GetCultureInfo($_)).Name } catch { $_ }
    } | Select-Object -Unique)

    $lxpTags = @()
    try {
        $apx = Get-AppxPackage -ErrorAction SilentlyContinue | Where-Object { $_.Name -like '*LanguageExperiencePack*' }
        if (-not $apx -and -not $Fast) {
            $apx = Get-AppxPackage -AllUsers -ErrorAction SilentlyContinue | Where-Object { $_.Name -like '*LanguageExperiencePack*' }
        }
        foreach ($a in $apx) {
            if ($a.Name -match 'LanguageExperiencePack\.?([a-zA-Z]{2,3}-?[a-zA-Z]{2,4})') {
                $rawTag = $Matches[1]
                if ($rawTag -notmatch '-' -and $rawTag.Length -eq 4) {
                    $rawTag = $rawTag.Substring(0,2) + '-' + $rawTag.Substring(2,2)
                }
                try { $lxpTags += ([System.Globalization.CultureInfo]::GetCultureInfo($rawTag)).Name } catch { $lxpTags += $rawTag }
            }
        }
    } catch { }
    $lxpTags = @($lxpTags | Select-Object -Unique)

    $installedLangs = @()
    if (-not $Fast) {
        try {
            if (Get-Command Get-InstalledLanguage -ErrorAction SilentlyContinue) {
                $installedLangs = @(Get-InstalledLanguage -ErrorAction SilentlyContinue | ForEach-Object {
                    [PSCustomObject]@{
                        Id    = $_.LanguageId
                        Packs = ($_.LanguagePacks -join ',')
                    }
                })
            }
        } catch { }
    }

    $langLockExists = $false
    try {
        $q = Invoke-CapturedProcess -FilePath 'schtasks.exe' -Arguments "/Query /TN `"$($script:LangLockTaskName)`"" -TimeoutMs 15000
        $langLockExists = ($q.ExitCode -eq 0)
    } catch { }

    $isSingleLang = ($editionId -match 'SingleLanguage') -or ($productName -match 'Single Language')
    $nonEnMui = @($muiPacks | Where-Object { $_ -ine 'en-US' })
    $hasOemConflict = ($isSingleLang -and ($muiPacks.Count -gt 1 -or $nonEnMui.Count -gt 0))

    return [PSCustomObject]@{
        ProductName        = $productName
        EditionID          = $editionId
        IsSingleLanguage   = $isSingleLang
        DisplayVersion     = $displayVer
        BuildNumber        = $buildNum
        UBR                = $ubr
        Arch               = $arch
        SystemPreferredUI  = $sysPref
        WinUIOverride      = $winUiOvr
        UserLanguageList   = $userList
        NlsInstallLangHex  = [string]$nls.InstallLanguage
        NlsDefaultHex      = [string]$nls.Default
        InstalledMuiPacks  = $muiPacks
        InstalledLxpTags   = $lxpTags
        InstalledLanguages = $installedLangs
        LangLockActive     = $langLockExists
        HasOemConflict     = $hasOemConflict
    }
}

function Save-LanguageSnapshot {
    param(
        [string]$TargetTag = '',
        [hashtable]$Sync = $null
    )
    try {
        Initialize-SavioFolders
        $stamp = (Get-Date).ToString('yyyyMMdd_HHmmss')
        $snapName = "snap_${stamp}_$PID.json"
        $snapPath = Join-Path $script:BackupDir $snapName

        $cv = Get-ItemProperty -Path 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion' -ErrorAction SilentlyContinue
        $nls = Get-ItemProperty -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\Nls\Language' -ErrorAction SilentlyContinue
        $mui = Get-ItemProperty -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\MUI\Settings' -ErrorAction SilentlyContinue
        $desk = Get-ItemProperty -Path 'HKCU:\Control Panel\Desktop' -ErrorAction SilentlyContinue
        $intl = Get-ItemProperty -Path 'HKCU:\Control Panel\International' -ErrorAction SilentlyContinue
        $cloud = Get-ItemProperty -Path 'HKCU:\Software\Microsoft\Windows\CurrentVersion\SettingSync\Groups\Language' -ErrorAction SilentlyContinue

        $userLangs = @()
        try {
            $userLangs = @(Get-WinUserLanguageList -ErrorAction SilentlyContinue | ForEach-Object {
                [ordered]@{
                    LanguageTag     = [string]$_.LanguageTag
                    InputMethodTips = @($_.InputMethodTips)
                }
            })
        } catch { }

        $winOvr = $null
        try { $o = Get-WinUILanguageOverride -ErrorAction SilentlyContinue; if ($o) { $winOvr = $o.Name } } catch { }
        $sysPref = $null
        try { if (Get-Command Get-SystemPreferredUILanguage -ErrorAction SilentlyContinue) { $sysPref = [string](Get-SystemPreferredUILanguage -ErrorAction SilentlyContinue) } } catch { }
        $sysLoc = $null
        try { $sl = Get-WinSystemLocale -ErrorAction SilentlyContinue; if ($sl) { $sysLoc = $sl.Name } } catch { }

        $snapshot = [ordered]@{
            CreatedAt             = (Get-Date).ToString('o')
            TargetTag             = $TargetTag
            ProductName           = [string]$cv.ProductName
            EditionID             = [string]$cv.EditionID
            Build                 = "$($cv.CurrentBuildNumber).$($cv.UBR)"
            SystemPreferredUI     = $sysPref
            WinUIOverride         = $winOvr
            WinSystemLocale       = $sysLoc
            UserLanguageList      = $userLangs
            NlsInstallLanguage    = [string]$nls.InstallLanguage
            NlsDefault            = [string]$nls.Default
            NlsFallback           = [string]$nls.InstallLanguageFallback
            MuiSettingsPreferred  = @($mui.PreferredUILanguages)
            HkcuDesktopPreferred  = @($desk.PreferredUILanguages)
            HkcuDesktopPending    = @($desk.PreferredUILanguagesPending)
            HkcuLocaleName        = [string]$intl.LocaleName
            CloudLangSyncEnabled  = $cloud.Enabled
        }

        $json = $snapshot | ConvertTo-Json -Depth 5
        [System.IO.File]::WriteAllText($snapPath, $json, (New-Object System.Text.UTF8Encoding($false)))
        Write-AppLog "[Backup] Da tao snapshot cau hinh ngon ngu: $snapName" 'OK' $Sync
        return $snapPath
    } catch {
        Write-AppLog "[Backup] Khong tao duoc snapshot: $($_.Exception.Message)" 'WARN' $Sync
        return $null
    }
}

function Get-WuStorePolicyWarnings {
    $warnings = New-Object System.Collections.Generic.List[string]
    try {
        $wuPol = Get-ItemProperty -Path 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate' -ErrorAction SilentlyContinue
        if ($wuPol) {
            if ($wuPol.DoNotConnectToWindowsUpdateInternetLocations -eq 1) {
                $warnings.Add('Policy DoNotConnectToWindowsUpdateInternetLocations=1 (chan ket noi Windows Update Internet)')
            }
            if ($wuPol.DisableWindowsUpdateAccess -eq 1) {
                $warnings.Add('Policy DisableWindowsUpdateAccess=1 (vo hieu hoa Windows Update)')
            }
            if ($wuPol.WUServer) {
                $warnings.Add("Policy WUServer=$($wuPol.WUServer) (tro ve may chu WSUS noi bo)")
            }
        }
        $wuAu = Get-ItemProperty -Path 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate\AU' -ErrorAction SilentlyContinue
        if ($wuAu -and $wuAu.UseWUServer -eq 1) {
            $warnings.Add('Policy AU\UseWUServer=1 (may dang dung WSUS - Install-Language/FOD tu MS co the bi chan)')
        }
        $stPol = Get-ItemProperty -Path 'HKLM:\SOFTWARE\Policies\Microsoft\WindowsStore' -ErrorAction SilentlyContinue
        if ($stPol) {
            if ($stPol.RemoveWindowsStore -eq 1) {
                $warnings.Add('Policy RemoveWindowsStore=1 (Microsoft Store bi chan boi Group Policy)')
            }
            if ($stPol.AutoDownload -eq 2) {
                $warnings.Add('Policy WindowsStore\AutoDownload=2 (tat tu dong cap nhat goi Store)')
            }
        }
    } catch { }
    return @($warnings.ToArray())
}

function Enter-WuUnpause {
    param([hashtable]$Sync = $null)
    $wuKey = 'HKLM:\SOFTWARE\Microsoft\WindowsUpdate\UX\Settings'
    $names = @(
        'PauseFeatureUpdatesStartTime', 'PauseFeatureUpdatesEndTime',
        'PauseQualityUpdatesStartTime', 'PauseQualityUpdatesEndTime',
        'PauseUpdatesStartTime', 'PauseUpdatesExpiryTime'
    )
    $state = [ordered]@{
        WasPaused = $false
        Values    = @{}
    }
    try {
        if (Test-Path -LiteralPath $wuKey) {
            $props = Get-ItemProperty -Path $wuKey -ErrorAction SilentlyContinue
            foreach ($n in $names) {
                $val = $props.$n
                if ($null -ne $val -and [string]$val -ne '') {
                    $state.Values[$n] = [string]$val
                }
            }
            if ($state.Values.ContainsKey('PauseUpdatesExpiryTime')) {
                try {
                    $exp = [datetimeoffset]::Parse($state.Values['PauseUpdatesExpiryTime'])
                    if ($exp -gt [datetimeoffset]::UtcNow) {
                        $state.WasPaused = $true
                    }
                } catch { }
            }
        }
    } catch { }

    Initialize-SavioFolders
    ($state | ConvertTo-Json -Depth 4) | Set-Content -Path $script:PauseBackupFile -Encoding Ascii

    $polWarns = Get-WuStorePolicyWarnings
    foreach ($pw in $polWarns) {
        Write-AppLog "[Policy] Phat hien chinh sach chan WU/Store: $pw" 'WARN' $Sync
    }

    if ($state.WasPaused) {
        Write-AppLog 'Windows Update dang Pause - tam mo dung trong luc cai goi ngon ngu (se bat Pause lai ngay sau buoc nay)...' 'INFO' $Sync
        foreach ($n in $names) {
            Remove-ItemProperty -Path $wuKey -Name $n -ErrorAction SilentlyContinue
        }
    }

    # IMPORTANT: Both wuauserv AND UsoSvc MUST be running for Install-Language on Win11!
    # (Stopping UsoSvc causes Install-Language to deadlock/timeout at 180s; we do NOT run UsoClient StartScan,
    #  and we restore Pause keys immediately in finally to avoid unwanted Cumulative Updates.)
    foreach ($svcName in @('wuauserv', 'UsoSvc')) {
        try {
            $svc = Get-Service -Name $svcName -ErrorAction SilentlyContinue
            if ($svc) {
                if ($svc.StartType -eq 'Disabled') {
                    Write-AppLog "Dich vu $svcName dang bi Disabled - kenh Windows Update co the khong hoat dong." 'WARN' $Sync
                } elseif ($svcName -eq 'wuauserv' -and $state.WasPaused -and $svc.Status -eq 'Running') {
                    Restart-Service -Name 'wuauserv' -Force -ErrorAction SilentlyContinue
                } elseif ($svc.Status -ne 'Running') {
                    Start-Service -Name $svcName -ErrorAction SilentlyContinue
                }
            }
        } catch { }
    }

    return $state
}

function Exit-WuPauseRestore {
    param($BackupState, [hashtable]$Sync = $null)
    $wuKey = 'HKLM:\SOFTWARE\Microsoft\WindowsUpdate\UX\Settings'

    if ($null -eq $BackupState -and (Test-Path -LiteralPath $script:PauseBackupFile)) {
        try {
            $raw = Get-Content -LiteralPath $script:PauseBackupFile -Raw | ConvertFrom-Json
            $vals = @{}
            if ($raw.Values) {
                foreach ($p in $raw.Values.PSObject.Properties) { $vals[$p.Name] = [string]$p.Value }
            }
            $BackupState = [ordered]@{
                WasPaused = [bool]$raw.WasPaused
                Values    = $vals
            }
        } catch { }
    }

    if ($BackupState -and $BackupState.WasPaused) {
        try {
            if (-not (Test-Path -LiteralPath $wuKey)) { New-Item -Path $wuKey -Force | Out-Null }
            foreach ($kv in $BackupState.Values.GetEnumerator()) {
                New-ItemProperty -Path $wuKey -Name $kv.Key -PropertyType String -Value $kv.Value -Force -ErrorAction SilentlyContinue | Out-Null
            }
            $wuSvc = Get-Service -Name 'wuauserv' -ErrorAction SilentlyContinue
            if ($wuSvc -and $wuSvc.Status -eq 'Running') {
                Restart-Service -Name 'wuauserv' -Force -ErrorAction SilentlyContinue
            }
            Write-AppLog 'Da bat lai trang thai Pause Windows Update ngay lap tuc.' 'INFO' $Sync
        } catch {
            Write-AppLog "Khong khoi phuc duoc Pause Windows Update: $($_.Exception.Message)" 'WARN' $Sync
        }
    }
    Remove-Item -LiteralPath $script:PauseBackupFile -Force -ErrorAction SilentlyContinue
}

# ==============================================================================
# 5. FAST DOWNLOAD, PACKAGE VERIFICATION & AUTOMATED ESD -> CAB CONVERTER
# ==============================================================================
function Test-DisplayPackInstalled {
    param([string]$Tag)
    $meta = Resolve-LanguageMeta -Tag $Tag
    $normTag = $meta.Tag

    try {
        if (Get-Command Get-InstalledLanguage -ErrorAction SilentlyContinue) {
            $l = Get-InstalledLanguage -Language $normTag -ErrorAction SilentlyContinue
            if ($null -ne $l -and (($l.LanguagePacks -join ' ') -match 'LpCab|LXP')) {
                return $true
            }
        }
    } catch { }

    try {
        $pkgs = Get-WindowsPackage -Online -ErrorAction SilentlyContinue | Where-Object {
            $_.PackageName -match 'Client-LanguagePack-Package' -and
            $_.PackageName -match [regex]::Escape($normTag) -and
            $_.PackageState -in @('Installed', 'InstallPending')
        }
        if ($pkgs) { return $true }
    } catch { }

    $key = $normTag.Replace('-', '').ToLowerInvariant()
    try {
        $apx = Get-AppxPackage -AllUsers -ErrorAction SilentlyContinue | Where-Object {
            $_.Name -like '*LanguageExperiencePack*' -and
            ($_.Name.Replace('-', '').Replace('.', '').ToLowerInvariant() -like "*$key*")
        }
        if (-not $apx) {
            $apx = Get-AppxPackage -ErrorAction SilentlyContinue | Where-Object {
                $_.Name -like '*LanguageExperiencePack*' -and
                ($_.Name.Replace('-', '').Replace('.', '').ToLowerInvariant() -like "*$key*")
            }
        }
        if ($apx) { return $true }
    } catch { }

    return $false
}

function Test-FullMuiInstalled {
    param([string]$Tag)
    $meta = Resolve-LanguageMeta -Tag $Tag
    $normTag = $meta.Tag
    try {
        if (Get-Command Get-InstalledLanguage -ErrorAction SilentlyContinue) {
            $l = Get-InstalledLanguage -Language $normTag -ErrorAction SilentlyContinue
            if ($null -ne $l -and (($l.LanguagePacks -join ' ') -match 'LpCab')) {
                return $true
            }
        }
    } catch { }
    try {
        $pkgs = Get-WindowsPackage -Online -ErrorAction SilentlyContinue | Where-Object {
            $_.PackageName -match 'Client-LanguagePack-Package' -and
            $_.PackageName -match [regex]::Escape($normTag) -and
            $_.PackageState -in @('Installed', 'InstallPending')
        }
        if ($pkgs) { return $true }
    } catch { }
    return $false
}

function Test-LipCabInstalled {
    param([string]$Tag)
    $meta = Resolve-LanguageMeta -Tag $Tag
    $normTag = $meta.Tag
    try {
        if (Get-Command Get-InstalledLanguage -ErrorAction SilentlyContinue) {
            $l = Get-InstalledLanguage -Language $normTag -ErrorAction SilentlyContinue
            if ($null -ne $l -and (($l.LanguagePacks -join ' ') -match 'LpCab')) { return $true }
        }
    } catch { }
    try {
        $cbsRoot = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\Packages'
        $hit = Get-ChildItem -Path $cbsRoot -ErrorAction SilentlyContinue | Where-Object {
            $_.PSChildName -match "(?i)(LIP-LanguagePack|Client-LanguagePack)-Package.*~$([regex]::Escape($normTag))~"
        }
        foreach ($ck in $hit) {
            $st = (Get-ItemProperty -Path $ck.PSPath -Name 'CurrentState' -ErrorAction SilentlyContinue).CurrentState
            if ($st -eq 112 -or $st -eq 128) { return $true }
        }
    } catch { }
    try {
        # Note: Windows ships 7-13 stub .mui files (comctl32/mlang) in System32\<tag> for ALL languages!
        # Only a genuinely installed LIP/LP CAB provides shell32.dll.mui or explorer.exe.mui.
        $shellMui = Join-Path $env:SystemRoot "System32\$normTag\shell32.dll.mui"
        $expMui = Join-Path $env:SystemRoot "$normTag\explorer.exe.mui"
        if ((Test-Path -LiteralPath $shellMui) -or (Test-Path -LiteralPath $expMui)) {
            return $true
        }
    } catch { }
    return $false
}

function Test-LxpOverlayRegistered {
    param([string]$Tag)
    $meta = Resolve-LanguageMeta -Tag $Tag
    $normTag = $meta.Tag
    try {
        $ovPath = "HKLM:\SOFTWARE\Microsoft\LanguageOverlay\OverlayPackages\$normTag"
        if (Test-Path -LiteralPath $ovPath) {
            $ov = Get-ItemProperty -Path $ovPath -ErrorAction SilentlyContinue
            if ($ov -and $ov.Latest -and (Test-Path -LiteralPath ([string]$ov.Latest))) {
                return $true
            }
        }
    } catch { }
    return $false
}

function Resolve-LanguageBasicCapabilityName {
    param([string]$Tag)
    $meta = Resolve-LanguageMeta -Tag $Tag
    $normTag = $meta.Tag
    try {
        $cap = Get-WindowsCapability -Online -Name "Language.Basic~~~$normTag*" -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($cap -and $cap.Name) { return [string]$cap.Name }
    } catch { }
    # Official Windows capability naming uses ONE tilde before 0.0.1.0 (Language.Basic~~~vi-VN~0.0.1.0)
    return "Language.Basic~~~$normTag~0.0.1.0"
}

function Test-BasicCapabilityInstalled {
    param([string]$Tag)
    $meta = Resolve-LanguageMeta -Tag $Tag
    $normTag = $meta.Tag
    # 1) Fast CBS Registry check (112=Installed, 128=InstallPending)
    try {
        $cbsRoot = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\Packages'
        $hit = Get-ChildItem -Path $cbsRoot -ErrorAction SilentlyContinue | Where-Object {
            $_.PSChildName -match "(?i)LanguageFeatures-Basic-$([regex]::Escape($normTag))"
        }
        foreach ($ck in $hit) {
            $st = (Get-ItemProperty -Path $ck.PSPath -Name 'CurrentState' -ErrorAction SilentlyContinue).CurrentState
            if ($st -eq 112 -or $st -eq 128) { return $true }
        }
    } catch { }
    # 2) Capability check with correct single-tilde name (Language.Basic~~~<tag>~0.0.1.0)
    try {
        $cap = Get-WindowsCapability -Online -Name "Language.Basic~~~$normTag~0.0.1.0" -ErrorAction SilentlyContinue
        if (-not $cap) {
            $cap = Get-WindowsCapability -Online -Name "Language.Basic~~~$normTag*" -ErrorAction SilentlyContinue | Select-Object -First 1
        }
        if ($null -ne $cap -and $cap.State -in @('Installed', 'InstallPending')) { return $true }
    } catch { }
    try {
        $pkg = Get-WindowsPackage -Online -ErrorAction SilentlyContinue | Where-Object {
            $_.PackageName -match "LanguageFeatures-Basic-$([regex]::Escape($normTag))" -and
            $_.PackageState -in @('Installed', 'InstallPending')
        }
        if ($pkg) { return $true }
    } catch { }
    return $false
}

function Invoke-FastFileDownload {
    param(
        [string]$Url,
        [string]$OutFile,
        [string]$ExpectedSha256 = '',
        [string]$Label = 'file',
        [int]$RangeStart = 20,
        [int]$RangeEnd = 48,
        [hashtable]$Sync = $null
    )
    Ensure-NativeModuleLoaded
    Test-CancelRequested -Sync $Sync
    Write-AppLog "Dang tai $Label (multi-connection HTTP)..." 'INFO' $Sync
    Set-UiProgress -Sync $Sync -Status "Dang ket noi tai $Label..." -Percent $RangeStart -SoftMax ([Math]::Min($RangeEnd, $RangeStart + 2)) -Style 'Continuous'

    $cb = [Action[long, long, double]]{
        param($done, $total, $mbps)
        if ($null -ne $Sync) {
            $doneMb = [math]::Round($done / 1MB, 1)
            $spd = [math]::Round($mbps, 1)
            if ($total -gt 0) {
                $dlPct = [int][math]::Min(100, [math]::Floor(($done * 100.0) / $total))
                $mapped = $RangeStart + [int][math]::Floor((($RangeEnd - $RangeStart) * $dlPct) / 100.0)
                $totMb = [math]::Round($total / 1MB, 1)
                Set-UiProgress -Sync $Sync -Status "Dang tai $Label`: $doneMb / $totMb MB ($dlPct% - $spd MB/s)" -Percent $mapped -Style 'Continuous'
            } else {
                $midPct = [Math]::Min($RangeEnd, $RangeStart + 4)
                Set-UiProgress -Sync $Sync -Status "Dang tai $Label`: $doneMb MB ($spd MB/s)" -Percent $midPct -SoftMax $RangeEnd -Style 'Continuous'
            }
        }
    }
    $cancelFn = [Func[bool]]{
        if ($null -ne $Sync -and $Sync.CancelRequested) { return $true }
        return $false
    }

    [SavioLangNative.FastDownloader]::DownloadFile($Url, $OutFile, 4, $cb, $cancelFn)

    if (-not (Test-Path -LiteralPath $OutFile)) {
        throw "Khong tim thay file sau khi tai: $OutFile"
    }
    if (-not [string]::IsNullOrEmpty($ExpectedSha256)) {
        Set-UiProgress -Sync $Sync -Status "Dang kiem tra toan ven SHA-256 cho $Label..." -Percent $RangeEnd -Style 'Continuous'
        $actual = (Get-FileHash -LiteralPath $OutFile -Algorithm SHA256).Hash
        if ($actual -ine $ExpectedSha256) {
            Remove-Item -LiteralPath $OutFile -Force -ErrorAction SilentlyContinue
            throw "Sai SHA-256 checksum cho $Label (ky vong $ExpectedSha256, thuc te $actual)"
        }
        Write-AppLog "Da xac minh SHA-256 thanh cong cho $Label." 'OK' $Sync
    }
}

function Remove-DirectoryForceWithAcl {
    param([string]$DirPath)
    if (-not (Test-Path -LiteralPath $DirPath)) { return }
    try {
        Remove-Item -LiteralPath $DirPath -Recurse -Force -ErrorAction Stop
    } catch {
        try {
            $null = Invoke-CapturedProcess -FilePath 'cmd.exe' -Arguments "/c `"takeown /F `"`"$DirPath`"`" /R /D Y >nul 2>&1 & icacls `"`"$DirPath`"`" /grant Administrators:F /T /Q >nul 2>&1`"" -TimeoutMs 60000
            Remove-Item -LiteralPath $DirPath -Recurse -Force -ErrorAction SilentlyContinue
        } catch { }
    }
}

function Invoke-CapturedProcess {
    param(
        [string]$FilePath,
        [string]$Arguments,
        [int]$TimeoutMs = 900000,
        [hashtable]$Sync = $null,
        [int]$RangeStart = -1,
        [int]$RangeEnd = -1,
        [string]$ProgressLabel = ''
    )
    if ($null -ne $Sync) {
        Ensure-NativeModuleLoaded
        Test-CancelRequested -Sync $Sync
        $pctCb = $null
        if ($RangeStart -ge 0 -and $RangeEnd -gt $RangeStart) {
            $pctCb = [Action[double]]{
                param($p)
                $mapped = $RangeStart + [int][math]::Floor((($RangeEnd - $RangeStart) * $p) / 100.0)
                $stTxt = if (-not [string]::IsNullOrEmpty($ProgressLabel)) {
                    "$ProgressLabel ($([int][math]::Round($p))%)"
                } else { '' }
                Set-UiProgress -Sync $Sync -Status $stTxt -Percent $mapped -SoftMax $RangeEnd -Style 'Continuous'
            }
        }
        $cancelFn = [Func[bool]]{
            if ($null -ne $Sync -and $Sync.CancelRequested) { return $true }
            return $false
        }
        $r = [SavioLangNative.ProcessRunner]::Run($FilePath, $Arguments, $TimeoutMs, $pctCb, $cancelFn)
        return [PSCustomObject]@{
            ExitCode = $r.ExitCode
            StdOut   = $r.StdOut
            StdErr   = $r.StdErr
        }
    }

    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $FilePath
    $psi.Arguments = $Arguments
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true

    $proc = New-Object System.Diagnostics.Process
    $proc.StartInfo = $psi
    $outSb = New-Object System.Text.StringBuilder
    $errSb = New-Object System.Text.StringBuilder

    $null = $proc.Start()
    $outTask = $proc.StandardOutput.ReadToEndAsync()
    $errTask = $proc.StandardError.ReadToEndAsync()
    if (-not $proc.WaitForExit($TimeoutMs)) {
        try { $proc.Kill() } catch { }
        throw "Tien trinh $FilePath qua thoi gian cho ($($TimeoutMs / 1000)s)"
    }
    [void]$outSb.Append($outTask.GetAwaiter().GetResult())
    [void]$errSb.Append($errTask.GetAwaiter().GetResult())
    return [PSCustomObject]@{
        ExitCode = $proc.ExitCode
        StdOut   = $outSb.ToString().Trim()
        StdErr   = $errSb.ToString().Trim()
    }
}

function Install-CabPackage {
    param(
        [string]$CabPath,
        [int]$RangeStart = 60,
        [int]$RangeEnd = 66,
        [hashtable]$Sync = $null
    )
    if (-not (Test-Path -LiteralPath $CabPath)) { throw "Khong tim thay file CAB: $CabPath" }
    Test-CancelRequested -Sync $Sync
    $fileName = [System.IO.Path]::GetFileName($CabPath)
    Write-AppLog "Dang nap goi CAB vao Windows: $fileName ..." 'INFO' $Sync
    Set-UiProgress -Sync $Sync -Status "Dang cai dat goi $fileName (DISM)..." -Percent $RangeStart -SoftMax $RangeEnd -Style 'Continuous'

    # Use dism.exe directly first so we get real-time DISM stdout % progress AND instant Cancel support
    $res = Invoke-CapturedProcess -FilePath 'dism.exe' -Arguments "/Online /Add-Package /PackagePath:`"$CabPath`" /NoRestart" -Sync $Sync -RangeStart $RangeStart -RangeEnd $RangeEnd -ProgressLabel "Dang nap goi $fileName vao Windows"
    if ($res.ExitCode -eq 0 -or $res.ExitCode -eq 3010) {
        Set-UiProgress -Sync $Sync -Percent $RangeEnd -Style 'Continuous'
        Write-AppLog "DISM da cai dat thanh cong $fileName (ExitCode=$($res.ExitCode))." 'OK' $Sync
        return $true
    }

    Write-AppLog "dism.exe tra ve ma $($res.ExitCode), thu lai bang Add-WindowsPackage..." 'WARN' $Sync
    try {
        Add-WindowsPackage -Online -PackagePath $CabPath -NoRestart -ErrorAction Stop | Out-Null
        Set-UiProgress -Sync $Sync -Percent $RangeEnd -Style 'Continuous'
        Write-AppLog "Da cai dat thanh cong $fileName qua Add-WindowsPackage." 'OK' $Sync
        return $true
    } catch {
        $detail = if ($res.StdErr) { $res.StdErr } elseif ($res.StdOut) { ($res.StdOut -split "`r?`n" | Select-Object -Last 4) -join ' | ' } else { $_.Exception.Message }
        throw "DISM tra ve ma loi $($res.ExitCode) khi cai $fileName ($detail)"
    }
}

function ConvertFrom-LanguageEsdToCab {
    param(
        [string]$EsdPath,
        [string]$OutCabPath = '',
        [switch]$KeepCab,
        [int]$RangeStart = 48,
        [int]$RangeEnd = 62,
        [hashtable]$Sync = $null
    )
    if (-not (Test-Path -LiteralPath $EsdPath)) { throw "Khong tim thay file ESD: $EsdPath" }
    Ensure-NativeModuleLoaded
    Initialize-SavioFolders
    Test-CancelRequested -Sync $Sync

    $baseName = [System.IO.Path]::GetFileNameWithoutExtension($EsdPath)
    $guid = ([Guid]::NewGuid().ToString('N')).Substring(0, 8)
    # Keep staging paths short so WinSxS component paths stay safely below MAX_PATH (260)
    $extractDir = Join-Path $script:StagingRoot "e_$guid"
    $ddfPath = Join-Path $script:StagingRoot "d_$guid.ddf"
    $cabOutDir = Join-Path $script:StagingRoot "c_$guid"
    $cabFileName = "$baseName.cab"
    $generatedCab = Join-Path $cabOutDir $cabFileName
    $movedOut = $false

    $span = [Math]::Max(3, $RangeEnd - $RangeStart)
    $mid1 = $RangeStart + [int][math]::Floor($span * 0.35)
    $mid2 = $RangeStart + [int][math]::Floor($span * 0.65)

    New-Item -ItemType Directory -Path $extractDir, $cabOutDir -Force | Out-Null
    try {
        Write-AppLog "Buoc ESD->CAB [1/3]: Dang giai nen anh ESD ($baseName)..." 'INFO' $Sync
        Set-UiProgress -Sync $Sync -Status 'Buoc ESD->CAB [1/3]: Dang giai nen goi ESD (DISM)...' -Percent $RangeStart -SoftMax $mid1 -Style 'Continuous'
        $pApply = Invoke-CapturedProcess -FilePath 'dism.exe' -Arguments "/Apply-Image /ImageFile:`"$EsdPath`" /Index:1 /ApplyDir:`"$extractDir`"" -Sync $Sync -RangeStart $RangeStart -RangeEnd $mid1 -ProgressLabel 'Buoc ESD->CAB [1/3]: Giai nen ESD'
        if ($pApply.ExitCode -ne 0) {
            throw "DISM /Apply-Image that bai (ExitCode=$($pApply.ExitCode)): $($pApply.StdOut)"
        }

        if (-not (Test-Path -LiteralPath (Join-Path $extractDir 'update.mum'))) {
            $anyMum = Get-ChildItem -LiteralPath $extractDir -Filter '*.mum' -ErrorAction SilentlyContinue | Select-Object -First 1
            if (-not $anyMum) {
                throw 'File ESD khong chua cau truc goi CBS (thieu update.mum).'
            }
        }

        Test-CancelRequested -Sync $Sync
        Write-AppLog 'Buoc ESD->CAB [2/3]: Dang giai ma WinSxS manifests (msdelta/cabinet)...' 'INFO' $Sync
        Set-UiProgress -Sync $Sync -Status 'Buoc ESD->CAB [2/3]: Dang giai ma manifests (DCM/DCN/DCS)...' -Percent $mid1 -SoftMax $mid2 -Style 'Continuous'
        $manCb = [Action[int, int]]{
            param($doneM, $totM)
            if ($null -ne $Sync -and $totM -gt 0) {
                $mPct = [int][math]::Floor(($doneM * 100.0) / $totM)
                $mapped = $mid1 + [int][math]::Floor((($mid2 - $mid1) * $mPct) / 100.0)
                Set-UiProgress -Sync $Sync -Status "Buoc ESD->CAB [2/3]: Giai ma manifests $doneM / $totM ($mPct%)..." -Percent $mapped -Style 'Continuous'
            }
        }
        $manCancel = [Func[bool]]{
            if ($null -ne $Sync -and $Sync.CancelRequested) { return $true }
            return $false
        }
        $expanded = [SavioLangNative.SxsExpand]::ExpandManifestDirectory($extractDir, $script:WcpSrcManifestGzipB64, $manCb, $manCancel)
        Write-AppLog "Da giai ma $expanded file .manifest thanh cong." 'OK' $Sync

        Test-CancelRequested -Sync $Sync
        Write-AppLog 'Buoc ESD->CAB [3/3]: Dang dong goi thanh file .CAB bang makecab.exe...' 'INFO' $Sync
        Set-UiProgress -Sync $Sync -Status 'Buoc ESD->CAB [3/3]: Dang dong goi file .CAB (makecab)...' -Percent $mid2 -SoftMax $RangeEnd -Style 'Continuous'

        $sb = New-Object System.Text.StringBuilder
        [void]$sb.AppendLine('.OPTION EXPLICIT')
        [void]$sb.AppendLine(".Set CabinetNameTemplate=$cabFileName")
        [void]$sb.AppendLine(".Set DiskDirectory1=$cabOutDir")
        [void]$sb.AppendLine('.Set CompressionType=MSZIP')
        [void]$sb.AppendLine('.Set FolderSizeThreshold=5000000')
        [void]$sb.AppendLine('.Set Cabinet=on')
        [void]$sb.AppendLine('.Set Compress=on')
        [void]$sb.AppendLine('.Set MaxDiskSize=0')
        [void]$sb.AppendLine('.Set MaxCabinetSize=0')
        [void]$sb.AppendLine('.Set InfFileName=NUL')
        [void]$sb.AppendLine('.Set RptFileName=NUL')
        [void]$sb.AppendLine('.Set UniqueFiles=OFF')

        $srcRoot = (Get-Item -LiteralPath $extractDir).FullName
        $allFiles = Get-ChildItem -LiteralPath $srcRoot -Recurse -File
        $grouped = $allFiles | Group-Object { $_.DirectoryName }
        foreach ($g in $grouped) {
            $relDir = ''
            if ($g.Name.Length -gt $srcRoot.Length) {
                $relDir = $g.Name.Substring($srcRoot.Length + 1)
            }
            [void]$sb.AppendLine(".Set DestinationDir=$relDir")
            foreach ($f in $g.Group) {
                [void]$sb.AppendLine(('"' + $f.FullName + '" "' + $f.Name + '"'))
            }
        }
        [System.IO.File]::WriteAllText($ddfPath, $sb.ToString(), [System.Text.Encoding]::ASCII)

        $pCab = Invoke-CapturedProcess -FilePath 'makecab.exe' -Arguments "/F `"$ddfPath`"" -Sync $Sync -RangeStart $mid2 -RangeEnd $RangeEnd -ProgressLabel 'Buoc ESD->CAB [3/3]: Dong goi .CAB'
        if ($pCab.ExitCode -ne 0 -or -not (Test-Path -LiteralPath $generatedCab)) {
            throw "makecab.exe that bai (ExitCode=$($pCab.ExitCode)): $($pCab.StdOut) $($pCab.StdErr)"
        }

        $finalCab = $generatedCab
        if (-not [string]::IsNullOrEmpty($OutCabPath)) {
            $outParent = [System.IO.Path]::GetDirectoryName($OutCabPath)
            if ($outParent -and -not (Test-Path -LiteralPath $outParent)) {
                New-Item -ItemType Directory -Path $outParent -Force | Out-Null
            }
            Move-Item -LiteralPath $generatedCab -Destination $OutCabPath -Force
            $finalCab = $OutCabPath
            $movedOut = $true
        }
        if ($KeepCab) {
            $desktopCab = Join-Path ([Environment]::GetFolderPath('Desktop')) $cabFileName
            Copy-Item -LiteralPath $finalCab -Destination $desktopCab -Force
            Write-AppLog "Da luu ban sao file CAB ra Desktop: $desktopCab" 'OK' $Sync
        }

        Set-UiProgress -Sync $Sync -Percent $RangeEnd -Style 'Continuous'
        $cabSizeMB = [math]::Round((Get-Item -LiteralPath $finalCab).Length / 1MB, 1)
        Write-AppLog "Chuyen doi ESD -> CAB hoan tat: $finalCab ($cabSizeMB MB)." 'OK' $Sync
        return $finalCab
    } finally {
        Remove-DirectoryForceWithAcl -DirPath $extractDir
        Remove-Item -LiteralPath $ddfPath -Force -ErrorAction SilentlyContinue
        if ((-not [string]::IsNullOrEmpty($OutCabPath)) -or $movedOut -or -not (Test-Path -LiteralPath $generatedCab)) {
            Remove-DirectoryForceWithAcl -DirPath $cabOutDir
        }
    }
}

# ==============================================================================
# 6. DOWNLOAD & INSTALL SOURCES (Windows Update -> MS Store Winget -> UUPDump)
# ==============================================================================
function Find-WingetExe {
    $cmd = Get-Command 'winget.exe' -ErrorAction SilentlyContinue
    if ($cmd -and (Test-Path -LiteralPath $cmd.Source)) { return $cmd.Source }

    $userApps = Join-Path $env:LOCALAPPDATA 'Microsoft\WindowsApps\winget.exe'
    if (Test-Path -LiteralPath $userApps) { return $userApps }

    $progApps = Get-ChildItem -Path (Join-Path $env:ProgramFiles 'WindowsApps') -Filter 'Microsoft.DesktopAppInstaller_*' -Directory -ErrorAction SilentlyContinue |
        Sort-Object Name -Descending
    foreach ($dir in $progApps) {
        $cand = Join-Path $dir.FullName 'winget.exe'
        if (Test-Path -LiteralPath $cand) { return $cand }
    }
    return $null
}

function Get-WingetOutputSummary {
    param([string]$StdOut, [string]$StdErr)
    $combined = @($StdOut, $StdErr) -join "`n"
    if ([string]::IsNullOrWhiteSpace($combined)) { return '' }
    # Strip ANSI escape sequences and spinner-only lines
    $clean = [regex]::Replace($combined, '\x1B\[[0-9;?]*[A-Za-z]', '')
    $lines = @($clean -split "`r?`n" | ForEach-Object { $_.Trim() } | Where-Object {
        $_ -ne '' -and $_ -notmatch '^[\-\|\\/\s\.\u2580-\u259F\u2800-\u28FF]+$'
    })
    if ($lines.Count -eq 0) { return '' }
    $picked = @($lines | Where-Object { $_ -match '(?i)error|fail|cert|0x|not found|denied|unable|block|already|success|install' } | Select-Object -Last 3)
    if ($picked.Count -eq 0) { $picked = @($lines | Select-Object -Last 3) }
    $text = ($picked -join ' | ')
    if ($text.Length -gt 280) { $text = $text.Substring(0, 280) + '...' }
    return $text
}

function Get-WingetBypassPinningState {
    param([string]$WingetPath)
    try {
        $p = Invoke-CapturedProcess -FilePath $WingetPath -Arguments 'settings export' -TimeoutMs 15000
        if ($p.ExitCode -eq 0 -and -not [string]::IsNullOrWhiteSpace($p.StdOut)) {
            $jsonStart = $p.StdOut.IndexOf('{')
            if ($jsonStart -ge 0) {
                $obj = $p.StdOut.Substring($jsonStart) | ConvertFrom-Json
                if ($null -ne $obj.adminSettings -and $null -ne $obj.adminSettings.PSObject.Properties['BypassCertificatePinningForMicrosoftStore']) {
                    return [bool]$obj.adminSettings.BypassCertificatePinningForMicrosoftStore
                }
            }
        }
    } catch { }
    return $null
}

function Install-AppxLxpPackage {
    param(
        [string]$PackagePath,
        [string]$Label = '',
        [hashtable]$Sync = $null
    )
    if (-not $Label) { $Label = [System.IO.Path]::GetFileName($PackagePath) }
    $provOk = $false
    $userOk = $false

    Write-AppLog "[LXP 1/2] Dang nap Provisioned LXP cho toan bo nguoi dung ($Label)..." 'INFO' $Sync
    try {
        Add-AppxProvisionedPackage -Online -PackagePath $PackagePath -SkipLicense -ErrorAction Stop | Out-Null
        $provOk = $true
        Write-AppLog "[LXP 1/2] Add-AppxProvisionedPackage thanh cong." 'OK' $Sync
    } catch {
        Write-AppLog "[LXP 1/2] Add-AppxProvisionedPackage bo qua ($($_.Exception.Message)); tiep tuc dang ky cho user hien tai..." 'WARN' $Sync
    }

    Write-AppLog "[LXP 2/2] Dang dang ky LXP cho tai khoan hien tai ($Label)..." 'INFO' $Sync
    try {
        Add-AppxPackage -Path $PackagePath -ErrorAction Stop
        $userOk = $true
        Write-AppLog "[LXP 2/2] Add-AppxPackage thanh cong." 'OK' $Sync
    } catch {
        if (-not $provOk) { throw $_ }
        Write-AppLog "[LXP 2/2] Add-AppxPackage canh bao (goi da duoc Provisioned): $($_.Exception.Message)" 'WARN' $Sync
    }
    return ($provOk -or $userOk)
}

function Install-FromWindowsUpdate {
    param(
        [string]$Tag,
        [ValidateSet('Full', 'Display', 'Keyboard')]
        [string]$Mode,
        [int]$InstallLangTimeoutSec = 180,
        [switch]$SkipDisplayInstall,
        [bool]$ManageWuPause = $false,
        [hashtable]$Sync = $null
    )
    Write-AppLog "Thu tai va cai $Tag tu Windows Update..." 'INFO' $Sync
    Set-UiProgress -Sync $Sync -Status "Dang ket noi Windows Update cho $Tag..." -Percent 12 -SoftMax 18 -Style 'Continuous'

    $wuBackup = $null
    try {
        Test-CancelRequested -Sync $Sync
        if ($ManageWuPause) {
            $wuBackup = Enter-WuUnpause -Sync $Sync
        }

        if ($Mode -eq 'Full' -or $Mode -eq 'Keyboard') {
            # Step 1: Install Language.Basic ALONE first (~1-15 MB, critical for typing/IME like Pinyin/Telex/Hangul).
            # Never bundle with huge ~120MB CJK supplemental fonts so a font timeout can NEVER roll back Basic typing!
            $basicCapName = Resolve-LanguageBasicCapabilityName -Tag $Tag
            if (-not (Test-BasicCapabilityInstalled -Tag $Tag)) {
                try {
                    Set-UiProgress -Sync $Sync -Status "Dang cai goi ban phim/go chu ($basicCapName) qua Windows Update..." -Percent 14 -SoftMax 25 -Style 'Continuous'
                    Write-AppLog "[WU Basic] Dang cai $basicCapName (doc lap, gioi han 240s)..." 'INFO' $Sync
                    $dr1 = Invoke-CapturedProcess -FilePath 'dism.exe' -Arguments "/Online /Add-Capability /CapabilityName:$basicCapName" -TimeoutMs 240000 -Sync $Sync -RangeStart 14 -RangeEnd 25 -ProgressLabel "Dang cai $basicCapName"
                    if ($dr1.ExitCode -eq 0 -or $dr1.ExitCode -eq 3010) {
                        Set-UiProgress -Sync $Sync -Percent 25 -Style 'Continuous'
                        if (Test-BasicCapabilityInstalled -Tag $Tag) {
                            Write-AppLog "Da cai dat va xac nhan $basicCapName qua Windows Update." 'OK' $Sync
                        } else {
                            Write-AppLog "DISM /Add-Capability ($basicCapName) tra ve $($dr1.ExitCode) nhung chua xac nhan trang thai Installed." 'WARN' $Sync
                        }
                    } else {
                        Write-AppLog "DISM /Add-Capability ($basicCapName) tra ve ma $($dr1.ExitCode), thu lai bang Add-WindowsCapability..." 'WARN' $Sync
                        Add-WindowsCapability -Online -Name $basicCapName -ErrorAction Stop | Out-Null
                        if (Test-BasicCapabilityInstalled -Tag $Tag) {
                            Write-AppLog "Da cai dat va xac nhan $basicCapName qua Windows Update." 'OK' $Sync
                        } else {
                            Write-AppLog "Add-WindowsCapability ($basicCapName) chay xong nhung chua xac nhan trang thai Installed." 'WARN' $Sync
                        }
                    }
                } catch {
                    if ($_.Exception -is [System.OperationCanceledException] -or $_.Exception.Message -match 'Da huy') { throw $_ }
                    Write-AppLog "Cai dat $basicCapName khong thanh cong: $($_.Exception.Message)" 'WARN' $Sync
                }
            }

            # Step 2: Optional CJK/Thai supplemental fonts in a SEPARATE DISM call (300s timeout; failure never hurts Basic typing)
            if ($Mode -eq 'Full') {
                Test-CancelRequested -Sync $Sync
                $fontCapMap = @{
                    'ko-kr' = 'Language.Fonts.Kore~~~und-KORE~0.0.1.0'
                    'ja-jp' = 'Language.Fonts.Jpan~~~und-JPAN~0.0.1.0'
                    'zh-cn' = 'Language.Fonts.Hans~~~und-HANS~0.0.1.0'
                    'zh-tw' = 'Language.Fonts.Hant~~~und-HANT~0.0.1.0'
                    'th-th' = 'Language.Fonts.Thai~~~und-THAI~0.0.1.0'
                }
                $fontCap = $fontCapMap[$Tag.ToLowerInvariant()]
                if ($fontCap) {
                    $needFont = $false
                    try {
                        $fc = Get-WindowsCapability -Online -Name $fontCap -ErrorAction SilentlyContinue
                        if ($fc -and $fc.State -eq 'NotPresent') { $needFont = $true }
                    } catch { }
                    if ($needFont) {
                        try {
                            Set-UiProgress -Sync $Sync -Status "Dang cai goi font bo sung ($fontCap)..." -Percent 26 -SoftMax 32 -Style 'Continuous'
                            Write-AppLog "[WU Font] Dang cai goi font bo sung $fontCap (gioi han 300s)..." 'INFO' $Sync
                            $drf = Invoke-CapturedProcess -FilePath 'dism.exe' -Arguments "/Online /Add-Capability /CapabilityName:$fontCap" -TimeoutMs 300000 -Sync $Sync -RangeStart 26 -RangeEnd 32 -ProgressLabel "Dang cai font $fontCap"
                            if ($drf.ExitCode -eq 0 -or $drf.ExitCode -eq 3010) {
                                Set-UiProgress -Sync $Sync -Percent 32 -Style 'Continuous'
                                Write-AppLog "[WU Font] Da cai dat thanh cong $fontCap." 'OK' $Sync
                            } else {
                                Write-AppLog "[WU Font] Bo qua $fontCap (DISM ExitCode=$($drf.ExitCode); khong anh huong bo go Basic)." 'WARN' $Sync
                            }
                        } catch {
                            if ($_.Exception -is [System.OperationCanceledException] -or $_.Exception.Message -match 'Da huy') { throw $_ }
                            Write-AppLog "[WU Font] Bo qua $fontCap ($($_.Exception.Message); khong anh huong bo go Basic)." 'WARN' $Sync
                        }
                    }
                }
            }
        }

        Test-CancelRequested -Sync $Sync
        if (-not $SkipDisplayInstall -and ($Mode -eq 'Full' -or $Mode -eq 'Display')) {
            if (Get-Command 'Install-Language' -ErrorAction SilentlyContinue) {
                try {
                    $timeoutMs = [Math]::Max(30, $InstallLangTimeoutSec) * 1000
                    $psExe = Join-Path $PSHOME 'powershell.exe'
                    if (-not (Test-Path -LiteralPath $psExe)) { $psExe = 'powershell.exe' }
                    $ilCmd = "Install-Language -Language '$Tag' -ExcludeFeatures -ErrorAction Stop | Out-Null"
                    $encIl = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($ilCmd))
                    Write-AppLog "Dang goi Install-Language ($Tag -ExcludeFeatures, gioi han cho ${InstallLangTimeoutSec}s)..." 'INFO' $Sync
                    Set-UiProgress -Sync $Sync -Status "Dang tai va cai goi hien thi $Tag tu Windows Update..." -Percent 32 -SoftMax 58 -Style 'Continuous'
                    $resIl = Invoke-CapturedProcess -FilePath $psExe -Arguments "-NoProfile -ExecutionPolicy Bypass -EncodedCommand $encIl" -TimeoutMs $timeoutMs -Sync $Sync -RangeStart 32 -RangeEnd 58 -ProgressLabel "Install-Language ($Tag)"
                    if ($resIl.ExitCode -eq 0) {
                        Set-UiProgress -Sync $Sync -Percent 60 -Style 'Continuous'
                        Write-AppLog "Install-Language ($Tag) hoan tat." 'OK' $Sync
                    } else {
                        $errDetail = if ($resIl.StdErr) { ($resIl.StdErr -split "`r?`n" | Select-Object -First 3) -join ' ' } else { "ExitCode=$($resIl.ExitCode)" }
                        Write-AppLog "Install-Language ($Tag) khong thanh cong: $errDetail" 'WARN' $Sync
                    }
                } catch {
                    if ($_.Exception -is [System.OperationCanceledException] -or $_.Exception.Message -match 'Da huy') { throw $_ }
                    Write-AppLog "Install-Language ($Tag) khong thanh cong / qua thoi gian cho: $($_.Exception.Message)" 'WARN' $Sync
                }
            } else {
                Write-AppLog 'Windows nay khong co lenh Install-Language (Win 10 cu), chuyen sang kenh du phong.' 'WARN' $Sync
            }
            $wuMeta = Resolve-LanguageMeta -Tag $Tag
            $wuLpOk = if ($wuMeta.IsLip) { Test-LipCabInstalled -Tag $Tag } else { Test-FullMuiInstalled -Tag $Tag }
            Write-AppLog "[WU Check] $Tag -> LpCab=$wuLpOk | OverlayReg=$(Test-LxpOverlayRegistered -Tag $Tag) | BasicCap=$(Test-BasicCapabilityInstalled -Tag $Tag)" 'INFO' $Sync
        }
    } finally {
        if ($ManageWuPause) {
            Exit-WuPauseRestore -BackupState $wuBackup -Sync $Sync
        }
    }
}

function Install-FromMicrosoftStore {
    param(
        [string]$Tag,
        [hashtable]$Sync = $null
    )
    Test-CancelRequested -Sync $Sync
    $meta = Resolve-LanguageMeta -Tag $Tag
    if (-not $meta.StoreId) { return $false }

    $winget = Find-WingetExe
    if (-not $winget) {
        Write-AppLog 'Khong tim thay winget.exe tren may, bo qua kenh Microsoft Store.' 'WARN' $Sync
        return $false
    }

    Write-AppLog "Thu cai goi LXP $Tag tu Microsoft Store qua winget ($($meta.StoreId))..." 'INFO' $Sync
    Set-UiProgress -Sync $Sync -Status "Dang tai LXP $Tag tu Microsoft Store (winget)..." -Percent 36 -SoftMax 58 -Style 'Continuous'
    $wgArgs = "install --id $($meta.StoreId) --exact --source msstore --accept-package-agreements --accept-source-agreements --disable-interactivity"
    $bypassToggled = $false
    try {
        $p = Invoke-CapturedProcess -FilePath $winget -Arguments $wgArgs -TimeoutMs 300000 -Sync $Sync -RangeStart 36 -RangeEnd 58 -ProgressLabel "Tai LXP $Tag tu Store"
        if ($p.ExitCode -ne 0) {
            $summary = Get-WingetOutputSummary -StdOut $p.StdOut -StdErr $p.StdErr
            $hexCode = ('0x{0:X8}' -f ($p.ExitCode -band 0xFFFFFFFFL))
            Write-AppLog "winget tra ve ma $($p.ExitCode) ($hexCode)$(if ($summary) { ": $summary" })." 'WARN' $Sync

            # Auto-handle 0x8A15005E (-1978335138: certificate pinning mismatch on OEM/outdated App Installer or AV SSL proxy)
            $isCertPinErr = ($p.ExitCode -eq -1978335138) -or ($summary -match '(?i)certificate|0x8a15005e')
            if ($isCertPinErr) {
                $prevBypass = Get-WingetBypassPinningState -WingetPath $winget
                if ($prevBypass -eq $false -or $null -eq $prevBypass) {
                    Write-AppLog 'Phat hien loi chung chi Store (0x8A15005E) -> tam bat BypassCertificatePinningForMicrosoftStore va thu lai...' 'INFO' $Sync
                    Set-UiProgress -Sync $Sync -Status "Dang thu lai Microsoft Store (bo qua ghim chung chi)..." -Percent 42 -SoftMax 60 -Style 'Continuous'
                    $en = Invoke-CapturedProcess -FilePath $winget -Arguments 'settings --enable BypassCertificatePinningForMicrosoftStore' -TimeoutMs 15000 -Sync $Sync
                    if ($en.ExitCode -eq 0) {
                        $bypassToggled = ($prevBypass -eq $false)
                        $p2 = Invoke-CapturedProcess -FilePath $winget -Arguments $wgArgs -TimeoutMs 300000 -Sync $Sync -RangeStart 42 -RangeEnd 60 -ProgressLabel "Tai LXP $Tag tu Store"
                        if ($p2.ExitCode -eq 0) {
                            Set-UiProgress -Sync $Sync -Percent 62 -Style 'Continuous'
                            Write-AppLog "winget cai thanh cong LXP $Tag sau khi bo qua kiem tra ghim chung chi." 'OK' $Sync
                        } else {
                            $sum2 = Get-WingetOutputSummary -StdOut $p2.StdOut -StdErr $p2.StdErr
                            $hex2 = ('0x{0:X8}' -f ($p2.ExitCode -band 0xFFFFFFFFL))
                            Write-AppLog "winget thu lai van tra ve ma $($p2.ExitCode) ($hex2)$(if ($sum2) { ": $sum2" })." 'WARN' $Sync
                        }
                    } else {
                        Write-AppLog "Khong bat duoc BypassCertificatePinningForMicrosoftStore (winget ban cu? Exit=$($en.ExitCode))." 'WARN' $Sync
                    }
                }
            }
        } else {
            Set-UiProgress -Sync $Sync -Percent 62 -Style 'Continuous'
            Write-AppLog "winget cai dat LXP $Tag tu Microsoft Store thanh cong." 'OK' $Sync
        }
    } catch {
        if ($_.Exception -is [System.OperationCanceledException] -or $_.Exception.Message -match 'Da huy') { throw $_ }
        Write-AppLog "winget gap loi: $($_.Exception.Message)" 'WARN' $Sync
    } finally {
        if ($bypassToggled) {
            try {
                $null = Invoke-CapturedProcess -FilePath $winget -Arguments 'settings --disable BypassCertificatePinningForMicrosoftStore' -TimeoutMs 15000
                Write-AppLog 'Da khoi phuc cai dat BypassCertificatePinningForMicrosoftStore ve trang thai ban dau.' 'INFO' $Sync
            } catch { }
        }
    }
    try {
        $lxpKey = $meta.Tag.Replace('-', '').ToLowerInvariant()
        $lxpFound = Get-AppxPackage -AllUsers -ErrorAction SilentlyContinue | Where-Object {
            $_.Name -like '*LanguageExperiencePack*' -and ($_.Name.Replace('-', '').Replace('.', '').ToLowerInvariant() -like "*$lxpKey*")
        } | Select-Object -First 1
        if (-not $lxpFound) {
            $lxpFound = Get-AppxPackage -ErrorAction SilentlyContinue | Where-Object {
                $_.Name -like '*LanguageExperiencePack*' -and ($_.Name.Replace('-', '').Replace('.', '').ToLowerInvariant() -like "*$lxpKey*")
            } | Select-Object -First 1
        }
        if ($lxpFound) {
            Write-AppLog "[Store] Goi LXP hien co: $($lxpFound.PackageFullName) | OverlayReg=$(Test-LxpOverlayRegistered -Tag $meta.Tag)" 'INFO' $Sync
        }
    } catch { }
    return (Test-DisplayPackInstalled -Tag $Tag)
}

function Invoke-UupApiJson {
    param(
        [string]$Uri,
        [hashtable]$Sync = $null
    )
    $delays = @(4, 8, 14)
    for ($attempt = 0; $attempt -le $delays.Count; $attempt++) {
        try {
            return Invoke-RestMethod -Uri $Uri -UseBasicParsing -TimeoutSec 25
        } catch {
            $statusCode = $null
            try { $statusCode = [int]$_.Exception.Response.StatusCode } catch { }
            if ($statusCode -eq 400) {
                throw $_
            }
            if (($statusCode -eq 429 -or $statusCode -ge 500 -or $null -eq $statusCode) -and $attempt -lt $delays.Count) {
                $waitSec = $delays[$attempt]
                Write-AppLog "UUPDump dang gioi han/ban (HTTP $statusCode), doi $waitSec giay roi thu lai..." 'WARN' $Sync
                Start-Sleep -Seconds $waitSec
                continue
            }
            throw $_
        }
    }
}

function Get-UupFileMap {
    param($FilesObj)
    $map = @{}
    if ($null -eq $FilesObj) { return $map }
    if ($FilesObj -is [System.Collections.IDictionary]) {
        foreach ($k in $FilesObj.Keys) { $map[[string]$k] = $FilesObj[$k] }
    } elseif ($null -ne $FilesObj.PSObject.Properties) {
        foreach ($p in $FilesObj.PSObject.Properties) { $map[$p.Name] = $p.Value }
    }
    return $map
}

function Install-FromUupDump {
    param(
        [string]$Tag,
        [ValidateSet('Full', 'Display', 'Keyboard')]
        [string]$Mode,
        [switch]$KeepCab,
        [hashtable]$Sync = $null
    )
    $meta = Resolve-LanguageMeta -Tag $Tag
    $normTag = $meta.Tag
    $tagLower = $normTag.ToLowerInvariant()
    $tagEsc = [regex]::Escape($normTag)

    $cv = Get-ItemProperty -Path 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion'
    $buildNumber = [string]$cv.CurrentBuildNumber
    $arch = Get-SystemArchNormalized
    $fullBuild = $null
    if ($null -ne $cv.UBR) {
        try { $fullBuild = [version]"$buildNumber.$($cv.UBR)" } catch { }
    }

    Write-AppLog "Dang tim ban Windows build $buildNumber ($arch) tren UUPDump..." 'INFO' $Sync
    Set-UiProgress -Sync $Sync -Status "Dang tra cuu build $buildNumber ($arch) tren UUPDump..." -Percent 15 -SoftMax 20 -Style 'Continuous'

    $searchBuilds = @($buildNumber)
    $buildInt = 0
    [void][int]::TryParse($buildNumber, [ref]$buildInt)
    if ($buildInt -ge 26200) {
        # Win11 25H2 (26200) shares the exact 26100 (24H2) platform base; never cross-fallback to Win11 22H2 or Win10 19045!
        $searchBuilds += '26100'
    } elseif ($buildInt -eq 22631) {
        $searchBuilds += '22621'
    }

    foreach ($searchNum in ($searchBuilds | Select-Object -Unique)) {
        $list = $null
        try {
            $list = Invoke-UupApiJson -Uri "https://api.uupdump.net/listid.php?search=$searchNum" -Sync $Sync
        } catch {
            $errBody = ''
            try {
                if ($_.Exception.Response) {
                    $srErr = New-Object System.IO.StreamReader($_.Exception.Response.GetResponseStream())
                    $errBody = $srErr.ReadToEnd()
                }
            } catch { }
            if ($errBody -match 'SEARCH_NO_RESULTS') {
                Write-AppLog "UUPDump API khong co chi muc cho build $searchNum (SEARCH_NO_RESULTS - may chu UUPDump co the dang bao tri)." 'WARN' $Sync
            } else {
                Write-AppLog "Loi truy van danh sach UUPDump ($searchNum): $($_.Exception.Message)" 'WARN' $Sync
            }
            continue
        }
        if (-not $list -or -not $list.response -or -not $list.response.builds) { continue }

        # Support BOTH object-map and array schema from api.uupdump.net/listid.php
        $rawBuilds = @()
        if ($list.response.builds -is [System.Array]) {
            $rawBuilds = $list.response.builds
        } else {
            foreach ($prop in $list.response.builds.PSObject.Properties) {
                $rawBuilds += $prop.Value
            }
        }

        $candidates = @()
        foreach ($b in $rawBuilds) {
            if ($null -eq $b -or $b.build -eq 'UNKNOWN' -or $b.arch -ne $arch) { continue }
            if ($b.title -like 'Feature update to Windows*' -or
                $b.title -like 'Windows 1*, version *' -or
                $b.title -like 'Windows 11 (*' -or
                $b.title -like 'Upgrade to Windows 11*') {
                $candidates += $b
            }
        }
        if ($candidates.Count -eq 0) { continue }

        if ($searchNum -eq $buildNumber -and $null -ne $fullBuild) {
            $fitting = @($candidates | Where-Object {
                try { ([version]$_.build) -le $fullBuild } catch { $false }
            })
            if ($fitting.Count -gt 0) { $candidates = $fitting }
        }

        $ordered = @($candidates | Sort-Object { [long]$_.created } -Descending | Select-Object -First 4)
        foreach ($cand in $ordered) {
            Test-CancelRequested -Sync $Sync
            Write-AppLog "Dang kiem tra file trong ban: $($cand.title)..." 'INFO' $Sync
            Set-UiProgress -Sync $Sync -Status "Dang lay danh sach goi tu UUPDump ($($cand.build))..." -Percent 18 -SoftMax 22 -Style 'Continuous'
            $fileMap = @{}
            $triedUrls = @(
                "https://api.uupdump.net/get.php?id=$($cand.uuid)&lang=$tagLower",
                "https://api.uupdump.net/get.php?id=$($cand.uuid)"
            )
            foreach ($u in $triedUrls) {
                try {
                    Start-Sleep -Milliseconds 1200
                    $info = Invoke-UupApiJson -Uri $u -Sync $Sync
                    $fileMap = Get-UupFileMap -FilesObj $info.response.files
                    if ($fileMap.Count -gt 0) { break }
                } catch {
                    # HTTP 400 UNSUPPORTED_LANG falls through cleanly to no-&lang= call
                }
            }
            if ($fileMap.Count -eq 0) { continue }

            $allNames = @($fileMap.Keys)
            Write-AppLog "UUPDump tra ve $($allNames.Count) file cho $($cand.title)." 'INFO' $Sync

            $installedDisplay = ($Mode -eq 'Keyboard')
            $installedBasic = ($Mode -eq 'Display')

            # 1) Keyboard / Basic FOD (.cab)
            if (($Mode -eq 'Full' -or $Mode -eq 'Keyboard') -and -not (Test-BasicCapabilityInstalled -Tag $normTag)) {
                $basicPattern = "(?i)^Microsoft-Windows-LanguageFeatures-Basic-$tagEsc-Package.*-$arch.*\.cab$"
                $basicName = $allNames | Where-Object { $_ -match $basicPattern } | Select-Object -First 1
                if (-not $basicName) {
                    $basicName = $allNames | Where-Object { $_ -match "(?i)LanguageFeatures-Basic-$tagEsc.*\.cab$" } | Select-Object -First 1
                }
                if ($basicName) {
                    $entry = $fileMap[$basicName]
                    $basicPath = Join-Path $script:StagingRoot $basicName
                    try {
                        Invoke-FastFileDownload -Url $entry.url -OutFile $basicPath -ExpectedSha256 $entry.sha256 -Label $basicName -RangeStart 20 -RangeEnd 26 -Sync $Sync
                        $installedBasic = Install-CabPackage -CabPath $basicPath -RangeStart 26 -RangeEnd 30 -Sync $Sync
                    } catch {
                        if ($_.Exception -is [System.OperationCanceledException] -or $_.Exception.Message -match 'Da huy') { throw $_ }
                        Write-AppLog "Loi tai/cai Basic FOD ($basicName): $($_.Exception.Message)" 'WARN' $Sync
                    } finally {
                        Remove-Item -LiteralPath $basicPath -Force -ErrorAction SilentlyContinue
                    }
                }
            } else {
                $installedBasic = $true
            }

            if ($Mode -eq 'Keyboard') {
                if ($installedBasic -or (Test-BasicCapabilityInstalled -Tag $normTag)) { return $true }
                continue
            }

            # 2) Display Pack: For Full MUI, check real LpCab (.cab/.esd) FIRST even if bare LXP exists; for LIP check LXP->CAB->ESD
            $needUupDisplay = if ($meta.IsLip) { -not (Test-DisplayPackInstalled -Tag $normTag) } else { -not (Test-FullMuiInstalled -Tag $normTag) }
            if ($needUupDisplay) {
                if ($meta.IsLip) {
                    $lxpName = $allNames | Where-Object { $_ -match "(?i)^LanguageExperiencePack\.$tagEsc\.Neutral\.(appx|msix)$" } | Select-Object -First 1
                    if ($lxpName) {
                        $entry = $fileMap[$lxpName]
                        $lxpPath = Join-Path $script:StagingRoot $lxpName
                        try {
                            Invoke-FastFileDownload -Url $entry.url -OutFile $lxpPath -ExpectedSha256 $entry.sha256 -Label $lxpName -RangeStart 30 -RangeEnd 54 -Sync $Sync
                            Set-UiProgress -Sync $Sync -Status "Dang cai dat goi LXP $lxpName..." -Percent 55 -SoftMax 64 -Style 'Continuous'
                            $null = Install-AppxLxpPackage -PackagePath $lxpPath -Label $lxpName -Sync $Sync
                            if (Test-DisplayPackInstalled -Tag $normTag) {
                                $installedDisplay = $true
                                Set-UiProgress -Sync $Sync -Percent 65 -Style 'Continuous'
                                Write-AppLog "Da cai dat thanh cong $lxpName." 'OK' $Sync
                            }
                        } catch {
                            if ($_.Exception -is [System.OperationCanceledException] -or $_.Exception.Message -match 'Da huy') { throw $_ }
                            Write-AppLog "Loi cai LXP ($lxpName): $($_.Exception.Message)" 'WARN' $Sync
                        } finally {
                            Remove-Item -LiteralPath $lxpPath -Force -ErrorAction SilentlyContinue
                        }
                    }
                }

                if (-not $installedDisplay) {
                    $cabName = $allNames | Where-Object { $_ -match "(?i)^Microsoft-Windows-Client-LanguagePack-Package.*$tagEsc.*\.cab$" } | Select-Object -First 1
                    if ($cabName) {
                        $entry = $fileMap[$cabName]
                        $cabPath = Join-Path $script:StagingRoot $cabName
                        try {
                            Invoke-FastFileDownload -Url $entry.url -OutFile $cabPath -ExpectedSha256 $entry.sha256 -Label $cabName -RangeStart 30 -RangeEnd 55 -Sync $Sync
                            if (Install-CabPackage -CabPath $cabPath -RangeStart 55 -RangeEnd 65 -Sync $Sync) {
                                $installedDisplay = $true
                                if ($KeepCab) {
                                    $deskCab = Join-Path ([Environment]::GetFolderPath('Desktop')) $cabName
                                    Copy-Item -LiteralPath $cabPath -Destination $deskCab -Force
                                }
                            }
                        } catch {
                            if ($_.Exception -is [System.OperationCanceledException] -or $_.Exception.Message -match 'Da huy') { throw $_ }
                            Write-AppLog "Loi tai/cai CAB ($cabName): $($_.Exception.Message)" 'WARN' $Sync
                        } finally {
                            Remove-Item -LiteralPath $cabPath -Force -ErrorAction SilentlyContinue
                        }
                    }
                }

                if (-not $installedDisplay) {
                    $esdName = $allNames | Where-Object { $_ -match "(?i)^Microsoft-Windows-Client-LanguagePack-Package.*$tagEsc.*\.esd$" } | Select-Object -First 1
                    if (-not $esdName) {
                        $esdName = $allNames | Where-Object { $_ -match "(?i)$tagEsc.*\.esd$" -and $_ -match 'LanguagePack' } | Select-Object -First 1
                    }
                    if ($esdName) {
                        $entry = $fileMap[$esdName]
                        $esdPath = Join-Path $script:StagingRoot $esdName
                        $cabOutPath = Join-Path $script:StagingRoot (([System.IO.Path]::GetFileNameWithoutExtension($esdName)) + '_' + ([Guid]::NewGuid().ToString('N').Substring(0,6)) + '.cab')
                        try {
                            Invoke-FastFileDownload -Url $entry.url -OutFile $esdPath -ExpectedSha256 $entry.sha256 -Label $esdName -RangeStart 30 -RangeEnd 48 -Sync $Sync
                            $convertedCab = ConvertFrom-LanguageEsdToCab -EsdPath $esdPath -OutCabPath $cabOutPath -KeepCab:$KeepCab -RangeStart 48 -RangeEnd 60 -Sync $Sync
                            if (Install-CabPackage -CabPath $convertedCab -RangeStart 60 -RangeEnd 66 -Sync $Sync) {
                                $installedDisplay = $true
                            }
                        } catch {
                            if ($_.Exception -is [System.OperationCanceledException] -or $_.Exception.Message -match 'Da huy') { throw $_ }
                            Write-AppLog "Loi chuyen doi/cai ESD ($esdName): $($_.Exception.Message)" 'ERROR' $Sync
                        } finally {
                            Remove-Item -LiteralPath $esdPath -Force -ErrorAction SilentlyContinue
                            Remove-Item -LiteralPath $cabOutPath -Force -ErrorAction SilentlyContinue
                        }
                    }
                }

                if (-not $installedDisplay -and (-not $meta.IsLip) -and (-not (Test-DisplayPackInstalled -Tag $normTag))) {
                    $lxpName2 = $allNames | Where-Object { $_ -match "(?i)^LanguageExperiencePack\.$tagEsc\.Neutral\.(appx|msix)$" } | Select-Object -First 1
                    if ($lxpName2) {
                        $entry = $fileMap[$lxpName2]
                        $lxpPath = Join-Path $script:StagingRoot $lxpName2
                        try {
                            Invoke-FastFileDownload -Url $entry.url -OutFile $lxpPath -ExpectedSha256 $entry.sha256 -Label $lxpName2 -RangeStart 30 -RangeEnd 54 -Sync $Sync
                            $null = Install-AppxLxpPackage -PackagePath $lxpPath -Label $lxpName2 -Sync $Sync
                            if (Test-DisplayPackInstalled -Tag $normTag) { $installedDisplay = $true }
                        } catch {
                            if ($_.Exception -is [System.OperationCanceledException] -or $_.Exception.Message -match 'Da huy') { throw $_ }
                            Write-AppLog "Loi cai LXP ($lxpName2): $($_.Exception.Message)" 'WARN' $Sync
                        } finally {
                            Remove-Item -LiteralPath $lxpPath -Force -ErrorAction SilentlyContinue
                        }
                    }
                }
            } else {
                $installedDisplay = $true
            }

            if ($installedDisplay) { return $true }
        }
    }
    return $false
}

function Ensure-TargetLanguageInstalled {
    param(
        [string]$Tag,
        [ValidateSet('Full', 'Display', 'Keyboard')]
        [string]$Mode,
        [switch]$KeepCab,
        [switch]$PreferUupFast,
        [bool]$ManageWuPause = $false,
        [hashtable]$Sync = $null
    )
    $meta = Resolve-LanguageMeta -Tag $Tag
    $normTag = $meta.Tag

    $isHomeSl = $false
    try {
        $cvEd = Get-ItemProperty -Path 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion' -ErrorAction SilentlyContinue
        $isHomeSl = ($cvEd.EditionID -match 'SingleLanguage') -or ($cvEd.ProductName -match 'Single Language')
    } catch { }

    # Pre-check: For LIP display languages (vi-VN, hi-IN, id-ID), en-US MUST be installed as base MUI!
    if ($Mode -ne 'Keyboard' -and $meta.IsLip) {
        if (-not (Test-FullMuiInstalled -Tag 'en-US')) {
            Write-AppLog "Ngon ngu $normTag la dang LIP, can goi goc en-US (Full MUI) truoc. Dang kiem tra & cai en-US..." 'WARN' $Sync
            $enTimeout = if ($isHomeSl) { 60 } else { 150 }
            Install-FromWindowsUpdate -Tag 'en-US' -Mode 'Display' -InstallLangTimeoutSec $enTimeout -ManageWuPause $ManageWuPause -Sync $Sync
            if (-not (Test-FullMuiInstalled -Tag 'en-US')) {
                $null = Install-FromUupDump -Tag 'en-US' -Mode 'Display' -KeepCab:$KeepCab -Sync $Sync
            }
            if (Test-FullMuiInstalled -Tag 'en-US') {
                Write-AppLog 'Da dam bao goi goc en-US Full MUI ton tai.' 'OK' $Sync
            } else {
                Write-AppLog 'Chua cai duoc goi goc en-US Full MUI; se giu nguyen MUI goc hien co de tranh hong giao dien.' 'WARN' $Sync
            }
        }
    }

    # Strict display readiness check:
    # - For LIP (vi-VN): require BOTH LanguageOverlay AND LpCab.
    # - For Full MUI (zh-CN, ko-KR, ...): require real Full MUI LpCab so bare LXP-only systems still attempt WU/UUPDump for full Win32 Control Panel!
    $displayReady = if ($meta.IsLip) {
        (Test-LxpOverlayRegistered -Tag $normTag) -and (Test-LipCabInstalled -Tag $normTag)
    } else {
        Test-FullMuiInstalled -Tag $normTag
    }

    $alreadyOk = if ($Mode -eq 'Keyboard') {
        Test-BasicCapabilityInstalled -Tag $normTag
    } elseif ($Mode -eq 'Display') {
        $displayReady
    } else {
        $displayReady -and (Test-BasicCapabilityInstalled -Tag $normTag)
    }
    if ($alreadyOk) {
        Write-AppLog "Goi ngon ngu $normTag da co san va da dang ky day du tren may." 'OK' $Sync
        Set-UiProgress -Sync $Sync -Status "Goi ngon ngu $normTag da co san, chuan bi ap dung..." -Percent 62 -Style 'Continuous'
        return $true
    }

    # Optional opt-in Fast Path for Full-MUI ONLY (when user explicitly checks UUPDump first)
    if ($PreferUupFast -and (-not $meta.IsLip) -and $Mode -ne 'Keyboard') {
        Write-AppLog "Che do tuy chon uu tien UUPDump truoc WU duoc bat cho Full MUI $normTag..." 'INFO' $Sync
        $null = Install-FromUupDump -Tag $normTag -Mode $Mode -KeepCab:$KeepCab -Sync $Sync
        if (Test-FullMuiInstalled -Tag $normTag) {
            if ($Mode -eq 'Full' -and -not (Test-BasicCapabilityInstalled -Tag $normTag)) {
                Install-FromWindowsUpdate -Tag $normTag -Mode 'Full' -SkipDisplayInstall -ManageWuPause $ManageWuPause -Sync $Sync
            }
            return $true
        }
        Write-AppLog "UUPDump chua cai duoc Full MUI $normTag -> chuyen ve Windows Update (Install-Language) & Microsoft Store..." 'WARN' $Sync
        $wuFbTimeout = if ($isHomeSl) { 150 } else { 240 }
        Install-FromWindowsUpdate -Tag $normTag -Mode $Mode -InstallLangTimeoutSec $wuFbTimeout -ManageWuPause $ManageWuPause -Sync $Sync
        if (-not (Test-FullMuiInstalled -Tag $normTag) -and -not (Test-LxpOverlayRegistered -Tag $normTag)) {
            $null = Install-FromMicrosoftStore -Tag $normTag -Sync $Sync
        }
        return (Test-DisplayPackInstalled -Tag $normTag)
    }

    # Default Tier 1 (ALWAYS FIRST): Windows Update (Language.Basic isolated + Fonts isolated + Install-Language)
    $wuTimeout = if ($meta.IsLip) { 300 } elseif ($isHomeSl) { 150 } else { 240 }
    Install-FromWindowsUpdate -Tag $normTag -Mode $Mode -InstallLangTimeoutSec $wuTimeout -ManageWuPause $ManageWuPause -Sync $Sync

    $displayReadyAfterWu = if ($meta.IsLip) {
        (Test-LxpOverlayRegistered -Tag $normTag) -and (Test-LipCabInstalled -Tag $normTag)
    } else {
        Test-FullMuiInstalled -Tag $normTag
    }
    if ($Mode -eq 'Keyboard' -and (Test-BasicCapabilityInstalled -Tag $normTag)) { return $true }
    if ($Mode -eq 'Display' -and $displayReadyAfterWu) { return $true }
    if ($Mode -eq 'Full' -and $displayReadyAfterWu -and (Test-BasicCapabilityInstalled -Tag $normTag)) { return $true }

    # Tier 2: UUPDump + Auto ESD->CAB (for Full MUI LpCab when WU couldn't install LpCab, or Keyboard Basic fallback)
    $needUup = if ($Mode -eq 'Keyboard') {
        -not (Test-BasicCapabilityInstalled -Tag $normTag)
    } elseif ($meta.IsLip) {
        (-not (Test-DisplayPackInstalled -Tag $normTag)) -or ($Mode -eq 'Full' -and -not (Test-BasicCapabilityInstalled -Tag $normTag))
    } else {
        (-not (Test-FullMuiInstalled -Tag $normTag)) -or ($Mode -eq 'Full' -and -not (Test-BasicCapabilityInstalled -Tag $normTag))
    }
    if ($needUup) {
        $null = Install-FromUupDump -Tag $normTag -Mode $Mode -KeepCab:$KeepCab -Sync $Sync
    }

    # Tier 3: Microsoft Store via winget (for Display LXP overlay, with automatic 0x8A15005E certificate bypass)
    $needStoreLxp = if ($meta.IsLip) {
        -not (Test-LxpOverlayRegistered -Tag $normTag)
    } else {
        (-not (Test-FullMuiInstalled -Tag $normTag)) -and (-not (Test-LxpOverlayRegistered -Tag $normTag))
    }
    if ($Mode -ne 'Keyboard' -and $needStoreLxp) {
        $null = Install-FromMicrosoftStore -Tag $normTag -Sync $Sync
    }

    if ($Mode -eq 'Keyboard') {
        return (Test-BasicCapabilityInstalled -Tag $normTag)
    }
    return (Test-DisplayPackInstalled -Tag $normTag)
}

# ==============================================================================
# 7. OEM MULTI-LANGUAGE CLEANUP, DISPLAY ENFORCEMENT & SAVIO-LANGLOCK
# ==============================================================================
function Set-SafeRegistryValue {
    param([string]$Path, [string]$Name, [string]$Type, $Value)
    if (-not (Test-Path -LiteralPath $Path)) { New-Item -Path $Path -Force | Out-Null }
    Set-ItemProperty -Path $Path -Name $Name -Value $Value -Type $Type -Force
}

function Remove-ConflictingOemPackages {
    param(
        [string]$TargetTag,
        [hashtable]$Sync = $null
    )
    $meta = Resolve-LanguageMeta -Tag $TargetTag
    $keepTags = @('en-US', $meta.Tag) | ForEach-Object { $_.ToLowerInvariant() } | Select-Object -Unique

    # Safety Gate: Never delete OEM MUI packs if target is LIP and en-US Full MUI is NOT installed!
    if ($meta.IsLip -and -not (Test-FullMuiInstalled -Tag 'en-US')) {
        Write-AppLog 'AN TOAN: Khong tim thay goi en-US Full MUI nen bo qua buoc go goi ngon ngu OEM (tranh trang giao dien).' 'WARN' $Sync
        return
    }
    if (-not $meta.IsLip -and -not (Test-FullMuiInstalled -Tag $meta.Tag) -and -not (Test-FullMuiInstalled -Tag 'en-US')) {
        Write-AppLog 'AN TOAN: Chua xac nhan duoc goi Full MUI nao, bo qua go goi OEM.' 'WARN' $Sync
        return
    }

    Write-AppLog "Dang kiem tra va go cac goi ngon ngu OEM xung dot (chi giu lai: $($keepTags -join ', '))..." 'INFO' $Sync
    Set-UiProgress -Sync $Sync -Status 'Dang kiem tra va go goi ngon ngu OEM xung dot (ASUS/MSI fix)...' -Percent 67 -SoftMax 72 -Style 'Continuous'

    # Temporarily point system UI to en-US (if installed) so Windows releases lock on OEM MUI like th-TH/zh-CN
    if (Test-FullMuiInstalled -Tag 'en-US') {
        try {
            if (Get-Command Set-SystemPreferredUILanguage -ErrorAction SilentlyContinue) {
                Set-SystemPreferredUILanguage -Language 'en-US' -ErrorAction SilentlyContinue | Out-Null
            }
            Set-SafeRegistryValue 'HKLM:\SYSTEM\CurrentControlSet\Control\Nls\Language' 'InstallLanguage' 'String' '0409'
            Set-SafeRegistryValue 'HKLM:\SYSTEM\CurrentControlSet\Control\Nls\Language' 'Default' 'String' '0409'
        } catch { }
    }

    # 1) Remove conflicting Client-LanguagePack-Package CBS packages
    try {
        $pkgs = Get-WindowsPackage -Online -ErrorAction Stop | Where-Object {
            $_.PackageName -match 'Client-LanguagePack-Package' -and $_.PackageState -in @('Installed', 'InstallPending')
        }
        foreach ($p in $pkgs) {
            $pkgTag = $null
            if ($p.PackageName -match '~([a-z]{2,3}(?:-[A-Za-z0-9]+)+)~') {
                $pkgTag = $Matches[1].ToLowerInvariant()
            } elseif ($p.PackageName -match '-([a-z]{2,3}-[a-zA-Z]{2,4})\b') {
                $pkgTag = $Matches[1].ToLowerInvariant()
            }
            if ($pkgTag -and ($keepTags -notcontains $pkgTag)) {
                Write-AppLog "Dang go goi MUI OEM: $pkgTag ($($p.PackageName))..." 'INFO' $Sync
                try {
                    Remove-WindowsPackage -Online -PackageName $p.PackageName -NoRestart -ErrorAction Stop | Out-Null
                    Write-AppLog "Da go thanh cong goi MUI OEM: $pkgTag." 'OK' $Sync
                } catch {
                    Write-AppLog "Khong go duoc $pkgTag`: $($_.Exception.Message)" 'WARN' $Sync
                }
            }
        }
    } catch {
        Write-AppLog "Loi khi liet ke goi CBS de go: $($_.Exception.Message)" 'WARN' $Sync
    }

    # 2) Remove conflicting OEM LanguageExperiencePack Appx packages (e.g., pre-staged Thai/Chinese LXP)
    try {
        $apxList = Get-AppxPackage -AllUsers -ErrorAction SilentlyContinue | Where-Object { $_.Name -like '*LanguageExperiencePack*' }
        foreach ($a in $apxList) {
            $matchedKeep = $false
            foreach ($k in $keepTags) {
                $compact = $k.Replace('-', '')
                if ($a.Name.Replace('-', '').Replace('.', '').ToLowerInvariant() -like "*$compact*") {
                    $matchedKeep = $true
                    break
                }
            }
            if (-not $matchedKeep) {
                Write-AppLog "Dang go LXP OEM xung dot: $($a.Name)..." 'INFO' $Sync
                try { Remove-AppxPackage -Package $a.PackageFullName -AllUsers -ErrorAction SilentlyContinue | Out-Null } catch { }
                try {
                    $prov = Get-AppxProvisionedPackage -Online -ErrorAction SilentlyContinue | Where-Object { $_.DisplayName -eq $a.Name }
                    foreach ($pr in $prov) {
                        Remove-AppxProvisionedPackage -Online -PackageName $pr.PackageName -ErrorAction SilentlyContinue | Out-Null
                    }
                } catch { }
            }
        }
    } catch { }
}

function Set-LangLockTask {
    param(
        [string]$TargetTag,
        [string]$HexId,
        [bool]$IsLip,
        [bool]$Enable,
        [bool]$KeepEnUsQwertyForVi = $false,
        [bool]$UseBaseFallback = $false,
        [hashtable]$Sync = $null
    )
    if (-not $Enable) {
        try {
            $null = Invoke-CapturedProcess -FilePath 'schtasks.exe' -Arguments "/Delete /TN `"$($script:LangLockTaskName)`" /F" -TimeoutMs 15000
            Remove-Item -LiteralPath $script:LangLockScript -Force -ErrorAction SilentlyContinue
            Write-AppLog "Da xoa tac vu $($script:LangLockTaskName) (khong can thiet hoac nguoi dung tat)." 'INFO' $Sync
        } catch { }
        return
    }

    Initialize-SavioFolders
    $keepBaseEn = ($IsLip -or $UseBaseFallback) -and ($TargetTag -ine 'en-US')
    $installHex = if ($keepBaseEn) { '0409' } else { $HexId }
    $langListItems = if ($keepBaseEn) { "'$TargetTag', 'en-US'" } else { "'$TargetTag'" }
    $useViQwerty = ($KeepEnUsQwertyForVi -and ($TargetTag -ieq 'vi-VN'))

    $lockContent = @"
`$ErrorActionPreference = 'SilentlyContinue'
`$Target = '$TargetTag'
`$DefaultHex = '$HexId'
`$InstallHex = '$installHex'
`$UseViQwerty = `$$useViQwerty
`$LogPath = '$($script:WorkRoot)\LangLock.log'

Set-ItemProperty -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\Nls\Language' -Name 'InstallLanguage' -Value `$InstallHex -Type String -Force
Set-ItemProperty -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\Nls\Language' -Name 'Default' -Value `$DefaultHex -Type String -Force
if ('$keepBaseEn' -eq 'True') {
    Set-ItemProperty -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\Nls\Language' -Name 'InstallLanguageFallback' -Value 'en-US' -Type String -Force
    `$muiPath = "HKLM:\SYSTEM\CurrentControlSet\Control\MUI\UILanguages\`$Target"
    if (Test-Path -LiteralPath `$muiPath) {
        Set-ItemProperty -Path `$muiPath -Name 'DefaultFallback' -Value 'en-US' -Type String -Force
    }
}
if (Get-Command Set-SystemPreferredUILanguage -ErrorAction SilentlyContinue) {
    Set-SystemPreferredUILanguage -Language `$Target | Out-Null
}
Set-WinUILanguageOverride -Language `$Target | Out-Null

`$baseRoot = (`$Target -split '-')[0].ToLowerInvariant()
`$existing = @(Get-WinUserLanguageList | ForEach-Object { `$_.LanguageTag })
`$newOrder = New-WinUserLanguageList -Language `$Target
if (`$UseViQwerty -and `$newOrder.Count -gt 0) {
    `$newOrder[0].InputMethodTips.Clear()
    `$newOrder[0].InputMethodTips.Add('0409:00000409')
}
foreach (`$item in @($langListItems)) {
    if (`$item -ine `$Target -and -not (`$newOrder.LanguageTag -contains `$item)) {
        `$newOrder.Add(`$item)
    }
}
foreach (`$old in `$existing) {
    if (`$old -ine `$Target -and `$old.ToLowerInvariant() -ne `$baseRoot -and -not (`$newOrder.LanguageTag -contains `$old)) {
        `$newOrder.Add(`$old)
    }
}
Set-WinUserLanguageList -LanguageList `$newOrder -Force | Out-Null

Add-Content -Path `$LogPath -Value ((Get-Date).ToString('yyyy-MM-dd HH:mm:ss') + " LangLock applied `$Target (Default=`$DefaultHex, Install=`$InstallHex, ViQwerty=`$UseViQwerty)")
"@
    [System.IO.File]::WriteAllText($script:LangLockScript, $lockContent, (New-Object System.Text.UTF8Encoding($false)))

    $psExe = Join-Path $PSHOME 'powershell.exe'
    if (-not (Test-Path -LiteralPath $psExe)) { $psExe = 'powershell.exe' }
    $tr = "`"$psExe`" -NoProfile -STA -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$($script:LangLockScript)`""
    try {
        $null = Invoke-CapturedProcess -FilePath 'schtasks.exe' -Arguments "/Delete /TN `"$($script:LangLockTaskName)`" /F" -TimeoutMs 15000
    } catch { }
    $createArgs = "/Create /TN `"$($script:LangLockTaskName)`" /TR `"$($tr.Replace('"', '\"'))`" /SC ONLOGON /DELAY 0000:20 /RL HIGHEST /F"
    $p = Invoke-CapturedProcess -FilePath 'schtasks.exe' -Arguments $createArgs -TimeoutMs 20000
    if ($p.ExitCode -eq 0) {
        Write-AppLog "Da tao tac vu $($script:LangLockTaskName) (tre 20s sau dang nhap)." 'OK' $Sync
    } else {
        Write-AppLog "Khong tao duoc tac vu $($script:LangLockTaskName) (ExitCode=$($p.ExitCode)): $($p.StdErr)" 'WARN' $Sync
    }
}

function Test-LanguageTagMatch {
    param([string]$Actual, [string]$Target)
    if ([string]::IsNullOrWhiteSpace($Actual) -or [string]::IsNullOrWhiteSpace($Target)) { return $false }
    $a = $Actual.Trim().ToLowerInvariant().Replace('_', '-')
    $t = $Target.Trim().ToLowerInvariant().Replace('_', '-')
    if ($a -eq $t) { return $true }
    # Normalize Windows BCP-47 script aliases (e.g. zh-Hans-CN == zh-CN, zh-Hant-TW == zh-TW)
    $mapTag = {
        param([string]$x)
        if ($x -in @('zh-hans', 'zh-hans-cn', 'zh-cn', 'zh-sg', 'zh-hans-sg')) { return 'zh-cn' }
        if ($x -in @('zh-hant', 'zh-hant-tw', 'zh-tw', 'zh-hk', 'zh-hant-hk', 'zh-mo', 'zh-hant-mo')) { return 'zh-tw' }
        return $x
    }
    $aNorm = & $mapTag $a
    $tNorm = & $mapTag $t
    if ($aNorm -eq $tNorm) { return $true }
    # Distinguish regional variants that share a root (zh-cn vs zh-tw, en-us vs en-gb)
    if ($tNorm -in @('zh-cn', 'zh-tw', 'en-us', 'en-gb') -and $aNorm.Contains('-')) {
        return ($aNorm -eq $tNorm)
    }
    return (($aNorm -split '-')[0] -eq ($tNorm -split '-')[0])
}

function Set-UserPreferredLanguageFirst {
    param(
        [string]$TargetTag,
        [bool]$KeepEnUsSecond,
        [bool]$KeepEnUsQwertyForVi = $false,
        [hashtable]$Sync = $null
    )
    $meta = Resolve-LanguageMeta -Tag $TargetTag
    $normTag = $meta.Tag
    $baseRoot = ($normTag -split '-')[0].ToLowerInvariant()
    $useViQwerty = ($KeepEnUsQwertyForVi -and ($normTag -ieq 'vi-VN'))

    # Build deduplicated ordered list of language tags (target at index 0)
    $existingTags = @()
    try {
        $existingTags = @(Get-WinUserLanguageList -ErrorAction Stop | ForEach-Object { $_.LanguageTag })
    } catch { }

    $orderedTags = New-Object System.Collections.Generic.List[string]
    $orderedTags.Add($normTag)
    if ($KeepEnUsSecond -and ($normTag -ine 'en-US')) {
        $orderedTags.Add('en-US')
    }
    foreach ($old in $existingTags) {
        if ([string]::IsNullOrWhiteSpace($old)) { continue }
        $isDupTarget = (Test-LanguageTagMatch -Actual $old -Target $normTag) -or ($old.ToLowerInvariant() -eq $baseRoot)
        if ($isDupTarget) { continue }
        $already = $false
        foreach ($x in $orderedTags) { if ($x -ieq $old) { $already = $true; break } }
        if (-not $already) { $orderedTags.Add($old) }
    }

    # Layer 1: Native Set-WinUserLanguageList in current STA thread
    try {
        $newList = New-WinUserLanguageList -Language $orderedTags[0]
        if ($useViQwerty -and $newList.Count -gt 0) {
            $newList[0].InputMethodTips.Clear()
            $newList[0].InputMethodTips.Add('0409:00000409')
        }
        for ($i = 1; $i -lt $orderedTags.Count; $i++) {
            $newList.Add($orderedTags[$i])
        }
        Set-WinUserLanguageList -LanguageList $newList -Force -ErrorAction Stop | Out-Null
    } catch {
        Write-AppLog "Set-WinUserLanguageList (Layer 1) bao loi: $($_.Exception.Message)" 'WARN' $Sync
    }

    $verify1 = @()
    try { $verify1 = @(Get-WinUserLanguageList -ErrorAction SilentlyContinue | ForEach-Object { $_.LanguageTag }) } catch { }
    if ($verify1.Count -gt 0 -and (Test-LanguageTagMatch -Actual $verify1[0] -Target $normTag)) {
        $kbNote = if ($useViQwerty) { ' | Ban phim: EN-US QWERTY (UniKey)' } else { '' }
        Write-AppLog "Da dat $normTag len dau Preferred Languages (UserList: $($verify1 -join ', ')$kbNote)." 'OK' $Sync
        return $true
    }

    # Layer 2: Retry inside a clean STA powershell.exe child process
    try {
        $psExe = Join-Path $PSHOME 'powershell.exe'
        if (-not (Test-Path -LiteralPath $psExe)) { $psExe = 'powershell.exe' }
        $tagLiterals = ($orderedTags | ForEach-Object { "'$_'" }) -join ', '
        $viKbSnippet = if ($useViQwerty) { "`$list[0].InputMethodTips.Clear(); `$list[0].InputMethodTips.Add('0409:00000409')" } else { '' }
        $staCmd = @"
`$ErrorActionPreference = 'Stop'
`$tags = @($tagLiterals)
`$list = New-WinUserLanguageList -Language `$tags[0]
$viKbSnippet
for (`$i = 1; `$i -lt `$tags.Count; `$i++) { `$list.Add(`$tags[`$i]) }
Set-WinUserLanguageList -LanguageList `$list -Force
"@
        $enc = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($staCmd))
        $r2 = Invoke-CapturedProcess -FilePath $psExe -Arguments "-NoProfile -STA -ExecutionPolicy Bypass -EncodedCommand $enc" -TimeoutMs 30000
        if ($r2.ExitCode -ne 0) {
            Write-AppLog "Set-WinUserLanguageList (Layer 2 STA) bao loi (Exit=$($r2.ExitCode)): $($r2.StdErr)" 'WARN' $Sync
        }
    } catch {
        Write-AppLog "Set-WinUserLanguageList (Layer 2 STA) ngoai le: $($_.Exception.Message)" 'WARN' $Sync
    }

    $verify2 = @()
    try { $verify2 = @(Get-WinUserLanguageList -ErrorAction SilentlyContinue | ForEach-Object { $_.LanguageTag }) } catch { }
    if ($verify2.Count -gt 0 -and (Test-LanguageTagMatch -Actual $verify2[0] -Target $normTag)) {
        Write-AppLog "Da dat $normTag len dau Preferred Languages qua STA child (UserList: $($verify2 -join ', '))." 'OK' $Sync
        return $true
    }

    # Layer 3: Direct Registry write to HKCU\Control Panel\International\User Profile
    try {
        Write-AppLog "Ap dung Layer 3: Ghi truc tiep HKCU User Profile\Languages cho $normTag..." 'WARN' $Sync
        $upKey = 'HKCU:\Control Panel\International\User Profile'
        Set-SafeRegistryValue $upKey 'Languages' 'MultiString' ([string[]]$orderedTags.ToArray())
        $langSub = Join-Path $upKey $normTag
        if (-not (Test-Path -LiteralPath $langSub)) { New-Item -Path $langSub -Force | Out-Null }
        if ($useViQwerty) {
            # Clear existing Vietnamese TIP values and bind EN-US QWERTY (0409:00000409)
            try {
                $existingProps = Get-ItemProperty -Path $langSub -ErrorAction SilentlyContinue
                if ($existingProps) {
                    foreach ($pr in $existingProps.PSObject.Properties) {
                        if ($pr.Name -match '^[0-9A-Fa-f]{4}:') {
                            Remove-ItemProperty -Path $langSub -Name $pr.Name -ErrorAction SilentlyContinue
                        }
                    }
                }
            } catch { }
            Set-SafeRegistryValue $langSub '0409:00000409' 'DWord' 1
        } else {
            $sampleObj = (New-WinUserLanguageList -Language $normTag)[0]
            if ($sampleObj -and $sampleObj.InputMethodTips) {
                $idxTip = 1
                foreach ($tip in $sampleObj.InputMethodTips) {
                    Set-SafeRegistryValue $langSub $tip 'DWord' $idxTip
                    $idxTip++
                }
            }
        }
    } catch {
        Write-AppLog "Loi khi ghi truc tiep User Profile Registry: $($_.Exception.Message)" 'WARN' $Sync
    }

    $verify3 = @()
    try { $verify3 = @(Get-WinUserLanguageList -ErrorAction SilentlyContinue | ForEach-Object { $_.LanguageTag }) } catch { }
    if ($verify3.Count -gt 0 -and (Test-LanguageTagMatch -Actual $verify3[0] -Target $normTag)) {
        Write-AppLog "Da xac nhan $normTag o dau Preferred Languages sau Layer 3 (UserList: $($verify3 -join ', '))." 'OK' $Sync
        return $true
    }
    Write-AppLog "Chua xac nhan duoc UserList[0]=$normTag truoc khi khoi dong lai (hien tai: $($verify3 -join ', '))." 'WARN' $Sync
    return $false
}

function Register-PostRebootFinalizeTask {
    param(
        [string]$TargetTag,
        [string]$HexId,
        [bool]$IsLip,
        [bool]$KeepEnUsQwertyForVi = $false,
        [bool]$UseBaseFallback = $false,
        [hashtable]$Sync = $null
    )
    Initialize-SavioFolders
    $keepEn = ($IsLip -or $UseBaseFallback) -and ($TargetTag -ine 'en-US')
    $useViQwerty = ($KeepEnUsQwertyForVi -and ($TargetTag -ieq 'vi-VN'))
    $finContent = @"
`$ErrorActionPreference = 'SilentlyContinue'
`$Target = '$TargetTag'
`$KeepEn = `$$keepEn
`$UseViQwerty = `$$useViQwerty
`$LogPath = '$($script:LogFile)'

function Write-FinLog([string]`$m) {
    try {
        `$line = "[{0}] [FINALIZE] {1}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), `$m
        [System.IO.File]::AppendAllText(`$LogPath, (`$line + "`r`n"), (New-Object System.Text.UTF8Encoding(`$false)))
    } catch { }
}

Write-FinLog "Chay hau khoi dong cho `$Target..."
if (Get-Command Set-SystemPreferredUILanguage -ErrorAction SilentlyContinue) {
    try { Set-SystemPreferredUILanguage -Language `$Target -ErrorAction Stop | Out-Null; Write-FinLog "Set-SystemPreferredUILanguage OK" }
    catch { Write-FinLog ("Set-SystemPreferredUILanguage loi: " + `$_.Exception.Message) }
}
try { Set-WinUILanguageOverride -Language `$Target -ErrorAction Stop | Out-Null } catch { }

try {
    `$baseRoot = (`$Target -split '-')[0].ToLowerInvariant()
    `$existing = @(Get-WinUserLanguageList | ForEach-Object { `$_.LanguageTag })
    `$newList = New-WinUserLanguageList -Language `$Target
    if (`$UseViQwerty -and `$newList.Count -gt 0) {
        `$newList[0].InputMethodTips.Clear()
        `$newList[0].InputMethodTips.Add('0409:00000409')
    }
    if (`$KeepEn -and -not (`$newList.LanguageTag -contains 'en-US')) { `$newList.Add('en-US') }
    foreach (`$old in `$existing) {
        if (`$old -ine `$Target -and `$old.ToLowerInvariant() -ne `$baseRoot -and -not (`$newList.LanguageTag -contains `$old)) {
            `$newList.Add(`$old)
        }
    }
    Set-WinUserLanguageList -LanguageList `$newList -Force -ErrorAction Stop | Out-Null
    Write-FinLog ("UserList sau finalize: " + ((Get-WinUserLanguageList | ForEach-Object { `$_.LanguageTag }) -join ', '))
} catch {
    Write-FinLog ("Set-WinUserLanguageList loi: " + `$_.Exception.Message)
}

if (Get-Command Copy-UserInternationalSettingsToSystem -ErrorAction SilentlyContinue) {
    try { Copy-UserInternationalSettingsToSystem -WelcomeScreen `$true -NewUser `$true -ErrorAction SilentlyContinue | Out-Null } catch { }
}

try {
    Get-Process -Name 'SystemSettings' -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
    Get-ChildItem -Path (Join-Path `$env:SystemDrive 'Users') -Directory -ErrorAction SilentlyContinue | ForEach-Object {
        `$cpBase = Join-Path `$_.FullName 'AppData\Local\Packages\windows.immersivecontrolpanel_cw5n1h2txyewy'
        if (Test-Path -LiteralPath `$cpBase) {
            Remove-Item -LiteralPath (Join-Path `$cpBase 'LocalState') -Recurse -Force -ErrorAction SilentlyContinue
            Remove-Item -LiteralPath (Join-Path `$cpBase 'TempState') -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
    Remove-Item -Path 'HKCU:\Software\Classes\Local Settings\MuiCache' -Recurse -Force -ErrorAction SilentlyContinue
    Remove-Item -Path 'HKCU:\Software\Classes\Local Settings\MrtCache' -Recurse -Force -ErrorAction SilentlyContinue
} catch { }

try { Start-Process -FilePath (Join-Path `$env:SystemRoot 'System32\mcbuilder.exe') -WindowStyle Hidden -Wait -ErrorAction SilentlyContinue } catch { }
try { Start-ScheduledTask -TaskPath '\Microsoft\Windows\LanguageComponentsInstaller\' -TaskName 'ReconcileLanguageResources' -ErrorAction SilentlyContinue } catch { }

# One-shot self-cleanup
try { Unregister-ScheduledTask -TaskName '$($script:FinalizeTaskName)' -Confirm:`$false -ErrorAction SilentlyContinue } catch { }
try { Start-Process -FilePath 'schtasks.exe' -ArgumentList '/Delete', '/TN', '$($script:FinalizeTaskName)', '/F' -WindowStyle Hidden -Wait -ErrorAction SilentlyContinue } catch { }
Write-FinLog "Hoan tat hau khoi dong va tu xoa tac vu $($script:FinalizeTaskName)."
Remove-Item -LiteralPath '$($script:FinalizeScript)' -Force -ErrorAction SilentlyContinue
"@
    [System.IO.File]::WriteAllText($script:FinalizeScript, $finContent, (New-Object System.Text.UTF8Encoding($false)))

    $psExe = Join-Path $PSHOME 'powershell.exe'
    if (-not (Test-Path -LiteralPath $psExe)) { $psExe = 'powershell.exe' }
    $tr = "`"$psExe`" -NoProfile -STA -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$($script:FinalizeScript)`""
    try {
        $null = Invoke-CapturedProcess -FilePath 'schtasks.exe' -Arguments "/Delete /TN `"$($script:FinalizeTaskName)`" /F" -TimeoutMs 15000
    } catch { }
    $createArgs = "/Create /TN `"$($script:FinalizeTaskName)`" /TR `"$($tr.Replace('"', '\"'))`" /SC ONLOGON /DELAY 0000:10 /RL HIGHEST /F"
    $p = Invoke-CapturedProcess -FilePath 'schtasks.exe' -Arguments $createArgs -TimeoutMs 20000
    if ($p.ExitCode -eq 0) {
        Write-AppLog "Da dat tac vu hoan tat 1 lan sau khoi dong ($($script:FinalizeTaskName)) de dong bo SysPref & Preferred Languages sau khi CBS nap xong goi." 'OK' $Sync
    } else {
        Write-AppLog "Khong tao duoc tac vu $($script:FinalizeTaskName) (ExitCode=$($p.ExitCode)): $($p.StdErr)" 'WARN' $Sync
    }
}

function Sync-BootLocale {
    param(
        [string]$TargetTag,
        [hashtable]$Sync = $null
    )
    $meta = Resolve-LanguageMeta -Tag $TargetTag
    # LIP languages (like vi-VN) do NOT have bootmgr .mui files; always use base Full MUI (en-US) for BCD!
    $bcdLocale = $null
    if ($meta.IsLip) {
        if (Test-FullMuiInstalled -Tag 'en-US') { $bcdLocale = 'en-US' }
    } elseif (Test-FullMuiInstalled -Tag $meta.Tag) {
        $bcdLocale = $meta.Tag
    } elseif (Test-FullMuiInstalled -Tag 'en-US') {
        $bcdLocale = 'en-US'
    }
    if (-not $bcdLocale) { return }

    $bcdedit = Join-Path $env:SystemRoot 'System32\bcdedit.exe'
    $bcdboot = Join-Path $env:SystemRoot 'System32\bcdboot.exe'
    if (-not (Test-Path -LiteralPath $bcdedit)) { return }

    try {
        $updated = New-Object System.Collections.Generic.List[string]
        foreach ($entryId in @('{bootmgr}', '{current}', '{default}')) {
            try {
                $r = Invoke-CapturedProcess -FilePath $bcdedit -Arguments "/set $entryId locale $bcdLocale" -TimeoutMs 15000
                if ($r.ExitCode -eq 0) { $updated.Add($entryId) }
            } catch { }
        }
        if ($updated.Count -gt 0) {
            Write-AppLog "[BCD] Da dat locale $bcdLocale cho: $($updated -join ', ')." 'INFO' $Sync
        }
        if (Test-Path -LiteralPath $bcdboot) {
            # /d preserves existing UEFI boot order so dual-boot or firmware boot order is never altered
            $bb = Invoke-CapturedProcess -FilePath $bcdboot -Arguments "`"$env:SystemRoot`" /l $bcdLocale /d" -TimeoutMs 25000
            if ($bb.ExitCode -eq 0) {
                Write-AppLog "[BCD] bcdboot /l $bcdLocale /d OK (dong bo .mui ra phan vung boot, giu nguyen thu tu UEFI)." 'OK' $Sync
            } else {
                Write-AppLog "[BCD] bcdboot bo qua (ExitCode=$($bb.ExitCode))." 'WARN' $Sync
            }
        }
    } catch {
        Write-AppLog "[BCD] Khong dong bo duoc boot locale: $($_.Exception.Message)" 'WARN' $Sync
    }
}

function Get-LanguageSyncAudit {
    param(
        [string]$TargetTag,
        $State = $null
    )
    $meta = Resolve-LanguageMeta -Tag $TargetTag
    $normTag = $meta.Tag
    if ($null -eq $State) { $State = Get-SystemLanguageState -Fast }

    $targetHasFullMui = (-not $meta.IsLip) -and (Test-FullMuiInstalled -Tag $normTag)
    $expectedInstallHex = if ((-not $targetHasFullMui) -and (Test-FullMuiInstalled -Tag 'en-US')) { '0409' } else { $meta.HexId }
    $firstTag = if ($State.UserLanguageList -and $State.UserLanguageList.Count -gt 0) { $State.UserLanguageList[0] } else { '' }

    $hkcuPending = ''
    try {
        $dp = (Get-ItemProperty -Path 'HKCU:\Control Panel\Desktop' -Name 'PreferredUILanguagesPending' -ErrorAction SilentlyContinue).PreferredUILanguagesPending
        if ($dp) { $hkcuPending = [string]@($dp)[0] }
    } catch { }
    $hklmMui = ''
    try {
        $mp = (Get-ItemProperty -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\MUI\Settings' -Name 'PreferredUILanguages' -ErrorAction SilentlyContinue).PreferredUILanguages
        if ($mp) { $hklmMui = [string]@($mp)[0] }
    } catch { }
    $defDesk = ''
    try {
        $dd = (Get-ItemProperty -Path 'Registry::HKEY_USERS\.DEFAULT\Control Panel\Desktop' -Name 'PreferredUILanguages' -ErrorAction SilentlyContinue).PreferredUILanguages
        if ($dd) { $defDesk = [string]@($dd)[0] }
    } catch { }

    $hasLipCab = if ($meta.IsLip) { Test-LipCabInstalled -Tag $normTag } else { $false }
    $hasOverlay = if ($meta.IsLip) { Test-LxpOverlayRegistered -Tag $normTag } else { $false }
    $hasMuiReg = Test-Path -LiteralPath "HKLM:\SYSTEM\CurrentControlSet\Control\MUI\UILanguages\$normTag"
    $displayOk = if ($meta.IsLip) { $hasOverlay -and $hasLipCab } else { Test-DisplayPackInstalled -Tag $normTag }
    $baseMuiOk = if ($meta.IsLip) {
        ((Test-FullMuiInstalled -Tag 'en-US') -or ($State.InstalledMuiPacks.Count -gt 0)) -and $hasMuiReg
    } else {
        Test-FullMuiInstalled -Tag $normTag
    }

    $checks = @(
        @{ Name = 'DisplayPack'; Ok = $displayOk }
        @{ Name = 'BaseMUI';     Ok = $baseMuiOk }
        @{ Name = 'UserList[0]'; Ok = (Test-LanguageTagMatch -Actual $firstTag -Target $normTag) }
        @{ Name = 'Override';    Ok = (Test-LanguageTagMatch -Actual $State.WinUIOverride -Target $normTag) }
        @{ Name = 'SysPref';     Ok = ((-not $State.SystemPreferredUI) -or (Test-LanguageTagMatch -Actual $State.SystemPreferredUI -Target $normTag)) }
        @{ Name = 'NlsInstall';  Ok = ($State.NlsInstallLangHex -ieq $expectedInstallHex) }
        @{ Name = 'NlsDefault';  Ok = ($State.NlsDefaultHex -ieq $meta.HexId) }
        @{ Name = 'HkcuPending'; Ok = (Test-LanguageTagMatch -Actual $hkcuPending -Target $normTag) }
        @{ Name = 'HklmMui';     Ok = (Test-LanguageTagMatch -Actual $hklmMui -Target $normTag) }
        @{ Name = 'WelcomeHive'; Ok = (Test-LanguageTagMatch -Actual $defDesk -Target $normTag) }
    )

    $passed = @($checks | Where-Object { $_.Ok }).Count
    $total = $checks.Count
    $pct = [int][Math]::Round(($passed * 100.0) / $total)
    $failedNames = @($checks | Where-Object { -not $_.Ok } | ForEach-Object { $_.Name })

    return [PSCustomObject]@{
        Passed      = $passed
        Total       = $total
        Percent     = $pct
        FailedItems = $failedNames
        Summary     = "$passed/$total ($pct%)"
        Checks      = $checks
    }
}

function Apply-DisplayLanguageSettings {
    param(
        [string]$Tag,
        [bool]$RemoveOemConflicts,
        [bool]$EnableLangLock,
        [bool]$KeepEnUsQwertyForVi = $false,
        [hashtable]$Sync = $null
    )
    $meta = Resolve-LanguageMeta -Tag $Tag
    $normTag = $meta.Tag
    $hexId = $meta.HexId

    if ($meta.IsLip) {
        Write-AppLog "Luu y: $normTag la goi ngon ngu dang LIP (su dung $($(if (Test-FullMuiInstalled 'en-US') { 'en-US' } else { 'MUI he thong' })) lam nen)." 'INFO' $Sync
    }

    if ($RemoveOemConflicts) {
        Remove-ConflictingOemPackages -TargetTag $normTag -Sync $Sync
    }

    Write-AppLog "Dang ap dung dong bo sau da lop cho ngon ngu hien thi ($normTag / HEX=$hexId)..." 'INFO' $Sync
    Set-UiProgress -Sync $Sync -Status "Dang dong bo Preferred Languages cho $normTag..." -Percent 74 -SoftMax 77 -Style 'Continuous'

    $hasEnUsMui = Test-FullMuiInstalled -Tag 'en-US'
    $targetHasFullMui = (-not $meta.IsLip) -and (Test-FullMuiInstalled -Tag $normTag)
    $needBaseFallback = (-not $targetHasFullMui) -and ($normTag -ine 'en-US') -and $hasEnUsMui

    $prefArr = if ($needBaseFallback) { @($normTag, 'en-US') } else { @($normTag) }

    # 1) Disable Windows Cloud Language Sync (prevents Microsoft Account roaming from reverting Preferred Languages after reboot!)
    try {
        Set-SafeRegistryValue 'HKCU:\Software\Microsoft\Windows\CurrentVersion\SettingSync\Groups\Language' 'Enabled' 'DWord' 0
        Write-AppLog '[Sync] Da tat Cloud Language Sync (tranh tai khoan MS tu dong bo nguoc ngon ngu cu).' 'INFO' $Sync
    } catch { }

    # 2) User Preferred Language List FIRST (so Modern Settings & Store Apps use target language, and Copy-UserInternationalSettingsToSystem copies the new list!)
    $keepEnSecond = $needBaseFallback
    $userListOk = Set-UserPreferredLanguageFirst -TargetTag $normTag -KeepEnUsSecond $keepEnSecond -KeepEnUsQwertyForVi $KeepEnUsQwertyForVi -Sync $Sync

    # 3) User UI Override & Desktop/MUI Pending Registry keys
    Set-UiProgress -Sync $Sync -Status "Dang ap dung Override, Registry MUI & NLS cho $normTag..." -Percent 78 -SoftMax 81 -Style 'Continuous'
    try {
        Set-WinUILanguageOverride -Language $normTag -ErrorAction Stop | Out-Null
    } catch {
        Write-AppLog "Set-WinUILanguageOverride ($normTag) bao loi: $($_.Exception.Message)" 'WARN' $Sync
    }
    try {
        Set-SafeRegistryValue 'HKCU:\Control Panel\International' 'LocaleName' 'String' $normTag
        Set-SafeRegistryValue 'HKCU:\Control Panel\Desktop' 'PreferredUILanguages' 'MultiString' ([string[]]$prefArr)
        Set-SafeRegistryValue 'HKCU:\Control Panel\Desktop' 'PreferredUILanguagesPending' 'MultiString' ([string[]]$prefArr)
        Set-SafeRegistryValue 'HKCU:\Control Panel\Desktop\MuiCached' 'MachinePreferredUILanguages' 'MultiString' ([string[]]$prefArr)
    } catch { }

    # 4) System Preferred UI & HKLM MUI\Settings + Nls\Language
    $sysPrefOk = $false
    try {
        if (Get-Command Set-SystemPreferredUILanguage -ErrorAction SilentlyContinue) {
            $sysPrefTags = @($normTag)
            if ($normTag -ieq 'zh-CN') { $sysPrefTags += 'zh-Hans-CN' }
            elseif ($normTag -ieq 'zh-TW') { $sysPrefTags += 'zh-Hant-TW' }
            $lastSysErr = ''
            foreach ($spTag in $sysPrefTags) {
                try {
                    Set-SystemPreferredUILanguage -Language $spTag -ErrorAction Stop | Out-Null
                    $sysPrefOk = $true
                    break
                } catch {
                    $lastSysErr = $_.Exception.Message
                }
            }
            if (-not $sysPrefOk -and $lastSysErr) {
                Write-AppLog "Set-SystemPreferredUILanguage ($normTag) chua ap dung duoc truoc khi khoi dong lai ($lastSysErr); se ghi Registry va hoan tat tu dong sau reboot." 'WARN' $Sync
            }
        }
    } catch {
        Write-AppLog "Set-SystemPreferredUILanguage ($normTag) chua ap dung duoc truoc khi khoi dong lai ($($_.Exception.Message)); se ghi Registry va hoan tat tu dong sau reboot." 'WARN' $Sync
    }

    try {
        Set-SafeRegistryValue 'HKLM:\SYSTEM\CurrentControlSet\Control\MUI\Settings' 'PreferredUILanguages' 'MultiString' ([string[]]$prefArr)
    } catch { }

    # IRON RULE FOR Nls\Language\InstallLanguage:
    # NEVER point InstallLanguage to a language whose Full MUI (LpCab) is NOT installed (LIP OR LXP-only Full MUI)!
    # Doing so breaks Win32 MUI fallback -> blank white Control Panel & broken Win+R (shell:::{2559a1f3-...})!
    $installHex = $hexId
    if (-not $targetHasFullMui) {
        if ($hasEnUsMui) {
            $installHex = '0409'
            if (-not $meta.IsLip) {
                Write-AppLog "[SafeMUI] Chua co goi Full MUI (LpCab) cho $normTag (hien chi co LXP) -> giu nguyen InstallLanguage=0409 (en-US) lam nen Win32 de Control Panel va hop thoai Run (Win+R) khong bi trang/loi!" 'WARN' $Sync
            }
            Set-SafeRegistryValue 'HKLM:\SYSTEM\CurrentControlSet\Control\Nls\Language' 'InstallLanguageFallback' 'String' 'en-US'
            $muiSub = "HKLM:\SYSTEM\CurrentControlSet\Control\MUI\UILanguages\$normTag"
            try {
                if (-not (Test-Path -LiteralPath $muiSub)) {
                    New-Item -Path $muiSub -Force | Out-Null
                    Set-SafeRegistryValue $muiSub 'LCID' 'DWord' ([Convert]::ToInt32($hexId, 16))
                    Set-SafeRegistryValue $muiSub 'Type' 'DWord' 148
                    Set-SafeRegistryValue $muiSub 'en-US' 'MultiString' ([string[]]@(''))
                } else {
                    $existingEnProp = (Get-ItemProperty -Path $muiSub -ErrorAction SilentlyContinue).PSObject.Properties['en-US']
                    if ($null -eq $existingEnProp) {
                        Set-SafeRegistryValue $muiSub 'en-US' 'MultiString' ([string[]]@(''))
                    }
                }
                Set-SafeRegistryValue $muiSub 'DefaultFallback' 'String' 'en-US'
                Set-SafeRegistryValue 'HKLM:\SYSTEM\CurrentControlSet\Control\MUI\Settings\LanguageConfiguration' $normTag 'MultiString' ([string[]]@('en-US'))
                Set-SafeRegistryValue 'HKCU:\Control Panel\Desktop\LanguageConfiguration' $normTag 'MultiString' ([string[]]@('en-US'))
            } catch {
                Write-AppLog "[MUI] Khong ghi duoc MUI\UILanguages/$normTag hoac LanguageConfiguration: $($_.Exception.Message)" 'WARN' $Sync
            }
        } else {
            # Preserve existing InstallLanguage if neither target LpCab nor en-US LpCab exists
            $curInst = (Get-ItemProperty -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\Nls\Language' -Name 'InstallLanguage' -ErrorAction SilentlyContinue).InstallLanguage
            if ($curInst) {
                $installHex = [string]$curInst
                Write-AppLog "[SafeMUI] Giu nguyen InstallLanguage=$installHex hien co vi chua cai LpCab cho $normTag." 'WARN' $Sync
            }
        }
    }
    Set-SafeRegistryValue 'HKLM:\SYSTEM\CurrentControlSet\Control\Nls\Language' 'InstallLanguage' 'String' $installHex
    Set-SafeRegistryValue 'HKLM:\SYSTEM\CurrentControlSet\Control\Nls\Language' 'Default' 'String' $hexId

    # 5) Sync Welcome Screen & System Service Hives (.DEFAULT, LocalService S-1-5-19, NetworkService S-1-5-20)
    Set-UiProgress -Sync $Sync -Status "Dang dong bo Welcome Screen & cac System Hive..." -Percent 82 -SoftMax 85 -Style 'Continuous'
    try {
        if (Get-Command Copy-UserInternationalSettingsToSystem -ErrorAction SilentlyContinue) {
            Copy-UserInternationalSettingsToSystem -WelcomeScreen $true -NewUser $true -ErrorAction SilentlyContinue | Out-Null
            Write-AppLog 'Da dong bo ngon ngu ra Welcome Screen va New User Accounts.' 'OK' $Sync
        }
        $syncedHives = New-Object System.Collections.Generic.List[string]
        foreach ($sid in @('.DEFAULT', 'S-1-5-19', 'S-1-5-20')) {
            $hiveDesk = "Registry::HKEY_USERS\$sid\Control Panel\Desktop"
            if (Test-Path -LiteralPath $hiveDesk) {
                Set-SafeRegistryValue $hiveDesk 'PreferredUILanguages' 'MultiString' ([string[]]$prefArr)
                Set-SafeRegistryValue $hiveDesk 'PreferredUILanguagesPending' 'MultiString' ([string[]]$prefArr)
                $syncedHives.Add($sid)
            }
        }
        if ($syncedHives.Count -gt 0) {
            Write-AppLog "[Sync] Da dong bo PreferredUILanguages cho cac system hive: $($syncedHives -join ', ')." 'INFO' $Sync
        }
    } catch { }

    # 6) Re-register target LXP Appx manifest (fixes half-English Settings)
    Set-UiProgress -Sync $Sync -Status "Dang dang ky lai LXP & don cache giao dien (MuiCache/MrtCache)..." -Percent 85 -SoftMax 88 -Style 'Continuous'
    $lxpNameLog = 'None'
    try {
        $key = $normTag.Replace('-', '').ToLowerInvariant()
        $lxpPkg = Get-AppxPackage -AllUsers -ErrorAction SilentlyContinue | Where-Object {
            $_.Name -like '*LanguageExperiencePack*' -and
            ($_.Name.Replace('-', '').Replace('.', '').ToLowerInvariant() -like "*$key*")
        } | Select-Object -First 1
        if (-not $lxpPkg) {
            $lxpPkg = Get-AppxPackage -ErrorAction SilentlyContinue | Where-Object {
                $_.Name -like '*LanguageExperiencePack*' -and
                ($_.Name.Replace('-', '').Replace('.', '').ToLowerInvariant() -like "*$key*")
            } | Select-Object -First 1
        }
        if ($lxpPkg) {
            $lxpNameLog = [string]$lxpPkg.PackageFullName
            if ($lxpPkg.InstallLocation) {
                $man = Join-Path $lxpPkg.InstallLocation 'AppxManifest.xml'
                if (Test-Path -LiteralPath $man) {
                    Add-AppxPackage -Register -Path $man -DisableDevelopmentMode -ErrorAction SilentlyContinue
                    Write-AppLog "[LXP] Da dang ky lai goi LXP ($($lxpPkg.PackageFullName))." 'INFO' $Sync
                }
            }
        }
    } catch { }

    # 7) Clear Win32 MuiCache, Start Menu/MSIX MrtCache, SystemSettings cache across profiles, then rebuild MUI cache via mcbuilder.exe!
    try {
        Get-Process -Name 'SystemSettings' -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
        $userDirs = Get-ChildItem -Path (Join-Path $env:SystemDrive 'Users') -Directory -ErrorAction SilentlyContinue
        foreach ($ud in $userDirs) {
            $cpBase = Join-Path $ud.FullName 'AppData\Local\Packages\windows.immersivecontrolpanel_cw5n1h2txyewy'
            if (Test-Path -LiteralPath $cpBase) {
                Remove-Item -LiteralPath (Join-Path $cpBase 'LocalState') -Recurse -Force -ErrorAction SilentlyContinue
                Remove-Item -LiteralPath (Join-Path $cpBase 'TempState') -Recurse -Force -ErrorAction SilentlyContinue
            }
        }
        Remove-Item -Path 'HKCU:\Software\Classes\Local Settings\MuiCache' -Recurse -Force -ErrorAction SilentlyContinue
        Remove-Item -Path 'HKCU:\Software\Classes\Local Settings\MrtCache' -Recurse -Force -ErrorAction SilentlyContinue
        Write-AppLog '[Cache] Da xoa cache SystemSettings, Win32 (MuiCache) va Start Menu / MSIX (MrtCache).' 'INFO' $Sync
    } catch { }

    try {
        $mcb = Join-Path $env:SystemRoot 'System32\mcbuilder.exe'
        if (Test-Path -LiteralPath $mcb) {
            Set-UiProgress -Sync $Sync -Status 'Dang dung lai cache tai nguyen MUI (mcbuilder.exe)...' -Percent 88 -SoftMax 92 -Style 'Continuous'
            Write-AppLog '[Cache] Dang chay mcbuilder.exe dung lai cache tai nguyen MUI...' 'INFO' $Sync
            $mr = Invoke-CapturedProcess -FilePath $mcb -Arguments '' -TimeoutMs 45000 -Sync $Sync
            Write-AppLog "[Cache] mcbuilder.exe ket thuc (exit $($mr.ExitCode))." 'INFO' $Sync
        }
    } catch {
        Write-AppLog "[Cache] mcbuilder.exe bo qua: $($_.Exception.Message)" 'WARN' $Sync
    }

    # 8) Trigger Windows LanguageComponentsInstaller tasks, prevent silent auto-uninstall, prompt Store UWP
    Set-UiProgress -Sync $Sync -Status 'Dang dong bo ngon ngu ung dung Store / UWP...' -Percent 93 -SoftMax 95 -Style 'Continuous'
    try {
        $uninstTask = Get-ScheduledTask -TaskPath '\Microsoft\Windows\LanguageComponentsInstaller\' -TaskName 'Uninstallation' -ErrorAction SilentlyContinue
        if ($uninstTask -and $uninstTask.State -ne 'Disabled') {
            Disable-ScheduledTask -TaskPath '\Microsoft\Windows\LanguageComponentsInstaller\' -TaskName 'Uninstallation' -ErrorAction SilentlyContinue | Out-Null
            Write-AppLog '[Sync] Da tam tat tac vu LanguageComponentsInstaller\Uninstallation (tranh Windows tu go goi ngon ngu).' 'INFO' $Sync
        }
    } catch { }

    foreach ($lciTask in @('Installation', 'ReconcileLanguageResources')) {
        try {
            $trLci = Invoke-CapturedProcess -FilePath 'schtasks.exe' -Arguments "/Run /TN `"\Microsoft\Windows\LanguageComponentsInstaller\$lciTask`"" -TimeoutMs 15000
            if ($trLci.ExitCode -eq 0) {
                Write-AppLog "[UWP] Da kich hoat tac vu: \Microsoft\Windows\LanguageComponentsInstaller\$lciTask" 'INFO' $Sync
            }
        } catch { }
    }

    # Trigger Microsoft Store UWP app language resource sync via MDM WMI Bridge (best-effort; does NOT trigger OS Cumulative Updates)
    try {
        $dmmap = Get-CimInstance -Namespace 'root\cimv2\mdm\dmmap' -ClassName 'MDM_EnterpriseModernAppManagement_AppManagement01' -OperationTimeoutSec 15 -ErrorAction SilentlyContinue
        if ($dmmap) {
            $scanRes = Invoke-CimMethod -InputObject $dmmap -MethodName 'UpdateScanMethod' -OperationTimeoutSec 15 -ErrorAction SilentlyContinue
            if ($null -ne $scanRes) {
                Write-AppLog "[Store] Da kich hoat quet goi ngon ngu ung dung UWP (UpdateScanMethod ReturnValue=$($scanRes.ReturnValue))." 'INFO' $Sync
            }
        }
    } catch { }

    # 9) Safe BCD Boot Locale Sync (uses Base MUI for LIP so bootmgr never lacks .mui files; /d keeps UEFI boot order!)
    Set-UiProgress -Sync $Sync -Status 'Dang dong bo ngon ngu khoi dong (BCD / bcdboot)...' -Percent 95 -SoftMax 97 -Style 'Continuous'
    Sync-BootLocale -TargetTag $normTag -Sync $Sync

    # 10) Manage Savio-LangLock Task
    Set-UiProgress -Sync $Sync -Status 'Dang cau hinh Savio-LangLock & kiem tra 10 lop dong bo...' -Percent 97 -SoftMax 99 -Style 'Continuous'
    Set-LangLockTask -TargetTag $normTag -HexId $hexId -IsLip $meta.IsLip -Enable $EnableLangLock -KeepEnUsQwertyForVi $KeepEnUsQwertyForVi -UseBaseFallback $needBaseFallback -Sync $Sync

    # 11) Final 10-Point Verification Audit + Auto One-Shot Post-Reboot Finalizer if CBS is InstallPending
    $state = Get-SystemLanguageState -Fast
    $audit = Get-LanguageSyncAudit -TargetTag $normTag -State $state
    if ($null -ne $Sync) { $Sync.AuditSummary = $audit.Summary }
    $firstTag = if ($state.UserLanguageList.Count -gt 0) { $state.UserLanguageList[0] } else { '' }
    $okUser = Test-LanguageTagMatch -Actual $firstTag -Target $normTag
    $okOvr  = Test-LanguageTagMatch -Actual $state.WinUIOverride -Target $normTag
    $okSys  = (-not $state.SystemPreferredUI) -or (Test-LanguageTagMatch -Actual $state.SystemPreferredUI -Target $normTag)

    $lpCabOk = if ($meta.IsLip) { Test-LipCabInstalled -Tag $normTag } else { Test-FullMuiInstalled -Tag $normTag }
    $ovRegOk = Test-LxpOverlayRegistered -Tag $normTag
    $muiRegOk = Test-Path -LiteralPath "HKLM:\SYSTEM\CurrentControlSet\Control\MUI\UILanguages\$normTag"
    $basicOk = Test-BasicCapabilityInstalled -Tag $normTag

    Write-AppLog "[PackInfo] LXP=$lxpNameLog | LpCab=$lpCabOk | OverlayReg=$ovRegOk | MuiReg=$muiRegOk | BasicCap=$basicOk" 'INFO' $Sync
    Write-AppLog "Xac nhan lop hien thi -> UserList[0]=$firstTag | Override=$($state.WinUIOverride) | SysPref=$($state.SystemPreferredUI) | InstallHex=$($state.NlsInstallLangHex) | DefaultHex=$($state.NlsDefaultHex)" 'INFO' $Sync
    if ($audit.FailedItems.Count -eq 0) {
        Write-AppLog "[Audit] Diem dong bo he thong: $($audit.Summary) - Tat ca 10/10 lop da khop hoan toan!" 'OK' $Sync
    } else {
        Write-AppLog "[Audit] Diem dong bo he thong: $($audit.Summary) (chua dat / cho hoan tat: $($audit.FailedItems -join ', '))." 'WARN' $Sync
    }

    if ($meta.IsLip -and ((-not $ovRegOk) -or (-not $lpCabOk))) {
        $missingParts = @()
        if (-not $lpCabOk) { $missingParts += 'LpCab (Win32 MUI)' }
        if (-not $ovRegOk) { $missingParts += 'LanguageOverlay (Modern Settings LXP)' }
        Write-AppLog "[WARN] Goi LIP $normTag dang thieu: $($missingParts -join ' + '). Giao dien Settings/Win32 co the chua full cho den khi Windows Update (Install-Language) chay thanh cong (kiem tra mang/dich vu wuauserv & UsoSvc roi chay lai tool)." 'WARN' $Sync
    } elseif ((-not $meta.IsLip) -and (-not $lpCabOk)) {
        Write-AppLog "[INFO] $normTag dang chay che do LXP tren nen en-US (SafeMUI) vi chua co file Full MUI LpCab (Control Panel & Win+R se hoat dong binh thuong, khong bi trang). Neu muon dich 100% Control Panel, co the dung nut 'Cai tu file ESD/CAB...' hoac chay lai khi UUPDump hoat dong." 'INFO' $Sync
    }

    if ($okUser -and $okOvr -and $okSys) {
        if ($audit.FailedItems.Count -eq 0) {
            Write-AppLog "HOAN TAT: Tat ca lop hien thi da khop. Ban co the dang xuat hoac khoi dong lai may de giao dien $normTag ap dung 100%." 'OK' $Sync
        } else {
            Write-AppLog "HOAN TAT MOT PHAN: Cac lop cau hinh da ghi, nhung con muc chua dat ($($audit.FailedItems -join ', ')). Hay khoi dong lai va kiem tra log neu giao dien chua full." 'WARN' $Sync
        }
    } else {
        Write-AppLog 'Mot so lop hien thi dang cho CBS hoan tat khi khoi dong lai -> dang tao tac vu tu dong hoan tat 1 lan sau reboot...' 'INFO' $Sync
        Register-PostRebootFinalizeTask -TargetTag $normTag -HexId $hexId -IsLip $meta.IsLip -KeepEnUsQwertyForVi $KeepEnUsQwertyForVi -UseBaseFallback $needBaseFallback -Sync $Sync
    }
}

function Enable-KeyboardAndLangBar {
    param(
        [string]$Tag,
        [bool]$AddToList = $true,
        [hashtable]$Sync = $null
    )
    $meta = Resolve-LanguageMeta -Tag $Tag
    $normTag = $meta.Tag
    if ($AddToList) {
        try {
            $list = Get-WinUserLanguageList -ErrorAction SilentlyContinue
            if (-not ($list.LanguageTag -contains $normTag)) {
                $list.Add($normTag)
                Set-WinUserLanguageList -LanguageList $list -Force -ErrorAction SilentlyContinue | Out-Null
                Write-AppLog "Da them bo go $normTag vao danh sach ban phim." 'OK' $Sync
            }
        } catch { }
    }
    try {
        Set-SafeRegistryValue 'HKCU:\Software\Microsoft\CTF\LangBar' 'ShowStatus' 'DWord' 4
        Set-SafeRegistryValue 'HKCU:\Software\Microsoft\CTF\LangBar' 'ExtraIconsOnTaskbar' 'DWord' 1
        Set-SafeRegistryValue 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run' 'ctfmon' 'String' "$env:SystemRoot\System32\ctfmon.exe"
        if (-not (Get-Process -Name 'ctfmon' -ErrorAction SilentlyContinue)) {
            Start-Process -FilePath "$env:SystemRoot\System32\ctfmon.exe" -ErrorAction SilentlyContinue
        }
        Write-AppLog 'Da kich hoat thanh chuyen doi ngon ngu ban phim (ctfmon).' 'OK' $Sync
    } catch { }
}

# ==============================================================================
# 8. ORCHESTRATION WORKFLOWS (Online Install & Local ESD/CAB Install)
# ==============================================================================
function Invoke-LanguageChangeJob {
    param(
        [string]$Tag,
        [string]$Mode,
        [bool]$RemoveOem,
        [bool]$EnableLangLock,
        [bool]$ManageWuPause,
        [bool]$KeepCab,
        [bool]$KeepEnUsQwertyForVi = $false,
        [bool]$PreferUupFast = $false,
        [hashtable]$Sync = $null
    )
    $meta = Resolve-LanguageMeta -Tag $Tag
    $normTag = $meta.Tag
    try {
        Initialize-SavioFolders
        Write-AppLog "=== BAT DAU TIEN TRINH: $normTag | Che do: $Mode ===" 'INFO' $Sync
        Set-UiProgress -Sync $Sync -Status "Dang tao ban sao luu cau hinh ngon ngu (Snapshot)..." -Percent 4 -SoftMax 8 -Style 'Continuous'
        $null = Save-LanguageSnapshot -TargetTag $normTag -Sync $Sync

        Set-UiProgress -Sync $Sync -Status "Dang kiem tra goi ngon ngu $normTag tren he thong..." -Percent 8 -SoftMax 12 -Style 'Continuous'
        $pkgOk = Ensure-TargetLanguageInstalled -Tag $normTag -Mode $Mode -KeepCab:$KeepCab -PreferUupFast:$PreferUupFast -ManageWuPause $ManageWuPause -Sync $Sync
        if (-not $pkgOk) {
            Write-AppLog "THAT BAI: Khong tai hoac xac nhan duoc goi ngon ngu $normTag. Tool DUNG lai va KHONG thay doi Registry de tranh loi giao dien." 'ERROR' $Sync
            if ($null -ne $Sync) { $Sync.Succeeded = $false; $Sync.NeedsReboot = $false }
            return $false
        }

        Test-CancelRequested -Sync $Sync
        if ($Mode -eq 'Keyboard') {
            Set-UiProgress -Sync $Sync -Status "Dang kich hoat bo go va thanh ban phim $normTag..." -Percent 85 -SoftMax 98 -Style 'Continuous'
            Enable-KeyboardAndLangBar -Tag $normTag -AddToList $true -Sync $Sync
        } else {
            Apply-DisplayLanguageSettings -Tag $normTag -RemoveOemConflicts $RemoveOem -EnableLangLock $EnableLangLock -KeepEnUsQwertyForVi $KeepEnUsQwertyForVi -Sync $Sync
            if ($Mode -eq 'Full') {
                Set-UiProgress -Sync $Sync -Status 'Dang kich hoat thanh chuyen doi ngon ngu ban phim (ctfmon)...' -Percent 99 -Style 'Continuous'
                Enable-KeyboardAndLangBar -Tag $normTag -AddToList $false -Sync $Sync
            }
        }

        if ($null -ne $Sync) {
            $Sync.Succeeded = $true
            $Sync.NeedsReboot = ($Mode -ne 'Keyboard')
        }
        Write-AppLog "=== TIEN TRINH HOAN TAT CHO $normTag ===" 'OK' $Sync
        return $true
    } catch {
        Write-AppLog "LOI TRONG QUA TRINH XU LY: $($_.Exception.Message)" 'ERROR' $Sync
        if ($null -ne $Sync) { $Sync.Succeeded = $false; $Sync.NeedsReboot = $false }
        return $false
    } finally {
        # Safety net: restore WU Pause/AU policy if a backup file was left behind by an abrupt abort
        if ($ManageWuPause -and (Test-Path -LiteralPath $script:PauseBackupFile)) {
            Exit-WuPauseRestore -BackupState $null -Sync $Sync
        }
        $endPct = if ($null -ne $Sync -and $Sync.Succeeded) { 100 } else { 0 }
        Set-UiProgress -Sync $Sync -Percent $endPct -Style 'Continuous'
    }
}

function Invoke-LocalPackageJob {
    param(
        [string]$PackageFilePath,
        [string]$ApplyTag,
        [bool]$RemoveOem,
        [bool]$EnableLangLock,
        [bool]$KeepCab,
        [bool]$KeepEnUsQwertyForVi = $false,
        [hashtable]$Sync = $null
    )
    try {
        Initialize-SavioFolders
        $ext = [System.IO.Path]::GetExtension($PackageFilePath).ToLowerInvariant()
        Write-AppLog "=== XU LY FILE CUC BO: $PackageFilePath ===" 'INFO' $Sync
        Set-UiProgress -Sync $Sync -Status 'Dang tao ban sao luu cau hinh ngon ngu (Snapshot)...' -Percent 5 -SoftMax 10 -Style 'Continuous'
        $null = Save-LanguageSnapshot -TargetTag $ApplyTag -Sync $Sync

        $installed = $false
        $pkgEnd = if ($ApplyTag) { 65 } else { 96 }
        if ($ext -eq '.esd') {
            $cabDir = $null
            try {
                $esdEnd = if ($ApplyTag) { 48 } else { 70 }
                $cabPath = ConvertFrom-LanguageEsdToCab -EsdPath $PackageFilePath -KeepCab:$KeepCab -RangeStart 10 -RangeEnd $esdEnd -Sync $Sync
                $cabDir = [System.IO.Path]::GetDirectoryName($cabPath)
                $installed = Install-CabPackage -CabPath $cabPath -RangeStart $esdEnd -RangeEnd $pkgEnd -Sync $Sync
            } finally {
                if ($cabDir) { Remove-DirectoryForceWithAcl -DirPath $cabDir }
            }
        } elseif ($ext -eq '.cab') {
            $installed = Install-CabPackage -CabPath $PackageFilePath -RangeStart 12 -RangeEnd $pkgEnd -Sync $Sync
        } elseif ($ext -eq '.appx' -or $ext -eq '.msix') {
            Set-UiProgress -Sync $Sync -Status "Dang cai dat goi LXP cuc bo..." -Percent 20 -SoftMax $pkgEnd -Style 'Continuous'
            $installed = Install-AppxLxpPackage -PackagePath $PackageFilePath -Sync $Sync
            Set-UiProgress -Sync $Sync -Percent $pkgEnd -Style 'Continuous'
            Write-AppLog "Da cai dat LXP cuc bo: $PackageFilePath" 'OK' $Sync
        } else {
            throw "Dinh dang file khong ho tro: $ext (chi ho tro .esd, .cab, .appx, .msix)"
        }

        if ($installed -and $ApplyTag) {
            Apply-DisplayLanguageSettings -Tag $ApplyTag -RemoveOemConflicts $RemoveOem -EnableLangLock $EnableLangLock -KeepEnUsQwertyForVi $KeepEnUsQwertyForVi -Sync $Sync
            Set-UiProgress -Sync $Sync -Status 'Dang kich hoat thanh ban phim (ctfmon)...' -Percent 99 -Style 'Continuous'
            Enable-KeyboardAndLangBar -Tag $ApplyTag -AddToList $false -Sync $Sync
            if ($null -ne $Sync) { $Sync.NeedsReboot = $true }
        }
        if ($null -ne $Sync) { $Sync.Succeeded = $installed }
        return $installed
    } catch {
        Write-AppLog "LOI XU LY FILE CUC BO: $($_.Exception.Message)" 'ERROR' $Sync
        if ($null -ne $Sync) { $Sync.Succeeded = $false }
        return $false
    } finally {
        $endPct = if ($null -ne $Sync -and $Sync.Succeeded) { 100 } else { 0 }
        Set-UiProgress -Sync $Sync -Percent $endPct -Style 'Continuous'
    }
}

# ==============================================================================
# 9. MODERN WINFORMS GUI (Vector Flags + Rainbow ProgressBar + Async Runspace)
# ==============================================================================
$script:UiCSharpCode = @'
using System;
using System.Collections.Generic;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Windows.Forms;

namespace Savio.Ui
{
    public static class FlagRenderer
    {
        private static readonly Dictionary<string, Bitmap> Cache = new Dictionary<string, Bitmap>(StringComparer.OrdinalIgnoreCase);

        private static GraphicsPath CreateRoundRect(float x, float y, float w, float h, float r)
        {
            GraphicsPath path = new GraphicsPath();
            float d = r * 2f;
            if (d > w) d = w;
            if (d > h) d = h;
            if (d <= 0.1f)
            {
                path.AddRectangle(new RectangleF(x, y, w, h));
                return path;
            }
            path.AddArc(x, y, d, d, 180, 90);
            path.AddArc(x + w - d, y, d, d, 270, 90);
            path.AddArc(x + w - d, y + h - d, d, d, 0, 90);
            path.AddArc(x, y + h - d, d, d, 90, 90);
            path.CloseFigure();
            return path;
        }

        private static void DrawStar(Graphics g, Brush brush, float cx, float cy, float outerR, float innerR, float startDeg)
        {
            PointF[] pts = new PointF[10];
            for (int i = 0; i < 10; i++)
            {
                double ang = (startDeg + i * 36.0) * Math.PI / 180.0;
                float rad = (i % 2 == 0) ? outerR : innerR;
                pts[i] = new PointF(cx + (float)(Math.Cos(ang) * rad), cy + (float)(Math.Sin(ang) * rad));
            }
            g.FillPolygon(brush, pts);
        }

        private static string NormalizeCode(string langTag)
        {
            if (string.IsNullOrEmpty(langTag)) return "globe";
            string t = langTag.Trim().ToLowerInvariant().Replace('_', '-');
            if (t == "vi" || t.StartsWith("vi-")) return "vi-vn";
            if (t == "en-gb" || t == "en-au" || t == "en-nz") return "en-gb";
            if (t == "en" || t.StartsWith("en-")) return "en-us";
            if (t == "ja" || t.StartsWith("ja-")) return "ja-jp";
            if (t == "ko" || t.StartsWith("ko-")) return "ko-kr";
            if (t == "zh-tw" || t == "zh-hk" || t == "zh-hant") return "zh-tw";
            if (t == "zh" || t.StartsWith("zh-")) return "zh-cn";
            if (t == "th" || t.StartsWith("th-")) return "th-th";
            if (t == "fr" || t.StartsWith("fr-")) return "fr-fr";
            if (t == "de" || t.StartsWith("de-")) return "de-de";
            if (t == "ru" || t.StartsWith("ru-")) return "ru-ru";
            if (t == "es" || t.StartsWith("es-")) return "es-es";
            if (t == "pt" || t.StartsWith("pt-")) return "pt-br";
            if (t == "it" || t.StartsWith("it-")) return "it-it";
            if (t == "id" || t.StartsWith("id-")) return "id-id";
            if (t == "hi" || t.StartsWith("hi-")) return "hi-in";
            return "globe";
        }

        public static Bitmap GetFlag(string langTag, int width, int height)
        {
            string code = NormalizeCode(langTag);
            string key = code + "_" + width + "x" + height;
            Bitmap cached;
            if (Cache.TryGetValue(key, out cached) && cached != null)
            {
                return cached;
            }

            Bitmap bmp = new Bitmap(width, height);
            using (Graphics g = Graphics.FromImage(bmp))
            {
                g.SmoothingMode = SmoothingMode.AntiAlias;
                g.PixelOffsetMode = PixelOffsetMode.HighQuality;
                g.Clear(Color.Transparent);

                float w = width - 1f;
                float h = height - 1f;
                float r = Math.Max(2f, Math.Min(width, height) * 0.16f);

                using (GraphicsPath clip = CreateRoundRect(0.5f, 0.5f, w, h, r))
                {
                    g.SetClip(clip);
                    DrawFlagContent(g, code, width, height);
                    g.ResetClip();
                    using (Pen border = new Pen(Color.FromArgb(70, 100, 116, 139), 1f))
                    {
                        g.DrawPath(border, clip);
                    }
                }
            }

            Cache[key] = bmp;
            return bmp;
        }

        private static void DrawFlagContent(Graphics g, string code, float w, float h)
        {
            if (code == "vi-vn")
            {
                using (Brush red = new SolidBrush(Color.FromArgb(218, 37, 29)))
                using (Brush yellow = new SolidBrush(Color.FromArgb(255, 255, 0)))
                {
                    g.FillRectangle(red, 0, 0, w, h);
                    float outerR = h * 0.31f;
                    DrawStar(g, yellow, w * 0.5f, h * 0.52f, outerR, outerR * 0.39f, -90f);
                }
                return;
            }
            if (code == "en-us")
            {
                using (Brush white = new SolidBrush(Color.White))
                using (Brush red = new SolidBrush(Color.FromArgb(178, 34, 52)))
                using (Brush blue = new SolidBrush(Color.FromArgb(60, 59, 110)))
                {
                    g.FillRectangle(white, 0, 0, w, h);
                    float sh = h / 13f;
                    for (int i = 0; i < 13; i += 2)
                    {
                        g.FillRectangle(red, 0, i * sh, w, sh + 0.4f);
                    }
                    float cw = w * 0.44f;
                    float ch = sh * 7f;
                    g.FillRectangle(blue, 0, 0, cw, ch);
                    float dot = Math.Max(1.2f, h * 0.08f);
                    for (int row = 0; row < 3; row++)
                    {
                        for (int col = 0; col < 4; col++)
                        {
                            float sx = (col + 0.65f) * (cw / 4.4f);
                            float sy = (row + 0.65f) * (ch / 3.4f);
                            g.FillEllipse(white, sx - dot * 0.5f, sy - dot * 0.5f, dot, dot);
                        }
                    }
                }
                return;
            }
            if (code == "en-gb")
            {
                using (Brush blue = new SolidBrush(Color.FromArgb(1, 33, 105)))
                using (Pen pw = new Pen(Color.White, Math.Max(2.2f, h * 0.22f)))
                using (Pen pr = new Pen(Color.FromArgb(200, 16, 46), Math.Max(1.2f, h * 0.11f)))
                using (Brush white = new SolidBrush(Color.White))
                using (Brush red = new SolidBrush(Color.FromArgb(200, 16, 46)))
                {
                    g.FillRectangle(blue, 0, 0, w, h);
                    g.DrawLine(pw, 0, 0, w, h);
                    g.DrawLine(pw, w, 0, 0, h);
                    g.DrawLine(pr, 0, 0, w, h);
                    g.DrawLine(pr, w, 0, 0, h);
                    g.FillRectangle(white, 0, h * 0.34f, w, h * 0.32f);
                    g.FillRectangle(white, w * 0.38f, 0, w * 0.24f, h);
                    g.FillRectangle(red, 0, h * 0.40f, w, h * 0.20f);
                    g.FillRectangle(red, w * 0.43f, 0, w * 0.14f, h);
                }
                return;
            }
            if (code == "ja-jp")
            {
                using (Brush white = new SolidBrush(Color.White))
                using (Brush red = new SolidBrush(Color.FromArgb(188, 0, 45)))
                {
                    g.FillRectangle(white, 0, 0, w, h);
                    float d = h * 0.58f;
                    g.FillEllipse(red, (w - d) * 0.5f, (h - d) * 0.5f, d, d);
                }
                return;
            }
            if (code == "ko-kr")
            {
                using (Brush white = new SolidBrush(Color.White))
                using (Brush red = new SolidBrush(Color.FromArgb(205, 46, 58)))
                using (Brush blue = new SolidBrush(Color.FromArgb(0, 71, 160)))
                using (Pen blk = new Pen(Color.FromArgb(24, 24, 27), Math.Max(1.1f, h * 0.07f)))
                {
                    g.FillRectangle(white, 0, 0, w, h);
                    float r = h * 0.27f;
                    float cx = w * 0.5f;
                    float cy = h * 0.5f;
                    g.FillPie(red, cx - r, cy - r, r * 2f, r * 2f, 180f, 180f);
                    g.FillPie(blue, cx - r, cy - r, r * 2f, r * 2f, 0f, 180f);
                    g.FillEllipse(red, cx - r, cy - r * 0.5f, r, r);
                    g.FillEllipse(blue, cx, cy - r * 0.5f, r, r);
                    // Four corner trigram accents
                    g.DrawLine(blk, w * 0.14f, h * 0.32f, w * 0.25f, h * 0.16f);
                    g.DrawLine(blk, w * 0.75f, h * 0.16f, w * 0.86f, h * 0.32f);
                    g.DrawLine(blk, w * 0.14f, h * 0.68f, w * 0.25f, h * 0.84f);
                    g.DrawLine(blk, w * 0.75f, h * 0.84f, w * 0.86f, h * 0.68f);
                }
                return;
            }
            if (code == "zh-cn")
            {
                using (Brush red = new SolidBrush(Color.FromArgb(222, 41, 16)))
                using (Brush yellow = new SolidBrush(Color.FromArgb(255, 222, 0)))
                {
                    g.FillRectangle(red, 0, 0, w, h);
                    float bigR = h * 0.20f;
                    DrawStar(g, yellow, w * 0.20f, h * 0.28f, bigR, bigR * 0.40f, -90f);
                    float smR = h * 0.075f;
                    DrawStar(g, yellow, w * 0.36f, h * 0.14f, smR, smR * 0.40f, -90f);
                    DrawStar(g, yellow, w * 0.42f, h * 0.26f, smR, smR * 0.40f, -90f);
                    DrawStar(g, yellow, w * 0.42f, h * 0.40f, smR, smR * 0.40f, -90f);
                    DrawStar(g, yellow, w * 0.36f, h * 0.52f, smR, smR * 0.40f, -90f);
                }
                return;
            }
            if (code == "zh-tw")
            {
                using (Brush red = new SolidBrush(Color.FromArgb(254, 0, 0)))
                using (Brush blue = new SolidBrush(Color.FromArgb(0, 0, 149)))
                using (Brush white = new SolidBrush(Color.White))
                {
                    g.FillRectangle(red, 0, 0, w, h);
                    g.FillRectangle(blue, 0, 0, w * 0.5f, h * 0.52f);
                    float r = h * 0.16f;
                    g.FillEllipse(white, w * 0.25f - r, h * 0.26f - r, r * 2f, r * 2f);
                }
                return;
            }
            if (code == "th-th")
            {
                using (Brush red = new SolidBrush(Color.FromArgb(165, 25, 49)))
                using (Brush white = new SolidBrush(Color.FromArgb(244, 245, 248)))
                using (Brush blue = new SolidBrush(Color.FromArgb(45, 42, 74)))
                {
                    float u = h / 6f;
                    g.FillRectangle(red, 0, 0, w, u + 0.5f);
                    g.FillRectangle(white, 0, u, w, u + 0.5f);
                    g.FillRectangle(blue, 0, u * 2f, w, u * 2f + 0.5f);
                    g.FillRectangle(white, 0, u * 4f, w, u + 0.5f);
                    g.FillRectangle(red, 0, u * 5f, w, u + 0.5f);
                }
                return;
            }
            if (code == "fr-fr")
            {
                using (Brush b = new SolidBrush(Color.FromArgb(0, 35, 149)))
                using (Brush wh = new SolidBrush(Color.White))
                using (Brush r = new SolidBrush(Color.FromArgb(237, 41, 57)))
                {
                    float u = w / 3f;
                    g.FillRectangle(b, 0, 0, u + 0.5f, h);
                    g.FillRectangle(wh, u, 0, u + 0.5f, h);
                    g.FillRectangle(r, u * 2f, 0, u + 0.5f, h);
                }
                return;
            }
            if (code == "de-de")
            {
                using (Brush b1 = new SolidBrush(Color.FromArgb(18, 18, 18)))
                using (Brush b2 = new SolidBrush(Color.FromArgb(221, 0, 0)))
                using (Brush b3 = new SolidBrush(Color.FromArgb(255, 206, 0)))
                {
                    float u = h / 3f;
                    g.FillRectangle(b1, 0, 0, w, u + 0.5f);
                    g.FillRectangle(b2, 0, u, w, u + 0.5f);
                    g.FillRectangle(b3, 0, u * 2f, w, u + 0.5f);
                }
                return;
            }
            if (code == "ru-ru")
            {
                using (Brush b1 = new SolidBrush(Color.White))
                using (Brush b2 = new SolidBrush(Color.FromArgb(0, 57, 166)))
                using (Brush b3 = new SolidBrush(Color.FromArgb(213, 43, 30)))
                {
                    float u = h / 3f;
                    g.FillRectangle(b1, 0, 0, w, u + 0.5f);
                    g.FillRectangle(b2, 0, u, w, u + 0.5f);
                    g.FillRectangle(b3, 0, u * 2f, w, u + 0.5f);
                }
                return;
            }
            if (code == "es-es")
            {
                using (Brush red = new SolidBrush(Color.FromArgb(170, 21, 27)))
                using (Brush gold = new SolidBrush(Color.FromArgb(241, 191, 0)))
                {
                    g.FillRectangle(red, 0, 0, w, h * 0.25f + 0.5f);
                    g.FillRectangle(gold, 0, h * 0.25f, w, h * 0.50f + 0.5f);
                    g.FillRectangle(red, 0, h * 0.75f, w, h * 0.25f + 0.5f);
                    g.FillRectangle(red, w * 0.24f, h * 0.36f, w * 0.11f, h * 0.28f);
                }
                return;
            }
            if (code == "pt-br")
            {
                using (Brush green = new SolidBrush(Color.FromArgb(0, 156, 59)))
                using (Brush yellow = new SolidBrush(Color.FromArgb(255, 223, 0)))
                using (Brush blue = new SolidBrush(Color.FromArgb(0, 39, 118)))
                using (Pen whitePen = new Pen(Color.White, Math.Max(1f, h * 0.06f)))
                {
                    g.FillRectangle(green, 0, 0, w, h);
                    PointF[] diamond = new PointF[]
                    {
                        new PointF(w * 0.5f, h * 0.12f),
                        new PointF(w * 0.88f, h * 0.5f),
                        new PointF(w * 0.5f, h * 0.88f),
                        new PointF(w * 0.12f, h * 0.5f)
                    };
                    g.FillPolygon(yellow, diamond);
                    float d = h * 0.42f;
                    g.FillEllipse(blue, (w - d) * 0.5f, (h - d) * 0.5f, d, d);
                    g.DrawLine(whitePen, w * 0.38f, h * 0.46f, w * 0.62f, h * 0.54f);
                }
                return;
            }
            if (code == "it-it")
            {
                using (Brush g1 = new SolidBrush(Color.FromArgb(0, 146, 70)))
                using (Brush wh = new SolidBrush(Color.White))
                using (Brush r = new SolidBrush(Color.FromArgb(206, 43, 55)))
                {
                    float u = w / 3f;
                    g.FillRectangle(g1, 0, 0, u + 0.5f, h);
                    g.FillRectangle(wh, u, 0, u + 0.5f, h);
                    g.FillRectangle(r, u * 2f, 0, u + 0.5f, h);
                }
                return;
            }
            if (code == "id-id")
            {
                using (Brush red = new SolidBrush(Color.FromArgb(206, 17, 38)))
                using (Brush white = new SolidBrush(Color.White))
                {
                    g.FillRectangle(red, 0, 0, w, h * 0.5f + 0.5f);
                    g.FillRectangle(white, 0, h * 0.5f, w, h * 0.5f + 0.5f);
                }
                return;
            }
            if (code == "hi-in")
            {
                using (Brush b1 = new SolidBrush(Color.FromArgb(255, 153, 51)))
                using (Brush b2 = new SolidBrush(Color.White))
                using (Brush b3 = new SolidBrush(Color.FromArgb(19, 136, 8)))
                using (Pen nav = new Pen(Color.FromArgb(0, 0, 128), Math.Max(1f, h * 0.06f)))
                {
                    float u = h / 3f;
                    g.FillRectangle(b1, 0, 0, w, u + 0.5f);
                    g.FillRectangle(b2, 0, u, w, u + 0.5f);
                    g.FillRectangle(b3, 0, u * 2f, w, u + 0.5f);
                    float d = u * 0.72f;
                    g.DrawEllipse(nav, (w - d) * 0.5f, (h - d) * 0.5f, d, d);
                }
                return;
            }
            // Fallback: Crisp blue globe icon for custom BCP-47 tags
            using (Brush bg = new SolidBrush(Color.FromArgb(37, 99, 235)))
            using (Pen wp = new Pen(Color.FromArgb(220, 255, 255, 255), 1.1f))
            {
                g.FillRectangle(bg, 0, 0, w, h);
                float d = Math.Min(w, h) * 0.72f;
                float gx = (w - d) * 0.5f;
                float gy = (h - d) * 0.5f;
                g.DrawEllipse(wp, gx, gy, d, d);
                g.DrawEllipse(wp, gx + d * 0.22f, gy, d * 0.56f, d);
                g.DrawLine(wp, gx, gy + d * 0.5f, gx + d, gy + d * 0.5f);
            }
        }
    }

    public class RainbowProgressBar : Control
    {
        private int _value = 0;
        private bool _isMarquee = false;
        private bool _isError = false;
        private float _phase = 0f;

        public RainbowProgressBar()
        {
            SetStyle(ControlStyles.AllPaintingInWmPaint | ControlStyles.UserPaint | ControlStyles.OptimizedDoubleBuffer | ControlStyles.ResizeRedraw, true);
            this.Height = 20;
            this.BackColor = Color.White;
        }

        public int Value
        {
            get { return _value; }
            set
            {
                int clamped = Math.Max(0, Math.Min(100, value));
                if (_value != clamped)
                {
                    _value = clamped;
                    Invalidate();
                }
            }
        }

        public bool IsMarquee
        {
            get { return _isMarquee; }
            set
            {
                if (_isMarquee != value)
                {
                    _isMarquee = value;
                    Invalidate();
                }
            }
        }

        public bool IsError
        {
            get { return _isError; }
            set
            {
                if (_isError != value)
                {
                    _isError = value;
                    Invalidate();
                }
            }
        }

        public void StepAnimation()
        {
            _phase += 0.028f;
            if (_phase >= 1f) _phase -= 1f;
            Invalidate();
        }

        private static GraphicsPath CreatePill(float x, float y, float w, float h)
        {
            GraphicsPath path = new GraphicsPath();
            if (w <= 0.5f || h <= 0.5f) return path;
            float d = Math.Min(h, w);
            path.AddArc(x, y, d, d, 180, 90);
            path.AddArc(x + w - d, y, d, d, 270, 90);
            path.AddArc(x + w - d, y + h - d, d, d, 0, 90);
            path.AddArc(x, y + h - d, d, d, 90, 90);
            path.CloseFigure();
            return path;
        }

        private static ColorBlend CreateRainbowBlend()
        {
            ColorBlend cb = new ColorBlend();
            cb.Positions = new float[] { 0.00f, 0.16f, 0.33f, 0.50f, 0.67f, 0.84f, 1.00f };
            cb.Colors = new Color[]
            {
                Color.FromArgb(99, 102, 241),   // Indigo
                Color.FromArgb(59, 130, 246),   // Blue
                Color.FromArgb(6, 182, 212),    // Cyan
                Color.FromArgb(16, 185, 129),   // Emerald
                Color.FromArgb(250, 204, 21),   // Yellow
                Color.FromArgb(249, 115, 22),   // Orange
                Color.FromArgb(236, 72, 153)    // Pink
            };
            return cb;
        }

        protected override void OnPaint(PaintEventArgs e)
        {
            Graphics g = e.Graphics;
            g.SmoothingMode = SmoothingMode.AntiAlias;
            g.Clear(this.Parent != null ? this.Parent.BackColor : Color.White);

            float w = this.Width - 2f;
            float h = this.Height - 2f;
            if (w < 8f || h < 6f) return;

            using (GraphicsPath track = CreatePill(1f, 1f, w, h))
            {
                using (Brush trackBg = new SolidBrush(Color.FromArgb(226, 232, 240)))
                {
                    g.FillPath(trackBg, track);
                }

                g.SetClip(track);

                float shiftX = _phase * w;
                if (_isError)
                {
                    using (LinearGradientBrush errBrush = new LinearGradientBrush(new RectangleF(1f, 1f, w, h), Color.FromArgb(244, 63, 94), Color.FromArgb(225, 29, 72), LinearGradientMode.Horizontal))
                    using (GraphicsPath fill = CreatePill(1f, 1f, Math.Max(h, w * 0.22f), h))
                    {
                        g.FillPath(errBrush, fill);
                    }
                }
                else if (_isMarquee)
                {
                    float segW = Math.Max(h * 2.4f, w * 0.44f);
                    float startX = (_phase * (w + segW)) - segW;
                    using (LinearGradientBrush rb = new LinearGradientBrush(new PointF(startX, 0f), new PointF(startX + segW, 0f), Color.Blue, Color.Magenta))
                    {
                        rb.InterpolationColors = CreateRainbowBlend();
                        using (GraphicsPath seg = CreatePill(startX, 1f, segW, h))
                        {
                            g.FillPath(rb, seg);
                        }
                    }
                    // Subtle glossy sheen
                    using (Brush sheen = new SolidBrush(Color.FromArgb(55, 255, 255, 255)))
                    {
                        g.FillRectangle(sheen, 1f, 1f, w, h * 0.42f);
                    }
                }
                else if (_value > 0)
                {
                    float fillW = Math.Max(h, (w * _value) / 100f);
                    using (LinearGradientBrush rb = new LinearGradientBrush(new PointF(-shiftX, 0f), new PointF(w - shiftX, 0f), Color.Blue, Color.Magenta))
                    {
                        rb.InterpolationColors = CreateRainbowBlend();
                        rb.WrapMode = WrapMode.TileFlipX;
                        using (GraphicsPath fill = CreatePill(1f, 1f, fillW, h))
                        {
                            g.FillPath(rb, fill);
                        }
                    }
                    using (Brush sheen = new SolidBrush(Color.FromArgb(55, 255, 255, 255)))
                    {
                        g.FillRectangle(sheen, 1f, 1f, fillW, h * 0.42f);
                    }
                }

                g.ResetClip();

                using (Pen border = new Pen(Color.FromArgb(203, 213, 225), 1f))
                {
                    g.DrawPath(border, track);
                }

                // Crisp percentage readout at EVERY value 1%..100%
                if (!_isMarquee && !_isError && _value > 0)
                {
                    string pctTxt = _value.ToString() + "%";
                    using (Font f = new Font("Segoe UI", 8.2f, FontStyle.Bold))
                    {
                        SizeF sz = g.MeasureString(pctTxt, f);
                        float tx = (this.Width - sz.Width) * 0.5f;
                        float ty = (this.Height - sz.Height) * 0.5f;
                        if (_value >= 53)
                        {
                            using (Brush shadow = new SolidBrush(Color.FromArgb(150, 15, 23, 42)))
                            using (Brush fg = new SolidBrush(Color.White))
                            {
                                g.DrawString(pctTxt, f, shadow, tx + 0.8f, ty + 0.8f);
                                g.DrawString(pctTxt, f, fg, tx, ty);
                            }
                        }
                        else if (_value >= 45)
                        {
                            // Subtle frosted dark pill when rainbow tip crosses center text
                            using (GraphicsPath badge = CreatePill(tx - 6f, 2f, sz.Width + 12f, this.Height - 4f))
                            using (Brush badgeBg = new SolidBrush(Color.FromArgb(145, 15, 23, 42)))
                            using (Brush fg = new SolidBrush(Color.White))
                            {
                                g.FillPath(badgeBg, badge);
                                g.DrawString(pctTxt, f, fg, tx, ty);
                            }
                        }
                        else
                        {
                            using (Brush dark = new SolidBrush(Color.FromArgb(30, 41, 59)))
                            {
                                g.DrawString(pctTxt, f, dark, tx, ty);
                            }
                        }
                    }
                }
            }
        }
    }

    public class FlagBannerControl : Control
    {
        public string SourceTag = "en-US";
        public string SourceCaption = "Current";
        public string TargetTag = "vi-VN";
        public string TargetTitle = "vi-VN";
        public string TargetSubtitle = "";
        public bool IsActive = false;
        private int _tick = 0;

        public FlagBannerControl()
        {
            SetStyle(ControlStyles.AllPaintingInWmPaint | ControlStyles.UserPaint | ControlStyles.OptimizedDoubleBuffer | ControlStyles.ResizeRedraw, true);
            this.Height = 52;
            this.BackColor = Color.White;
        }

        public void StepAnimation()
        {
            _tick = (_tick + 1) % 12;
            Invalidate();
        }

        private static GraphicsPath RoundBox(float x, float y, float w, float h, float r)
        {
            GraphicsPath p = new GraphicsPath();
            float d = r * 2f;
            p.AddArc(x, y, d, d, 180, 90);
            p.AddArc(x + w - d, y, d, d, 270, 90);
            p.AddArc(x + w - d, y + h - d, d, d, 0, 90);
            p.AddArc(x, y + h - d, d, d, 90, 90);
            p.CloseFigure();
            return p;
        }

        protected override void OnPaint(PaintEventArgs e)
        {
            Graphics g = e.Graphics;
            g.SmoothingMode = SmoothingMode.AntiAlias;
            g.TextRenderingHint = System.Drawing.Text.TextRenderingHint.ClearTypeGridFit;
            g.Clear(this.Parent != null ? this.Parent.BackColor : Color.White);

            float w = this.Width - 2f;
            float h = this.Height - 2f;
            if (w < 200f || h < 34f) return;

            // Soft pastel rounded backdrop (inspired by modern conversion card)
            using (GraphicsPath bgPath = RoundBox(1f, 1f, w, h, 10f))
            using (LinearGradientBrush bgBrush = new LinearGradientBrush(new RectangleF(1f, 1f, w, h), Color.FromArgb(248, 250, 252), Color.FromArgb(239, 246, 255), LinearGradientMode.Horizontal))
            using (Pen borderPen = new Pen(Color.FromArgb(219, 234, 254), 1f))
            {
                g.FillPath(bgBrush, bgPath);
                g.DrawPath(borderPen, bgPath);
            }

            // Left pill: Current OS Language
            float pillH = h - 8f;
            float pillY = 5f;
            float leftW = Math.Min(210f, w * 0.30f);
            float rightW = Math.Min(360f, w * 0.46f);
            float leftX = 8f;
            float rightX = w - rightW - 6f;

            using (GraphicsPath lp = RoundBox(leftX, pillY, leftW, pillH, 8f))
            using (Brush wb = new SolidBrush(Color.White))
            using (Pen bp = new Pen(Color.FromArgb(226, 232, 240), 1f))
            {
                g.FillPath(wb, lp);
                g.DrawPath(bp, lp);
            }
            Bitmap srcFlag = FlagRenderer.GetFlag(SourceTag, 32, 21);
            g.DrawImage(srcFlag, leftX + 10f, pillY + (pillH - 21f) * 0.5f, 32f, 21f);
            using (Font fTag = new Font("Segoe UI", 9.2f, FontStyle.Bold))
            using (Font fSub = new Font("Segoe UI", 7.8f, FontStyle.Regular))
            using (Brush dark = new SolidBrush(Color.FromArgb(30, 41, 59)))
            using (Brush muted = new SolidBrush(Color.FromArgb(100, 116, 139)))
            {
                g.DrawString(string.IsNullOrEmpty(SourceTag) ? "en-US" : SourceTag, fTag, dark, leftX + 49f, pillY + 2f);
                g.DrawString(SourceCaption, fSub, muted, leftX + 49f, pillY + 18f);
            }

            // Right pill: Selected Target Language
            using (GraphicsPath rp = RoundBox(rightX, pillY, rightW, pillH, 8f))
            using (Brush wb = new SolidBrush(Color.White))
            using (Pen bp = new Pen(Color.FromArgb(147, 197, 253), 1.2f))
            {
                g.FillPath(wb, rp);
                g.DrawPath(bp, rp);
            }
            Bitmap dstFlag = FlagRenderer.GetFlag(TargetTag, 32, 21);
            g.DrawImage(dstFlag, rightX + 10f, pillY + (pillH - 21f) * 0.5f, 32f, 21f);
            using (Font fTag = new Font("Segoe UI", 9.2f, FontStyle.Bold))
            using (Font fSub = new Font("Segoe UI", 7.8f, FontStyle.Regular))
            using (Brush accent = new SolidBrush(Color.FromArgb(0, 103, 192)))
            using (Brush muted = new SolidBrush(Color.FromArgb(71, 85, 105)))
            using (StringFormat sf = new StringFormat())
            {
                sf.Trimming = StringTrimming.EllipsisCharacter;
                sf.FormatFlags = StringFormatFlags.NoWrap;
                RectangleF rTop = new RectangleF(rightX + 49f, pillY + 2f, rightW - 56f, 17f);
                RectangleF rBot = new RectangleF(rightX + 49f, pillY + 18f, rightW - 56f, 15f);
                g.DrawString(TargetTitle, fTag, accent, rTop, sf);
                g.DrawString(TargetSubtitle, fSub, muted, rBot, sf);
            }

            // Center rainbow flow line & chevrons
            float midStart = leftX + leftW + 12f;
            float midEnd = rightX - 12f;
            float midY = 1f + h * 0.5f;
            if (midEnd - midStart > 36f)
            {
                Color[] arrowColors = new Color[]
                {
                    Color.FromArgb(99, 102, 241),
                    Color.FromArgb(6, 182, 212),
                    Color.FromArgb(16, 185, 129),
                    Color.FromArgb(249, 115, 22),
                    Color.FromArgb(236, 72, 153)
                };
                using (LinearGradientBrush lineBrush = new LinearGradientBrush(new PointF(midStart, midY), new PointF(midEnd, midY), arrowColors[0], arrowColors[4]))
                {
                    ColorBlend cb = new ColorBlend();
                    cb.Positions = new float[] { 0f, 0.25f, 0.5f, 0.75f, 1f };
                    cb.Colors = arrowColors;
                    lineBrush.InterpolationColors = cb;
                    using (Pen linePen = new Pen(lineBrush, 2.4f))
                    {
                        linePen.StartCap = LineCap.Round;
                        linePen.EndCap = LineCap.Round;
                        g.DrawLine(linePen, midStart, midY, midEnd - 8f, midY);
                    }
                    PointF[] head = new PointF[]
                    {
                        new PointF(midEnd - 9f, midY - 5f),
                        new PointF(midEnd, midY),
                        new PointF(midEnd - 9f, midY + 5f)
                    };
                    g.FillPolygon(lineBrush, head);
                }

                // Animated pulse dots above the arrow while running
                int dotCount = 4;
                float span = (midEnd - midStart - 20f);
                for (int i = 0; i < dotCount; i++)
                {
                    float dx = midStart + 8f + (span * i / (dotCount - 1f));
                    int activeIdx = _tick / 3;
                    int alpha = (IsActive && i == activeIdx) ? 240 : 95;
                    using (Brush db = new SolidBrush(Color.FromArgb(alpha, arrowColors[i % arrowColors.Length])))
                    {
                        g.FillEllipse(db, dx - 2.5f, midY - 12f, 5f, 5f);
                    }
                }
            }
        }
    }
}
'@

function Ensure-UiModuleLoaded {
    if (-not ('Savio.Ui.FlagRenderer' -as [type])) {
        Add-Type -TypeDefinition $script:UiCSharpCode -ReferencedAssemblies @('System.Windows.Forms', 'System.Drawing') -ErrorAction Stop
    }
}

function Start-GuiApp {
    Add-Type -AssemblyName System.Windows.Forms
    Add-Type -AssemblyName System.Drawing
    [System.Windows.Forms.Application]::EnableVisualStyles()
    Ensure-UiModuleLoaded

    $fontMain = New-Object System.Drawing.Font('Segoe UI', 9.5)
    $fontBold = New-Object System.Drawing.Font('Segoe UI', 9.5, [System.Drawing.FontStyle]::Bold)
    $fontTitle = New-Object System.Drawing.Font('Segoe UI', 13, [System.Drawing.FontStyle]::Bold)
    $fontSub = New-Object System.Drawing.Font('Segoe UI', 8.5)
    $fontMono = New-Object System.Drawing.Font('Consolas', 9)

    $form = New-Object System.Windows.Forms.Form
    $form.SuspendLayout()
    $form.Text = T 'Savio Language Changer - Windows 10/11 (Home Single Language Ready)'
    $form.ClientSize = New-Object System.Drawing.Size(920, 700)
    $form.MinimumSize = New-Object System.Drawing.Size(830, 650)
    $form.StartPosition = 'CenterScreen'
    $form.AutoScaleMode = [System.Windows.Forms.AutoScaleMode]::Font
    $form.BackColor = [System.Drawing.Color]::FromArgb(245, 247, 250)
    $form.Font = $fontMain

    # --- Header Banner ---
    $pnlHeader = New-Object System.Windows.Forms.Panel
    $pnlHeader.Dock = 'Top'
    $pnlHeader.Height = 58
    $pnlHeader.Padding = New-Object System.Windows.Forms.Padding(16, 7, 16, 6)
    $pnlHeader.BackColor = [System.Drawing.Color]::FromArgb(0, 103, 192)

    $lblTitle = New-Object System.Windows.Forms.Label
    $lblTitle.Text = T 'C\u00f4ng c\u1ee5 \u0110\u1ed5i Ng\u00f4n Ng\u1eef Windows 10/11 (Home Single Language)'
    $lblTitle.Font = $fontTitle
    $lblTitle.ForeColor = [System.Drawing.Color]::White
    $lblTitle.Dock = 'Top'
    $lblTitle.AutoSize = $true

    $lblSub = New-Object System.Windows.Forms.Label
    $lblSub.Text = 'by Savio'
    $lblSub.Font = $fontSub
    $lblSub.ForeColor = [System.Drawing.Color]::FromArgb(220, 236, 252)
    $lblSub.Dock = 'Bottom'
    $lblSub.AutoSize = $true

    $pnlHeader.Controls.AddRange(@($lblSub, $lblTitle))

    # --- Bottom Action Bar (FlowLayout Left + Right so buttons never clip!) ---
    $pnlBottom = New-Object System.Windows.Forms.Panel
    $pnlBottom.Dock = 'Bottom'
    $pnlBottom.Height = 50
    $pnlBottom.BackColor = [System.Drawing.Color]::FromArgb(241, 245, 249)

    $flowBottomLeft = New-Object System.Windows.Forms.FlowLayoutPanel
    $flowBottomLeft.Dock = 'Left'
    $flowBottomLeft.AutoSize = $true
    $flowBottomLeft.WrapContents = $false
    $flowBottomLeft.Padding = New-Object System.Windows.Forms.Padding(12, 8, 0, 6)

    $btnStart = New-Object System.Windows.Forms.Button
    $btnStart.Text = T 'B\u1eaft \u0111\u1ea7u c\u00e0i \u0111\u1eb7t'
    $btnStart.Font = $fontBold
    $btnStart.Size = New-Object System.Drawing.Size(146, 34)
    $btnStart.Margin = New-Object System.Windows.Forms.Padding(0, 0, 8, 0)
    $btnStart.FlatStyle = 'Flat'
    $btnStart.BackColor = [System.Drawing.Color]::FromArgb(0, 103, 192)
    $btnStart.ForeColor = [System.Drawing.Color]::White

    $btnLocal = New-Object System.Windows.Forms.Button
    $btnLocal.Text = T 'C\u00e0i t\u1eeb file ESD/CAB...'
    $btnLocal.Font = $fontMain
    $btnLocal.Size = New-Object System.Drawing.Size(158, 34)
    $btnLocal.Margin = New-Object System.Windows.Forms.Padding(0, 0, 8, 0)
    $btnLocal.FlatStyle = 'Flat'
    $btnLocal.BackColor = [System.Drawing.Color]::White

    $btnSaveLog = New-Object System.Windows.Forms.Button
    $btnSaveLog.Text = T 'M\u1edf file Log'
    $btnSaveLog.Font = $fontMain
    $btnSaveLog.Size = New-Object System.Drawing.Size(98, 34)
    $btnSaveLog.Margin = New-Object System.Windows.Forms.Padding(0, 0, 8, 0)
    $btnSaveLog.FlatStyle = 'Flat'
    $btnSaveLog.BackColor = [System.Drawing.Color]::White

    $btnCancel = New-Object System.Windows.Forms.Button
    $btnCancel.Text = T 'H\u1ee7y'
    $btnCancel.Font = $fontMain
    $btnCancel.Size = New-Object System.Drawing.Size(70, 34)
    $btnCancel.Margin = New-Object System.Windows.Forms.Padding(0, 0, 0, 0)
    $btnCancel.FlatStyle = 'Flat'
    $btnCancel.BackColor = [System.Drawing.Color]::White
    $btnCancel.Enabled = $false

    $flowBottomLeft.Controls.AddRange(@($btnStart, $btnLocal, $btnSaveLog, $btnCancel))

    $flowBottomRight = New-Object System.Windows.Forms.FlowLayoutPanel
    $flowBottomRight.Dock = 'Right'
    $flowBottomRight.AutoSize = $true
    $flowBottomRight.WrapContents = $false
    $flowBottomRight.Padding = New-Object System.Windows.Forms.Padding(0, 8, 14, 6)

    $btnSignOut = New-Object System.Windows.Forms.Button
    $btnSignOut.Text = T '\u0110\u0103ng xu\u1ea5t'
    $btnSignOut.Font = $fontMain
    $btnSignOut.Size = New-Object System.Drawing.Size(102, 34)
    $btnSignOut.Margin = New-Object System.Windows.Forms.Padding(0, 0, 8, 0)
    $btnSignOut.FlatStyle = 'Flat'
    $btnSignOut.BackColor = [System.Drawing.Color]::White

    $btnReboot = New-Object System.Windows.Forms.Button
    $btnReboot.Text = T 'Kh\u1edfi \u0111\u1ed9ng l\u1ea1i'
    $btnReboot.Font = $fontBold
    $btnReboot.Size = New-Object System.Drawing.Size(126, 34)
    $btnReboot.Margin = New-Object System.Windows.Forms.Padding(0)
    $btnReboot.FlatStyle = 'Flat'
    $btnReboot.BackColor = [System.Drawing.Color]::FromArgb(22, 163, 74)
    $btnReboot.ForeColor = [System.Drawing.Color]::White

    $flowBottomRight.Controls.AddRange(@($btnSignOut, $btnReboot))
    $pnlBottom.Controls.AddRange(@($flowBottomLeft, $flowBottomRight))

    # --- Main Content TableLayoutPanel (Auto-adjusting rows, zero clipping!) ---
    $tblBody = New-Object System.Windows.Forms.TableLayoutPanel
    $tblBody.Dock = 'Fill'
    $tblBody.Padding = New-Object System.Windows.Forms.Padding(12, 8, 12, 8)
    $tblBody.ColumnCount = 1
    $tblBody.RowCount = 3
    [void]$tblBody.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 100)))
    [void]$tblBody.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::AutoSize)))
    [void]$tblBody.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::AutoSize)))
    [void]$tblBody.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Percent, 100)))

    # Group 1: System Status
    $grpInfo = New-Object System.Windows.Forms.GroupBox
    $grpInfo.Text = T ' Tr\u1ea1ng th\u00e1i h\u1ec7 th\u1ed1ng hi\u1ec7n t\u1ea1i '
    $grpInfo.Font = $fontBold
    $grpInfo.Dock = 'Fill'
    $grpInfo.AutoSize = $true
    $grpInfo.AutoSizeMode = 'GrowAndShrink'
    $grpInfo.Padding = New-Object System.Windows.Forms.Padding(12, 6, 12, 8)
    $grpInfo.Margin = New-Object System.Windows.Forms.Padding(0, 0, 0, 8)
    $grpInfo.BackColor = [System.Drawing.Color]::White

    $tblInfo = New-Object System.Windows.Forms.TableLayoutPanel
    $tblInfo.Dock = 'Fill'
    $tblInfo.AutoSize = $true
    $tblInfo.AutoSizeMode = 'GrowAndShrink'
    $tblInfo.ColumnCount = 2
    $tblInfo.RowCount = 1
    [void]$tblInfo.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 100)))
    [void]$tblInfo.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::AutoSize)))

    $pnlInfoLeft = New-Object System.Windows.Forms.Panel
    $pnlInfoLeft.Dock = 'Fill'
    $pnlInfoLeft.AutoSize = $true
    $pnlInfoLeft.AutoSizeMode = 'GrowAndShrink'

    $lblSysInfo = New-Object System.Windows.Forms.Label
    $lblSysInfo.Font = $fontMain
    $lblSysInfo.Dock = 'Top'
    $lblSysInfo.AutoSize = $true
    $lblSysInfo.Margin = New-Object System.Windows.Forms.Padding(0, 2, 10, 4)

    $lblOemWarn = New-Object System.Windows.Forms.Label
    $lblOemWarn.Font = $fontSub
    $lblOemWarn.ForeColor = [System.Drawing.Color]::FromArgb(180, 83, 9)
    $lblOemWarn.Dock = 'Top'
    $lblOemWarn.AutoSize = $true
    $lblOemWarn.Padding = New-Object System.Windows.Forms.Padding(0, 4, 0, 0)

    $pnlInfoLeft.Controls.AddRange(@($lblOemWarn, $lblSysInfo))

    $flowInfoBtns = New-Object System.Windows.Forms.FlowLayoutPanel
    $flowInfoBtns.FlowDirection = 'TopDown'
    $flowInfoBtns.AutoSize = $true
    $flowInfoBtns.WrapContents = $false
    $flowInfoBtns.Dock = 'Top'
    $flowInfoBtns.Padding = New-Object System.Windows.Forms.Padding(8, 0, 0, 0)

    $btnRefresh = New-Object System.Windows.Forms.Button
    $btnRefresh.Text = T 'L\u00e0m m\u1edbi'
    $btnRefresh.Font = $fontMain
    $btnRefresh.Size = New-Object System.Drawing.Size(112, 28)
    $btnRefresh.Margin = New-Object System.Windows.Forms.Padding(0, 0, 0, 4)
    $btnRefresh.FlatStyle = 'Flat'
    $btnRefresh.BackColor = [System.Drawing.Color]::FromArgb(241, 245, 249)

    $btnRemoveLock = New-Object System.Windows.Forms.Button
    $btnRemoveLock.Text = T 'G\u1ee1 LangLock'
    $btnRemoveLock.Font = $fontMain
    $btnRemoveLock.Size = New-Object System.Drawing.Size(112, 28)
    $btnRemoveLock.Margin = New-Object System.Windows.Forms.Padding(0)
    $btnRemoveLock.FlatStyle = 'Flat'
    $btnRemoveLock.BackColor = [System.Drawing.Color]::FromArgb(254, 242, 242)
    $btnRemoveLock.ForeColor = [System.Drawing.Color]::FromArgb(185, 28, 28)

    $flowInfoBtns.Controls.AddRange(@($btnRefresh, $btnRemoveLock))
    $tblInfo.Controls.Add($pnlInfoLeft, 0, 0)
    $tblInfo.Controls.Add($flowInfoBtns, 1, 0)
    $grpInfo.Controls.Add($tblInfo)

    # Group 2: Configuration
    $grpConfig = New-Object System.Windows.Forms.GroupBox
    $grpConfig.Text = T ' C\u1ea5u h\u00ecnh c\u00e0i \u0111\u1eb7t ng\u00f4n ng\u1eef '
    $grpConfig.Font = $fontBold
    $grpConfig.Dock = 'Fill'
    $grpConfig.AutoSize = $true
    $grpConfig.AutoSizeMode = 'GrowAndShrink'
    $grpConfig.Padding = New-Object System.Windows.Forms.Padding(12, 6, 12, 8)
    $grpConfig.Margin = New-Object System.Windows.Forms.Padding(0, 0, 0, 8)
    $grpConfig.BackColor = [System.Drawing.Color]::White

    $tblCfg = New-Object System.Windows.Forms.TableLayoutPanel
    $tblCfg.Dock = 'Fill'
    $tblCfg.AutoSize = $true
    $tblCfg.AutoSizeMode = 'GrowAndShrink'
    $tblCfg.ColumnCount = 1
    $tblCfg.RowCount = 7
    [void]$tblCfg.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 100)))
    for ($r = 0; $r -lt 7; $r++) {
        [void]$tblCfg.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::AutoSize)))
    }

    # Row 0: Visual Conversion Banner with National Flags (Current -> Target)
    $flagBanner = New-Object Savio.Ui.FlagBannerControl
    $flagBanner.Dock = 'Top'
    $flagBanner.Height = 46
    $flagBanner.Margin = New-Object System.Windows.Forms.Padding(0, 0, 0, 5)
    $flagBanner.SourceTag = 'en-US'
    $flagBanner.SourceCaption = T 'Hi\u1ec7n t\u1ea1i'
    $flagBanner.TargetTag = 'vi-VN'
    $flagBanner.TargetTitle = T 'Ti\u1ebfng Vi\u1ec7t (Vi\u1ec7t Nam)'
    $flagBanner.TargetSubtitle = 'vi-VN (LIP)'

    # Row 1: Language selector (OwnerDraw with Flag icons) + custom code
    $tblLangRow = New-Object System.Windows.Forms.TableLayoutPanel
    $tblLangRow.Dock = 'Top'
    $tblLangRow.AutoSize = $true
    $tblLangRow.AutoSizeMode = 'GrowAndShrink'
    $tblLangRow.ColumnCount = 4
    $tblLangRow.RowCount = 1
    $tblLangRow.Margin = New-Object System.Windows.Forms.Padding(0, 0, 0, 3)
    [void]$tblLangRow.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::AutoSize)))
    [void]$tblLangRow.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 64)))
    [void]$tblLangRow.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::AutoSize)))
    [void]$tblLangRow.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 36)))

    $lblLang = New-Object System.Windows.Forms.Label
    $lblLang.Text = T 'Ch\u1ecdn ng\u00f4n ng\u1eef \u0111\u00edch:'
    $lblLang.Font = $fontMain
    $lblLang.AutoSize = $true
    $lblLang.Anchor = 'Left'
    $lblLang.Margin = New-Object System.Windows.Forms.Padding(0, 5, 8, 0)

    $cmbLang = New-Object System.Windows.Forms.ComboBox
    $cmbLang.Font = $fontMain
    $cmbLang.DropDownStyle = 'DropDownList'
    $cmbLang.DrawMode = 'OwnerDrawFixed'
    $cmbLang.ItemHeight = 24
    $cmbLang.MaxDropDownItems = 12
    $cmbLang.Dock = 'Fill'
    $cmbLang.Margin = New-Object System.Windows.Forms.Padding(0, 0, 14, 0)
    foreach ($item in $script:LanguageCatalog) {
        $tagType = if ($item.IsLip) { 'LIP' } else { 'MUI' }
        [void]$cmbLang.Items.Add((T "$($item.NameUi) [$($item.Tag) - $tagType]"))
    }
    $cmbLang.Add_DrawItem({
        param($sender, $e)
        $e.DrawBackground()
        if ($e.Index -ge 0 -and $e.Index -lt $script:LanguageCatalog.Count) {
            $itemObj = $script:LanguageCatalog[$e.Index]
            $isSel = (($e.State -band [System.Windows.Forms.DrawItemState]::Selected) -ne 0)
            $bgColor = if ($isSel) { [System.Drawing.Color]::FromArgb(219, 234, 254) } else { [System.Drawing.Color]::White }
            $fgColor = if ($isSel) { [System.Drawing.Color]::FromArgb(0, 82, 163) } else { [System.Drawing.Color]::FromArgb(30, 41, 59) }
            $bgBrush = New-Object System.Drawing.SolidBrush($bgColor)
            $fgBrush = New-Object System.Drawing.SolidBrush($fgColor)
            try {
                $e.Graphics.FillRectangle($bgBrush, $e.Bounds)
                $flagBmp = [Savio.Ui.FlagRenderer]::GetFlag($itemObj.Tag, 24, 16)
                $fy = $e.Bounds.Top + [int](($e.Bounds.Height - 16) / 2)
                $e.Graphics.DrawImage($flagBmp, ($e.Bounds.Left + 6), $fy, 24, 16)
                $txtRect = New-Object System.Drawing.RectangleF(($e.Bounds.Left + 36), ($e.Bounds.Top + 3), ($e.Bounds.Width - 40), ($e.Bounds.Height - 4))
                $sf = New-Object System.Drawing.StringFormat
                $sf.FormatFlags = [System.Drawing.StringFormatFlags]::NoWrap
                $sf.Trimming = [System.Drawing.StringTrimming]::EllipsisCharacter
                $e.Graphics.DrawString([string]$sender.Items[$e.Index], $e.Font, $fgBrush, $txtRect, $sf)
                $sf.Dispose()
            } finally {
                $bgBrush.Dispose()
                $fgBrush.Dispose()
            }
        }
        $e.DrawFocusRectangle()
    })
    $cmbLang.SelectedIndex = 0

    $lblCustomTag = New-Object System.Windows.Forms.Label
    $lblCustomTag.Text = T 'Ho\u1eb7c m\u00e3 kh\u00e1c:'
    $lblCustomTag.Font = $fontMain
    $lblCustomTag.AutoSize = $true
    $lblCustomTag.Anchor = 'Left'
    $lblCustomTag.Margin = New-Object System.Windows.Forms.Padding(0, 4, 8, 0)

    $txtCustomTag = New-Object System.Windows.Forms.TextBox
    $txtCustomTag.Font = $fontMain
    $txtCustomTag.Dock = 'Fill'
    $txtCustomTag.Margin = New-Object System.Windows.Forms.Padding(0)

    $tblLangRow.Controls.Add($lblLang, 0, 0)
    $tblLangRow.Controls.Add($cmbLang, 1, 0)
    $tblLangRow.Controls.Add($lblCustomTag, 2, 0)
    $tblLangRow.Controls.Add($txtCustomTag, 3, 0)

    # Row 1: Mode radio buttons
    $flowMode = New-Object System.Windows.Forms.FlowLayoutPanel
    $flowMode.Dock = 'Top'
    $flowMode.AutoSize = $true
    $flowMode.AutoSizeMode = 'GrowAndShrink'
    $flowMode.WrapContents = $false
    $flowMode.Margin = New-Object System.Windows.Forms.Padding(0, 1, 0, 2)

    $lblMode = New-Object System.Windows.Forms.Label
    $lblMode.Text = T 'Ph\u01b0\u01a1ng th\u1ee9c c\u00e0i:'
    $lblMode.Font = $fontMain
    $lblMode.AutoSize = $true
    $lblMode.Margin = New-Object System.Windows.Forms.Padding(0, 3, 14, 0)

    $rbFull = New-Object System.Windows.Forms.RadioButton
    $rbFull.Text = T 'C\u00e0i \u0111\u1ea7y \u0111\u1ee7 (Giao di\u1ec7n + B\u1ed9 g\u00f5)'
    $rbFull.Font = $fontMain
    $rbFull.AutoSize = $true
    $rbFull.Margin = New-Object System.Windows.Forms.Padding(0, 0, 18, 0)
    $rbFull.Checked = $true

    $rbDisplay = New-Object System.Windows.Forms.RadioButton
    $rbDisplay.Text = T 'Ch\u1ec9 Giao di\u1ec7n hi\u1ec3n th\u1ecb (UI)'
    $rbDisplay.Font = $fontMain
    $rbDisplay.AutoSize = $true
    $rbDisplay.Margin = New-Object System.Windows.Forms.Padding(0, 0, 18, 0)

    $rbKey = New-Object System.Windows.Forms.RadioButton
    $rbKey.Text = T 'Ch\u1ec9 B\u1ed9 g\u00f5 b\u00e0n ph\u00edm'
    $rbKey.Font = $fontMain
    $rbKey.AutoSize = $true
    $rbKey.Margin = New-Object System.Windows.Forms.Padding(0)

    $flowMode.Controls.AddRange(@($lblMode, $rbFull, $rbDisplay, $rbKey))

    # Checkboxes
    $chkRemoveOem = New-Object System.Windows.Forms.CheckBox
    $chkRemoveOem.Text = T 'G\u1ee1 g\u00f3i ng\u00f4n ng\u1eef OEM xung \u0111\u1ed9t (ch\u1ec9 gi\u1eef en-US + ng\u00f4n ng\u1eef \u0111\u00edch - Fix m\u00e1y ASUS/MSI t\u1ef1 v\u1ec1 ti\u1ebfng Th\u00e1i)'
    $chkRemoveOem.Font = $fontMain
    $chkRemoveOem.AutoSize = $true
    $chkRemoveOem.Margin = New-Object System.Windows.Forms.Padding(2, 1, 0, 1)
    $chkRemoveOem.Checked = $true

    $chkLangLock = New-Object System.Windows.Forms.CheckBox
    $chkLangLock.Text = T 'B\u1eadt t\u00e1c v\u1ee5 gi\u1eef ng\u00f4n ng\u1eef khi kh\u1edfi \u0111\u1ed9ng (Savio-LangLock - khuy\u00ean d\u00f9ng cho LIP tr\u00ean Home SL)'
    $chkLangLock.Font = $fontMain
    $chkLangLock.AutoSize = $true
    $chkLangLock.Margin = New-Object System.Windows.Forms.Padding(2, 1, 0, 1)
    $chkLangLock.Checked = $true

    $flowChkMid = New-Object System.Windows.Forms.TableLayoutPanel
    $flowChkMid.Dock = 'Top'
    $flowChkMid.AutoSize = $true
    $flowChkMid.AutoSizeMode = 'GrowAndShrink'
    $flowChkMid.ColumnCount = 2
    $flowChkMid.RowCount = 1
    $flowChkMid.Margin = New-Object System.Windows.Forms.Padding(0, 1, 0, 1)
    [void]$flowChkMid.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 52)))
    [void]$flowChkMid.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 48)))

    $chkViQwerty = New-Object System.Windows.Forms.CheckBox
    $chkViQwerty.Text = T 'Gi\u1eef b\u00e0n ph\u00edm EN-US QWERTY cho Ti\u1ebfng Vi\u1ec7t (d\u00f9ng UniKey)'
    $chkViQwerty.Font = $fontMain
    $chkViQwerty.AutoSize = $true
    $chkViQwerty.Margin = New-Object System.Windows.Forms.Padding(2, 0, 8, 0)
    $chkViQwerty.Checked = $true

    $chkPreferUup = New-Object System.Windows.Forms.CheckBox
    $chkPreferUup.Text = T '\u01afu ti\u00ean UUPDump tr\u01b0\u1edbc WU (ch\u1ec9 Full MUI - t\u00f9y ch\u1ecdn)'
    $chkPreferUup.Font = $fontMain
    $chkPreferUup.AutoSize = $true
    $chkPreferUup.Margin = New-Object System.Windows.Forms.Padding(0)
    $chkPreferUup.Checked = $false

    $flowChkMid.Controls.Add($chkViQwerty, 0, 0)
    $flowChkMid.Controls.Add($chkPreferUup, 1, 0)

    $flowChkBottom = New-Object System.Windows.Forms.TableLayoutPanel
    $flowChkBottom.Dock = 'Top'
    $flowChkBottom.AutoSize = $true
    $flowChkBottom.AutoSizeMode = 'GrowAndShrink'
    $flowChkBottom.ColumnCount = 2
    $flowChkBottom.RowCount = 1
    $flowChkBottom.Margin = New-Object System.Windows.Forms.Padding(0, 1, 0, 0)
    [void]$flowChkBottom.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 52)))
    [void]$flowChkBottom.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 48)))

    $chkWuPause = New-Object System.Windows.Forms.CheckBox
    $chkWuPause.Text = T 'T\u1ea1m m\u1edf Windows Update khi c\u00e0i g\u00f3i (b\u1eadt Pause l\u1ea1i ngay)'
    $chkWuPause.Font = $fontMain
    $chkWuPause.AutoSize = $true
    $chkWuPause.Margin = New-Object System.Windows.Forms.Padding(2, 0, 8, 0)
    $chkWuPause.Checked = $true

    $chkKeepCab = New-Object System.Windows.Forms.CheckBox
    $chkKeepCab.Text = T 'L\u01b0u b\u1ea3n sao file .CAB ra Desktop sau khi convert ESD'
    $chkKeepCab.Font = $fontMain
    $chkKeepCab.AutoSize = $true
    $chkKeepCab.Margin = New-Object System.Windows.Forms.Padding(0)
    $chkKeepCab.Checked = $false

    $flowChkBottom.Controls.Add($chkWuPause, 0, 0)
    $flowChkBottom.Controls.Add($chkKeepCab, 1, 0)

    $tblCfg.Controls.Add($flagBanner, 0, 0)
    $tblCfg.Controls.Add($tblLangRow, 0, 1)
    $tblCfg.Controls.Add($flowMode, 0, 2)
    $tblCfg.Controls.Add($chkRemoveOem, 0, 3)
    $tblCfg.Controls.Add($chkLangLock, 0, 4)
    $tblCfg.Controls.Add($flowChkMid, 0, 5)
    $tblCfg.Controls.Add($flowChkBottom, 0, 6)
    $grpConfig.Controls.Add($tblCfg)

    # Group 3: Progress & Log (use && so WinForms displays literal '&')
    $grpLog = New-Object System.Windows.Forms.GroupBox
    $grpLog.Text = T ' Ti\u1ebfn tr\u00ecnh && Nh\u1eadt k\u00fd x\u1eed l\u00fd '
    $grpLog.Font = $fontBold
    $grpLog.Dock = 'Fill'
    $grpLog.Padding = New-Object System.Windows.Forms.Padding(12, 8, 12, 10)
    $grpLog.Margin = New-Object System.Windows.Forms.Padding(0)
    $grpLog.BackColor = [System.Drawing.Color]::White

    $tblLog = New-Object System.Windows.Forms.TableLayoutPanel
    $tblLog.Dock = 'Fill'
    $tblLog.ColumnCount = 1
    $tblLog.RowCount = 3
    [void]$tblLog.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 100)))
    [void]$tblLog.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::AutoSize)))
    [void]$tblLog.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::AutoSize)))
    [void]$tblLog.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Percent, 100)))

    $lblStatus = New-Object System.Windows.Forms.Label
    $lblStatus.Text = T 'S\u1eb5n s\u00e0ng.'
    $lblStatus.Font = $fontMain
    $lblStatus.Dock = 'Fill'
    $lblStatus.AutoSize = $true
    $lblStatus.Margin = New-Object System.Windows.Forms.Padding(0, 2, 0, 4)

    $prgBar = New-Object Savio.Ui.RainbowProgressBar
    $prgBar.Dock = 'Fill'
    $prgBar.Height = 20
    $prgBar.Margin = New-Object System.Windows.Forms.Padding(0, 0, 0, 6)
    $prgBar.Value = 0
    $prgBar.IsMarquee = $false
    $prgBar.IsError = $false

    $txtLog = New-Object System.Windows.Forms.TextBox
    $txtLog.Font = $fontMono
    $txtLog.Multiline = $true
    $txtLog.ReadOnly = $true
    $txtLog.ScrollBars = 'Vertical'
    $txtLog.BackColor = [System.Drawing.Color]::FromArgb(24, 24, 27)
    $txtLog.ForeColor = [System.Drawing.Color]::FromArgb(228, 228, 231)
    $txtLog.Dock = 'Fill'
    $txtLog.Margin = New-Object System.Windows.Forms.Padding(0)

    $tblLog.Controls.Add($lblStatus, 0, 0)
    $tblLog.Controls.Add($prgBar, 0, 1)
    $tblLog.Controls.Add($txtLog, 0, 2)
    $grpLog.Controls.Add($tblLog)

    $tblBody.Controls.Add($grpInfo, 0, 0)
    $tblBody.Controls.Add($grpConfig, 0, 1)
    $tblBody.Controls.Add($grpLog, 0, 2)

    $form.Controls.AddRange(@($tblBody, $pnlHeader, $pnlBottom))
    $form.ResumeLayout($false)
    $form.PerformLayout()

    # --- Helpers for GUI State ---
    $getSelectedTag = {
        $custom = $txtCustomTag.Text.Trim()
        if ($custom) { return $custom }
        $idx = $cmbLang.SelectedIndex
        if ($idx -lt 0) { $idx = 0 }
        return $script:LanguageCatalog[$idx].Tag
    }

    # --- Synchronized Background Runspace State ---
    $sync = [hashtable]::Synchronized(@{
        LogQueue        = New-Object System.Collections.Concurrent.ConcurrentQueue[string]
        StatusText      = T 'S\u1eb5n s\u00e0ng.'
        ProgressPercent = 0
        SoftMaxPercent  = 0
        ProgressStyle   = 'Continuous'
        IsRunning       = $false
        Succeeded       = $false
        NeedsReboot     = $false
        AuditSummary    = ''
        CancelRequested = $false
        ActivePs        = $null
        AsyncHandle     = $null
        DiagPs          = $null
        DiagHandle      = $null
        DiagResult      = $null
        DiagError       = $null
    })

    $script:CachedIsSingleLang = $false
    try {
        $cvQuick = Get-ItemProperty -Path 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion' -ErrorAction SilentlyContinue
        $nlsQuick = Get-ItemProperty -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\Nls\Language' -ErrorAction SilentlyContinue
        $script:CachedIsSingleLang = ($cvQuick.EditionID -match 'SingleLanguage') -or ($cvQuick.ProductName -match 'Single Language')
        $slQuick = if ($script:CachedIsSingleLang) { 'Single Language' } else { [string]$cvQuick.EditionID }
        $archQuick = Get-SystemArchNormalized
        $lblSysInfo.Text = (T "OS: $($cvQuick.ProductName) ($slQuick) | Build $($cvQuick.CurrentBuildNumber).$($cvQuick.UBR) ($archQuick)`r`n") +
                           (T "NLS Install=$($nlsQuick.InstallLanguage) Default=$($nlsQuick.Default)`r`n") +
                           (T '\u0110ang qu\u00e9t c\u00e1c g\u00f3i ng\u00f4n ng\u1eef v\u00e0 t\u00e1c v\u1ee5 tr\u00ean m\u00e1y...')
        $upQuick = (Get-ItemProperty -Path 'HKCU:\Control Panel\International\User Profile' -Name 'Languages' -ErrorAction SilentlyContinue).Languages
        if ($upQuick -and @($upQuick).Count -gt 0) {
            $flagBanner.SourceTag = [string]@($upQuick)[0]
            $flagBanner.Invalidate()
        }
    } catch { }

    $applyDiagState = {
        param($st)
        if ($null -eq $st) { return }
        $script:CachedIsSingleLang = [bool]$st.IsSingleLanguage
        $muiStr = if ($st.InstalledMuiPacks.Count -gt 0) { $st.InstalledMuiPacks -join ', ' } else { '(Chua ro)' }
        $lxpStr = if ($st.InstalledLxpTags.Count -gt 0) { $st.InstalledLxpTags -join ', ' } else { 'Khong' }
        $lockStr = if ($st.LangLockActive) { 'Dang BAT' } else { 'Tat' }
        $slBadge = if ($st.IsSingleLanguage) { 'Single Language' } else { $st.EditionID }

        $u0 = if ($st.UserLanguageList -and $st.UserLanguageList.Count -gt 0) { $st.UserLanguageList[0] } else { '(none)' }
        $lblSysInfo.Text = (T "OS: $($st.ProductName) ($slBadge) | Build $($st.BuildNumber).$($st.UBR) ($($st.Arch))`r`n") +
                           (T "UI hi\u1ec7n t\u1ea1i: SysPref=$($st.SystemPreferredUI) | Override=$($st.WinUIOverride) | User[0]=$u0 | NLS Install=$($st.NlsInstallLangHex) Default=$($st.NlsDefaultHex)`r`n") +
                           (T "G\u00f3i \u0111\u00e3 c\u00e0i: MUI=[$muiStr] | LXP=[$lxpStr] | Savio-LangLock: $lockStr")

        $curUiTag = if ($st.WinUIOverride) { $st.WinUIOverride } elseif ($st.UserLanguageList -and $st.UserLanguageList.Count -gt 0) { $st.UserLanguageList[0] } elseif ($st.SystemPreferredUI) { $st.SystemPreferredUI } else { 'en-US' }
        $flagBanner.SourceTag = [string]$curUiTag
        $flagBanner.Invalidate()

        if ($st.HasOemConflict) {
            $lblOemWarn.Text = T "C\u1ea3nh b\u00e1o: Ph\u00e1t hi\u1ec7n nhi\u1ec1u g\u00f3i MUI OEM ($muiStr) tr\u00ean Home SL - n\u00ean b\u1eadt t\u00f9y ch\u1ecdn g\u1ee1 g\u00f3i xung \u0111\u1ed9t."
        } else {
            $lblOemWarn.Text = ''
        }
        $btnRemoveLock.Enabled = $st.LangLockActive
        & $syncDefaultsForLanguage
    }

    $refreshDiagnosticsAsync = {
        if ($null -ne $sync.DiagHandle) { return }
        $btnRefresh.Enabled = $false
        $sync.DiagResult = $null
        $sync.DiagError = $null

        $drs = [runspacefactory]::CreateRunspace()
        $drs.ApartmentState = 'STA'
        $drs.Open()
        $dps = [powershell]::Create()
        $dps.Runspace = $drs

        $diagBoot = @"
`$ErrorActionPreference = 'Stop'
`$script:LangLockTaskName = '$($script:LangLockTaskName)'
"@
        $diagFns = @('Get-SystemArchNormalized', 'Invoke-CapturedProcess', 'Get-SystemLanguageState') | ForEach-Object {
            "function $_ {`r`n$((Get-Item "Function:\$_").Definition)`r`n}"
        }
        [void]$dps.AddScript($diagBoot + "`r`n" + ($diagFns -join "`r`n"))
        [void]$dps.AddScript({
            param($s)
            try {
                $s.DiagResult = Get-SystemLanguageState -Fast
            } catch {
                $s.DiagError = $_.Exception.Message
            }
        })
        [void]$dps.AddArgument($sync)
        $sync.DiagPs = $dps
        $sync.DiagHandle = $dps.BeginInvoke()
    }

    $syncDefaultsForLanguage = {
        $tag = & $getSelectedTag
        try {
            $meta = Resolve-LanguageMeta -Tag $tag
            $chkLangLock.Checked = $meta.IsLip
            $chkRemoveOem.Checked = ($meta.IsLip -or $script:CachedIsSingleLang)
            $isVi = ($meta.Tag -ieq 'vi-VN')
            $chkViQwerty.Enabled = $isVi -and (-not $sync.IsRunning)
            $chkViQwerty.Checked = $isVi
            $chkPreferUup.Enabled = (-not $meta.IsLip) -and (-not $sync.IsRunning)
            if ($meta.IsLip) { $chkPreferUup.Checked = $false }

            $typeLbl = if ($meta.IsLip) { 'LIP' } else { 'Full MUI' }
            $flagBanner.TargetTag = $meta.Tag
            $flagBanner.TargetTitle = (T $meta.NameUi)
            $flagBanner.TargetSubtitle = "$($meta.Tag) ($typeLbl)"
            $flagBanner.Invalidate()
        } catch {
            $flagBanner.TargetTag = $tag
            $flagBanner.TargetTitle = $tag
            $flagBanner.TargetSubtitle = 'Custom BCP-47'
            $flagBanner.Invalidate()
        }
    }

    $cmbLang.Add_SelectedIndexChanged($syncDefaultsForLanguage)
    $txtCustomTag.Add_TextChanged($syncDefaultsForLanguage)
    $btnRefresh.Add_Click($refreshDiagnosticsAsync)

    $btnRemoveLock.Add_Click({
        Set-LangLockTask -TargetTag 'en-US' -HexId '0409' -IsLip $false -Enable $false
        $txtLog.AppendText("[INFO] Da go bo tac vu Savio-LangLock.`r`n")
        & $refreshDiagnosticsAsync
    })

    $btnSaveLog.Add_Click({
        Initialize-SavioFolders
        if (-not (Test-Path -LiteralPath $script:LogFile)) {
            [System.IO.File]::WriteAllText($script:LogFile, "Log khoi tao luc $(Get-Date)`r`n")
        }
        Start-Process -FilePath 'notepad.exe' -ArgumentList ('"' + $script:LogFile + '"')
    })

    $btnSignOut.Add_Click({
        $ans = [System.Windows.Forms.MessageBox]::Show(
            (T 'B\u1ea1n c\u00f3 mu\u1ed1n \u0110\u0102NG XU\u1ea4T t\u00e0i kho\u1ea3n Windows ngay b\u00e2y gi\u1edd \u0111\u1ec3 \u00e1p d\u1ee5ng ng\u00f4n ng\u1eef m\u1edbi kh\u00f4ng?\r\n(N\u00ean l\u01b0u c\u00f4ng vi\u1ec7c tr\u01b0\u1edbc khi \u0111\u0103ng xu\u1ea5t)'),
            (T 'X\u00e1c nh\u1eadn \u0111\u0103ng xu\u1ea5t'),
            [System.Windows.Forms.MessageBoxButtons]::YesNo,
            [System.Windows.Forms.MessageBoxIcon]::Question
        )
        if ($ans -eq [System.Windows.Forms.DialogResult]::Yes) {
            Start-Process -FilePath 'shutdown.exe' -ArgumentList @('/l') -NoNewWindow
            $form.Close()
        }
    })

    $btnReboot.Add_Click({
        $ans = [System.Windows.Forms.MessageBox]::Show(
            (T 'B\u1ea1n c\u00f3 mu\u1ed1n kh\u1edfi \u0111\u1ed9ng l\u1ea1i m\u00e1y t\u00ednh ngay b\u00e2y gi\u1edd \u0111\u1ec3 \u00e1p d\u1ee5ng ng\u00f4n ng\u1eef m\u1edbi kh\u00f4ng?'),
            (T 'X\u00e1c nh\u1eadn kh\u1edfi \u0111\u1ed9ng l\u1ea1i'),
            [System.Windows.Forms.MessageBoxButtons]::YesNo,
            [System.Windows.Forms.MessageBoxIcon]::Question
        )
        if ($ans -eq [System.Windows.Forms.DialogResult]::Yes) {
            Start-Process -FilePath 'shutdown.exe' -ArgumentList @('/r', '/t', '3') -NoNewWindow
            $form.Close()
        }
    })

    $setUiBusy = {
        param([bool]$Busy)
        $btnStart.Enabled = -not $Busy
        $btnLocal.Enabled = -not $Busy
        $btnRefresh.Enabled = -not $Busy
        $cmbLang.Enabled = -not $Busy
        $txtCustomTag.Enabled = -not $Busy
        $rbFull.Enabled = -not $Busy
        $rbDisplay.Enabled = -not $Busy
        $rbKey.Enabled = -not $Busy
        $chkRemoveOem.Enabled = -not $Busy
        $chkLangLock.Enabled = -not $Busy
        $curIsLip = $false
        try { $curIsLip = [bool](Resolve-LanguageMeta -Tag (& $getSelectedTag)).IsLip } catch { }
        $chkViQwerty.Enabled = (-not $Busy) -and ((& $getSelectedTag) -ieq 'vi-VN')
        $chkPreferUup.Enabled = (-not $Busy) -and (-not $curIsLip)
        $chkWuPause.Enabled = -not $Busy
        $chkKeepCab.Enabled = -not $Busy
        $btnCancel.Enabled = $Busy
    }

    $script:CreepTicks = 0
    $uiTimer = New-Object System.Windows.Forms.Timer
    $uiTimer.Interval = 120
    $uiTimer.Add_Tick({
        $msg = $null
        $batch = New-Object System.Text.StringBuilder
        while ($sync.LogQueue.TryDequeue([ref]$msg)) {
            [void]$batch.AppendLine($msg)
        }
        if ($batch.Length -gt 0) {
            $txtLog.AppendText($batch.ToString())
        }

        if (-not [string]::IsNullOrEmpty($sync.StatusText) -and $lblStatus.Text -ne $sync.StatusText) {
            $lblStatus.Text = $sync.StatusText
        }

        # Dynamic timer cadence: 55ms smooth rainbow animation while running, 140ms low-CPU when idle
        $targetInterval = if ($sync.IsRunning) { 55 } else { 140 }
        if ($uiTimer.Interval -ne $targetInterval) { $uiTimer.Interval = $targetInterval }
        $flagBanner.IsActive = [bool]$sync.IsRunning

        if ($sync.IsRunning) {
            # Gentle smooth creep (+1% every ~1.6s up to SoftMaxPercent) during silent external calls (e.g. Install-Language, mcbuilder)
            $script:CreepTicks++
            if ($script:CreepTicks -ge 28) {
                $script:CreepTicks = 0
                if ([int]$sync.ProgressPercent -lt [int]$sync.SoftMaxPercent) {
                    $sync.ProgressPercent = [int]$sync.ProgressPercent + 1
                }
            }
        } else {
            $script:CreepTicks = 0
        }

        if ($sync.ProgressStyle -eq 'Marquee') {
            $prgBar.IsError = $false
            $prgBar.IsMarquee = $true
            $prgBar.StepAnimation()
            $flagBanner.StepAnimation()
        } else {
            $prgBar.IsMarquee = $false
            $pct = [Math]::Min(100, [Math]::Max(0, [int]$sync.ProgressPercent))
            if ($prgBar.Value -ne $pct) { $prgBar.Value = $pct }
            if ($sync.IsRunning) {
                $prgBar.IsError = $false
                $prgBar.StepAnimation()
                $flagBanner.StepAnimation()
            }
        }

        if ($null -ne $sync.DiagHandle -and $sync.DiagHandle.IsCompleted) {
            try { $sync.DiagPs.EndInvoke($sync.DiagHandle) } catch { }
            try { $sync.DiagPs.Runspace.Close() } catch { }
            try { $sync.DiagPs.Runspace.Dispose() } catch { }
            try { $sync.DiagPs.Dispose() } catch { }
            $sync.DiagPs = $null
            $sync.DiagHandle = $null
            if (-not $sync.IsRunning) { $btnRefresh.Enabled = $true }
            if ($sync.DiagResult) {
                & $applyDiagState $sync.DiagResult
            } elseif ($sync.DiagError) {
                $lblSysInfo.Text = "Khong doc duoc trang thai he thong: $($sync.DiagError)"
            }
        }

        if ($sync.IsRunning -and $sync.AsyncHandle -and $sync.AsyncHandle.IsCompleted) {
            try { $sync.ActivePs.EndInvoke($sync.AsyncHandle) } catch {
                $txtLog.AppendText("[RUNSPACE EXCEPTION] $($_.Exception.Message)`r`n")
            }
            if ($sync.ActivePs.HadErrors -and $sync.ActivePs.Streams.Error.Count -gt 0) {
                foreach ($errRec in $sync.ActivePs.Streams.Error) {
                    $txtLog.AppendText("[RUNSPACE ERROR] $($errRec.ToString())`r`n")
                }
            }
            try { $sync.ActivePs.Runspace.Close() } catch { }
            try { $sync.ActivePs.Runspace.Dispose() } catch { }
            try { $sync.ActivePs.Dispose() } catch { }
            $sync.ActivePs = $null
            $sync.AsyncHandle = $null
            $sync.IsRunning = $false
            & $setUiBusy $false
            & $refreshDiagnosticsAsync

            if ($sync.Succeeded) {
                $prgBar.IsError = $false
                $prgBar.IsMarquee = $false
                $prgBar.Value = 100
                $sync.ProgressPercent = 100
                $sync.SoftMaxPercent = 100
                $auditLine = if ($sync.AuditSummary) { (T " (\u0110i\u1ec3m \u0111\u1ed3ng b\u1ed9: $($sync.AuditSummary))") } else { '' }
                $doneMsg = (T 'Ho\u00e0n t\u1ea5t th\u00e0nh c\u00f4ng!') + $auditLine
                $sync.StatusText = $doneMsg
                $lblStatus.Text = $doneMsg
                if ($sync.NeedsReboot) {
                    $ans = [System.Windows.Forms.MessageBox]::Show(
                        ((T 'C\u00e0i \u0111\u1eb7t v\u00e0 \u00e1p d\u1ee5ng ng\u00f4n ng\u1eef ho\u00e0n t\u1ea5t!') + $auditLine + (T '\r\nB\u1ea1n n\u00ean KH\u1edeI \u0110\u1ed8NG L\u1ea0I m\u00e1y t\u00ednh ngay \u0111\u1ec3 giao di\u1ec7n m\u1edbi c\u00f3 hi\u1ec7u l\u1ef1c 100%.\r\n\r\nKh\u1edfi \u0111\u1ed9ng l\u1ea1i ngay b\u00e2y gi\u1edd?')),
                        (T 'Ho\u00e0n t\u1ea5t'),
                        [System.Windows.Forms.MessageBoxButtons]::YesNo,
                        [System.Windows.Forms.MessageBoxIcon]::Information
                    )
                    if ($ans -eq [System.Windows.Forms.DialogResult]::Yes) {
                        Start-Process -FilePath 'shutdown.exe' -ArgumentList @('/r', '/t', '3') -NoNewWindow
                        $form.Close()
                    }
                } else {
                    [System.Windows.Forms.MessageBox]::Show((T 'C\u00e0i \u0111\u1eb7t ho\u00e0n t\u1ea5t!'), (T 'Th\u00e0nh c\u00f4ng'), 'OK', 'Information') | Out-Null
                }
            } else {
                $prgBar.IsMarquee = $false
                $prgBar.IsError = $true
                $prgBar.Value = 0
                $sync.ProgressPercent = 0
                $sync.SoftMaxPercent = 0
                $errMsg = T 'Qu\u00e1 tr\u00ecnh g\u1eb7p l\u1ed7i ho\u1eb7c b\u1ecb h\u1ee7y. Xem nh\u1eadt k\u00fd b\u00ean d\u01b0\u1edbi.'
                $sync.StatusText = $errMsg
                $lblStatus.Text = $errMsg
            }
        }
    })
    $uiTimer.Start()

    $launchWorker = {
        param([scriptblock]$WorkerScript, [object[]]$WorkerArgs)
        if ($sync.IsRunning) { return }
        $sync.IsRunning = $true
        $sync.Succeeded = $false
        $sync.NeedsReboot = $false
        $sync.AuditSummary = ''
        $sync.CancelRequested = $false
        $sync.ProgressPercent = 2
        $sync.SoftMaxPercent = 6
        $sync.ProgressStyle = 'Continuous'
        $sync.StatusText = T '\u0110ang kh\u1edfi t\u1ea1o ti\u1ebfn tr\u00ecnh...'
        $prgBar.IsError = $false
        $prgBar.IsMarquee = $false
        $prgBar.Value = 2
        & $setUiBusy $true

        $rs = [runspacefactory]::CreateRunspace()
        $rs.ApartmentState = 'STA'
        $rs.ThreadOptions = 'ReuseThread'
        $rs.Open()
        # Pass current script functions and variables into runspace cleanly
        $ps = [powershell]::Create()
        $ps.Runspace = $rs

        $bootstrap = @"
`$ErrorActionPreference = 'Stop'
`$ProgressPreference = 'SilentlyContinue'
`$script:WorkRoot = '$($script:WorkRoot)'
`$script:StagingRoot = '$($script:StagingRoot)'
`$script:LogDir = '$($script:LogDir)'
`$script:BackupDir = '$($script:BackupDir)'
`$script:LogFile = '$($script:LogFile)'
`$script:PauseBackupFile = '$($script:PauseBackupFile)'
`$script:LangLockTaskName = '$($script:LangLockTaskName)'
`$script:LangLockScript = '$($script:LangLockScript)'
`$script:FinalizeTaskName = '$($script:FinalizeTaskName)'
`$script:FinalizeScript = '$($script:FinalizeScript)'
`$script:WcpSrcManifestGzipB64 = '$($script:WcpSrcManifestGzipB64)'
`$script:LanguageCatalog = @(
    @{ Tag = 'vi-VN'; NameAscii = 'Tieng Viet'; NameUi = 'Ti\u1ebfng Vi\u1ec7t (Vi\u1ec7t Nam)'; HexId = '042a'; StoreId = '9P0W68X0XZPT'; IsLip = `$true; BaseMui = 'en-US' }
    @{ Tag = 'en-US'; NameAscii = 'Tieng Anh - My'; NameUi = 'Ti\u1ebfng Anh - M\u1ef9 (English US)'; HexId = '0409'; StoreId = '9PDSCC711RVF'; IsLip = `$false; BaseMui = 'en-US' }
    @{ Tag = 'en-GB'; NameAscii = 'Tieng Anh - Anh'; NameUi = 'Ti\u1ebfng Anh - Anh (English UK)'; HexId = '0809'; StoreId = '9NT52VQ39BVN'; IsLip = `$false; BaseMui = 'en-GB' }
    @{ Tag = 'ja-JP'; NameAscii = 'Tieng Nhat Ban'; NameUi = 'Ti\u1ebfng Nh\u1eadt B\u1ea3n (Japanese)'; HexId = '0411'; StoreId = '9N1W692FV4S1'; IsLip = `$false; BaseMui = 'ja-JP' }
    @{ Tag = 'ko-KR'; NameAscii = 'Tieng Han Quoc'; NameUi = 'Ti\u1ebfng H\u00e0n Qu\u1ed1c (Korean)'; HexId = '0412'; StoreId = '9N4TXPCVRNGF'; IsLip = `$false; BaseMui = 'ko-KR' }
    @{ Tag = 'zh-CN'; NameAscii = 'Tieng Trung - Gian'; NameUi = 'Ti\u1ebfng Trung - Gi\u1ea3n th\u1ec3 (Simplified)'; HexId = '0804'; StoreId = '9NRMNT6GMZ70'; IsLip = `$false; BaseMui = 'zh-CN' }
    @{ Tag = 'zh-TW'; NameAscii = 'Tieng Trung - Phon'; NameUi = 'Ti\u1ebfng Trung - Ph\u1ed3n th\u1ec3 (Traditional)'; HexId = '0404'; StoreId = '9PCJ4DHCQ1JQ'; IsLip = `$false; BaseMui = 'zh-TW' }
    @{ Tag = 'th-TH'; NameAscii = 'Tieng Thai Lan'; NameUi = 'Ti\u1ebfng Th\u00e1i Lan (Thai)'; HexId = '041e'; StoreId = '9MSTWFRL0LR4'; IsLip = `$false; BaseMui = 'th-TH' }
    @{ Tag = 'fr-FR'; NameAscii = 'Tieng Phap'; NameUi = 'Ti\u1ebfng Ph\u00e1p (French)'; HexId = '040c'; StoreId = '9NHMG4BJKMDG'; IsLip = `$false; BaseMui = 'fr-FR' }
    @{ Tag = 'de-DE'; NameAscii = 'Tieng Duc'; NameUi = 'Ti\u1ebfng \u0110\u1ee9c (German)'; HexId = '0407'; StoreId = '9P6CT0SLW589'; IsLip = `$false; BaseMui = 'de-DE' }
    @{ Tag = 'ru-RU'; NameAscii = 'Tieng Nga'; NameUi = 'Ti\u1ebfng Nga (Russian)'; HexId = '0419'; StoreId = '9NMJCX77QKPX'; IsLip = `$false; BaseMui = 'ru-RU' }
    @{ Tag = 'es-ES'; NameAscii = 'Tieng Tay Ban Nha'; NameUi = 'Ti\u1ebfng T\u00e2y Ban Nha (Spanish)'; HexId = '0c0a'; StoreId = '9NWVGWLHPB1Z'; IsLip = `$false; BaseMui = 'es-ES' }
    @{ Tag = 'pt-BR'; NameAscii = 'Tieng Bo Dao Nha'; NameUi = 'Ti\u1ebfng B\u1ed3 \u0110\u00e0o Nha (Brazil)'; HexId = '0416'; StoreId = '9P8LBDM4FW35'; IsLip = `$false; BaseMui = 'pt-BR' }
    @{ Tag = 'it-IT'; NameAscii = 'Tieng Y'; NameUi = 'Ti\u1ebfng \u00dd (Italian)'; HexId = '0410'; StoreId = '9P8PQWNS6VJX'; IsLip = `$false; BaseMui = 'it-IT' }
    @{ Tag = 'id-ID'; NameAscii = 'Tieng Indonesia'; NameUi = 'Ti\u1ebfng Indonesia'; HexId = '0421'; StoreId = '9P4X3N4SDK8P'; IsLip = `$true; BaseMui = 'en-US' }
    @{ Tag = 'hi-IN'; NameAscii = 'Tieng An Do'; NameUi = 'Ti\u1ebfng \u1ea4n \u0110\u1ed9 (Hindi)'; HexId = '0439'; StoreId = '9NZC3GRX8LD3'; IsLip = `$true; BaseMui = 'en-US' }
)
`$script:LogWriteLock = New-Object object
`$script:NativeCSharpCode = @'
$($script:NativeCSharpCode)
'@
"@
        $fnNames = @(
            'T', 'Initialize-SavioFolders', 'Write-AppLog', 'Set-UiProgress', 'Test-CancelRequested',
            'Resolve-LanguageMeta', 'Get-SystemArchNormalized', 'Ensure-NativeModuleLoaded',
            'Get-SystemLanguageState', 'Save-LanguageSnapshot', 'Get-WuStorePolicyWarnings',
            'Enter-WuUnpause', 'Exit-WuPauseRestore',
            'Test-DisplayPackInstalled', 'Test-FullMuiInstalled', 'Test-LipCabInstalled', 'Test-LxpOverlayRegistered',
            'Resolve-LanguageBasicCapabilityName', 'Test-BasicCapabilityInstalled',
            'Invoke-FastFileDownload', 'Remove-DirectoryForceWithAcl', 'Invoke-CapturedProcess', 'Install-CabPackage',
            'ConvertFrom-LanguageEsdToCab', 'Find-WingetExe', 'Get-WingetOutputSummary', 'Get-WingetBypassPinningState',
            'Install-AppxLxpPackage', 'Install-FromWindowsUpdate',
            'Install-FromMicrosoftStore', 'Invoke-UupApiJson', 'Get-UupFileMap',
            'Install-FromUupDump', 'Ensure-TargetLanguageInstalled',
            'Set-SafeRegistryValue', 'Remove-ConflictingOemPackages', 'Set-LangLockTask',
            'Test-LanguageTagMatch', 'Set-UserPreferredLanguageFirst', 'Register-PostRebootFinalizeTask',
            'Sync-BootLocale', 'Get-LanguageSyncAudit',
            'Apply-DisplayLanguageSettings', 'Enable-KeyboardAndLangBar',
            'Invoke-LanguageChangeJob', 'Invoke-LocalPackageJob'
        )
        $fnDefs = ($fnNames | ForEach-Object {
            $def = (Get-Item "Function:\$_").Definition
            "function $_ {`r`n$def`r`n}"
        }) -join "`r`n"

        [void]$ps.AddScript($bootstrap + "`r`n" + $fnDefs)
        [void]$ps.AddScript($WorkerScript.ToString())
        foreach ($arg in $WorkerArgs) {
            [void]$ps.AddArgument($arg)
        }
        $sync.ActivePs = $ps
        $sync.AsyncHandle = $ps.BeginInvoke()
    }

    $btnCancel.Add_Click({
        if ($sync.IsRunning) {
            $sync.CancelRequested = $true
            $sync.StatusText = T 'Dang y\u00eau c\u1ea7u h\u1ee7y...'
            $btnCancel.Enabled = $false
        }
    })

    $btnStart.Add_Click({
        $tag = & $getSelectedTag
        try {
            $null = Resolve-LanguageMeta -Tag $tag
        } catch {
            [System.Windows.Forms.MessageBox]::Show((T "M\u00e3 ng\u00f4n ng\u1eef kh\u00f4ng h\u1ee3p l\u1ec7: $tag (v\u00ed d\u1ee5 h\u1ee3p l\u1ec7: vi-VN, ja-JP, fr-FR)"), (T 'L\u1ed7i'), 'OK', 'Warning') | Out-Null
            return
        }
        $selMode = if ($rbKey.Checked) { 'Keyboard' } elseif ($rbDisplay.Checked) { 'Display' } else { 'Full' }
        $remOem = [bool]$chkRemoveOem.Checked
        $useLock = [bool]$chkLangLock.Checked
        $useWu = [bool]$chkWuPause.Checked
        $saveCab = [bool]$chkKeepCab.Checked
        $viQwerty = [bool]($chkViQwerty.Enabled -and $chkViQwerty.Checked)
        $uupFast = [bool]($chkPreferUup.Enabled -and $chkPreferUup.Checked)

        $txtLog.Clear()
        & $launchWorker {
            param($t, $m, $ro, $ul, $wu, $kc, $vq, $uf, $s)
            Invoke-LanguageChangeJob -Tag $t -Mode $m -RemoveOem $ro -EnableLangLock $ul -ManageWuPause $wu -KeepCab $kc -KeepEnUsQwertyForVi $vq -PreferUupFast $uf -Sync $s
        } @($tag, $selMode, $remOem, $useLock, $useWu, $saveCab, $viQwerty, $uupFast, $sync)
    })

    $btnLocal.Add_Click({
        $ofd = New-Object System.Windows.Forms.OpenFileDialog
        $ofd.Title = T 'Ch\u1ecdn file g\u00f3i ng\u00f4n ng\u1eef (.esd, .cab, .appx, .msix)'
        $ofd.Filter = 'Language Packages (*.esd;*.cab;*.appx;*.msix)|*.esd;*.cab;*.appx;*.msix|All files (*.*)|*.*'
        if ($ofd.ShowDialog() -ne [System.Windows.Forms.DialogResult]::OK) { return }

        $filePath = $ofd.FileName
        $guessTag = & $getSelectedTag
        $fileName = [System.IO.Path]::GetFileName($filePath)
        foreach ($c in $script:LanguageCatalog) {
            if ($fileName -match [regex]::Escape($c.Tag)) { $guessTag = $c.Tag; break }
        }
        $ans = [System.Windows.Forms.MessageBox]::Show(
            (T "C\u00e0i \u0111\u1eb7t file: $fileName`r`nN\u1ebfu l\u00e0 file .ESD, tool s\u1ebd t\u1ef1 \u0111\u1ed9ng chuy\u1ec3n sang .CAB r\u1ed3i n\u1ea1p v\u00e0o Windows.`r`n\r\nC\u00f3 \u00e1p d\u1ee5ng lu\u00f4n giao di\u1ec7n cho m\u00e3 [$guessTag] sau khi c\u00e0i xong kh\u00f4ng?"),
            (T 'C\u00e0i t\u1eeb file c\u1ee5c b\u1ed9'),
            [System.Windows.Forms.MessageBoxButtons]::YesNoCancel,
            [System.Windows.Forms.MessageBoxIcon]::Question
        )
        if ($ans -eq [System.Windows.Forms.DialogResult]::Cancel) { return }
        $applyTag = if ($ans -eq [System.Windows.Forms.DialogResult]::Yes) { $guessTag } else { '' }
        $remOem = [bool]$chkRemoveOem.Checked
        $useLock = [bool]$chkLangLock.Checked
        $saveCab = [bool]$chkKeepCab.Checked
        $viQwerty = [bool]($applyTag -ieq 'vi-VN' -and $chkViQwerty.Checked)

        $txtLog.Clear()
        & $launchWorker {
            param($fp, $at, $ro, $ul, $kc, $vq, $s)
            Invoke-LocalPackageJob -PackageFilePath $fp -ApplyTag $at -RemoveOem $ro -EnableLangLock $ul -KeepCab $kc -KeepEnUsQwertyForVi $vq -Sync $s
        } @($filePath, $applyTag, $remOem, $useLock, $saveCab, $viQwerty, $sync)
    })

    $form.Add_Shown({
        & $syncDefaultsForLanguage
        $form.Activate()
        $form.Update()
        & $refreshDiagnosticsAsync
    })
    $form.Add_FormClosing({
        param($sender, $e)
        if ($sync.IsRunning) {
            $e.Cancel = $true
            [System.Windows.Forms.MessageBox]::Show((T 'Ti\u1ebfn tr\u00ecnh \u0111ang ch\u1ea1y! Vui l\u00f2ng \u0111\u1ee3i ho\u00e0n t\u1ea5t ho\u1eb7c b\u1ea5m H\u1ee7y tr\u01b0\u1edbc khi \u0111\u00f3ng.'), (T '\u0110ang x\u1eed l\u00fd'), 'OK', 'Warning') | Out-Null
            return
        }
        $uiTimer.Stop()
        $uiTimer.Dispose()
    })

    [void]$form.ShowDialog()
}

# ==============================================================================
# 10. CLI MENU / UNATTENDED ENTRYPOINT
# ==============================================================================
function Start-CliMenu {
    while ($true) {
        Clear-Host
        $st = Get-SystemLanguageState
        Write-Host '=====================================================================' -ForegroundColor Cyan
        Write-Host '   CHANGE LANGUAGE WINDOWS 10/11 HOME SL (100% Pure PowerShell)      ' -ForegroundColor Cyan
        Write-Host '=====================================================================' -ForegroundColor Cyan
        Write-Host "OS: $($st.ProductName) | Build $($st.BuildNumber).$($st.UBR) ($($st.Arch))"
        $cliU0 = if ($st.UserLanguageList -and $st.UserLanguageList.Count -gt 0) { $st.UserLanguageList[0] } else { '(none)' }
        Write-Host "UI: SysPref=$($st.SystemPreferredUI) | Override=$($st.WinUIOverride) | User[0]=$cliU0"
        Write-Host "MUI da cai: $($st.InstalledMuiPacks -join ', ') | LXP: $($st.InstalledLxpTags -join ', ')"
        Write-Host '---------------------------------------------------------------------'
        for ($i = 0; $i -lt $script:LanguageCatalog.Count; $i += 2) {
            $l1 = $script:LanguageCatalog[$i]
            $col1 = ('  [{0,2}] {1,-22} ({2})' -f ($i + 1), $l1.NameAscii, $l1.Tag)
            if ($i + 1 -lt $script:LanguageCatalog.Count) {
                $l2 = $script:LanguageCatalog[$i + 1]
                $col2 = ('|  [{0,2}] {1,-22} ({2})' -f ($i + 2), $l2.NameAscii, $l2.Tag)
                Write-Host "$col1 $col2"
            } else {
                Write-Host $col1
            }
        }
        Write-Host ''
        Write-Host '  [L] Cai tu file .ESD/.CAB/.APPX cuc bo   [R] Go Savio-LangLock   [0] Thoat'
        Write-Host '====================================================================='
        $choice = (Read-Host 'Nhap lua chon').Trim()
        if ($choice -eq '0') { return }
        if ($choice -match '^[Rr]$') {
            Set-LangLockTask -TargetTag 'en-US' -HexId '0409' -IsLip $false -Enable $false
            Read-Host 'Nhan Enter de tiep tuc'
            continue
        }
        if ($choice -match '^[Ll]$') {
            $fp = (Read-Host 'Nhap duong dan file .esd/.cab/.appx').Trim('"')
            $at = (Read-Host 'Nhap ma ngon ngu de ap dung UI (bo trong neu chi cai goi)').Trim()
            $viQ = ($at -ieq 'vi-VN') -and (-not $DisableViQwerty)
            $null = Invoke-LocalPackageJob -PackageFilePath $fp -ApplyTag $at -RemoveOem $true -EnableLangLock $true -KeepCab:$KeepCab -KeepEnUsQwertyForVi $viQ
            Read-Host 'Nhan Enter de tiep tuc'
            continue
        }
        $num = 0
        if ([int]::TryParse($choice, [ref]$num) -and $num -ge 1 -and $num -le $script:LanguageCatalog.Count) {
            $sel = $script:LanguageCatalog[$num - 1]
            Write-Host ''
            Write-Host "Da chon: $($sel.NameAscii) ($($sel.Tag))"
            Write-Host '  [1] Cai day du (Giao dien + Bo go)  [2] Chi Giao dien  [3] Chi Bo go  [0] Quay lai'
            $m = (Read-Host 'Chon phuong thuc (1-3)').Trim()
            if ($m -eq '0') { continue }
            $modeStr = switch ($m) { '2' { 'Display' }; '3' { 'Keyboard' }; default { 'Full' } }
            $viQ = ($sel.Tag -ieq 'vi-VN') -and (-not $DisableViQwerty)
            $uupFast = [bool]$PreferUupDump -and (-not $sel.IsLip)
            $ok = Invoke-LanguageChangeJob -Tag $sel.Tag -Mode $modeStr -RemoveOem:(-not $SkipOemCleanup) -EnableLangLock:($sel.IsLip -and -not $SkipLangLock) -ManageWuPause:(-not $DisableWuUnpause) -KeepCab:$KeepCab -KeepEnUsQwertyForVi $viQ -PreferUupFast $uupFast
            if ($ok -and $modeStr -ne 'Keyboard') {
                $rb = (Read-Host 'Ban co muon KHOI DONG LAI ngay bay gio? (Y/N)').Trim()
                if ($rb -match '^(Y|YES)$') {
                    Start-Process -FilePath 'shutdown.exe' -ArgumentList @('/r', '/t', '5') -NoNewWindow
                    return
                }
            }
            Read-Host 'Nhan Enter de quay lai menu'
        }
    }
}

# ==============================================================================
# MAIN ENTRYPOINT
# ==============================================================================
Initialize-SavioFolders

if ($Language) {
    $meta = Resolve-LanguageMeta -Tag $Language
    $useLock = ($meta.IsLip -and -not $SkipLangLock)
    $viQ = ($meta.Tag -ieq 'vi-VN') -and (-not $DisableViQwerty)
    $ok = Invoke-LanguageChangeJob -Tag $meta.Tag -Mode $Mode -RemoveOem:(-not $SkipOemCleanup) -EnableLangLock $useLock -ManageWuPause:(-not $DisableWuUnpause) -KeepCab:$KeepCab -KeepEnUsQwertyForVi $viQ -PreferUupFast:([bool]$PreferUupDump)
    if (-not $ok) { exit 1 }
    exit 0
}

if ($NoGui) {
    Start-CliMenu
    exit 0
}

try {
    Start-GuiApp
} catch {
    Write-AppLog "Khong khoi tao duoc giao dien WinForms ($($_.Exception.Message)), chuyen sang menu CLI..." 'WARN'
    Start-CliMenu
}
