function Get-PackageUrl($Package) {
    $id = $Package.Id.ToLowerInvariant()
    $version = $Package.Version.ToLowerInvariant()
    "https://api.nuget.org/v3-flatcontainer/$id/$version/$id.$version.nupkg"
}

function Publish-NuGetPackages {
    $packages = @(Get-Content -LiteralPath (Join-Path $directory 'packages.json') -Raw | ConvertFrom-Json)
    $prior = @(Get-Content -LiteralPath (Join-Path $directory 'prior-receipts.json') -Raw | ConvertFrom-Json)
    if (Test-Path -LiteralPath $receiptPath) { $prior += @(Get-Content -LiteralPath $receiptPath | ForEach-Object { $_ | ConvertFrom-Json }) }
    $accepted = @{}
    foreach ($row in $prior) { $accepted[$row.Id] = $row }
    foreach ($package in $packages) {
        if ($package.Version -cne $env:PACKAGE_VERSION -or
            (Get-FileHash -LiteralPath $package.Path -Algorithm SHA256).Hash.ToLowerInvariant() -cne $package.Sha256) {
            throw "Validated package changed: $($package.Id)"
        }
        $previous = $accepted[$package.Id]
        if ($previous -and ($previous.Version -cne $package.Version -or $previous.Sha256 -cne $package.Sha256)) {
            throw "Previous upload differs for $($package.Id)."
        }
    }

    $reader = [Net.Http.HttpClient]::new()
    $handler = [Net.Http.HttpClientHandler]::new()
    $handler.AllowAutoRedirect = $false
    $writer = [Net.Http.HttpClient]::new($handler)
    $writer.Timeout = [TimeSpan]::FromMinutes(5)
    $writer.DefaultRequestHeaders.Add('X-NuGet-ApiKey', $env:NUGET_API_KEY)
    $writer.DefaultRequestHeaders.Add('X-NuGet-Protocol-Version', '4.1.0')
    try {
        foreach ($package in $packages | Sort-Object IsSdk, Id) {
            $previous = $accepted[$package.Id]
            if ($previous) {
                $receipt = $previous
            } else {
                $url = Get-PackageUrl $package
                $response = $reader.GetAsync($url, [Net.Http.HttpCompletionOption]::ResponseHeadersRead).GetAwaiter().GetResult()
                try { $status = [int]$response.StatusCode } finally { $response.Dispose() }
                $verifyOnline = $status -eq 200
                if ($status -eq 404) {
                    $multipart = [Net.Http.MultipartFormDataContent]::new()
                    try {
                        $content = [Net.Http.StreamContent]::new([IO.File]::OpenRead($package.Path))
                        $content.Headers.ContentType = [Net.Http.Headers.MediaTypeHeaderValue]::new('application/octet-stream')
                        $multipart.Add($content, 'package', [IO.Path]::GetFileName($package.Path))
                        $response = $writer.PutAsync('https://www.nuget.org/api/v2/package', $multipart).GetAwaiter().GetResult()
                        try {
                            $status = [int]$response.StatusCode
                            $verifyOnline = $status -eq 409
                            if (!$response.IsSuccessStatusCode -and !$verifyOnline) { throw "NuGet rejected $($package.Id) (HTTP $status)." }
                        } finally { $response.Dispose() }
                    } finally { $multipart.Dispose() }
                } elseif (!$verifyOnline) { throw "Cannot check $($package.Id) before upload (HTTP $status)." }
                $receipt = [ordered]@{Id=$package.Id; Version=$package.Version; Sha256=$package.Sha256; HttpStatus=$status; VerifyOnline=$verifyOnline}
            }
            $receipt | ConvertTo-Json -Compress | Add-Content -LiteralPath $receiptPath -Encoding utf8
            Write-Host "$($package.Id) $($package.Version): accepted"
        }
    } finally {
        $reader.Dispose()
        $writer.Dispose()
    }
}

function Wait-NuGetPackages {
    $packages = @(Get-Content -LiteralPath (Join-Path $directory 'packages.json') -Raw | ConvertFrom-Json)
    $receipts = @{}
    foreach ($row in (Get-Content -LiteralPath $receiptPath | ForEach-Object { $_ | ConvertFrom-Json })) { $receipts[$row.Id] = $row }
    $pending = @{}
    foreach ($package in $packages) {
        $receipt = $receipts[$package.Id]
        if (!$receipt -or $receipt.Version -cne $package.Version -or $receipt.Sha256 -cne $package.Sha256) { throw "Missing upload receipt for $($package.Id)." }
        $pending[$package.Id] = $package
    }
    $client = [Net.Http.HttpClient]::new()
    try {
        while ($pending.Count) {
            foreach ($package in @($pending.Values)) {
                $id = $package.Id.ToLowerInvariant()
                $index = $client.GetAsync("https://api.nuget.org/v3-flatcontainer/$id/index.json").GetAwaiter().GetResult()
                try {
                    if ([int]$index.StatusCode -in @(404,429,500,502,503,504)) { continue }
                    [void]$index.EnsureSuccessStatusCode()
                    $versions = $index.Content.ReadAsStringAsync().GetAwaiter().GetResult() | ConvertFrom-Json
                    if ($package.Version -cnotin $versions.versions) { continue }
                } finally { $index.Dispose() }
                $response = $client.GetAsync((Get-PackageUrl $package), [Net.Http.HttpCompletionOption]::ResponseHeadersRead).GetAwaiter().GetResult()
                try {
                    if ([int]$response.StatusCode -in @(404,429,500,502,503,504)) { continue }
                    [void]$response.EnsureSuccessStatusCode()
                    if ($receipts[$package.Id].VerifyOnline) {
                        $copy = Join-Path $directory 'nuget-readback.nupkg'
                        $file = [IO.File]::Create($copy)
                        try { [void]$response.Content.CopyToAsync($file).GetAwaiter().GetResult() } finally { $file.Dispose() }
                        & python3 (Join-Path $PSScriptRoot 'verify-packages.py') --published $package.Path $copy
                    }
                } finally { $response.Dispose() }
                $pending.Remove($package.Id)
            }
            Write-Host "Indexed and downloadable on NuGet: $($packages.Count - $pending.Count)/$($packages.Count)"
            if ($pending.Count) { Start-Sleep -Seconds 45 }
        }
    } finally { $client.Dispose() }
}
