#Requires -Version 5.1
<#
    DeskHop 클립보드 에이전트 — 켜기/끄기 토글

    '필요할 때만' 쓰는 방식을 위한 진입점이다.
    실행 중이면 정상 종료시키고, 꺼져 있으면 새로 띄운다.

    사용:
        powershell -ExecutionPolicy Bypass -File .\DeskHopClipToggle.ps1            # 토글
        powershell -ExecutionPolicy Bypass -File .\DeskHopClipToggle.ps1 -Action Stop
        powershell -ExecutionPolicy Bypass -File .\DeskHopClipToggle.ps1 -Action Status

    보통은 DeskHopClip.vbs(숨김 실행)를 바로가기에 걸어 쓴다.
#>
[CmdletBinding()]
param(
    [ValidateSet('Toggle', 'Start', 'Stop', 'Status')]
    [string]$Action = 'Toggle',

    # 시작할 때 이미 복사되어 있던 내용도 상대에게 보낸다.
    # (기본은 보내지 않는다 — 켜자마자 상대 클립보드가 덮어써지는 것을 막기 위함)
    [switch]$SendCurrent,

    # 정상 종료 요청 후 기다릴 시간. 넘으면 강제 종료한다.
    [int]$StopTimeoutSec = 6
)

$ErrorActionPreference = 'Stop'

$here    = Split-Path -Parent $MyInvocation.MyCommand.Path
$agent   = Join-Path $here 'DeskHopClipAgent.ps1'
$appRoot = Join-Path $env:LOCALAPPDATA 'DeskHopClip'
$logPath = Join-Path $appRoot 'agent.log'

$MUTEX_NAME = 'Local\DeskHopClipAgent'
$QUIT_NAME  = 'Local\DeskHopClipQuit'

function Write-Note {
    param([string]$Message)

    $line = '{0:yyyy-MM-dd HH:mm:ss} [toggle] {1}' -f (Get-Date), $Message
    try {
        if (-not (Test-Path -LiteralPath $appRoot)) {
            New-Item -ItemType Directory -Path $appRoot -Force | Out-Null
        }
        Add-Content -LiteralPath $logPath -Value $line -Encoding UTF8
    } catch { }

    Write-Host $line -ForegroundColor DarkGray
}

# 에이전트는 실행 중에 Local\DeskHopClipAgent 뮤텍스를 잡고 있다.
# 그 뮤텍스가 열리는지로 실행 여부를 판단하므로 프로세스 목록을 뒤질 필요가 없다.
function Test-AgentRunning {
    $m = $null
    try {
        $m = [System.Threading.Mutex]::OpenExisting($MUTEX_NAME)
        return $true
    } catch {
        return $false
    } finally {
        if ($null -ne $m) { try { $m.Dispose() } catch { } }
    }
}

function Stop-Agent {
    if (-not (Test-AgentRunning)) {
        Write-Note '이미 꺼져 있습니다'
        return $true
    }

    # 1) 정상 종료 요청: 에이전트가 루프에서 이 이벤트를 확인하고 스스로 빠져나온다.
    try {
        $ev = [System.Threading.EventWaitHandle]::OpenExisting($QUIT_NAME)
        [void]$ev.Set()
        $ev.Dispose()
        Write-Note '정상 종료를 요청했습니다'
    } catch {
        Write-Note "종료 이벤트를 열 수 없습니다: $($_.Exception.Message)"
    }

    $deadline = (Get-Date).AddSeconds($StopTimeoutSec)
    while ((Get-Date) -lt $deadline) {
        if (-not (Test-AgentRunning)) {
            Write-Note '종료했습니다'
            return $true
        }
        Start-Sleep -Milliseconds 120
    }

    # 2) 응답이 없으면 강제 종료. 클립보드 프레임은 작으므로 중간에 끊겨도 무해하다.
    Write-Note '응답이 없어 강제 종료합니다'
    $killed = 0
    try {
        Get-CimInstance Win32_Process -Filter "Name = 'powershell.exe'" -ErrorAction Stop |
            Where-Object { $_.CommandLine -and ($_.CommandLine -like '*DeskHopClipAgent.ps1*') } |
            ForEach-Object {
                try {
                    Stop-Process -Id $_.ProcessId -Force -ErrorAction Stop
                    $killed++
                } catch { }
            }
    } catch {
        Write-Note "강제 종료 실패: $($_.Exception.Message)"
    }
    Write-Note ("강제 종료 {0}건" -f $killed)

    return (-not (Test-AgentRunning))
}

function Start-Agent {
    if (Test-AgentRunning) {
        Write-Note '이미 켜져 있습니다'
        return $true
    }

    if (-not (Test-Path -LiteralPath $agent)) {
        Write-Note "에이전트 스크립트가 없습니다: $agent"
        return $false
    }

    $argLine = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -File "' + $agent + '"'
    if ($SendCurrent) { $argLine += ' -SendCurrent' }

    try {
        # WScript.Shell.Run 의 두 번째 인자 0 = 창 숨김
        $shell = New-Object -ComObject WScript.Shell
        [void]$shell.Run('powershell.exe ' + $argLine, 0, $false)
    } catch {
        Write-Note "실행 실패: $($_.Exception.Message)"
        return $false
    }

    # 기동 확인. C# 로드와 포트 탐색 때문에 1~2초 걸릴 수 있다.
    $deadline = (Get-Date).AddSeconds(8)
    while ((Get-Date) -lt $deadline) {
        if (Test-AgentRunning) {
            Write-Note '시작했습니다'
            return $true
        }
        Start-Sleep -Milliseconds 150
    }

    Write-Note '시작했지만 응답이 없습니다 — agent.log 를 확인하세요'
    return $false
}

switch ($Action) {
    'Start' {
        $ok = Start-Agent
    }
    'Stop' {
        $ok = Stop-Agent
    }
    'Status' {
        $running = Test-AgentRunning
        if ($running) { Write-Note '실행 중' } else { Write-Note '꺼져 있음' }
        $ok = $running
    }
    default {
        if (Test-AgentRunning) {
            $ok = Stop-Agent
        } else {
            $ok = Start-Agent
        }
    }
}

if ($ok) { exit 0 } else { exit 1 }
