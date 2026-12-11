#Requires -Version 7.4
[CmdletBinding()]
param([Parameter(Mandatory)][ValidateSet('Prepare','Push','Release')][string]$Stage)

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
$directory = Join-Path $env:RUNNER_TEMP 'satori-publication'
$planPath = Join-Path $directory 'release.json'
$receiptPath = Join-Path $directory 'receipts.jsonl'
$githubHeaders = @{ Authorization = "Bearer $env:GH_TOKEN"; Accept = 'application/vnd.github+json' }
$api = "https://api.github.com/repos/$env:GITHUB_REPOSITORY"

function Invoke-GitHub([string]$Path, [string]$Method = 'GET', $Body, [switch]$AllowNotFound) {
    $parameters = @{ Uri="$api/$Path"; Headers=$githubHeaders; Method=$Method; SkipHttpErrorCheck=$true; StatusCodeVariable='status' }
    if ($null -ne $Body) {
        $parameters.ContentType = 'application/json; charset=utf-8'
        $parameters.Body = ConvertTo-Json -InputObject $Body -Depth 10 -Compress
    }
    $result = Invoke-RestMethod @parameters
    if ($AllowNotFound -and $status -eq 404) { return }
    if ($status -lt 200 -or $status -ge 300) { throw "GitHub returned HTTP $status for $Method $Path." }
    $result
}

function Get-ReleaseNumber($Run) {
    $day = ([datetimeoffset]$Run.created_at).UtcDateTime.ToString('yyyy-MM-dd')
    $number = 0
    $found = $false
    $page = 0
    do {
        $page++
        $data = Invoke-GitHub "actions/workflows/satori.yaml/runs?branch=$($Run.head_branch)&event=push&created=$day&per_page=100&page=$page"
        foreach ($item in $data.workflow_runs) {
            if ($item.run_number -le $Run.run_number) { $number++ }
            if ($item.id -eq $Run.id) { $found = $true }
        }
    } while ($data.workflow_runs.Count -eq 100)
    if (!$found) { throw 'The production run is missing from its daily release sequence.' }
    "$($day.Replace('-','')).$number"
}

function Save-Original($Artifact) {
    $path = Join-Path $directory "$($Artifact.name).zip"
    $hash = $Artifact.digest.Substring(7)
    $cached = (Test-Path -LiteralPath $path -PathType Leaf) -and (Get-Item -LiteralPath $path).Length -eq $Artifact.size_in_bytes -and
        (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash.ToLowerInvariant() -ceq $hash
    if (!$cached) {
        [void][SatoriPublication.ArtifactDownload]::SaveAsync(
            $env:GITHUB_REPOSITORY, [long]$Artifact.id, $env:GH_TOKEN, "$path.partial", [long]$Artifact.size_in_bytes, 8
        ).GetAwaiter().GetResult()
        if ((Get-Item -LiteralPath "$path.partial").Length -ne $Artifact.size_in_bytes -or
            (Get-FileHash -LiteralPath "$path.partial" -Algorithm SHA256).Hash.ToLowerInvariant() -cne $hash) {
            throw "Downloaded artifact size or SHA-256 differs: $($Artifact.name)"
        }
        [IO.File]::Move("$path.partial", $path, $true)
    }
    [ordered]@{Name=$Artifact.name; Id=$Artifact.id; Path=$path; Bytes=$Artifact.size_in_bytes; Sha256=$hash}
}

function Prepare-Publication {
    $metadata = Get-Content -LiteralPath (Join-Path $PSScriptRoot 'release.json') -Raw | ConvertFrom-Json
    $matrix = Get-Content -LiteralPath (Join-Path $PSScriptRoot 'platforms.json') -Raw | ConvertFrom-Json -AsHashtable
    $targets = @($matrix.Values | ForEach-Object { $_ })
    $version = $env:PACKAGE_VERSION
    [xml]$versions = Get-Content -LiteralPath (Join-Path $PSScriptRoot '../Versions.props') -Raw
    $product = (@('MajorVersion','MinorVersion','PatchVersion') | ForEach-Object { $versions.SelectSingleNode("//$_").InnerText }) -join '.'
    $major = $versions.SelectSingleNode('//MajorVersion').InnerText
    $framework = "net$major.0"
    $run = Invoke-GitHub "actions/runs/$env:GITHUB_RUN_ID"
    if ($env:GITHUB_EVENT_NAME -cne 'push' -or $run.event -cne 'push' -or $run.path -cne '.github/workflows/satori.yaml' -or
        $run.repository.full_name -cne $env:GITHUB_REPOSITORY -or $run.head_repository.full_name -cne $env:GITHUB_REPOSITORY -or
        $run.head_branch -cne "build_$framework" -or $run.head_sha -cne $env:GITHUB_SHA -or [string]$run.id -cne $env:GITHUB_RUN_ID -or
        $run.run_attempt -ne [int]$env:GITHUB_RUN_ATTEMPT) { throw 'The build and publication producer identities differ.' }
    $prefix = [regex]::Escape("$product-satori.$($run.id).")
    if ($version -cnotmatch "^$prefix([1-9][0-9]*)$" -or [int]$Matches[1] -gt $run.run_attempt) {
        throw "The prepare job version '$version' does not belong to this push."
    }

    $data = Invoke-GitHub "actions/runs/$($run.id)/artifacts?per_page=100"
    $receiptArtifacts = @($data.artifacts | Where-Object name -CMatch '^satori-publish-receipts-[1-9][0-9]*$')
    $artifacts = @($data.artifacts | Where-Object { $_.name -cnotin $receiptArtifacts.name })
    $binaryNames = @($targets | Where-Object artifact | ForEach-Object artifact)
    $required = @('satori-nuget','satori-packages-sdk') + $binaryNames
    $required += @($targets | Where-Object artifact | ForEach-Object { "satori-packages-$($_.rid)" })
    if ($matrix.Contains('android')) { $required += 'satori-packages-android' }
    if ($data.total_count -ne $data.artifacts.Count -or (Compare-Object $required $artifacts.name -CaseSensitive)) {
        throw 'The CI artifact names differ from the platform matrix.'
    }
    foreach ($item in $data.artifacts) {
        if ($item.expired -or $item.workflow_run.id -ne $run.id -or $item.workflow_run.head_sha -cne $run.head_sha -or
            $item.digest -cnotmatch '^sha256:[0-9a-f]{64}$' -or $item.size_in_bytes -le 0) { throw "Invalid CI artifact: $($item.name)" }
    }

    [void][IO.Directory]::CreateDirectory($directory)
    Add-Type -Path (Join-Path $PSScriptRoot 'ArtifactDownload.cs')
    $batch = Get-ReleaseNumber $run
    $body = "Integrated upstream updates:" + [char]10 + "- Satori: $($metadata.satori)" + [char]10 + "- Runtime: $($metadata.runtime)"
    if ($metadata.notes) { $body += [string][char]10 + [char]10 + $metadata.notes }
    $binaries = @(foreach ($item in $artifacts | Where-Object { $_.name -cin $binaryNames }) { Save-Original $item })
    $plan = [ordered]@{
        Framework=$framework; Version=$version; RunId=$run.id; HeadSha=$run.head_sha
        Tag="$batch-$framework"; Title="$batch .NET $major"; Body=$body
        Targets=$targets; Readme=(Join-Path $PSScriptRoot 'README.md')
        Binaries=$binaries; Bundle=(Save-Original ($artifacts | Where-Object name -CEQ 'satori-nuget'))
    }
    $plan | ConvertTo-Json -Depth 12 | Set-Content -LiteralPath $planPath -Encoding utf8
    & python3 (Join-Path $PSScriptRoot 'verify-packages.py') $planPath
    $prior = @(foreach ($artifact in $receiptArtifacts | Sort-Object id) {
        $saved = Save-Original $artifact
        $zip = [IO.Compression.ZipFile]::OpenRead($saved.Path)
        try {
            $reader = [IO.StreamReader]::new($zip.GetEntry('receipts.jsonl').Open())
            try { while ($null -ne ($line = $reader.ReadLine())) { $line | ConvertFrom-Json } }
            finally { $reader.Dispose() }
        } finally { $zip.Dispose() }
    })
    ConvertTo-Json -InputObject $prior -Depth 6 | Set-Content -LiteralPath (Join-Path $directory 'prior-receipts.json') -Encoding utf8
    [void](Get-MatchingRelease $plan)
    Write-Host "Validated $framework $version from push $($run.id) at $($run.head_sha)."
}

. (Join-Path $PSScriptRoot 'release-assets.ps1')
. (Join-Path $PSScriptRoot 'publish-nuget.ps1')
switch ($Stage) {
    Prepare { Prepare-Publication }
    Push { Publish-NuGetPackages }
    Release {
        Wait-NuGetPackages
        $plan = Get-Content -LiteralPath $planPath -Raw | ConvertFrom-Json
        Publish-BinaryRelease $plan
    }
}
