#requires -Version 7.6

param(
    [string] $VeeamServer = 'localhost'
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$WarningPreference = 'SilentlyContinue'
$InformationPreference = 'SilentlyContinue'

function Get-PropertyValue {
    param(
        [AllowNull()] $Object,
        [Parameter(Mandatory = $true)] [string[]] $Names
    )

    if ($null -eq $Object) {
        return $null
    }

    foreach ($name in $Names) {
        $property = $Object.PSObject.Properties[$name]
        if ($null -ne $property -and $null -ne $property.Value) {
            return $property.Value
        }
    }

    return $null
}

function Format-DateValue {
    param($Value)

    if ($Value -is [datetime]) {
        return $Value.ToString('yyyy-MM-dd HH:mm:ss')
    }

    if ($null -ne $Value) {
        return [string] $Value
    }

    return $null
}

function Format-DurationValue {
    param($Start, $End)

    if ($Start -is [datetime] -and $End -is [datetime] -and $End -ge $Start) {
        $duration = $End - $Start
        if ($duration.TotalDays -ge 1) {
            return '{0}j {1:00}h {2:00}m' -f [math]::Floor($duration.TotalDays), $duration.Hours, $duration.Minutes
        }
        return '{0:00}h {1:00}m' -f $duration.Hours, $duration.Minutes
    }

    return $null
}

function Format-SizeValue {
    param($Bytes)

    [double] $number = 0
    if ($null -eq $Bytes -or -not [double]::TryParse(([string] $Bytes), [ref] $number)) {
        return $null
    }

    $units = @('o', 'Ko', 'Mo', 'Go', 'To', 'Po')
    $index = 0
    while ($number -ge 1024 -and $index -lt ($units.Count - 1)) {
        $number /= 1024
        $index++
    }

    return ('{0:0.##} {1}' -f $number, $units[$index])
}

try {
    if ([string]::IsNullOrWhiteSpace($VeeamServer) -or $VeeamServer -eq 'A_CONFIGURER') {
        throw 'Renseignez le nom DNS ou l''IP du serveur Veeam dans le paramètre VeeamServer.'
    }

    if (-not (Get-Command Get-VBRJob -ErrorAction SilentlyContinue)) {
        $veeamModule = Get-Module -ListAvailable -Name 'Veeam.Backup.PowerShell' |
            Sort-Object Version -Descending |
            Select-Object -First 1

        if ($null -eq $veeamModule) {
            throw "Le module Veeam.Backup.PowerShell est introuvable dans cet environnement PowerShell."
        }

        Import-Module $veeamModule.Path -Force -ErrorAction Stop | Out-Null
    }

    if (-not (Get-Command Get-VBRJob -ErrorAction SilentlyContinue)) {
        throw "Le module Veeam.Backup.PowerShell est chargé, mais Get-VBRJob est indisponible."
    }

    # When launched by the Zabbix agent, connect with the Windows account
    # running the agent. No password is stored in this script.
    if (Get-Command Connect-VBRServer -ErrorAction SilentlyContinue) {
        $connection = $null
        try { $connection = Get-VBRServerSession -ErrorAction Stop } catch { $connection = $null }
        if (-not $connection) {
            $connectParams = @{
                Server = $VeeamServer
                ErrorAction = 'Stop'
            }
            # Veeam uses a local/self-signed TLS certificate by default.
            # Accept it when the installed Veeam version exposes this parameter.
            $connectCommand = Get-Command Connect-VBRServer -ErrorAction Stop
            if ($connectCommand.Parameters.ContainsKey('ForceAcceptTlsCertificate')) {
                $connectParams.ForceAcceptTlsCertificate = $true
            }
            Connect-VBRServer @connectParams | Out-Null
        }
    }

    $sessions = @(Get-VBRBackupSession -ErrorAction Stop)

    $result = foreach ($job in @(Get-VBRJob -ErrorAction Stop)) {
        $jobId = [string] (Get-PropertyValue $job @('Id', 'JobId'))
        if ([string]::IsNullOrWhiteSpace($jobId)) { throw 'Job sans identifiant : collecte impossible.' }
        $jobSessions = @($sessions | Where-Object {
            [string] (Get-PropertyValue $_ @('JobId', 'JobUid')) -eq $jobId
        } | Sort-Object -Property @({
            $date = Get-PropertyValue $_ @('CreationTime', 'StartTime', 'EndTime')
            try { [datetime] $date } catch { [datetime]::MinValue }
        }, {
            $date = Get-PropertyValue $_ @('EndTime', 'FinishTime')
            try { [datetime] $date } catch { [datetime]::MinValue }
        }) -Descending)
        $session = $jobSessions | Select-Object -First 1


        $stateText = [string] (Get-PropertyValue $session @('State', 'Status'))
        $resultText = [string] (Get-PropertyValue $session @('Result', 'Status'))
        $isRunning = $stateText -match 'Running|Working|InProgress|In Progress' -or
            $resultText -match 'Running|Working|InProgress|In Progress'

        $status = if ($isRunning) {
            'Running'
        }
        elseif ($resultText -match 'Warning') {
            'Warning'
        }
        elseif ($resultText -match 'Fail|Error') {
            'Failed'
        }
        elseif ($resultText -eq 'Success') {
            'Success'
        }
        else { 'Unknown' }

        $progress = Get-PropertyValue $session @('Progress', 'ProgressPercent')
        $sessionProgress = $progress
        $processedSize = Get-PropertyValue $sessionProgress @('ProcessedSize')
        $readSize = Get-PropertyValue $sessionProgress @('ReadSize')
        $transferredSize = Get-PropertyValue $sessionProgress @('TransferedSize', 'TransferredSize')
        if ($null -ne $progress -and $progress -isnot [ValueType] -and $progress -isnot [string]) {
            $progress = Get-PropertyValue $progress @('Percents', 'Percent', 'Value')
        }
        [double] $progressNumber = 0
        if ($status -eq 'Success' -and -not $isRunning) {
            $progress = 100
        }
        elseif ($null -ne $progress -and [double]::TryParse(([string] $progress), [ref] $progressNumber)) {
            $progress = [math]::Max(0, [math]::Min(100, [math]::Round($progressNumber, 1)))
        }
        elseif ($status -eq 'Success' -and -not $isRunning) {
            $progress = 100
        }
        else {
            $progress = $null
        }

        $start = Get-PropertyValue $session @('CreationTime', 'StartTime')
        $end = Get-PropertyValue $session @('EndTime', 'FinishTime')
        if ($isRunning) { $end = Get-Date }
        $repository = Get-PropertyValue $job @('RepositoryName', 'TargetRepositoryName')
        if ($repository -isnot [string]) {
            $repository = Get-PropertyValue $repository @('Name')
        }
        # Size reste compatible avec le widget existant : volume transféré.
        $size = $transferredSize

        [ordered] @{
            Name       = [string] (Get-PropertyValue $job @('Name', 'JobName'))
            Status     = $status
            IsRunning  = [bool] $isRunning
            LastRun    = Format-DateValue $start
            Progress   = $progress
            ProcessedSize = Format-SizeValue $processedSize
            ReadSize = Format-SizeValue $readSize
            TransferredSize = Format-SizeValue $transferredSize
            Repository = if ($null -ne $repository) { [string] $repository } else { $null }
            Duration   = Format-DurationValue $start $end
            Size       = Format-SizeValue $size
        }
    }

    [ordered] @{
        CollectedAt = [datetime]::UtcNow.ToString('o')
        jobs = @($result)
    } | ConvertTo-Json -Depth 6 -Compress
}
catch {
    [ordered] @{ Error = $_.Exception.Message } | ConvertTo-Json -Depth 4 -Compress
    exit 1
}
