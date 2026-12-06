#Requires -Version 5.1
<#
.SYNOPSIS
    상대 PC 가 보낸 파일을 받아 다운로드 폴더에 저장하는 상주 수신기. 수신측 설치.

.DESCRIPTION
    Transfer.exe tunnel recv <COM> <폴더> 를 로그온 시 자동 시작하는
    예약 작업을 등록한다. 창 없이 돌고, 죽으면 1분 뒤 다시 뜬다.
    같은 이름의 파일이 있으면 Transfer 가 name-1.ext 로 비켜 저장한다.

    *** 중요: COM 포트는 배타적이다. ***
    수신기가 포트를 계속 쥐고 있으므로, 그동안 Transfer GUI 로는 같은 포트를
    열 수 없다. GUI 가 필요하면 아래 -Uninstall 로 수신기를 내렸다 올려야 한다.

.EXAMPLE
    install-receiver.ps1
        포트 자동 탐색, 저장 폴더는 실제 "다운로드" 폴더.

.EXAMPLE
    install-receiver.ps1 -Port COM8 -Dir D:\수신
#>
[CmdletBinding()]
param(
    [string]$Port,
    [string]$Dir,
    [string]$Exe,
    [int]$MI = 0,                     # CDC 인터페이스 인덱스 (터널 = 0)
    [string]$TaskName = 'DeskHop 수신기',
    [switch]$Uninstall
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'dh-common.ps1')

if ($Uninstall) {
    if (Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue) {
        Stop-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
        Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false
        Write-Host "  예약 작업을 제거했습니다: $TaskName" -ForegroundColor Green
    } else {
        Write-Host "  등록된 작업이 없습니다: $TaskName"
    }
    return
}

$exePath = Resolve-TransferExe -Exe $Exe -Hint $PSScriptRoot
$comPort = Resolve-DhPort -Port $Port -MI $MI
if (-not $Dir) { $Dir = Get-DownloadsFolder }
if (-not (Test-Path -LiteralPath $Dir)) {
    New-Item -ItemType Directory -Force -Path $Dir | Out-Null
}

$arguments = 'tunnel recv {0} "{1}"' -f $comPort, $Dir

$action = New-ScheduledTaskAction -Execute $exePath `
    -Argument $arguments -WorkingDirectory (Split-Path $exePath -Parent)

$trigger = New-ScheduledTaskTrigger -AtLogOn -User $env:USERNAME

$settings = New-ScheduledTaskSettingsSet `
    -Hidden `
    -AllowStartIfOnBatteries `
    -DontStopIfGoingOnBatteries `
    -StartWhenAvailable `
    -ExecutionTimeLimit ([TimeSpan]::Zero) `
    -RestartCount 999 `
    -RestartInterval (New-TimeSpan -Minutes 1) `
    -MultipleInstances IgnoreNew

Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger `
    -Settings $settings -Description 'DeskHop 터널 수신기 — 받은 파일을 다운로드 폴더에 저장' -Force | Out-Null

Start-ScheduledTask -TaskName $TaskName
Start-Sleep -Milliseconds 800

$info = Get-ScheduledTask -TaskName $TaskName
$state = (Get-ScheduledTaskInfo -TaskName $TaskName).LastTaskResult

Write-Host ''
Write-Host '  수신측 설치 완료' -ForegroundColor Green
Write-Host "    작업   : $TaskName  (상태: $($info.State), 마지막 결과: $state)"
Write-Host "    명령   : `"$exePath`" $arguments"
Write-Host "    저장   : $Dir"
Write-Host ''
Write-Host '  지금부터 상대 PC 에서 보내면 이 폴더에 저장됩니다.'
Write-Host '  해제   : install-receiver.ps1 -Uninstall'
Write-Host ('  로그   : ' + $script:DhLogFile)
Write-Host ''
Write-Host '  *** 이 작업이 도는 동안에는 Transfer GUI 가 같은 COM 포트를 쓸 수 없습니다.' -ForegroundColor Yellow
Write-Host '      GUI 를 쓰려면:  Stop-ScheduledTask -TaskName ' -NoNewline -ForegroundColor Yellow
Write-Host "'$TaskName'" -ForegroundColor Yellow
Write-Host '      다시 켜려면 :  Start-ScheduledTask -TaskName ' -NoNewline -ForegroundColor Yellow
Write-Host "'$TaskName'" -ForegroundColor Yellow
Write-Host ''
