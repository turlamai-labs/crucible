param([int]$AppPid,[string]$Output,[string]$Plan)
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName UIAutomationClient
Add-Type -AssemblyName UIAutomationTypes
Add-Type -AssemblyName System.Windows.Forms
Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class FlashPilotPackagedDialogWindow {
    [DllImport("user32.dll")]
    public static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")]
    public static extern bool SetForegroundWindow(IntPtr hwnd);
    [DllImport("user32.dll")]
    public static extern uint GetWindowThreadProcessId(IntPtr hwnd, out uint pid);
}
'@
$desktop = [System.Windows.Automation.AutomationElement]::RootElement
$scope = [System.Windows.Automation.TreeScope]::Descendants
$trueCondition = [System.Windows.Automation.Condition]::TrueCondition
$trace = [System.Collections.Generic.List[object]]::new()
$window = $null
New-Item -ItemType Directory -Force -Path $Output | Out-Null
function Wait-For($description, [scriptblock]$probe) {
    $deadline = [DateTime]::UtcNow.AddSeconds(25)
    while ([DateTime]::UtcNow -lt $deadline) {
        # Do not shadow the expected $value captured by Enter-Path's probe.
        try { $observed = & $probe; if ($observed) { return $observed } }
        catch [System.Windows.Automation.ElementNotAvailableException] {}
        Start-Sleep -Milliseconds 150
    }
    throw "timed out: $description"
}
function Nodes { $window.FindAll($scope,$trueCondition) }
function Node-Text($n) {
    $values = @($n.Current.Name)
    $p = $null
    if ($n.TryGetCurrentPattern([System.Windows.Automation.TextPattern]::Pattern,[ref]$p)) {
        $values += $p.DocumentRange.GetText(-1)
    }
    $p = $null
    if ($n.TryGetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern,[ref]$p)) {
        $values += $p.Current.Value
    }
    return ($values -join "`n")
}
function Check-Action([string]$label,[string[]]$fragments) {
    $button = Wait-For $label {
        Nodes | Where-Object {
            $_.Current.Name -eq $label -and $_.Current.IsEnabled -and
            $_.Current.ControlType -eq [System.Windows.Automation.ControlType]::Button
        } | Select-Object -First 1
    }
    $button.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()
    [void](Wait-For "$label result" {
        $payload = (Nodes | ForEach-Object { Node-Text $_ }) -join "`n"
        foreach ($fragment in $fragments) { if (-not $payload.Contains($fragment)) { return $false } }
        return $true
    })
    $trace.Add(@{action=$label;assertions=$fragments})
}
function Enter-Path([string]$value) {
    $field = Wait-For 'plan path field' {
        Nodes | Where-Object {
            $_.Current.ControlType -eq [System.Windows.Automation.ControlType]::Edit -and
            ($_.Current.Name -eq 'Local plan path' -or $_.Current.AutomationId -eq 'path')
        } | Select-Object -First 1
    }
    $field.SetFocus()
    $pattern = $field.GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern)
    $pattern.SetValue($value)
    [void](Wait-For 'entered plan path' {
        $current = $field.GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern)
        $current.Current.Value -ceq $value
    })
}
function Invoke-Button([string]$label) {
    $button = Wait-For $label {
        Nodes | Where-Object {
            $_.Current.Name -ceq $label -and $_.Current.IsEnabled -and
            $_.Current.ControlType -eq [System.Windows.Automation.ControlType]::Button
        } | Select-Object -First 1
    }
    $button.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()
}
function Wait-Text([string]$description,[string[]]$fragments) {
    [void](Wait-For $description {
        $payload = (Nodes | ForEach-Object { Node-Text $_ }) -join "\n"
        foreach ($fragment in $fragments) { if (-not $payload.Contains($fragment)) { return $false } }
        return $true
    })
}
function Read-PathField {
    $field = Nodes | Where-Object {
        $_.Current.Name -eq 'Local plan path' -and
        $_.Current.ControlType -eq [System.Windows.Automation.ControlType]::Edit
    } | Select-Object -First 1
    if ($field) {
        return $field.GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern).Current.Value
    }
}
function Native-Dialog([string]$title) {
    Wait-For "native dialog $title" {
        $matches = @($desktop.FindAll([System.Windows.Automation.TreeScope]::Children,$trueCondition) |
            Where-Object { $_.Current.ProcessId -eq $AppPid -and
                           $_.Current.Name -ceq $title -and -not $_.Current.IsOffscreen })
        if ($matches.Count -eq 1) { return $matches[0] }
    }
}
function Send-DialogKeys($dialog,[string]$title,[string]$keys) {
    $hwnd = [IntPtr]::new([long]$dialog.Current.NativeWindowHandle)
    [uint32]$owner = 0
    [void][FlashPilotPackagedDialogWindow]::GetWindowThreadProcessId($hwnd,[ref]$owner)
    if ($hwnd -eq [IntPtr]::Zero -or $owner -ne $AppPid -or $dialog.Current.Name -cne $title) {
        throw 'refusing input to an unrelated native dialog'
    }
    [void](Wait-For 'exact native dialog foreground' {
        if ([FlashPilotPackagedDialogWindow]::GetForegroundWindow() -eq $hwnd) { return $true }
        [void][FlashPilotPackagedDialogWindow]::SetForegroundWindow($hwnd)
        return $false
    })
    if ([FlashPilotPackagedDialogWindow]::GetForegroundWindow() -ne $hwnd) {
        throw 'native dialog lost foreground'
    }
    [System.Windows.Forms.SendKeys]::SendWait($keys)
}
function Escape-DialogPath([string]$path) {
    return [regex]::Replace($path,'[+^%~(){}\[\]]',{ param($m) '{' + $m.Value + '}' })
}
function Choose-NativePath($dialog,[string]$title,[string]$path) {
    Send-DialogKeys $dialog $title '%n'
    Send-DialogKeys $dialog $title '^a'
    Send-DialogKeys $dialog $title (Escape-DialogPath $path)
    # Common dialog UIA may expose the file-name combo as Pane 1148
    # with its value in Name, rather than an Edit 1001 / ValuePattern.
    # Both are observed native controls in the exact owned dialog.
    [void](Wait-For 'native filename readback' {
        foreach ($n in $dialog.FindAll($scope,$trueCondition)) {
            if ($n.Current.AutomationId -notin @('1001','1148')) { continue }
            if ($n.Current.Name -ceq $path) { return $true }
            $p = $null
            if ($n.TryGetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern,[ref]$p) -and
                $p.Current.Value -ceq $path) { return $true }
        }
        return $false
    })
    Send-DialogKeys $dialog $title '{ENTER}'
    [void](Wait-For 'native dialog closed after selection' {
        $matches = @($desktop.FindAll([System.Windows.Automation.TreeScope]::Children,$trueCondition) |
            Where-Object { $_.Current.ProcessId -eq $AppPid -and
                           $_.Current.Name -ceq $title -and -not $_.Current.IsOffscreen })
        return $matches.Count -eq 0
    })
}
function Read-DisplayedVerification {
    foreach ($n in (Nodes)) {
        $values = @($n.Current.Name)
        $p = $null
        if ($n.TryGetCurrentPattern([System.Windows.Automation.TextPattern]::Pattern,[ref]$p)) {
            $values += $p.DocumentRange.GetText(-1)
        }
        $p = $null
        if ($n.TryGetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern,[ref]$p)) {
            $values += $p.Current.Value
        }
        foreach ($value in $values) {
            if (-not $value -or -not $value.Trim().StartsWith('{')) { continue }
            try {
                $candidate = ConvertFrom-Json -InputObject $value -AsHashtable -ErrorAction Stop
                if ($candidate -is [System.Collections.IDictionary] -and
                    $candidate.Contains('verificationId') -and $candidate.ok -eq $true -and
                    $candidate.fingerprint) { return $candidate }
            } catch { continue }
        }
    }
}
try {
    $window = Wait-For 'packaged FlashPilot window' {
        $condition = [System.Windows.Automation.PropertyCondition]::new(
            [System.Windows.Automation.AutomationElement]::ProcessIdProperty,$AppPid)
        $desktop.FindFirst([System.Windows.Automation.TreeScope]::Children,$condition)
    }
    Check-Action 'Refresh status' @('FlashPilot sim-ecu','Ready · simulator','Simulator status refreshed.')
    Check-Action 'Validate bench' @('transport.alive','"passed": true')
    Check-Action 'Read simulated DTCs' @('"dtcs":','"ok": true')
    Check-Action 'Plans' @('Bundled plans','plan.sim.json')
    Check-Action 'Verify without ECU contact' @('passed','Fingerprint:')
    Enter-Path "${Plan}.missing"
    Check-Action 'Verify without ECU contact' @('plan-unreadable')
    Enter-Path "${Plan}.invalid"
    Check-Action 'Verify without ECU contact' @('plan-invalid')
    Enter-Path $Plan
    Check-Action 'Verify without ECU contact' @('passed','Fingerprint:')
    Check-Action 'Evidence' @('"verificationId":','"ok": true')
    $before = Wait-For 'displayed verification JSON' { Read-DisplayedVerification }
    Check-Action 'Plans' @('Bundled plans','plan.sim.json')
    $beforePath = Read-PathField
    if ([System.IO.Path]::GetFullPath($beforePath) -ne [System.IO.Path]::GetFullPath($Plan)) {
        throw 'local path not retained on returning to Plans'
    }
    $openTitle = 'Choose a FlashPilot plan'
    Invoke-Button 'Choose plan'
    $open = Native-Dialog $openTitle
    Send-DialogKeys $open $openTitle '{ESC}'
    Wait-Text 'native picker cancellation' @('Plan selection cancelled; the current selection is unchanged.')
    if ((Read-PathField) -cne $beforePath) { throw 'picker cancellation changed selection' }
    $trace.Add(@{action='Choose plan / cancel';assertions=@('exact native window','unchanged selected path')})
    # Select a distinct file using the real Windows common dialog. The plan
    # references its segment relative to this directory, so retain the files.
    $chosen = Join-Path (Split-Path -Parent $Plan) 'chosen-plan.json'
    Copy-Item -LiteralPath $Plan -Destination $chosen -ErrorAction Stop
    Invoke-Button 'Choose plan'
    $open = Native-Dialog $openTitle
    Choose-NativePath $open $openTitle $chosen
    [void](Wait-For 'native selected path readback' {
        $path = Read-PathField
        $path -and [System.IO.Path]::GetFullPath($path) -eq [System.IO.Path]::GetFullPath($chosen)
    })
    Wait-Text 'new selection invalidates verification' @('No plan verified yet.')
    $trace.Add(@{action='Choose plan / open';assertions=@('exact selected path','previous verification cleared')})
    Check-Action 'Verify without ECU contact' @('passed','Fingerprint:')
    Check-Action 'Evidence' @('"verificationId":','"ok": true')
    $displayed = Wait-For 'new displayed verification JSON' { Read-DisplayedVerification }
    if ($displayed.verificationId -eq $before.verificationId -or
        [System.IO.Path]::GetFullPath($displayed.file) -ne [System.IO.Path]::GetFullPath($chosen)) {
        throw 'verification did not bind to the newly selected plan'
    }
    $displayed | ConvertTo-Json -Depth 100 |
        Set-Content -LiteralPath (Join-Path $Output 'displayed-verification.json') -Encoding utf8NoBOM
    $target = [System.IO.Path]::GetFullPath((Join-Path $Output 'packaged-verification.json'))
    if (Test-Path -LiteralPath $target) { throw 'expected fresh export destination' }
    $saveTitle = 'Export verification evidence'
    Invoke-Button 'Export verification evidence'
    $save = Native-Dialog $saveTitle
    Send-DialogKeys $save $saveTitle '{ESC}'
    Wait-Text 'native save cancellation' @('Export cancelled. No file was written.')
    if (Test-Path -LiteralPath $target) { throw 'cancelled export created evidence' }
    $trace.Add(@{action='Export verification evidence / cancel';assertions=@('actual native cancel','no output file')})
    Invoke-Button 'Export verification evidence'
    $save = Native-Dialog $saveTitle
    Choose-NativePath $save $saveTitle $target
    Wait-Text 'native evidence saved' @('Verification evidence exported.')
    [void](Wait-For 'actual evidence file' { Test-Path -LiteralPath $target -PathType Leaf })
    $trace.Add(@{action='Export verification evidence / save';assertions=@('actual native save','exact selected output file')})
} catch {
    # Preserve both the application and native dialog state for a failed
    # run; do not send a second Open or Save action.
    try {
        $windows = @($desktop.FindAll([System.Windows.Automation.TreeScope]::Children,$trueCondition) |
            Where-Object { $_.Current.ProcessId -eq $AppPid -and -not $_.Current.IsOffscreen })
        $rows = @($windows | ForEach-Object {
            $w = $_
            @{title=$w.Current.Name; nodes=@($w.FindAll($scope,$trueCondition) |
                Select-Object -First 300 | ForEach-Object {
                    @{name=$_.Current.Name;id=$_.Current.AutomationId;
                      role=$_.Current.ControlType.ProgrammaticName;text=(Node-Text $_)}
                })}
        })
        $json = ConvertTo-Json -InputObject $rows -Depth 6
        $json | Set-Content -LiteralPath (Join-Path $Output 'native-failure-windows.json') -Encoding utf8NoBOM
        Write-Host "Native failure windows: $json"
        Write-Host "Export file exists: $(Test-Path -LiteralPath (Join-Path $Output 'packaged-verification.json'))"
    } catch { Write-Warning "Native failure capture unavailable: $_" }
    throw
} finally {
    @{platform='windows';scope='packaged bench, plan verification and native open/save journey';completed=($trace.Count -eq 16);actions=@($trace.ToArray())} |
        ConvertTo-Json -Depth 6 | Set-Content -LiteralPath (Join-Path $Output 'interaction-trace.json') -Encoding utf8NoBOM
    if ($window) {
        @(Nodes | Select-Object -First 300 | ForEach-Object {
            @{name=$_.Current.Name;role=$_.Current.ControlType.ProgrammaticName; text=(Node-Text $_)}
        }) | ConvertTo-Json -Depth 4 |
            Set-Content -LiteralPath (Join-Path $Output 'accessibility.json') -Encoding utf8NoBOM
    }
}
