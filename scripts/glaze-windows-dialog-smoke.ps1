param([Parameter(Mandatory=$true)][string]$Output)
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName UIAutomationClient
Add-Type -AssemblyName UIAutomationTypes
Add-Type -AssemblyName System.Windows.Forms
Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class FlashPilotDialogWindow {
    [DllImport("user32.dll")]
    public static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")]
    public static extern bool SetForegroundWindow(IntPtr hwnd);
    [DllImport("user32.dll")]
    public static extern uint GetWindowThreadProcessId(IntPtr hwnd, out uint pid);
}
'@
$desktop = [System.Windows.Automation.AutomationElement]::RootElement
$children = [System.Windows.Automation.TreeScope]::Children
$descendants = [System.Windows.Automation.TreeScope]::Descendants
$all = [System.Windows.Automation.Condition]::TrueCondition
$title = 'Export verification evidence'
$root = Split-Path -Parent $PSScriptRoot
$Output = [System.IO.Path]::GetFullPath($Output)
New-Item -ItemType Directory -Force -Path $Output | Out-Null
$target = Join-Path $Output 'native-evidence.json'
$report = Join-Path $Output 'dialog-report.json'
$log = Join-Path $Output 'native-dialog.log'
$errLog = Join-Path $Output 'native-dialog-stderr.log'
if ((Test-Path -LiteralPath $target) -or (Test-Path -LiteralPath $report)) {
    throw 'qualification requires a fresh evidence directory'
}
$racket = (Get-Command racket -ErrorAction Stop).Source
$harness = Join-Path $root 'scripts/glaze-dialog-smoke.rkt'
$proc = Start-Process -FilePath $racket -ArgumentList ('"{0}" "{1}"' -f $harness,$Output) -WorkingDirectory $root -RedirectStandardOutput $log -RedirectStandardError $errLog -PassThru
$dialog = $null
function Wait-For([string]$description,[scriptblock]$probe) {
    $deadline = [DateTime]::UtcNow.AddSeconds(40)
    while ([DateTime]::UtcNow -lt $deadline) {
        try { $observed = & $probe; if ($observed) { return $observed } }
        catch [System.Windows.Automation.ElementNotAvailableException] {}
        Start-Sleep -Milliseconds 150
    }
    throw "timed out: $description"
}
function Phase([string]$name) {
    [void](Wait-For "phase $name" {
        (Test-Path -LiteralPath $log) -and
            (@(Get-Content -LiteralPath $log) -ccontains "dialog-case: $name")
    })
}
function Find-Dialog {
    # Only a visible window from our isolated Racket child, never an
    # unrelated desktop dialog or an injected return value.
    $matches = @($desktop.FindAll($children,$all) | Where-Object {
        $_.Current.ProcessId -eq $proc.Id -and $_.Current.Name -ceq $title -and
        -not $_.Current.IsOffscreen
    })
    if ($matches.Count -eq 1) { return $matches[0] }
}
function Send-DialogKeys($window,[string]$keys) {
    $hwnd = [IntPtr]::new([long]$window.Current.NativeWindowHandle)
    if ($hwnd -eq [IntPtr]::Zero) { throw 'native dialog has no window handle' }
    [uint32]$ownerPid = 0
    [void][FlashPilotDialogWindow]::GetWindowThreadProcessId($hwnd,[ref]$ownerPid)
    if ($ownerPid -ne $proc.Id -or $window.Current.Name -cne $title) {
        throw 'refusing to send input to an unrelated window'
    }
    [void](Wait-For 'exact native dialog foreground' {
        if ([FlashPilotDialogWindow]::GetForegroundWindow() -eq $hwnd) { return $true }
        [void][FlashPilotDialogWindow]::SetForegroundWindow($hwnd)
        return $false
    })
    # Recheck immediately before sending actual keyboard input.
    if ([FlashPilotDialogWindow]::GetForegroundWindow() -ne $hwnd) {
        throw 'native dialog lost foreground'
    }
    [System.Windows.Forms.SendKeys]::SendWait($keys)
}
function Escape-SendKeys([string]$text) {
    # SendKeys interprets these characters as modifiers or special keys.
    return [regex]::Replace($text,'[+^%~(){}\[\]]',{ param($m) '{' + $m.Value + '}' })
}
function Write-DialogTree($window,[string]$name) {
    $snapshot = @($window.FindAll($descendants,$all) | Select-Object -First 300 | ForEach-Object {
        @{name=$_.Current.Name;id=$_.Current.AutomationId;role=$_.Current.ControlType.ProgrammaticName;
          enabled=$_.Current.IsEnabled;offscreen=$_.Current.IsOffscreen;class=$_.Current.ClassName}
    })
    $json = ConvertTo-Json -InputObject $snapshot -Depth 4
    $json | Set-Content -LiteralPath (Join-Path $Output "$name.json") -Encoding utf8NoBOM
    Write-Host "$name : $json"
}
try {
    Phase 'cancel'
    $dialog = Wait-For 'native cancel window' { Find-Dialog }
    Write-DialogTree $dialog 'cancel-accessibility'
    Send-DialogKeys $dialog '{ESC}'
    Phase 'save'
    if (Test-Path -LiteralPath $target) { throw 'cancellation created evidence' }
    # Reacquire the native window; Win32 can reuse window handles.
    $dialog = Wait-For 'native save window' { Find-Dialog }
    Write-DialogTree $dialog 'save-accessibility'
    # The classic Win32 common dialog uses Alt+N for the File name field.
    # Avoid depending on the UIA representation of its nested controls.
    Send-DialogKeys $dialog '%n'
    Send-DialogKeys $dialog '^a'
    Send-DialogKeys $dialog (Escape-SendKeys $target)
    Send-DialogKeys $dialog '{ENTER}'
    # The harness independently checks the selected absolute destination,
    # successful completion and exact immutable evidence bytes.
    Phase 'complete'
    if (-not $proc.WaitForExit(10000)) { throw 'dialog harness did not exit' }
    if ($proc.ExitCode -ne 0) { throw "dialog harness failed: $($proc.ExitCode)" }
    if (-not (Test-Path -LiteralPath $report -PathType Leaf)) { throw 'missing dialog report' }
    $evidence = Get-Content -LiteralPath $report -Raw | ConvertFrom-Json
    if ($evidence.platform -cne 'windows' -or $evidence.scope -cne 'native-dialog-adapter-integration' -or
        $evidence.hardware -cne 'none' -or $evidence.cancel.status -cne 'cancelled' -or
        $evidence.save.status -cne 'saved' -or $evidence.exactSnapshot -ne $true -or
        -not (Test-Path -LiteralPath $target -PathType Leaf)) { throw 'invalid native dialog evidence' }
    Write-Host 'Native Windows cancel/save and exact snapshot qualified'
} finally {
    if ($dialog -and -not $proc.HasExited) {
        try {
            Write-DialogTree $dialog 'failure-accessibility'
        } catch { Write-Warning "Unable to capture dialog tree: $_" }
    }
    if (-not $proc.HasExited) { $proc.Kill(); $proc.WaitForExit() }
    foreach ($path in @($log,$errLog)) {
        if (Test-Path -LiteralPath $path) { Get-Content -LiteralPath $path | Write-Host }
    }
}
