#!/usr/bin/env pwsh
#
# Build the "Transfer" host tool (DeskHop CDC file transfer).
#
# This is the only host tool left: the KeyTyper GUI (key injection) and the
# Writer tool (files onto the board's USB stick) were removed together with
# their firmware support. The "-H=windowsgui" linker flag is still REQUIRED so
# the GUI runs without an extra console window; when run from a terminal,
# "Transfer.exe tunnel send|recv ..." attaches to the parent console instead.
#
$ErrorActionPreference = 'Stop'
Set-Location -LiteralPath $PSScriptRoot

go build -ldflags "-H=windowsgui" -o Transfer.exe .
Write-Host "built: $PSScriptRoot\Transfer.exe"
