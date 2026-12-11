function Get-ReleaseTagCommit([string]$Tag) {
    $ref = Invoke-GitHub "git/ref/tags/$Tag" -AllowNotFound
    if (!$ref) { return }
    $object = $ref.object
    while ($object.type -ceq 'tag') { $object = (Invoke-GitHub "git/tags/$($object.sha)").object }
    if ($object.type -cne 'commit') { throw "Release tag $Tag does not point to a commit." }
    $object.sha
}

function Assert-Release($Plan, $Release, [switch]$Complete) {
    if ($Release.tag_name -cne $Plan.Tag -or $Release.target_commitish -cne $Plan.HeadSha -or
        $Release.name -cne $Plan.Title -or ![string]::Equals($Release.body, $Plan.Body, [StringComparison]::Ordinal)) {
        throw "Release metadata conflict for $($Plan.Tag)."
    }
    $expected = @{}
    foreach ($file in $Plan.Binaries) { $expected["$($file.Name).zip"] = $file }
    foreach ($asset in $Release.assets) {
        $file = $expected[$asset.name]
        if (!$file -or $asset.name -cne "$($file.Name).zip" -or $asset.state -cne 'uploaded' -or
            $asset.size -ne $file.Bytes -or $asset.digest -cne "sha256:$($file.Sha256)") {
            throw "Release asset conflicts with the CI artifact: $($asset.name)"
        }
        $expected.Remove($asset.name)
    }
    if (($Complete -or !$Release.draft) -and $expected.Count) { throw "Release $($Plan.Tag) is missing binary assets." }
}

function Get-MatchingRelease($Plan) {
    $commit = Get-ReleaseTagCommit $Plan.Tag
    if ($commit -and $commit -cne $Plan.HeadSha) { throw "Release tag $($Plan.Tag) already points to $commit." }
    $release = Invoke-GitHub "releases/tags/$($Plan.Tag)" -AllowNotFound
    if (!$release) {
        $page = 0
        do {
            $page++
            $items = @(Invoke-GitHub "releases?per_page=100&page=$page")
            $matchesForTag = @($items | Where-Object tag_name -CEQ $Plan.Tag)
            if ($matchesForTag.Count -gt 1) { throw "Ambiguous release tag $($Plan.Tag)." }
            if ($matchesForTag.Count) { $release = $matchesForTag[0]; break }
        } while ($items.Count -eq 100)
    }
    if ($release) { Assert-Release $Plan $release; $release }
}

function Publish-BinaryRelease($Plan) {
    foreach ($file in $Plan.Binaries) {
        if ((Get-FileHash -LiteralPath $file.Path -Algorithm SHA256).Hash.ToLowerInvariant() -cne $file.Sha256) {
            throw "Original release asset changed: $($file.Path)"
        }
    }
    $release = Get-MatchingRelease $Plan
    if (!$release) {
        $release = Invoke-GitHub 'releases' -Method POST -Body @{
            tag_name=$Plan.Tag; target_commitish=$Plan.HeadSha; name=$Plan.Title; body=$Plan.Body; draft=$true
        }
        Assert-Release $Plan $release
    }
    $missing = @($Plan.Binaries | Where-Object { "$($_.Name).zip" -cnotin $release.assets.name })
    if ($missing.Count) {
        $paths = @($missing.Path)
        & gh release upload $Plan.Tag @paths --repo $env:GITHUB_REPOSITORY
    }
    $release = Invoke-GitHub "releases/$($release.id)"
    Assert-Release $Plan $release -Complete
    if ($release.draft) {
        $release = Invoke-GitHub "releases/$($release.id)" -Method PATCH -Body @{draft=$false}
    }
    $release = Invoke-GitHub "releases/$($release.id)"
    Assert-Release $Plan $release -Complete
    if ($release.draft -or (Get-ReleaseTagCommit $Plan.Tag) -cne $Plan.HeadSha) { throw "Release tag commit differs for $($Plan.Tag)." }
    "Published $($Plan.Version) with $($release.assets.Count) binary archives: $($release.html_url)" |
        Tee-Object -FilePath $env:GITHUB_STEP_SUMMARY -Append
}
