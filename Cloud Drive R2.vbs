' Starts the Cloudflare R2 drive (separate from the Google drive) without a console window.
PROFILE = "r2"

Set sh = CreateObject("WScript.Shell")
dir = CreateObject("Scripting.FileSystemObject").GetParentFolderName(WScript.ScriptFullName)
extra = ""
If PROFILE <> "" Then extra = extra & " -DriveProfile " & PROFILE
If WScript.Arguments.Count > 0 Then extra = extra & " -AutoStart"
sh.Run "powershell.exe -NoProfile -ExecutionPolicy Bypass -STA -WindowStyle Hidden -File """ & dir & "\CloudDrive.ps1""" & extra, 0, False
