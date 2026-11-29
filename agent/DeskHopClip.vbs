' DeskHop clipboard agent - hidden launcher
' -----------------------------------------
' Double-click this file to start the agent with no console window.
' The agent then lives in the tray; right-click the tray icon and pick
' the quit item to stop it.
'
' Starting it again while it is already running is harmless: the agent
' holds a named mutex, detects the second instance and exits right away.
'
' This file is ASCII only (VBScript is read as ANSI).
'
' Usage: wscript DeskHopClip.vbs

Option Explicit

Dim shell, fso, baseDir, scriptPath, cmd

Set shell = CreateObject("WScript.Shell")
Set fso   = CreateObject("Scripting.FileSystemObject")

baseDir    = fso.GetParentFolderName(WScript.ScriptFullName)
scriptPath = fso.BuildPath(baseDir, "DeskHopClipAgent.ps1")

If Not fso.FileExists(scriptPath) Then
    MsgBox "DeskHopClipAgent.ps1 not found next to this launcher:" & vbCrLf & scriptPath, _
           16, "DeskHop Clipboard"
    WScript.Quit 1
End If

' -WindowStyle Hidden keeps the console from flashing; the tray icon is the UI.
cmd = "powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -File """ & scriptPath & """"

' 0 = hidden window, False = do not wait for exit
shell.Run cmd, 0, False
