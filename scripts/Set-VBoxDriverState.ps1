<#
.SYNOPSIS
    Inspect and isolate Oracle VirtualBox and optional MuMu kernel drivers.

.DESCRIPTION
    Manages the Start values of two decoupled service groups:
      * VBox (default, 5 items): VBoxSup, VBoxNetLwf, VBoxNetAdp, VBoxUSBMon, VBoxSDS
      * MuMu (optional, 1 item): MuMuVMMDrv

    Policy:
      * Off: Sets Start=4 (Disabled) via sc.exe config so kernel drivers will not
        load on the next boot. Never hot-unloads running kernel drivers (avoids
        runtime kernel-unload BSOD risk). Stops idle VBoxSDS/VBoxSVC cleanly.
      * On:  Restores baseline Start values via sc.exe config (updating SCM in
        memory immediately), then hot-starts any stopped kernel drivers without
        requiring a reboot (sc start for VBoxSup/VBoxUSBMon/VBoxNetLwf/MuMuVMMDrv
        and pnputil device restart for VBoxNetAdp). Falls back to a reboot notice
        if any driver cannot be hot-started.

    Never touches VMware services, Hyper-V/VBS/HVCI/DeviceGuard, VirtualBox COM
    ProgIDs, eNSP 32-bit CLSID/VBox52.dll, MuMuRemoteService, VM configs, or
    network adapter bindings. Never reboots automatically.

    Exit codes:
      0 - Success (including read-only Status, idempotent SKIP, or Off for next boot)
      1 - Permission error, UAC cancelled, invalid argument, or unexpected error
      2 - Completed with warning (e.g. Auto on MUMU/BROKEN, MuMu not installed, or hot-start needs reboot)
      3 - Blocking business/VM processes are running (zero writes)
      5 - Baseline missing or anti-pollution guardrail triggered (zero writes)
      6 - Registry/SCM config write failure; reverse rollback executed
#>
[CmdletBinding()]
param(
    [ValidateSet('Status', 'On', 'Off', 'Auto')]
    [string]$Mode = 'Status',

    [ValidateSet('VBox', 'MuMu', 'All')]
    [string]$Target = 'VBox',

    [string]$EnspDir,
    [string]$VBoxDir,

    [switch]$WhatIf,
    [switch]$Force,
    [switch]$NoElevate,
    [switch]$Elevated
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

$ExpectedHash = 'AEA65CA5A8863A308DA482379D0C02965C5336F7B80A61087549874387B51204'
$ClsidOracle  = '{B1A7A4F2-47B9-4A1E-82B2-07CCD5323C3F}'
$ClsidMuMu    = '{23CD1535-EDAA-4F21-A4AB-45D97FD1D58B}'

$DataRoot     = Join-Path $env:ProgramData 'eNSP-VBox7-Bridge'
$BaselinePath = Join-Path $DataRoot 'driver-baseline.json'
$StatePath    = Join-Path $DataRoot 'driver-state.json'

$ProjectRoot = Split-Path -Parent $PSScriptRoot
$BridgeLogsRoot = Join-Path $env:LOCALAPPDATA 'eNSP-VBox7-Bridge\logs'
if ((Test-Path -LiteralPath (Split-Path -Parent $PSScriptRoot)) -and
    ((Split-Path -Leaf (Split-Path -Parent $PSScriptRoot)) -eq 'eNSP-VBox7-Bridge')) {
    $LogsRoot = $BridgeLogsRoot
} else {
    $LogsRoot = Join-Path $ProjectRoot 'logs'
}

$ManagedGroups = [ordered]@{
    VBox = @(
        [pscustomobject]@{ Name = 'VBoxSup';    Kind = 'kernel'; HotStartOrder = 1 }
        [pscustomobject]@{ Name = 'VBoxNetLwf'; Kind = 'kernel'; HotStartOrder = 4 }
        [pscustomobject]@{ Name = 'VBoxNetAdp'; Kind = 'kernel'; HotStartOrder = 3 }
        [pscustomobject]@{ Name = 'VBoxUSBMon'; Kind = 'kernel'; HotStartOrder = 2 }
        [pscustomobject]@{ Name = 'VBoxSDS';    Kind = 'service'; HotStartOrder = 99 }
    )
    MuMu = @(
        [pscustomobject]@{ Name = 'MuMuVMMDrv'; Kind = 'kernel'; HotStartOrder = 1 }
    )
}

$BlockingProcesses = @{
    VBox = @(
        'eNSP_Client'
        'eNSP_VBoxServer'
        'VirtualBox'
        'VirtualBoxVM'
        'VBoxHeadless'
        'SimwareClient'
        'SimwareWrapper'
        'SimwareMultiCC'
    )
    MuMu = @(
        'MuMuNxMain'
        'MuMuNxLauncher'
        'MuMuPlayer'
        'MuMuVMMSVC'
        'MuMuVMMHeadless'
        'MuMuNxDevice'
    )
}

$StartTypeNames = @{
    0 = 'Boot'
    1 = 'System'
    2 = 'Auto'
    3 = 'Manual'
    4 = 'Disabled'
}

$ScStartArgs = @{
    0 = 'boot'
    1 = 'system'
    2 = 'auto'
    3 = 'demand'
    4 = 'disabled'
}

function Test-IsAdmin {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($identity)
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function New-SelfArgumentList([bool]$MarkElevated) {
    $arguments = @(
        '-NoProfile'
        '-ExecutionPolicy', 'Bypass'
        '-File', ('"{0}"' -f $PSCommandPath)
        '-Mode', $Mode
        '-Target', $Target
    )
    if ($EnspDir)      { $arguments += @('-EnspDir', ('"{0}"' -f $EnspDir)) }
    if ($VBoxDir)      { $arguments += @('-VBoxDir', ('"{0}"' -f $VBoxDir)) }
    if ($WhatIf)       { $arguments += '-WhatIf' }
    if ($Force)        { $arguments += '-Force' }
    if ($NoElevate)    { $arguments += '-NoElevate' }
    if ($MarkElevated) { $arguments += '-Elevated' }
    return $arguments
}

# 64-bit process guard: prevent WOW6432Node redirection when reading/writing HKLM.
if (-not [Environment]::Is64BitProcess) {
    $nativePowerShell = Join-Path $env:SystemRoot 'Sysnative\WindowsPowerShell\v1.0\powershell.exe'
    if (-not (Test-Path -LiteralPath $nativePowerShell)) {
        Write-Output 'ERROR: This script must run in 64-bit PowerShell; Sysnative PowerShell not found.'
        exit 1
    }
    Write-Host 'Re-launching in native 64-bit PowerShell...'
    $proc = Start-Process -FilePath $nativePowerShell -ArgumentList (New-SelfArgumentList $false) -Wait -PassThru
    exit $proc.ExitCode
}

$IsWriteMode = ($Mode -ne 'Status' -and -not $WhatIf)

# Elevation guard: only write modes elevate; Status and -WhatIf are strictly read-only.
if ($IsWriteMode -and -not (Test-IsAdmin)) {
    if ($NoElevate) {
        Write-Host 'ERROR: Administrator privileges are required (running with -NoElevate).'
        exit 1
    }
    if ($Elevated) {
        Write-Host 'ERROR: UAC elevation failed or was cancelled.'
        exit 1
    }
    Write-Host 'Requesting administrator elevation...'
    $powerShellExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    try {
        $proc = Start-Process -FilePath $powerShellExe -ArgumentList (New-SelfArgumentList $true) -Verb RunAs -Wait -PassThru
        exit $proc.ExitCode
    } catch {
        Write-Host 'ERROR: UAC elevation failed or was cancelled.'
        exit 1
    }
}

function Write-Log([string]$Message) {
    if ($IsWriteMode) {
        Write-Host $Message
    } else {
        Write-Output $Message
    }
}

function Invoke-NativeTool([string]$Exe, [string[]]$Arguments) {
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $out = & $Exe @Arguments 2>&1
        $rc = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $prev
    }
    return [pscustomobject]@{
        ExitCode = $rc
        Output   = (($out | Out-String).Trim())
    }
}

function Set-ServiceStartValue([string]$Name, [int]$TargetStart) {
    $regPath = "HKLM:\SYSTEM\CurrentControlSet\Services\$Name"
    if ($ScStartArgs.ContainsKey($TargetStart)) {
        $res = Invoke-NativeTool 'sc.exe' @('config', $Name, 'start=', $ScStartArgs[$TargetStart])
        if ($res.ExitCode -ne 0) {
            throw "sc.exe config failed for $Name (exit $($res.ExitCode)): $($res.Output)"
        }
    } else {
        Set-ItemProperty -LiteralPath $regPath -Name 'Start' -Value $TargetStart -Type DWord -ErrorAction Stop
    }
    $actual = [int](Get-ItemProperty -LiteralPath $regPath -Name 'Start' -ErrorAction Stop).Start
    if ($actual -ne $TargetStart) {
        throw "Read-back mismatch for $Name (expected $TargetStart, got $actual)."
    }
}

function Wait-DriverRunning([string]$Name, [int]$TimeoutSeconds = 10) {
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    while ((Get-Date) -lt $deadline) {
        $svc = Get-Service -Name $Name -ErrorAction SilentlyContinue
        if ($svc -and $svc.Status -eq 'Running') { return $true }
        Start-Sleep -Milliseconds 400
    }
    $svc = Get-Service -Name $Name -ErrorAction SilentlyContinue
    return ($null -ne $svc -and $svc.Status -eq 'Running')
}

function Start-KernelDriverHot([string]$Name) {
    $svc = Get-Service -Name $Name -ErrorAction SilentlyContinue
    if ($svc -and $svc.Status -eq 'Running') {
        Write-Log ("  [running] {0}: already Running" -f $Name)
        return $true
    }

    if ($Name -eq 'VBoxNetAdp') {
        $devices = @(Get-PnpDevice -ErrorAction SilentlyContinue | Where-Object { $_.Service -eq 'VBoxNetAdp' })
        if ($devices.Count -gt 0) {
            foreach ($dev in $devices) {
                $null = Invoke-NativeTool 'pnputil.exe' @('/enable-device', $dev.InstanceId)
                $null = Invoke-NativeTool 'pnputil.exe' @('/restart-device', $dev.InstanceId)
            }
            if (Wait-DriverRunning -Name $Name -TimeoutSeconds 10) {
                Write-Log ("  [started] {0}: hot-started without reboot" -f $Name)
                return $true
            }
        }
        $res = Invoke-NativeTool 'sc.exe' @('start', $Name)
        if ($res.ExitCode -eq 0 -or (Wait-DriverRunning -Name $Name -TimeoutSeconds 5)) {
            if (Wait-DriverRunning -Name $Name -TimeoutSeconds 5) {
                Write-Log ("  [started] {0}: hot-started without reboot" -f $Name)
                return $true
            }
        }
        $detail = if ($res.Output) { ($res.Output -replace '\s+', ' ') } else { "exit $($res.ExitCode)" }
        Write-Log ("WARNING: Could not hot-start {0} ({1}); reboot Windows to load it." -f $Name, $detail)
        return $false
    }

    $res = Invoke-NativeTool 'sc.exe' @('start', $Name)
    if ($res.ExitCode -eq 0 -or $res.ExitCode -eq 1056) {
        if (Wait-DriverRunning -Name $Name -TimeoutSeconds 10) {
            Write-Log ("  [started] {0}: hot-started without reboot" -f $Name)
            return $true
        }
    }
    $detail = if ($res.Output) { ($res.Output -replace '\s+', ' ') } else { "exit $($res.ExitCode)" }
    Write-Log ("WARNING: Could not hot-start {0} ({1}); reboot Windows to load it." -f $Name, $detail)
    return $false
}

function Find-Ensp([string]$Override) {
    if ($Override) { return $Override.TrimEnd('\') }
    $roots = @(
        'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall',
        'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall'
    )
    foreach ($root in $roots) {
        if (-not (Test-Path -LiteralPath $root)) { continue }
        $hit = Get-ChildItem -LiteralPath $root -ErrorAction SilentlyContinue | ForEach-Object {
            $p = Get-ItemProperty -LiteralPath $_.PSPath -ErrorAction SilentlyContinue
            if ($p.DisplayName -like '*eNSP*' -and $p.InstallLocation) { $p.InstallLocation }
        } | Where-Object { $_ -and (Test-Path -LiteralPath (Join-Path $_ 'tools')) } | Select-Object -First 1
        if ($hit) { return $hit.TrimEnd('\') }
    }
    foreach ($candidate in @(
        'C:\Program Files (x86)\Huawei\eNSP',
        'C:\Program Files\Huawei\eNSP',
        'D:\Program Files\Huawei\eNSP',
        'D:\Software\Huawei\eNSP'
    )) {
        if ($candidate -and (Test-Path -LiteralPath (Join-Path $candidate 'tools'))) { return $candidate.TrimEnd('\') }
    }
    return $null
}

function Get-RegDefault([string]$ProviderPath) {
    if (-not (Test-Path -LiteralPath $ProviderPath)) { return $null }
    try {
        $item = Get-Item -LiteralPath $ProviderPath -ErrorAction Stop
        if ($item.GetValueNames() -contains '') {
            return [string]$item.GetValue('', $null, 'DoNotExpandEnvironmentNames')
        }
    } catch { }
    return $null
}

function Get-StartTypeName($StartValue) {
    if ($null -eq $StartValue) { return 'NotFound' }
    $n = [int]$StartValue
    if ($StartTypeNames.ContainsKey($n)) { return $StartTypeNames[$n] }
    return "Unknown($n)"
}

function Get-ShimAndComInfo([string]$ResolvedEnspDir) {
    $relativeTargets = @(
        'tools\VBox52.dll'
        'vboxserver\VBox52.dll'
        'VBox52.dll'
        'plugin\ngfw\tools\ngfw\VBox52.dll'
    )
    $matched = 0
    if ($ResolvedEnspDir) {
        foreach ($rel in $relativeTargets) {
            $full = Join-Path $ResolvedEnspDir $rel
            if (Test-Path -LiteralPath $full) {
                try {
                    $hash = (Get-FileHash -LiteralPath $full -Algorithm SHA256 -ErrorAction Stop).Hash
                    if ($hash.ToUpperInvariant() -eq $ExpectedHash) { $matched++ }
                } catch { }
            }
        }
    }

    $a = if ($matched -eq 4) { 'Full' } elseif ($matched -eq 0) { 'None' } else { 'Partial' }

    $vboxVer = $null
    try {
        $vboxVer = (Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Oracle\VirtualBox' -Name 'Version' -ErrorAction Stop).Version
    } catch { }
    $b = ($vboxVer -eq '5.2.44')

    $clsid = Get-RegDefault 'HKLM:\SOFTWARE\Classes\VirtualBox.VirtualBox\CLSID'
    $comOwner = 'Unknown'
    if ($clsid -and ($clsid -ieq $ClsidOracle)) {
        $comOwner = 'Oracle'
    } elseif ($clsid -and ($clsid -ieq $ClsidMuMu)) {
        $comOwner = 'MuMu'
    }

    if ($a -eq 'Partial') {
        $shimState = 'BROKEN'
    } elseif ($a -eq 'None' -or -not $b) {
        $shimState = 'OFF'
    } elseif ($comOwner -eq 'Oracle') {
        $shimState = 'ON'
    } elseif ($comOwner -eq 'MuMu') {
        $shimState = 'MUMU'
    } else {
        $shimState = 'BROKEN'
    }

    return [pscustomobject]@{
        EnspDir          = $ResolvedEnspDir
        ShimMatchedCount = $matched
        ShimCoverage     = $a
        VersionDisguised = $b
        RegistryVersion  = $vboxVer
        ComOwner         = $comOwner
        ShimState        = $shimState
    }
}

function Get-OsPendingReboot {
    $paths = @(
        'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending',
        'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired'
    )
    foreach ($p in $paths) {
        if (Test-Path -LiteralPath $p) { return $true }
    }
    return $false
}

function Read-BaselineFile {
    if (-not (Test-Path -LiteralPath $BaselinePath)) { return $null }
    try {
        $raw = Get-Content -LiteralPath $BaselinePath -Raw -Encoding UTF8 -ErrorAction Stop
        $parsed = $raw | ConvertFrom-Json -ErrorAction Stop
    } catch {
        throw "Baseline file is corrupt or unreadable ($BaselinePath): $($_.Exception.Message)"
    }
    $groups = [ordered]@{}
    if ($parsed -and $parsed.groups) {
        foreach ($prop in $parsed.groups.PSObject.Properties) {
            $svcMap = [ordered]@{}
            if ($prop.Value -and $prop.Value.services) {
                foreach ($sp in $prop.Value.services.PSObject.Properties) {
                    $svcMap[$sp.Name] = [int]$sp.Value
                }
            }
            $groups[$prop.Name] = [ordered]@{
                capturedAt = [string]$prop.Value.capturedAt
                services   = $svcMap
            }
        }
    }
    return [ordered]@{
        schemaVersion = if ($parsed.schemaVersion) { [int]$parsed.schemaVersion } else { 1 }
        computer      = if ($parsed.computer) { [string]$parsed.computer } else { $env:COMPUTERNAME }
        groups        = $groups
    }
}

function Write-JsonAtomic([string]$Path, $Object) {
    $dir = Split-Path -Parent $Path
    if (-not (Test-Path -LiteralPath $dir)) {
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
    }
    $json = $Object | ConvertTo-Json -Depth 8
    $tmpPath = "$Path.tmp.$([guid]::NewGuid().ToString('N'))"
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    try {
        [System.IO.File]::WriteAllText($tmpPath, $json, $utf8NoBom)
        Move-Item -LiteralPath $tmpPath -Destination $Path -Force
    } finally {
        if (Test-Path -LiteralPath $tmpPath) {
            Remove-Item -LiteralPath $tmpPath -Force -ErrorAction SilentlyContinue
        }
    }
}

function Get-ServiceDriverItem([string]$Name, [string]$Kind, [int]$HotStartOrder, $GroupBaseline) {
    $regPath = "HKLM:\SYSTEM\CurrentControlSet\Services\$Name"
    $exists = Test-Path -LiteralPath $regPath
    $startVal = $null
    if ($exists) {
        try {
            $prop = Get-ItemProperty -LiteralPath $regPath -Name 'Start' -ErrorAction Stop
            $startVal = [int]$prop.Start
        } catch {
            $exists = $false
        }
    }

    $state = 'NotFound'
    if ($exists) {
        $svc = Get-Service -Name $Name -ErrorAction SilentlyContinue
        if ($svc) {
            $state = [string]$svc.Status
        } else {
            $state = 'Stopped'
        }
    }

    $baselineStart = $null
    if ($GroupBaseline -and $GroupBaseline.services -and $GroupBaseline.services.Contains($Name)) {
        $baselineStart = [int]$GroupBaseline.services[$Name]
    }

    $pendingReboot = $false
    if ($exists -and $Kind -eq 'kernel') {
        $expectedBootOrSystem = if ($null -ne $baselineStart) { $baselineStart } else { $startVal }
        if ($startVal -eq 4 -and $state -eq 'Running') {
            $pendingReboot = $true
        } elseif ($startVal -lt 4 -and ($expectedBootOrSystem -eq 0 -or $expectedBootOrSystem -eq 1) -and $state -eq 'Stopped') {
            $pendingReboot = $true
        }
    }

    return [pscustomobject]@{
        Name          = $Name
        Kind          = $Kind
        HotStartOrder = $HotStartOrder
        Exists        = $exists
        Start         = $startVal
        StartName     = Get-StartTypeName $startVal
        State         = $state
        BaselineStart = $baselineStart
        PendingReboot = $pendingReboot
    }
}

function Get-GroupStatus([string]$GroupName, $Baseline) {
    $groupBaseline = $null
    if ($Baseline -and $Baseline.groups -and $Baseline.groups.Contains($GroupName)) {
        $groupBaseline = $Baseline.groups[$GroupName]
    }

    $items = @()
    foreach ($def in $ManagedGroups[$GroupName]) {
        $items += Get-ServiceDriverItem -Name $def.Name -Kind $def.Kind -HotStartOrder $def.HotStartOrder -GroupBaseline $groupBaseline
    }

    $installed = @($items | Where-Object { $_.Exists })
    $pending = (@($installed | Where-Object { $_.PendingReboot }).Count -gt 0)

    if ($installed.Count -eq 0) {
        $summary = 'NotInstalled'
    } elseif ($pending) {
        $summary = 'PendingReboot'
    } else {
        $allDisabled = (@($installed | Where-Object { $_.Start -eq 4 -and $_.State -ne 'Running' }).Count -eq $installed.Count)
        $allEnabled  = (@($installed | Where-Object { $_.Start -lt 4 }).Count -eq $installed.Count)
        if ($allDisabled) {
            $summary = 'Disabled'
        } elseif ($allEnabled) {
            $summary = 'Enabled'
        } else {
            $summary = 'Mixed'
        }
    }

    return [pscustomobject]@{
        GroupName      = $GroupName
        BaselineExists = ($null -ne $groupBaseline)
        GroupBaseline  = $groupBaseline
        Items          = $items
        Installed      = $installed
        PendingReboot  = $pending
        Summary        = $summary
    }
}

function Get-TargetGroupNames([string]$TargetName) {
    if ($TargetName -eq 'All') { return @('VBox', 'MuMu') }
    return @($TargetName)
}

function Get-RunningBlockingProcesses([string]$GroupName) {
    $names = $BlockingProcesses[$GroupName]
    if (-not $names) { return @() }
    $running = @(Get-Process -Name $names -ErrorAction SilentlyContinue | Select-Object -ExpandProperty ProcessName -Unique)
    return $running
}

function Stop-IdleVBoxUserProcesses {
    $sds = Get-Service -Name 'VBoxSDS' -ErrorAction SilentlyContinue
    if ($sds -and $sds.Status -ne 'Stopped') {
        Write-Host '  Stopping idle VBoxSDS service...'
        try {
            Stop-Service -Name 'VBoxSDS' -ErrorAction SilentlyContinue
        } catch { }
        $deadline = (Get-Date).AddSeconds(10)
        while ((Get-Date) -lt $deadline) {
            $sds = Get-Service -Name 'VBoxSDS' -ErrorAction SilentlyContinue
            if (-not $sds -or $sds.Status -eq 'Stopped') { break }
            Start-Sleep -Milliseconds 500
        }
        $sds = Get-Service -Name 'VBoxSDS' -ErrorAction SilentlyContinue
        if ($sds -and $sds.Status -ne 'Stopped') {
            return 'VBoxSDS'
        }
    }

    $svcProcs = @(Get-Process -Name 'VBoxSVC' -ErrorAction SilentlyContinue)
    if ($svcProcs.Count -gt 0) {
        Write-Host '  Waiting for idle VBoxSVC process to exit...'
        $waitDeadline = (Get-Date).AddSeconds(5)
        while ((Get-Date) -lt $waitDeadline) {
            $svcProcs = @(Get-Process -Name 'VBoxSVC' -ErrorAction SilentlyContinue)
            if ($svcProcs.Count -eq 0) { break }
            Start-Sleep -Milliseconds 500
        }
    }

    $svcProcs = @(Get-Process -Name 'VBoxSVC' -ErrorAction SilentlyContinue)
    if ($svcProcs.Count -gt 0) {
        Write-Host '  Stopping idle VBoxSVC process...'
        foreach ($p in $svcProcs) {
            try {
                Stop-Process -Id $p.Id -ErrorAction SilentlyContinue
            } catch { }
        }
        $stopDeadline = (Get-Date).AddSeconds(5)
        while ((Get-Date) -lt $stopDeadline) {
            $svcProcs = @(Get-Process -Name 'VBoxSVC' -ErrorAction SilentlyContinue)
            if ($svcProcs.Count -eq 0) { break }
            Start-Sleep -Milliseconds 500
        }
        $svcProcs = @(Get-Process -Name 'VBoxSVC' -ErrorAction SilentlyContinue)
        if ($svcProcs.Count -gt 0) {
            return 'VBoxSVC'
        }
    }

    return $null
}

function Test-BaselineGuardrail([string]$GroupName, [string]$EffectiveMode, $GroupStatus) {
    if ($GroupStatus.Installed.Count -eq 0) {
        return [pscustomobject]@{
            Action   = 'Skip'
            ExitCode = 2
            Message  = if ($GroupName -eq 'MuMu') { 'MuMuVMMDrv is not installed; skipped.' } else { "No managed driver services installed for $GroupName; skipped." }
        }
    }

    if (-not $GroupStatus.BaselineExists) {
        $disabled = @($GroupStatus.Installed | Where-Object { $_.Start -eq 4 })
        if ($disabled.Count -gt 0) {
            return [pscustomobject]@{
                Action   = 'Abort'
                ExitCode = 5
                Message  = "Refusing to build baseline for ${GroupName}: service $($disabled[0].Name) is already Disabled (Start=4)."
            }
        }
        $captured = [ordered]@{}
        foreach ($item in $GroupStatus.Installed) {
            $captured[$item.Name] = [int]$item.Start
        }
        return [pscustomobject]@{
            Action           = 'Proceed'
            NeedsSave        = $true
            BaselineServices = $captured
            ExitCode         = 0
            Message          = $null
        }
    }

    $existingMap = [ordered]@{}
    foreach ($k in $GroupStatus.GroupBaseline.services.Keys) {
        $existingMap[$k] = [int]$GroupStatus.GroupBaseline.services[$k]
    }
    $needsSave = $false

    foreach ($item in $GroupStatus.Installed) {
        if (-not $existingMap.Contains($item.Name)) {
            if ($item.Start -eq 4) {
                return [pscustomobject]@{
                    Action   = 'Abort'
                    ExitCode = 5
                    Message  = "Refusing to build baseline for ${GroupName}: service $($item.Name) is already Disabled (Start=4)."
                }
            }
            $existingMap[$item.Name] = [int]$item.Start
            $needsSave = $true
        } else {
            $val = [int]$existingMap[$item.Name]
            if ($val -lt 0 -or $val -gt 3) {
                return [pscustomobject]@{
                    Action   = 'Abort'
                    ExitCode = 5
                    Message  = "Refusing to use baseline for ${GroupName}: service $($item.Name) has invalid Start=$val in baseline."
                }
            }
        }
    }

    return [pscustomobject]@{
        Action           = 'Proceed'
        NeedsSave        = $needsSave
        BaselineServices = $existingMap
        ExitCode         = 0
        Message          = $null
    }
}

$resolvedEnsp = Find-Ensp $EnspDir
$shimInfo     = Get-ShimAndComInfo $resolvedEnsp
$osPending    = Get-OsPendingReboot

# === Read-only Status mode ===
if ($Mode -eq 'Status') {
    try {
        $baseline = Read-BaselineFile
    } catch {
        Write-Output ('ERROR: ' + $_.Exception.Message)
        exit 5
    }

    $vboxStatus = Get-GroupStatus -GroupName 'VBox' -Baseline $baseline
    $mumuStatus = Get-GroupStatus -GroupName 'MuMu' -Baseline $baseline
    $driverPendingReboot = ($vboxStatus.PendingReboot -or $mumuStatus.PendingReboot)

    Write-Output ("Shim state: {0}" -f $shimInfo.ShimState)
    Write-Output ("Shim DLLs matched: {0}/4" -f $shimInfo.ShimMatchedCount)
    Write-Output ("64-bit COM owner: {0}" -f $shimInfo.ComOwner)

    $selectedGroups = Get-TargetGroupNames $Target
    if ($selectedGroups -contains 'VBox') {
        Write-Output ("VBox driver summary: {0}" -f $vboxStatus.Summary)
    }
    if ($selectedGroups -contains 'MuMu') {
        Write-Output ("MuMu driver summary: {0}" -f $mumuStatus.Summary)
    }

    foreach ($g in $selectedGroups) {
        $st = if ($g -eq 'VBox') { $vboxStatus } else { $mumuStatus }
        foreach ($item in $st.Items) {
            $startDisp = if ($null -ne $item.Start) { $item.Start } else { 'N/A' }
            Write-Output ("Driver {0}: Start={1} ({2}) | State={3}" -f $item.Name, $startDisp, $item.StartName, $item.State)
        }
    }

    $baselineDisp = if (Test-Path -LiteralPath $BaselinePath) { $BaselinePath } else { 'not created' }
    Write-Output ("Baseline file: {0}" -f $baselineDisp)
    Write-Output ("Pending reboot: {0}" -f $driverPendingReboot)
    Write-Output ("OS pending reboot: {0}" -f $osPending)
    Write-Output 'This command is read-only. It does not write files, registry values, ACLs, services, or VM registrations.'
    exit 0
}

# === Write or -WhatIf execution ===
$script:ExitCode = 0
$transcriptPath = $null
$transcriptStarted = $false

function Invoke-DriverStateChange {
    Write-Log '=== Set-VBoxDriverState ==='
    Write-Log ("Target: {0}" -f $Target)
    Write-Log ("Mode: {0}" -f $(if ($WhatIf) { "$Mode (WhatIf)" } else { $Mode }))

    try {
        $baseline = Read-BaselineFile
    } catch {
        Write-Log ('ERROR: ' + $_.Exception.Message)
        $script:ExitCode = 5
        return
    }

    $vboxStatus = Get-GroupStatus -GroupName 'VBox' -Baseline $baseline
    $mumuStatus = Get-GroupStatus -GroupName 'MuMu' -Baseline $baseline

    $hadWarning = $false
    $planGroups = [System.Collections.Generic.List[object]]::new()

    # Phase A: Pre-flight validation across ALL target groups (zero writes if any group aborts).
    foreach ($g in (Get-TargetGroupNames $Target)) {
        $effectiveMode = $Mode
        if ($Mode -eq 'Auto') {
            if ($g -ne 'VBox') {
                Write-Log 'WARNING: Auto mode only applies to VBox group; MuMu group skipped.'
                $hadWarning = $true
                continue
            }
            if ($shimInfo.ShimState -eq 'BROKEN') {
                Write-Log ("WARNING: Auto mode aborted: shim state is BROKEN ({0}/4 DLLs matched)." -f $shimInfo.ShimMatchedCount)
                $script:ExitCode = 2
                return
            }
            if ($shimInfo.ShimState -eq 'MUMU') {
                Write-Log 'WARNING: Auto mode skipped: shim state is MUMU (64-bit COM owned by MuMu). Use -Mode Off -Target VBox explicitly to disable Oracle drivers.'
                $script:ExitCode = 2
                return
            }
            $effectiveMode = if ($shimInfo.ShimState -eq 'ON') { 'On' } else { 'Off' }
            Write-Log ("Auto resolved VBox target mode: {0} (Shim state: {1})" -f $effectiveMode, $shimInfo.ShimState)
        }

        $st = if ($g -eq 'VBox') { $vboxStatus } else { $mumuStatus }

        # Blocking business/VM process check (never force-killed, even with -Force).
        $running = Get-RunningBlockingProcesses $g
        if ($running.Count -gt 0) {
            Write-Log ("Close running processes first: {0}" -f ($running -join ', '))
            $script:ExitCode = 3
            return
        }

        # Baseline anti-pollution guardrail.
        $guard = Test-BaselineGuardrail -GroupName $g -EffectiveMode $effectiveMode -GroupStatus $st
        if ($guard.Action -eq 'Abort') {
            Write-Log $guard.Message
            $script:ExitCode = $guard.ExitCode
            return
        }
        if ($guard.Action -eq 'Skip') {
            Write-Log ("WARNING: {0}" -f $guard.Message)
            $hadWarning = $true
            continue
        }

        $planGroups.Add([pscustomobject]@{
            GroupName     = $g
            EffectiveMode = $effectiveMode
            Status        = $st
            Guard         = $guard
        })
    }

    if ($planGroups.Count -eq 0) {
        if ($WhatIf) {
            Write-Log 'This command is read-only. It does not write files, registry values, ACLs, services, or VM registrations.'
        }
        $script:ExitCode = if ($hadWarning) { 2 } else { 0 }
        return
    }

    # Phase B: Stop idle VBoxSDS / VBoxSVC only when VBox -> Off (before any disk/registry write).
    foreach ($plan in $planGroups) {
        if ($plan.GroupName -eq 'VBox' -and $plan.EffectiveMode -eq 'Off') {
            if ($WhatIf) {
                $sds = Get-Service -Name 'VBoxSDS' -ErrorAction SilentlyContinue
                $svcProc = @(Get-Process -Name 'VBoxSVC' -ErrorAction SilentlyContinue)
                if (($sds -and $sds.Status -eq 'Running') -or $svcProc.Count -gt 0) {
                    Write-Log '  [whatif] Would stop idle VBoxSDS / VBoxSVC before disabling VBox drivers'
                }
            } else {
                $stuck = Stop-IdleVBoxUserProcesses
                if ($stuck) {
                    Write-Log ("Close running processes first: {0}" -f $stuck)
                    $script:ExitCode = 3
                    return
                }
            }
        }
    }

    # Phase C: Persist baseline if any planned group needs initial capture.
    $anyBaselineSave = $false
    foreach ($plan in $planGroups) {
        if ($plan.Guard.NeedsSave) {
            if ($WhatIf) {
                Write-Log ("Would save baseline for {0} to: {1}" -f $plan.GroupName, $BaselinePath)
            } else {
                if ($null -eq $baseline) {
                    $baseline = [ordered]@{
                        schemaVersion = 1
                        computer      = $env:COMPUTERNAME
                        groups        = [ordered]@{}
                    }
                }
                $baseline.groups[$plan.GroupName] = [ordered]@{
                    capturedAt = (Get-Date).ToString('o')
                    services   = $plan.Guard.BaselineServices
                }
                $anyBaselineSave = $true
            }
        }
    }
    if ($anyBaselineSave -and -not $WhatIf) {
        Write-JsonAtomic -Path $BaselinePath -Object $baseline
        Write-Log ("Baseline saved: {0}" -f $BaselinePath)
    }

    # Phase D: Apply Start values via sc.exe config with read-back check and reverse rollback.
    $appliedChanges = [System.Collections.Generic.List[object]]::new()
    $writeFailed = $false

    foreach ($plan in $planGroups) {
        foreach ($item in $plan.Status.Installed) {
            $name = $item.Name
            $oldStart = [int]$item.Start
            $targetStart = if ($plan.EffectiveMode -eq 'Off') { 4 } else { [int]$plan.Guard.BaselineServices[$name] }

            if ($oldStart -eq $targetStart) {
                Write-Log ("  [skip] {0}: Start already {1}" -f $name, $targetStart)
                continue
            }

            if ($WhatIf) {
                Write-Log ("  [whatif] {0}: Start {1} -> {2}" -f $name, $oldStart, $targetStart)
                continue
            }

            $regPath = "HKLM:\SYSTEM\CurrentControlSet\Services\$name"
            try {
                Set-ServiceStartValue -Name $name -TargetStart $targetStart
                $appliedChanges.Add([pscustomobject]@{
                    Name     = $name
                    Group    = $plan.GroupName
                    Kind     = $item.Kind
                    OldStart = $oldStart
                    NewStart = $targetStart
                })
                Write-Log ("  [set] {0}: Start {1} -> {2}" -f $name, $oldStart, $targetStart)
            } catch {
                $writeFailed = $true
                $failedService = $name
                Write-Log ("ERROR: Failed to update {0}: {1}" -f $failedService, $_.Exception.Message)

                $rollbackErrors = [System.Collections.Generic.List[string]]::new()

                # Attempt to restore the failed service itself if its Start was altered.
                try {
                    $curAfterErr = [int](Get-ItemProperty -LiteralPath $regPath -Name 'Start' -ErrorAction Stop).Start
                    if ($curAfterErr -ne $oldStart) {
                        Set-ServiceStartValue -Name $failedService -TargetStart $oldStart
                        Write-Log ("  [rollback] {0}: Start {1} -> {2}" -f $failedService, $curAfterErr, $oldStart)
                    }
                } catch {
                    $rollbackErrors.Add(("{0}: {1}" -f $failedService, $_.Exception.Message))
                }

                # Reverse-order rollback of all previously updated services in this run.
                for ($idx = $appliedChanges.Count - 1; $idx -ge 0; $idx--) {
                    $chg = $appliedChanges[$idx]
                    try {
                        Set-ServiceStartValue -Name $chg.Name -TargetStart $chg.OldStart
                        Write-Log ("  [rollback] {0}: Start {1} -> {2}" -f $chg.Name, $chg.NewStart, $chg.OldStart)
                    } catch {
                        $rollbackErrors.Add(("{0}: {1}" -f $chg.Name, $_.Exception.Message))
                    }
                }

                if ($rollbackErrors.Count -eq 0) {
                    Write-Log ("Rollback completed after write failure on {0}." -f $failedService)
                } else {
                    Write-Log ("ERROR: Rollback failed on {0}: {1}" -f $failedService, ($rollbackErrors -join '; '))
                }
                $script:ExitCode = 6
                break
            }
        }
        if ($writeFailed) { break }
    }

    if ($writeFailed) { return }

    # Phase E: For On mode, hot-start any stopped kernel drivers (zero reboot when successful).
    # For Off mode, never hot-unload kernel drivers (safer; takes effect on next normal restart).
    $hotStartFailed = $false
    $didOnMode = $false
    $didOffMode = $false

    foreach ($plan in $planGroups) {
        if ($plan.EffectiveMode -eq 'On') {
            $didOnMode = $true
            $kernelItems = @($plan.Status.Installed | Where-Object { $_.Kind -eq 'kernel' } | Sort-Object HotStartOrder)
            foreach ($item in $kernelItems) {
                if ($WhatIf) {
                    if ($item.State -ne 'Running') {
                        Write-Log ("  [whatif] Would hot-start {0} (currently {1})" -f $item.Name, $item.State)
                    } else {
                        Write-Log ("  [running] {0}: already Running" -f $item.Name)
                    }
                } else {
                    if (-not (Start-KernelDriverHot -Name $item.Name)) {
                        $hotStartFailed = $true
                        $hadWarning = $true
                    }
                }
            }
        } elseif ($plan.EffectiveMode -eq 'Off') {
            $didOffMode = $true
        }
    }

    if ($WhatIf) {
        Write-Log 'This command is read-only. It does not write files, registry values, ACLs, services, or VM registrations.'
        $script:ExitCode = if ($hadWarning) { 2 } else { 0 }
        return
    }

    # Phase F: Re-evaluate pending reboot and persist driver-state.json.
    $vboxAfter = Get-GroupStatus -GroupName 'VBox' -Baseline $baseline
    $mumuAfter = Get-GroupStatus -GroupName 'MuMu' -Baseline $baseline
    $pendingAfter = ($vboxAfter.PendingReboot -or $mumuAfter.PendingReboot)
    $osPendingAfter = Get-OsPendingReboot

    $stateObj = [ordered]@{
        schemaVersion       = 1
        timestamp           = (Get-Date).ToString('o')
        target              = $Target
        mode                = $Mode
        shimState           = $shimInfo.ShimState
        comOwner            = $shimInfo.ComOwner
        changes             = @($appliedChanges)
        driverPendingReboot = $pendingAfter
        osPendingReboot     = $osPendingAfter
        transcriptPath      = $transcriptPath
    }
    Write-JsonAtomic -Path $StatePath -Object $stateObj

    if ($didOnMode -and -not $hotStartFailed -and -not $pendingAfter) {
        Write-Log 'All target kernel drivers are running; no reboot required.'
    } elseif ($didOffMode -and $pendingAfter) {
        Write-Log 'Drivers disabled for next boot: kernel drivers were not hot-unloaded and will stop loading after your next restart.'
    } elseif ($pendingAfter -or $hotStartFailed) {
        Write-Log 'Reboot required: kernel driver changes take effect after system restart.'
    }
    Write-Log 'Driver state updated successfully.'
    $script:ExitCode = if ($hadWarning) { 2 } else { 0 }
}

if ($IsWriteMode) {
    if (-not (Test-Path -LiteralPath $LogsRoot)) {
        New-Item -ItemType Directory -Force -Path $LogsRoot | Out-Null
    }
    $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
    $transcriptPath = Join-Path $LogsRoot ("set-vbox-driver-{0}-{1}-{2}.log" -f $Target.ToLowerInvariant(), $Mode.ToLowerInvariant(), $stamp)
    Start-Transcript -Path $transcriptPath -Force | Out-Null
    $transcriptStarted = $true
}

try {
    Invoke-DriverStateChange
} catch {
    $script:ExitCode = 1
    Write-Log ('ERROR: ' + $_.Exception.Message)
    if ($_.ScriptStackTrace) { Write-Log $_.ScriptStackTrace }
} finally {
    if ($transcriptStarted) {
        try { Stop-Transcript | Out-Null } catch { }
    }
}

exit $script:ExitCode
