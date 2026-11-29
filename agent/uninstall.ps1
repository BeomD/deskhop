#Requires -Version 5.1
<#
    DeskHop 클립보드 에이전트 — 제거

    실행 중인 에이전트를 정상 종료시키고, 만든 바로가기를 모두 지운다.
    로그/설정 파일은 남긴다(-Purge 로 함께 삭제).
#>
[CmdletBinding()]
param(
    # %LOCALAPPDATA%\DeskHopClip 도 삭제 (로그, 저장된 포트, 캐시된 DLL)
    [switch]$Purge
)

$ErrorActionPreference = 'Stop'

$here   = Split-Path -Parent $MyInvocation.MyCommand.Path
$toggle = Join-Path $here 'DeskHopClipToggle.ps1'

# ---- 실행 중인 에이전트 종료 (토글 스크립트에 위임) ----
if (Test-Path -LiteralPath $toggle) {
    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $toggle -Action Stop
} else {
    Write-Host 'DeskHopClipToggle.ps1 이 없어 종료 단계를 건너뜁니다.' -ForegroundColor Yellow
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
