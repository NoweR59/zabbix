#requires -Version 7.6
# Le collecteur doit être exécuté avec une identité autorisée dans Veeam.
[CmdletBinding()]
param(
    [string] $OutputPath = 'C:\ProgramData\Zabbix\veeam-status.json',
    [string] $VeeamServer = 'localhost',
    [ValidateRange(1,3600)] [int] $TimeoutSeconds = 120
)
$ErrorActionPreference = 'Stop'
$lock = $null
$process = $null
$temp = $null
try {
    $OutputPath = [IO.Path]::GetFullPath($OutputPath)
    [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($OutputPath)) | Out-Null
    $deadline = [datetime]::UtcNow.AddSeconds($TimeoutSeconds + 15)
    do {
        try { $lock = [IO.File]::Open("$OutputPath.lock", 'OpenOrCreate', 'ReadWrite', 'None') }
        catch [IO.IOException] {
            if ([datetime]::UtcNow -ge $deadline) { throw 'Une autre collecte détient le verrou.' }
            Start-Sleep -Milliseconds 200
        }
    } until ($null -ne $lock)
    try {
        $info = [Diagnostics.ProcessStartInfo]::new()
        $info.FileName = Join-Path $PSHOME 'pwsh.exe'
        $info.UseShellExecute = $false
        $info.CreateNoWindow = $true
        $info.RedirectStandardOutput = $true
        $info.RedirectStandardError = $true
        foreach ($arg in @('-NoProfile','-NonInteractive','-File',(Join-Path $PSScriptRoot 'veeam-status.ps1'),'-VeeamServer',$VeeamServer)) {
            $info.ArgumentList.Add($arg)
        }
        $process = [Diagnostics.Process]::new()
        $process.StartInfo = $info
        $null = $process.Start()
        $stdout = $process.StandardOutput.ReadToEndAsync()
        $stderr = $process.StandardError.ReadToEndAsync()
        if (-not $process.WaitForExit($TimeoutSeconds * 1000)) {
            $process.Kill($true)
            $process.WaitForExit()
            throw "Délai de collecte Veeam dépassé ($TimeoutSeconds secondes)."
        }
        $raw = $stdout.GetAwaiter().GetResult()
        $err = $stderr.GetAwaiter().GetResult()
        if ([string]::IsNullOrWhiteSpace($raw)) { throw "Aucun JSON reçu. $err" }
        # Veeam peut écrire un avertissement ou une bannière dans stdout.
        # On isole l'objet JSON avant de le parser pour éviter les JSON invalides.
        $raw = $raw.Trim().Trim([char]0xFEFF)
        $jsonStart = $raw.IndexOf('{')
        $jsonEnd = $raw.LastIndexOf('}')
        if ($jsonStart -lt 0 -or $jsonEnd -lt $jsonStart) {
            throw "Aucun objet JSON valide reçu. $err"
        }
        $jsonText = $raw.Substring($jsonStart, $jsonEnd - $jsonStart + 1)
        $payload = ConvertFrom-Json -InputObject $jsonText -AsHashtable
        if ($payload -isnot [System.Collections.IDictionary]) { throw 'Objet JSON attendu.' }
        if ($payload.Contains('Error')) { throw [string]$payload.Error }
        if ($process.ExitCode -ne 0) { throw "Échec du collecteur : $err" }
        if (-not $payload.Contains('jobs') -or $payload.jobs -isnot [array]) { throw 'Liste jobs invalide.' }
        $payload.CollectedAt = [datetime]::UtcNow.ToString('o')
    }
    catch {
        $payload = @{ Error = $_.Exception.Message; CollectedAt = [datetime]::UtcNow.ToString('o') }
    }
    $json = ConvertTo-Json -InputObject $payload -Depth 10 -Compress
    $temp = "$OutputPath.$([guid]::NewGuid().ToString('N')).tmp"
    [IO.File]::WriteAllText($temp, $json, [Text.UTF8Encoding]::new($false))
    # Remplacement atomique : le lecteur ne voit jamais un fichier partiellement écrit.
    if ([IO.File]::Exists($OutputPath)) { [IO.File]::Replace($temp, $OutputPath, [NullString]::Value) }
    else { [IO.File]::Move($temp, $OutputPath) }
    $temp = $null
    Write-Output $json
    if ($payload.Contains('Error')) { exit 1 }
}
catch {
    @{ Error = $_.Exception.Message } | ConvertTo-Json -Compress
    exit 1
}
finally {
    if ($process) { $process.Dispose() }
    if ($lock) { $lock.Dispose() }
    if ($temp -and [IO.File]::Exists($temp)) { [IO.File]::Delete($temp) }
}
