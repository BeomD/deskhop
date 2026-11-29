#Requires -Version 5.1
<#
    DeskHop 클립보드 에이전트 — 제거

    자동 시작 등록을 지우고, 실행 중인 에이전트를 종료한다.
    로그/설정 파일은 남긴다(-Purge 로 함께 삭제).
#>
[CmdletBinding()]
param(
    # %LOCALAPPDATA%\DeskHopClip 도 삭제
    [switch]$Purge
)

$ErrorActionPreference = 'Stop'

# ---- 실행 중인 에이전트 종료 ----
$targets = Get-CimInstance Win32_Process -Filter "Name = 'powershell.exe'" -ErrorAction SilentlyContinue |
    Where-Object { $_.CommandLine -and ($_.CommandLine -like '*DeskHopClipAgent.ps1*') }

if ($targets) {
    foreach ($t in $targets) {
        Write-Host "종료: PID $($t.ProcessId)"
        try { Stop-Process -Id $t.ProcessId -Force -ErrorAction Stop } catch {
            Write-Host "  종료 실패: $($_.Exception.Message)" -ForegroundColor Yellow
        }
    }
} else {
    Write-Host "실행 중인 에이전트가 없습니다."
}

# ---- 자동 시작 바로가기 제거 ----
$startupDir = [Environment]::GetFolderPath('Startup')
$lnkPath    = Join-Path $startupDir 'DeskHop 클립보드.lnk'

if (Test-Path -LiteralPath $lnkPath) {
    Remove-Item -LiteralPath $lnkPath -Force
    Write-Host "자동 시작 제거: $lnkPath" -ForegroundColor Green
} else {
    Write-Host "자동 시작 항목이 없습니다."
}

# ---- 데이터 정리 ----
if ($Purge) {
    $appRoot = Join-Path $env:LOCALAPPDATA 'DeskHopClip'
    if (Test-Path -LiteralPath $appRoot) {
        Remove-Item -LiteralPath $appRoot -Recurse -Force
        Write-Host "데이터 삭제: $appRoot" -ForegroundColor Green
    }
}

Write-Host ""
Write-Host "제거 완료." -ForegroundColor Green
