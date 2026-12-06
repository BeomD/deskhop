#Requires -Version 5.1
<#
.SYNOPSIS
    탐색기에서 파일 클릭 → 단축키 → 상대 PC 다운로드 폴더. 발신측 설치.

.DESCRIPTION
    시작 메뉴에 바로가기를 만들고 "바로 가기 키"를 등록한다.
    이 방식은 Windows 탐색기가 단축키를 직접 잡아주므로 상주 프로세스가 없다.

    제약 (Windows 의 규칙)
      - 바로가기는 바탕화면 또는 시작 메뉴(프로그램) 폴더에 있어야 등록된다.
      - 이미 포커스된 앱이 같은 조합을 쓰면 그 앱이 이긴다.
      - 바로가기를 만든 직후에는 등록되지 않는다. 로그오프/로그온 1회 필요.

.EXAMPLE
    install-sender.ps1
        Ctrl+Alt+D 로 등록.

.EXAMPLE
    install-sender.ps1 -Hotkey 'CTRL+ALT+F9'
#>
[CmdletBinding()]
param(
    [string]$Script  = (Join-Path $PSScriptRoot 'dh-send.ps1'),
    [string]$Hotkey  = 'CTRL+ALT+D',
    [string]$Name    = 'DeskHop 파일 보내기',
    [switch]$Desktop
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'dh-common.ps1')

if (-not (Test-Path -LiteralPath $Script)) { throw "스크립트를 찾을 수 없습니다: $Script" }
$Script = (Resolve-Path -LiteralPath $Script).Path

$dir = if ($Desktop) {
    [Environment]::GetFolderPath('Desktop')
} else {
    Join-Path $env:APPDATA 'Microsoft\Windows\Start Menu\Programs'
}
$lnk = Join-Path $dir "$Name.lnk"

$ps = (Get-Command 'powershell.exe').Source
$shell = New-Object -ComObject WScript.Shell
$sc = $shell.CreateShortcut($lnk)
$sc.TargetPath       = $ps
$sc.Arguments        = '-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File "{0}"' -f $Script
$sc.WorkingDirectory = Split-Path $Script -Parent
$sc.WindowStyle      = 7
$sc.Description      = '선택한 파일을 DeskHop 으로 상대 PC 다운로드 폴더에 보냅니다'

try {
    $exe = Resolve-TransferExe -Hint (Split-Path $Script -Parent)
    $sc.IconLocation = "$exe,0"
} catch { }

try {
    $sc.Hotkey = $Hotkey
} catch {
    throw "단축키 형식이 잘못되었습니다: $Hotkey  (예: CTRL+ALT+D)"
}
$sc.Save()

Write-Host ''
Write-Host '  발신측 설치 완료' -ForegroundColor Green
Write-Host "    바로가기 : $lnk"
Write-Host "    단축키   : $Hotkey"
Write-Host "    실행     : powershell -File `"$Script`""
Write-Host ''
Write-Host '  사용법: 탐색기에서 파일(여러 개 가능)을 클릭 → 단축키'
Write-Host '  주의  : 단축키 등록은 로그오프/로그온 후 적용됩니다.'
Write-Host ('  로그  : ' + $script:DhLogFile)
Write-Host ''
Write-Host '  수신측(반대편 PC)에서 install-receiver.ps1 을 먼저 실행해야 합니다.'
Write-Host ''
