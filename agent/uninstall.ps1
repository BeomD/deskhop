#Requires -Version 5.1
<#
    DeskHop 클립보드 에이전트 — 제거

    실행 중인 에이전트를 종료하고, 만든 바로가기를 모두 지운다.
    로그/설정 파일은 남긴다(-Purge 로 함께 삭제).

    종료는 트레이 메뉴를 거치지 않고 프로세스를 정지시키는 방식이라
    상대편은 BYE 를 받지 못하고 6초 뒤에 회색으로 바뀐다.
    평소 끌 때는 트레이 아이콘 우클릭 → 종료를 쓰면 즉시 반영된다.
#>
[CmdletBinding()]
param(
    # %LOCALAPPDATA%\DeskHopClip 도 삭제 (로그, 저장된 포트, 캐시된 DLL)
    [switch]$Purge
)

$ErrorActionPreference = 'Stop'

# ---- 실행 중인 에이전트 종료 ----
$running = @(
    Get-CimInstance Win32_Process -Filter "Name = 'powershell.exe'" -ErrorAction SilentlyContinue |
        Where-Object { $_.CommandLine -and $_.CommandLine -like '*DeskHopClipAgent.ps1*' }
)

if ($running.Count -eq 0) {
    Write-Host '실행 중인 에이전트가 없습니다.'
} else {
    foreach ($proc in $running) {
        try {
            Stop-Process -Id $proc.ProcessId -Force -ErrorAction Stop
            Write-Host "종료: PID $($proc.ProcessId)" -ForegroundColor Green
        } catch {
            Write-Host "종료 실패: PID $($proc.ProcessId) — $($_.Exception.Message)" -ForegroundColor Yellow
        }
    }
}

# ---- 바로가기 제거 ----
$targets = @(
    (Join-Path ([Environment]::GetFolderPath('Programs')) 'DeskHop 클립보드.lnk'),
    (Join-Path ([Environment]::GetFolderPath('Desktop'))  'DeskHop 클립보드.lnk'),
    (Join-Path ([Environment]::GetFolderPath('Startup'))  'DeskHop 클립보드.lnk')
)

$removed = 0
foreach ($t in $targets) {
    if (Test-Path -LiteralPath $t) {
        try {
            Remove-Item -LiteralPath $t -Force -ErrorAction Stop
            Write-Host "삭제: $t" -ForegroundColor Green
            $removed++
        } catch {
            Write-Host "삭제 실패: $t — $($_.Exception.Message)" -ForegroundColor Yellow
        }
    }
}

if ($removed -eq 0) {
    Write-Host '남아 있는 바로가기가 없습니다.'
}

# ---- 데이터 정리 ----
if ($Purge) {
    $appRoot = Join-Path $env:LOCALAPPDATA 'DeskHopClip'
    if (Test-Path -LiteralPath $appRoot) {
        try {
            Remove-Item -LiteralPath $appRoot -Recurse -Force -ErrorAction Stop
            Write-Host "데이터 삭제: $appRoot" -ForegroundColor Green
        } catch {
            Write-Host "데이터 삭제 실패(파일이 사용 중일 수 있음): $($_.Exception.Message)" -ForegroundColor Yellow
        }
    }
}

Write-Host ''
Write-Host '제거 완료.' -ForegroundColor Green
