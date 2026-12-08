#requires -Version 7.6
# Lecture seule. 0 conserve le dernier résultat entre deux sauvegardes.
[CmdletBinding()]
param(
    [string] $InputPath = 'C:\ProgramData\Zabbix\veeam-status.json',
    [ValidateRange(0,2147483647)] [int] $MaxAgeSeconds = 0
)
$ErrorActionPreference = 'Stop'
try {
    $stream = [IO.FileStream]::new($InputPath, [IO.FileMode]::Open, [IO.FileAccess]::Read,
        ([IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete))
    $reader = [IO.StreamReader]::new($stream, [Text.Encoding]::UTF8, $true)
    try { $raw = $reader.ReadToEnd() } finally { $reader.Dispose() }
    $payload = ConvertFrom-Json -InputObject $raw -AsHashtable
    if ($payload -isnot [System.Collections.IDictionary]) { throw 'Objet JSON attendu.' }
    if ($payload.Contains('Error')) { throw [string]$payload.Error }
    if (-not $payload.Contains('jobs') -or $payload.jobs -isnot [array]) { throw 'Liste jobs invalide.' }
    foreach ($job in $payload.jobs) {
        if ($job -isnot [System.Collections.IDictionary] -or [string]::IsNullOrWhiteSpace($job.Name)) {
            throw 'Job invalide : nom absent.'
        }
    }
    if ($MaxAgeSeconds -gt 0) {
        if (-not $payload.CollectedAt) { throw 'Date de collecte absente.' }
        if ([datetimeoffset]::Parse($payload.CollectedAt) -lt [datetimeoffset]::UtcNow.AddSeconds(-$MaxAgeSeconds)) {
            throw 'Collecte trop ancienne.'
        }
    }
    ConvertTo-Json -InputObject $payload -Depth 10 -Compress
}
catch {
    # JSON transmis à l'élément Texte afin que le widget affiche l'erreur.
    @{ Error = $_.Exception.Message } | ConvertTo-Json -Compress
}
