<#
    Closes every process that runs from a SlimeVR installation folder (the app and its helper
    processes, its Java server, the bindings provider, an old feeder app) or runs its server jar
    with another Java. Windows are asked to close first; what is still running after a few
    seconds is terminated.

    Exit codes: 0 nothing left running, 1 something could not be stopped.
#>
[CmdletBinding(PositionalBinding = $false)]
param (
    [Parameter(Mandatory)][string]$Dir,
    # Processes never to stop (the installer itself)
    [int[]]$ExcludePid = @(),
    [string]$LogFile,
    # Only list what runs from the folder
    [switch]$ListOnly
)

$ErrorActionPreference = 'Stop'

function Write-Log([string]$Message) {
    Write-Host $Message
    if ($LogFile) { Add-Content -LiteralPath $LogFile -Value $Message -Encoding Unicode }
}

$prefix = $Dir.TrimEnd('\') + '\'
$jar = $prefix + 'slimevr.jar'
$skip = @($PID) + $ExcludePid

function Get-AppProcesses {
    @(Get-CimInstance -ClassName Win32_Process | Where-Object {
        ($skip -notcontains [int]$_.ProcessId) -and (
            ($_.ExecutablePath -and $_.ExecutablePath.StartsWith($prefix, [System.StringComparison]::OrdinalIgnoreCase)) -or
            ($_.CommandLine -and $_.CommandLine.IndexOf($jar, [System.StringComparison]::OrdinalIgnoreCase) -ge 0))
    })
}

try {
    $running = Get-AppProcesses
    if ($running.Count -eq 0) {
        Write-Log "Nothing runs from `"$Dir`"."
        exit 0
    }
    foreach ($p in $running) { Write-Log ("Running: {0} (PID {1})" -f $p.ExecutablePath, $p.ProcessId) }
    if ($ListOnly) { exit 1 }

    foreach ($p in $running) {
        $process = Get-Process -Id $p.ProcessId -ErrorAction SilentlyContinue
        if ($process -and $process.MainWindowHandle -ne [IntPtr]::Zero) { [void]$process.CloseMainWindow() }
    }
    $deadline = (Get-Date).AddSeconds(8)
    while ((Get-Date) -lt $deadline -and (Get-AppProcesses).Count -gt 0) { Start-Sleep -Milliseconds 500 }

    foreach ($p in Get-AppProcesses) {
        Write-Log ("Terminating {0} (PID {1})" -f $p.ExecutablePath, $p.ProcessId)
        Stop-Process -Id $p.ProcessId -Force -ErrorAction SilentlyContinue
    }
    $deadline = (Get-Date).AddSeconds(10)
    while ((Get-Date) -lt $deadline -and (Get-AppProcesses).Count -gt 0) { Start-Sleep -Milliseconds 500 }

    $left = Get-AppProcesses
    if ($left.Count -gt 0) {
        foreach ($p in $left) { Write-Log ("Still running: {0} (PID {1})" -f $p.ExecutablePath, $p.ProcessId) }
        exit 1
    }
    Write-Log 'SlimeVR is closed.'
    exit 0
} catch {
    Write-Log "Could not check the running processes: $_"
    exit 1
}
