Option Explicit
Dim shell, args, powershell, command, code
Set shell = CreateObject("WScript.Shell")
Set args = WScript.Arguments
If args.Count <> 2 Then WScript.Quit 2
powershell = shell.ExpandEnvironmentStrings("%SystemRoot%") & "\System32\WindowsPowerShell\v1.0\powershell.exe"
command = Quote(powershell) & " -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File " & Quote(args(0)) & " -Root " & Quote(args(1))
code = shell.Run(command, 0, True)
WScript.Quit code

Function Quote(ByVal value)
    Quote = Chr(34) & value & Chr(34)
End Function
