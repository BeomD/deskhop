#Requires -Version 5.1
<#
    DeskHop 클립보드 에이전트 — 설치(자동 시작 등록)

    로그온할 때 자동으로 트레이에 뜨도록 시작 프로그램에 바로가기를 만든다.
    관리자 권한은 필요 없다(현재 사용자만).

    사용:
        powershell -NoProfile -ExecutionPolicy Bypass -File .\install.ps1
        powershell -NoProfile -ExecutionPolicy Bypass -File .\install.ps1 -StartNow
        powershell -NoProfile -ExecutionPolicy Bypass -File .\install.ps1 -SelfTest
#>
[CmdletBinding()]
param(
    # 등록 직후 바로 실행
    [switch]$StartNow,

    # 등록하지 않고 프레이밍/CRC 자체 검사만
    [switch]$SelfTest
)

$ErrorActionPreference = 'Stop'

$here        = Split-Path -Parent $MyInvocation.MyCommand.Path
$agentScript = Join-Path $here 'DeskHopClipAgent.ps1'
$launcher    = Join-Path $here 'DeskHopClip.vbs'

function Assert-Files {
    foreach ($f in @($agentScript, $launcher)) {
        if (-not (Test-Path -LiteralPath $f)) {
            throw "필요한 파일이 없습니다: $f"
        }
    }
}

Assert-Files

if ($SelfTest) {
    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $agentScript -SelfTest
    exit $LASTEXITCODE
}

# 이미 실행 중이면 알려준다(등록은 그대로 진행).
# Get-Process 의 Process 객체에는 CommandLine 이 없으므로 CIM 을 쓴다.
$running = @(Get-CimInstance Win32_Process -Filter "Name = 'powershell.exe'" -ErrorAction SilentlyContinue |
    Where-Object { $_.CommandLine -and ($_.CommandLine -like '*DeskHopClipAgent.ps1*') })

if ($running.Count -gt 0) {
    Write-Host "이미 실행 중인 에이전트가 있습니다 (PID $($running[0].ProcessId))." -ForegroundColor Yellow
}

$startupDir = [Environment]::GetFolderPath('Startup')
$lnkPath    = Join-Path $startupDir 'DeskHop 클립보드.lnk'

$wsh = New-Object -ComObject WScript.Shell
$lnk = $wsh.CreateShortcut($lnkPath)
$lnk.TargetPath       = Join-Path $env:SystemRoot 'System32\wscript.exe'
$lnk.Arguments        = '"' + $launcher + '"'
$lnk.WorkingDirectory = $here
$lnk.WindowStyle      = 7          # 최소화(숨김 실행은 VBS 가 담당)
$lnk.Description      = 'DeskHop 클립보드 공유 에이전트'
$lnk.Save()

Write-Host "자동 시작 등록 완료:" -ForegroundColor Green
Write-Host "  $lnkPath"
Write-Host ""
Write-Host "다음 로그온부터 트레이에 자동으로 뜹니다."

if ($StartNow) {
    Write-Host "지금 시작합니다..."
    Start-Process -FilePath (Join-Path $env:SystemRoot 'System32\wscript.exe') -ArgumentList ('"' + $launcher + '"')
    Write-Host "트레이 아이콘을 확인하세요." -ForegroundColor Green
} else {
    Write-Host ""
    Write-Host "지금 시작하려면: wscript `"$launcher`"" -ForegroundColor Yellow
}

Write-Host ""
Write-Host "주의: 이 에이전트가 실행 중인 동안에는 Transfer.exe(Go)가"
Write-Host "      같은 COM 포트를 열 수 없습니다. 파일 전송이 필요하면"
Write-Host "      트레이 메뉴에서 '종료' 후 Transfer.exe 를 실행하세요." -ForegroundColor Yellow
