#Requires -Version 5.1
<#
    DeskHop 클립보드 에이전트 — 설치

    기본 동작(권장): 시작 메뉴에 'DeskHop 클립보드' 바로가기를 만든다.
    이 바로가기를 누를 때마다 켜짐/꺼짐이 바뀐다. 자동 실행은 하지 않는다.

    사용:
        powershell -NoProfile -ExecutionPolicy Bypass -File .\install.ps1
        powershell -NoProfile -ExecutionPolicy Bypass -File .\install.ps1 -Desktop
        powershell -NoProfile -ExecutionPolicy Bypass -File .\install.ps1 -Autostart   # 로그온 시 자동 실행
        powershell -NoProfile -ExecutionPolicy Bypass -File .\install.ps1 -StartNow
        powershell -NoProfile -ExecutionPolicy Bypass -File .\install.ps1 -SelfTest
#>
[CmdletBinding()]
param(
    # 시작 메뉴 대신(또는 함께) 바탕화면에도 바로가기를 만든다
    [switch]$Desktop,

    # 로그온할 때 자동으로 켠다 (기본은 꺼짐 — 필요할 때만 켜는 방식)
    [switch]$Autostart,

    # 설치 직후 바로 켠다
    [switch]$StartNow,

    # 설치하지 않고 프레이밍/CRC 자체 검사만
    [switch]$SelfTest
)

$ErrorActionPreference = 'Stop'

$here        = Split-Path -Parent $MyInvocation.MyCommand.Path
$agentScript = Join-Path $here 'DeskHopClipAgent.ps1'
$launcher    = Join-Path $here 'DeskHopClip.vbs'
$toggle      = Join-Path $here 'DeskHopClipToggle.ps1'

foreach ($f in @($agentScript, $launcher, $toggle)) {
    if (-not (Test-Path -LiteralPath $f)) {
        throw "필요한 파일이 없습니다: $f"
    }
}

if ($SelfTest) {
    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $agentScript -SelfTest
    exit $LASTEXITCODE
}

$wscript = Join-Path $env:SystemRoot 'System32\wscript.exe'

function New-LauncherShortcut {
    param(
        [string]$Path,
        [string]$Description
    )

    $shell = New-Object -ComObject WScript.Shell
    $lnk = $shell.CreateShortcut($Path)
    $lnk.TargetPath       = $wscript
    $lnk.Arguments        = '"' + $launcher + '"'
    $lnk.WorkingDirectory = $here
    $lnk.WindowStyle      = 7
    $lnk.Description      = $Description
    $lnk.Save()
}

# ---- 시작 메뉴 (검색으로 바로 실행 가능) ----
$programsDir = [Environment]::GetFolderPath('Programs')
$startMenuLnk = Join-Path $programsDir 'DeskHop 클립보드.lnk'
New-LauncherShortcut -Path $startMenuLnk -Description 'DeskHop 클립보드 공유 켜기/끄기'
Write-Host "시작 메뉴 등록: $startMenuLnk" -ForegroundColor Green

# ---- 바탕화면 (선택) ----
if ($Desktop) {
    $desktopDir = [Environment]::GetFolderPath('Desktop')
    $desktopLnk = Join-Path $desktopDir 'DeskHop 클립보드.lnk'
    New-LauncherShortcut -Path $desktopLnk -Description 'DeskHop 클립보드 공유 켜기/끄기'
    Write-Host "바탕화면 등록: $desktopLnk" -ForegroundColor Green
}

# ---- 자동 시작 (선택) ----
if ($Autostart) {
    $startupDir = [Environment]::GetFolderPath('Startup')
    $startupLnk = Join-Path $startupDir 'DeskHop 클립보드.lnk'
    New-LauncherShortcut -Path $startupLnk -Description 'DeskHop 클립보드 공유 (자동 시작)'
    Write-Host "자동 시작 등록: $startupLnk" -ForegroundColor Green
    Write-Host "  (해제하려면 uninstall.ps1 을 실행하세요)" -ForegroundColor DarkGray
}

# ---- 즉시 실행 ----
if ($StartNow) {
    Write-Host '지금 켭니다...'
    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $toggle -Action Start
}

Write-Host ''
Write-Host '사용법' -ForegroundColor Cyan
Write-Host '  · 시작 메뉴에서 "DeskHop" 을 검색해 실행하면 켜짐/꺼짐이 바뀝니다.'
Write-Host '  · 작업 표시줄에 고정해 두면 더 편합니다 (우클릭 → 작업 표시줄에 고정).'
Write-Host ''
Write-Host '참고' -ForegroundColor Yellow
Write-Host '  · 켤 때 이미 복사되어 있던 내용은 상대에게 보내지 않습니다.'
Write-Host '    그 내용을 보내려면 트레이 → [지금 클립보드 보내기].'
Write-Host '  · 이 에이전트가 켜져 있는 동안에는 Transfer.exe 가 같은 COM 포트를'
Write-Host '    열 수 없습니다. 파일 전송 전에 한 번 꺼 주세요.'
