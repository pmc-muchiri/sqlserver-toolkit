<#
.SYNOPSIS
    Is it the server? A quick health check of a Windows server that runs SQL Server:
    CPU (and which processes use it), memory, disk space, disk latency and SQL Server services.

.DESCRIPTION
    Read-only. Every check gets a status: OK, WARN or CRIT.

    Built to be used by people and by automation:
      - On screen: a table of checks and the top processes by CPU.
      - -Json:     the same results as JSON, for a monitoring tool, a log or a pipeline.
      - Exit code: 0 = all OK, 1 = at least one WARN, 2 = at least one CRIT.
                   A scheduled task or CI job can alert on it.

    Remote servers are reached over WinRM (CIM) for most checks and over the
    Performance Counter API for CPU and disk latency. You need local admin rights
    on the target, or membership of Performance Monitor Users plus WMI read access.

.PARAMETER ComputerName
    One or more servers. Default: this machine.

.EXAMPLE
    .\Get-ServerHealth.ps1

.EXAMPLE
    .\Get-ServerHealth.ps1 -ComputerName SQL01, SQL02 -Top 5

.EXAMPLE
    .\Get-ServerHealth.ps1 -Json | Out-File health.json
    if ($LASTEXITCODE -eq 2) { Write-Warning 'Critical issue found' }
#>
[CmdletBinding()]
param(
    [string[]] $ComputerName = @($env:COMPUTERNAME),
    [int]      $Top = 10,
    [int]      $SampleSeconds = 3,

    [int]      $CpuWarnPct = 80,
    [int]      $CpuCritPct = 95,
    [int]      $MemAvailableWarnMB = 1024,   # SQL Server uses most memory by design, so check what is LEFT, not % used
    [int]      $MemAvailableCritMB = 512,
    [int]      $DiskFreeWarnPct = 15,
    [int]      $DiskFreeCritPct = 5,
    [int]      $LatencyWarnMs = 20,          # common SQL Server guidance: under 20 ms is fine for data files
    [int]      $LatencyCritMs = 50,

    [switch]   $Json
)

$ErrorActionPreference = 'Stop'
$severity = @{ OK = 0; WARN = 1; CRIT = 2 }

function Get-Level {
    param([double] $Value, [double] $Warn, [double] $Crit, [switch] $LowIsBad)
    if ($LowIsBad) {
        if ($Value -le $Crit) { 'CRIT' } elseif ($Value -le $Warn) { 'WARN' } else { 'OK' }
    } else {
        if ($Value -ge $Crit) { 'CRIT' } elseif ($Value -ge $Warn) { 'WARN' } else { 'OK' }
    }
}

function New-Check {
    param($Computer, $Check, $Item, $Value, $Status, $Detail = '')
    [pscustomobject]@{
        Computer = $Computer
        Check    = $Check
        Item     = $Item
        Value    = $Value
        Status   = $Status
        Detail   = $Detail
    }
}

$allChecks    = [System.Collections.Generic.List[object]]::new()
$allProcesses = [System.Collections.Generic.List[object]]::new()

foreach ($computer in $ComputerName) {

    $isLocal = $computer -in @($env:COMPUTERNAME, 'localhost', '.', '127.0.0.1')
    $cim     = @{}
    $counter = @{}
    $session = $null

    try {
        if (-not $isLocal) {
            $session = New-CimSession -ComputerName $computer
            $cim     = @{ CimSession = $session }
            $counter = @{ ComputerName = $computer }
        }

        # --- Basics -----------------------------------------------------------------
        $os     = Get-CimInstance @cim -ClassName Win32_OperatingSystem
        $system = Get-CimInstance @cim -ClassName Win32_ComputerSystem
        $cores  = [int] $system.NumberOfLogicalProcessors
        $uptime = (Get-Date) - $os.LastBootUpTime

        $allChecks.Add((New-Check $computer 'System' $os.Caption `
            ('up {0}d {1}h' -f $uptime.Days, $uptime.Hours) 'OK' `
            ("$cores logical CPUs, last boot $($os.LastBootUpTime.ToString('yyyy-MM-dd HH:mm'))")))

        # --- CPU and disk latency: sample performance counters over a few seconds -----
        # Process CPU comes from a formatted WMI class, which needs a first read to
        # start measuring. Read it once now and again after the sampling window.
        $null = Get-CimInstance @cim -ClassName Win32_PerfFormattedData_PerfProc_Process

        $samples = Get-Counter @counter -SampleInterval 1 -MaxSamples $SampleSeconds -Counter @(
            '\Processor(_Total)\% Processor Time',
            '\LogicalDisk(*)\Avg. Disk sec/Read',
            '\LogicalDisk(*)\Avg. Disk sec/Write'
        )
        $averages = $samples.CounterSamples |
            Group-Object Path |
            ForEach-Object {
                [pscustomobject]@{
                    Path     = $_.Name
                    Instance = $_.Group[0].InstanceName
                    Average  = ($_.Group | Measure-Object CookedValue -Average).Average
                }
            }

        # CPU total
        $cpuTotal = [math]::Round(($averages | Where-Object Path -like '*\processor(_total)\*').Average, 1)
        $allChecks.Add((New-Check $computer 'CPU' 'Total' "$cpuTotal %" `
            (Get-Level $cpuTotal $CpuWarnPct $CpuCritPct) "average over $SampleSeconds s"))

        # Top processes by CPU, with the Windows service each one runs (if any)
        $services = Get-CimInstance @cim -ClassName Win32_Service
        $serviceByPid = @{}
        $services | Where-Object ProcessId -gt 0 | Group-Object ProcessId | ForEach-Object {
            $serviceByPid[[int] $_.Name] = ($_.Group.Name -join ', ')
        }

        Get-CimInstance @cim -ClassName Win32_PerfFormattedData_PerfProc_Process |
            Where-Object { $_.Name -notin '_Total', 'Idle' } |
            Sort-Object PercentProcessorTime -Descending |
            Select-Object -First $Top |
            ForEach-Object {
                $allProcesses.Add([pscustomobject]@{
                    Computer  = $computer
                    Process   = $_.Name
                    PID       = [int] $_.IDProcess
                    'CPU %'   = [math]::Round($_.PercentProcessorTime / $cores, 1)   # WMI reports per core
                    'Mem MB'  = [math]::Round($_.WorkingSetPrivate / 1MB, 0)
                    Service   = $serviceByPid[[int] $_.IDProcess]
                })
            }

        # --- Memory ---------------------------------------------------------------------
        $totalMB     = [math]::Round($os.TotalVisibleMemorySize / 1KB, 0)
        $availableMB = [math]::Round($os.FreePhysicalMemory / 1KB, 0)
        $usedPct     = [math]::Round(100 * ($totalMB - $availableMB) / $totalMB, 1)
        $allChecks.Add((New-Check $computer 'Memory' 'Available' "$availableMB MB" `
            (Get-Level $availableMB $MemAvailableWarnMB $MemAvailableCritMB -LowIsBad) `
            "$usedPct % of $totalMB MB in use"))

        # --- Disk space -----------------------------------------------------------------
        Get-CimInstance @cim -ClassName Win32_LogicalDisk -Filter 'DriveType = 3' | ForEach-Object {
            $freePct = [math]::Round(100 * $_.FreeSpace / $_.Size, 1)
            $freeGB  = [math]::Round($_.FreeSpace / 1GB, 1)
            $sizeGB  = [math]::Round($_.Size / 1GB, 1)
            $allChecks.Add((New-Check $computer 'Disk space' $_.DeviceID "$freePct % free" `
                (Get-Level $freePct $DiskFreeWarnPct $DiskFreeCritPct -LowIsBad) `
                "$freeGB GB free of $sizeGB GB"))
        }

        # --- Disk latency ----------------------------------------------------------------
        $averages |
            Where-Object { $_.Path -like '*\logicaldisk(*' -and $_.Instance -match '^[a-z]:$' } |
            Group-Object Instance |
            ForEach-Object {
                $readMs  = [math]::Round(1000 * ($_.Group | Where-Object Path -like '*sec/read').Average, 1)
                $writeMs = [math]::Round(1000 * ($_.Group | Where-Object Path -like '*sec/write').Average, 1)
                $worst   = [math]::Max($readMs, $writeMs)
                $allChecks.Add((New-Check $computer 'Disk latency' $_.Name.ToUpper() "$worst ms" `
                    (Get-Level $worst $LatencyWarnMs $LatencyCritMs) `
                    "read $readMs ms, write $writeMs ms"))
            }

        # --- SQL Server services ------------------------------------------------------------
        # Engine and Agent set to start automatically but not running = CRIT.
        # Other SQL services in that state = WARN. Manual or disabled and stopped = OK.
        $sqlServices = $services | Where-Object {
            $_.Name -match '^(MSSQL\$|MSSQLSERVER$|SQLAgent\$|SQLSERVERAGENT$|SQLBrowser$|SQLWriter$|MSSQLFDLauncher|SQLTELEMETRY|MsDtsServer|ReportServer|SSISTELEMETRY)'
        }
        if (-not $sqlServices) {
            $allChecks.Add((New-Check $computer 'SQL service' '(none)' 'not installed' 'OK'))
        }
        foreach ($svc in $sqlServices | Sort-Object Name) {
            $isCore = $svc.Name -match '^(MSSQL\$|MSSQLSERVER$|SQLAgent\$|SQLSERVERAGENT$)'
            $status =
                if ($svc.State -eq 'Running')     { 'OK' }
                elseif ($svc.StartMode -ne 'Auto') { 'OK' }
                elseif ($isCore)                   { 'CRIT' }
                else                               { 'WARN' }
            $allChecks.Add((New-Check $computer 'SQL service' $svc.Name $svc.State $status `
                "start mode $($svc.StartMode), runs as $($svc.StartName)"))
        }
    }
    catch {
        $allChecks.Add((New-Check $computer 'Connection' $computer 'failed' 'CRIT' $_.Exception.Message))
    }
    finally {
        if ($session) { Remove-CimSession $session }
    }
}

# --- Output ---------------------------------------------------------------------------------
$worst    = ($allChecks | ForEach-Object { $severity[$_.Status] } | Measure-Object -Maximum).Maximum
$overall  = ($severity.GetEnumerator() | Where-Object Value -eq $worst).Name

if ($Json) {
    [pscustomobject]@{
        CheckedAt    = (Get-Date).ToString('s')
        Overall      = $overall
        Checks       = $allChecks
        TopProcesses = $allProcesses
    } | ConvertTo-Json -Depth 4
}
else {
    $allChecks |
        Sort-Object Computer, @{ Expression = { $severity[$_.Status] }; Descending = $true }, Check, Item |
        Format-Table Computer, Check, Item, Value, Status, Detail -AutoSize | Out-String -Width 220 | Write-Host
    Write-Host "Top $Top processes by CPU (average over the last second of sampling):"
    $allProcesses | Format-Table -AutoSize | Out-String -Width 220 | Write-Host
    Write-Host "Overall: $overall"
}

exit $worst
