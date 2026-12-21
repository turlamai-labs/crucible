$ErrorActionPreference = 'Stop'

Add-Type -AssemblyName UIAutomationClient
Add-Type -AssemblyName UIAutomationTypes

$repo = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
$output = Join-Path $repo '.rivet\acceptance\windows'
$executable = Get-ChildItem -LiteralPath (Join-Path $repo 'dist') `
    -Filter RivetHost.exe -File -Recurse | Select-Object -First 1
if (-not $executable) { throw 'packaged Crucible executable was not found' }
New-Item -ItemType Directory -Force -Path $output | Out-Null

function Wait-Until {
    param([string]$Description, [scriptblock]$Probe, [int]$TimeoutSeconds = 45)
    $deadline = [DateTime]::UtcNow.AddSeconds($TimeoutSeconds)
    while ([DateTime]::UtcNow -lt $deadline) {
        $value = & $Probe
        if ($null -ne $value -and $value -ne $false) { return $value }
        Start-Sleep -Milliseconds 100
    }
    throw "timed out waiting for $Description"
}

function Find-ById {
    param($Root, [string]$AutomationId)
    $condition = [System.Windows.Automation.PropertyCondition]::new(
        [System.Windows.Automation.AutomationElement]::AutomationIdProperty,
        $AutomationId)
    $Root.FindFirst([System.Windows.Automation.TreeScope]::Descendants, $condition)
}

$process = $null
$sim = $null
try {
    # Standalone simulated DoIP entity: resets away its TCP link and refuses
    # connections for a window. The app's Target port defaults to it via
    # CRUCIBLE_SIM_DOIP_PORT.
    $simOut = Join-Path $output 'sim-server.log'
    $sim = Start-Process -FilePath 'racket' -PassThru -NoNewWindow `
        -ArgumentList @((Join-Path $repo 'app\cli.rkt'), 'sim-server', '--refuse-seconds', '2') `
        -RedirectStandardOutput $simOut `
        -RedirectStandardError (Join-Path $output 'sim-server.err.log')
    $simPort = $null
    for ($i = 0; $i -lt 1200; $i++) {
        if (Test-Path $simOut) {
            try {
                $line = (Get-Content $simOut -Raw | ConvertFrom-Json)
                if ($line.ok) { $simPort = $line.port; break }
            } catch { Start-Sleep -Milliseconds 100 }
        }
        Start-Sleep -Milliseconds 100
    }
    if (-not $simPort) {
        Write-Host '--- sim-server.log ---'
        Get-Content $simOut -ErrorAction SilentlyContinue | Write-Host
        throw 'simulated DoIP server did not report a port'
    }
    $env:CRUCIBLE_SIM_DOIP_PORT = [string]$simPort

    $process = Start-Process -FilePath $executable.FullName -PassThru `
        -WorkingDirectory $repo `
        -RedirectStandardOutput (Join-Path $output 'application.stdout.log') `
        -RedirectStandardError (Join-Path $output 'application.stderr.log')
    $desktop = [System.Windows.Automation.AutomationElement]::RootElement
    $window = Wait-Until 'Crucible window' {
        $condition = [System.Windows.Automation.PropertyCondition]::new(
            [System.Windows.Automation.AutomationElement]::ProcessIdProperty, $process.Id)
        $desktop.FindFirst([System.Windows.Automation.TreeScope]::Children, $condition)
    }
    $validate = Wait-Until 'enabled Validate bench button' {
        $candidate = Find-ById $window 'ValidateBenchButton'
        if ($candidate -and $candidate.Current.IsEnabled) { return $candidate }
        return $null
    }
    $invoke = $validate.GetCurrentPattern(
        [System.Windows.Automation.InvokePattern]::Pattern)
    ([System.Windows.Automation.InvokePattern]$invoke).Invoke()
    [void](Wait-Until 'validation result from embedded backend' {
        $result = Find-ById $window 'ValidateResult'
        if ($result -and $result.Current.Name -match '"ok":true') { return $true }
        return $false
    })

    $flash = Wait-Until 'enabled Flash plan button' {
        $candidate = Find-ById $window 'FlashPlanButton'
        if ($candidate -and $candidate.Current.IsEnabled) { return $candidate }
        return $null
    }
    $flashInvoke = $flash.GetCurrentPattern(
        [System.Windows.Automation.InvokePattern]::Pattern)
    ([System.Windows.Automation.InvokePattern]$flashInvoke).Invoke()
    [void](Wait-Until 'flash result from the simulated bench' {
        $result = Find-ById $window 'FlashResult'
        if ($result -and $result.Current.Name -match '"ok":true') { return $true }
        return $false
    })
    [void](Wait-Until 'streamed flash timeline' {
        $timeline = Find-ById $window 'FlashTimeline'
        if ($timeline -and $timeline.Current.Name -match 'identity') { return $true }
        return $false
    })

    $remote = Wait-Until 'enabled Flash over DoIP button' {
        $candidate = Find-ById $window 'FlashRemoteButton'
        if ($candidate -and $candidate.Current.IsEnabled) { return $candidate }
        return $null
    }
    $remoteInvoke = $remote.GetCurrentPattern(
        [System.Windows.Automation.InvokePattern]::Pattern)
    ([System.Windows.Automation.InvokePattern]$remoteInvoke).Invoke()
    [void](Wait-Until 'remote flash result over DoIP' {
        $result = Find-ById $window 'RemoteFlashResult'
        if ($result -and $result.Current.Name -match '"ok":true') { return $true }
        return $false
    } 90)

    $nodes = $window.FindAll(
        [System.Windows.Automation.TreeScope]::Descendants,
        [System.Windows.Automation.Condition]::TrueCondition)
    $snapshot = for ($index = 0; $index -lt [Math]::Min($nodes.Count, 300); $index++) {
        $node = $nodes[$index]
        [ordered]@{
            name = $node.Current.Name
            controlType = $node.Current.ControlType.ProgrammaticName
            automationId = $node.Current.AutomationId
        }
    }
    $snapshot | ConvertTo-Json -Depth 4 |
        Set-Content -LiteralPath (Join-Path $output 'accessibility.json') -Encoding utf8
    [ordered]@{
        platform = 'windows'
        artifact = $executable.FullName
        actions = @('invoke:ValidateBenchButton', 'invoke:FlashPlanButton', 'invoke:FlashRemoteButton')
        assertions = @(
            'packaged WinUI window activated',
            'Validate bench exposed through UI Automation',
            'validation request crossed RVT1 into the simulated ECU backend',
            'native result contains ok=true',
            'flash plan executed on the simulated bench through UI Automation',
            'flash executed over DoIP against a resetting simulated ECU'
        )
    } | ConvertTo-Json -Depth 5 |
        Set-Content -LiteralPath (Join-Path $output 'interaction-trace.json') -Encoding utf8

    $window.GetCurrentPattern(
        [System.Windows.Automation.WindowPattern]::Pattern).Close()
    [void](Wait-Until 'orderly process exit' {
        $process.Refresh()
        if ($process.HasExited) { return $true }
        return $false
    } 15)
} finally {
    if ($process -and -not $process.HasExited) {
        Stop-Process -Id $process.Id -Force -ErrorAction SilentlyContinue
        $process.WaitForExit()
    }
    if ($process) { $process.Dispose() }
    if ($sim -and -not $sim.HasExited) {
        Stop-Process -Id $sim.Id -Force -ErrorAction SilentlyContinue
    }
    Remove-Item Env:CRUCIBLE_SIM_DOIP_PORT -ErrorAction SilentlyContinue
}
