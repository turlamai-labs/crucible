param([int]$AppPid,[string]$Output,[string]$Plan)
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName UIAutomationClient
Add-Type -AssemblyName UIAutomationTypes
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
        $observed = & $probe
        if ($observed) { return $observed }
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
} finally {
    @{platform='windows';scope='packaged bench, plan verification and evidence views';completed=($trace.Count -eq 9);actions=@($trace.ToArray())} |
        ConvertTo-Json -Depth 6 | Set-Content -LiteralPath (Join-Path $Output 'interaction-trace.json') -Encoding utf8NoBOM
    if ($window) {
        @(Nodes | Select-Object -First 300 | ForEach-Object {
            @{name=$_.Current.Name;role=$_.Current.ControlType.ProgrammaticName; text=(Node-Text $_)}
        }) | ConvertTo-Json -Depth 4 |
            Set-Content -LiteralPath (Join-Path $Output 'accessibility.json') -Encoding utf8NoBOM
    }
}
