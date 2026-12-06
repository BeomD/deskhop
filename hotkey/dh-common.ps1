# =============================================================================
#  dh-common.ps1 — DeskHop 핫키 전송/수신 공용 함수
#
#  dh-send.ps1 / install-sender.ps1 / install-receiver.ps1 이 dot-source 한다.
#  (직접 실행하는 스크립트가 아니다)
# =============================================================================

$script:DhVidPid = 'USB\VID_1209&PID_C000*'   # src/usb_descriptors.c:24

# --------------------------------------------------------------------------
#  로그
# --------------------------------------------------------------------------
$script:DhLogDir = Join-Path $env:LOCALAPPDATA 'DeskHop'
$script:DhLogFile = Join-Path $script:DhLogDir 'deskhp.log'

function Initialize-DhLog {
    if (-not (Test-Path -LiteralPath $script:DhLogDir)) {
        New-Item -ItemType Directory -Force -Path $script:DhLogDir | Out-Null
    }
}

function Write-DhLog {
    param([string]$Message, [switch]$Echo)
    Initialize-DhLog
    $line = '{0:yyyy-MM-dd HH:mm:ss} [{1}] {2}' -f (Get-Date), $PID, $Message
    try { Add-Content -LiteralPath $script:DhLogFile -Value $line -Encoding UTF8 } catch { }
    if ($Echo) { Write-Host $Message }
}

function Show-DhError {
    param([string]$Message)
    try {
        Add-Type -AssemblyName System.Windows.Forms
        [void][System.Windows.Forms.MessageBox]::Show(
            $Message, 'DeskHop', 'OK', 'Error')
    } catch {
        Write-Host "오류: $Message" -ForegroundColor Red
    }
}

# --------------------------------------------------------------------------
#  DeskHop CDC 포트 탐색
#
#  COM 번호는 재연결마다 밀리므로 번호로 고르면 안 된다.
#  VID_1209&PID_C000 으로 찾고, 인터페이스 컬렉션 번호(MI_xx)로 역할을 가른다.
#      MI_00 → 첫 번째 CDC  = 터널 (Transfer GUI / 수신기)
# --------------------------------------------------------------------------
function Get-DeskHopPorts {
    $found = @()
    $devs = @()
    try { $devs = Get-CimInstance Win32_PnPEntity -ErrorAction Stop } catch { return $found }
    foreach ($d in $devs) {
        if ($d.PNPDeviceID -notlike $script:DhVidPid) { continue }
        if ($d.Name -notmatch '\((COM\d+)\)') { continue }
        $com = $Matches[1]
        $mi = 0
        if ($d.PNPDeviceID -match '&MI_([0-9A-Fa-f]{2})') {
            $mi = [Convert]::ToInt32($Matches[1], 16)
        }
        $found += [pscustomobject]@{
            Port = $com
            MI   = $mi
            Name = $d.Name
            Id   = $d.PNPDeviceID
        }
    }
    return @($found | Sort-Object MI)
}

function Resolve-DhPort {
    param([string]$Port, [int]$MI = 0)
    if ($Port) { return $Port }
    $ports = @(Get-DeskHopPorts)
    if ($ports.Count -eq 0) {
        throw 'DeskHop CDC 포트를 찾지 못했습니다 (VID_1209&PID_C000). USB 케이블과 보드 전원을 확인하세요.'
    }
    $p = $ports | Where-Object { $_.MI -eq $MI } | Select-Object -First 1
    if (-not $p) { $p = $ports | Select-Object -First 1 }
    return $p.Port
}

# --------------------------------------------------------------------------
#  Transfer.exe 위치
# --------------------------------------------------------------------------
function Resolve-TransferExe {
    param([string]$Exe, [string]$Hint = $PSScriptRoot)
    if ($Exe) {
        if (Test-Path -LiteralPath $Exe) { return (Resolve-Path -LiteralPath $Exe).Path }
        throw "Transfer.exe 를 찾을 수 없습니다: $Exe"
    }
    $cands = @(
        (Join-Path $Hint 'Transfer.exe'),
        (Join-Path (Split-Path $Hint -Parent) 'Transfer.exe'),
        (Join-Path $env:LOCALAPPDATA 'DeskHop\Transfer.exe'),
        (Join-Path $env:ProgramFiles 'DeskHop\Transfer.exe')
    )
    foreach ($c in $cands) {
        if ($c -and (Test-Path -LiteralPath $c)) { return (Resolve-Path -LiteralPath $c).Path }
    }
    $cmd = Get-Command 'Transfer.exe' -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    throw 'Transfer.exe 를 찾지 못했습니다. -Exe 로 경로를 지정하세요.'
}

# --------------------------------------------------------------------------
#  실제 "다운로드" 폴더
#
#  %USERPROFILE%\Downloads 를 그냥 쓰면 OneDrive 로 리디렉션된 PC 에서 빗나간다.
#  셸 폴더 GUID 를 먼저 읽는다.
# --------------------------------------------------------------------------
function Get-DownloadsFolder {
    $guid = '{374DE290-123F-4565-9164-39C4925E467B}'
    $key = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\User Shell Folders'
    try {
        $v = (Get-ItemProperty -Path $key -Name $guid -ErrorAction Stop).$guid
        if ($v) {
            $expanded = [Environment]::ExpandEnvironmentVariables($v)
            if ($expanded) { return $expanded }
        }
    } catch { }
    return (Join-Path $env:USERPROFILE 'Downloads')
}
