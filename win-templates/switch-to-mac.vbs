Option Explicit

' Mac + Windows KVM v3: Windows -> Mac DDC switch wrapper
' - Runs via wscript.exe (GUI subsystem: zero console window flash)
' - Invoked by Deskflow v1.27.0 startDetachedAsSessionUser under interactive session user
' - Reads read-only admin-owned config from C:\ProgramData\MacWinKVM\bin\kvm-config.ini
' - Performs pre-read, /SetValueIfNeeded, post-read verification, 1x /SetValue retry, structured logging

Dim fso, shell, scriptDir, cfgPath, cfg
Set fso = CreateObject("Scripting.FileSystemObject")
Set shell = CreateObject("WScript.Shell")

scriptDir = fso.GetParentFolderName(WScript.ScriptFullName)
cfgPath = fso.BuildPath(scriptDir, "kvm-config.ini")
Set cfg = ReadIni(cfgPath)

Dim cmmExe, monitorTarget, macDdc, winDdc
cmmExe = GetCfg(cfg, "cmm_exe", fso.BuildPath(scriptDir, "ControlMyMonitor.exe"))
monitorTarget = GetCfg(cfg, "monitor_target", "Primary")
macDdc = SafeInt(GetCfg(cfg, "mac_ddc", "17"), 17)
winDdc = SafeInt(GetCfg(cfg, "win_ddc", "0"), 0)

Dim logPath
logPath = GetLogPath()

Dim t0, userName
t0 = Timer
userName = shell.ExpandEnvironmentStrings("%USERNAME%")

If Not fso.FileExists(cmmExe) Then
    WriteLog logPath, "status=FAILED reason=cmm_missing user=" & userName & " cmm=" & cmmExe
    WScript.Quit 1
End If

Dim beforeVal
beforeVal = RunCmm(cmmExe, "/GetValue " & QuoteArg(monitorTarget) & " 60")

If VcpMatches(beforeVal, macDdc) Then
    WriteLog logPath, "status=ALREADY_SET user=" & userName & " monitor=" & monitorTarget & " target=" & macDdc & " before=" & beforeVal & " elapsedMs=" & ElapsedMs(t0)
    WScript.Quit 0
End If

Dim setRc, afterVal, retried
retried = 0
setRc = RunCmm(cmmExe, "/SetValueIfNeeded " & QuoteArg(monitorTarget) & " 60 " & macDdc)
WScript.Sleep 300
afterVal = RunCmm(cmmExe, "/GetValue " & QuoteArg(monitorTarget) & " 60")

If (setRc <> 0) Or (winDdc > 0 And VcpMatches(afterVal, winDdc)) Then
    retried = 1
    setRc = RunCmm(cmmExe, "/SetValue " & QuoteArg(monitorTarget) & " 60 " & macDdc)
    WScript.Sleep 300
    afterVal = RunCmm(cmmExe, "/GetValue " & QuoteArg(monitorTarget) & " 60")
End If

Dim status, finalExit
If setRc <> 0 Then
    status = "FAILED_RC"
    finalExit = 1
ElseIf VcpMatches(afterVal, macDdc) Then
    status = "OK_VERIFIED"
    finalExit = 0
ElseIf winDdc > 0 And VcpMatches(afterVal, winDdc) Then
    status = "FAILED_STILL_ON_WIN"
    finalExit = 1
Else
    ' Switching input away from Windows frequently causes monitor DDC readback to return 0
    status = "OK_SIGNAL_SWITCHED"
    finalExit = 0
End If

WriteLog logPath, "status=" & status & " rc=" & setRc & " retry=" & retried & " user=" & userName & _
    " monitor=" & monitorTarget & " target=" & macDdc & " before=" & beforeVal & _
    " after=" & afterVal & " elapsedMs=" & ElapsedMs(t0)

WScript.Quit finalExit

' ---------------- Helpers ----------------

Function QuoteArg(s)
    QuoteArg = """" & Replace(s, """", "") & """"
End Function

Function RunCmm(exePath, args)
    On Error Resume Next
    Dim rc
    rc = shell.Run(QuoteArg(exePath) & " " & args, 0, True)
    If Err.Number <> 0 Then
        Err.Clear
        RunCmm = -1
    Else
        RunCmm = rc
    End If
    On Error GoTo 0
End Function

Function VcpMatches(rawVal, targetVal)
    If rawVal <= 0 Or targetVal <= 0 Then
        VcpMatches = False
    ElseIf rawVal = targetVal Then
        VcpMatches = True
    ElseIf (rawVal And 255) = targetVal Then
        ' Handle monitors (e.g. Dell S2725DSM) returning high+low byte such as 0x1111 (4369) for 17
        VcpMatches = True
    Else
        VcpMatches = False
    End If
End Function

Function SafeInt(s, fallbackVal)
    On Error Resume Next
    If IsNumeric(s) Then
        SafeInt = CLng(s)
    Else
        SafeInt = fallbackVal
    End If
    If Err.Number <> 0 Then
        Err.Clear
        SafeInt = fallbackVal
    End If
    On Error GoTo 0
End Function

Function ElapsedMs(startTimer)
    Dim diff
    diff = Timer - startTimer
    If diff < 0 Then diff = diff + 86400
    ElapsedMs = CLng(diff * 1000)
End Function

Function ReadIni(path)
    Dim dict, ts, line, pos, k, v
    Set dict = CreateObject("Scripting.Dictionary")
    dict.CompareMode = 1
    If Not fso.FileExists(path) Then
        Set ReadIni = dict
        Exit Function
    End If
    On Error Resume Next
    Set ts = fso.OpenTextFile(path, 1, False)
    Do Until ts.AtEndOfStream
        line = Trim(ts.ReadLine)
        If Len(line) > 0 And Left(line, 1) <> "#" And Left(line, 1) <> ";" Then
            pos = InStr(line, "=")
            If pos > 1 Then
                k = Trim(Left(line, pos - 1))
                v = Trim(Mid(line, pos + 1))
                dict(k) = v
            End If
        End If
    Loop
    ts.Close
    On Error GoTo 0
    Set ReadIni = dict
End Function

Function GetCfg(dict, key, fallbackVal)
    If dict.Exists(key) Then
        If Len(Trim(dict(key))) > 0 Then
            GetCfg = Trim(dict(key))
            Exit Function
        End If
    End If
    GetCfg = fallbackVal
End Function

Function GetLogPath()
    Dim baseDir
    baseDir = shell.ExpandEnvironmentStrings("%LOCALAPPDATA%")
    If Len(baseDir) = 0 Or InStr(baseDir, "%LOCALAPPDATA%") > 0 Then
        baseDir = shell.ExpandEnvironmentStrings("%TEMP%")
    End If
    Dim logDir
    logDir = fso.BuildPath(baseDir, "MacWinKVM")
    On Error Resume Next
    If Not fso.FolderExists(logDir) Then
        fso.CreateFolder logDir
    End If
    On Error GoTo 0
    GetLogPath = fso.BuildPath(logDir, "switch-to-mac.log")
End Function

Function IsoTimestamp()
    Dim d
    d = Now
    IsoTimestamp = Year(d) & "-" & Right("0" & Month(d), 2) & "-" & Right("0" & Day(d), 2) & "T" & _
        Right("0" & Hour(d), 2) & ":" & Right("0" & Minute(d), 2) & ":" & Right("0" & Second(d), 2)
End Function

Sub WriteLog(path, message)
    On Error Resume Next
    If fso.FileExists(path) Then
        Dim f
        Set f = fso.GetFile(path)
        If f.Size > 204800 Then
            fso.CopyFile path, path & ".old", True
            fso.DeleteFile path, True
        End If
    End If
    Dim ts
    Set ts = fso.OpenTextFile(path, 8, True)
    ts.WriteLine IsoTimestamp() & " " & message
    ts.Close
    On Error GoTo 0
End Sub
