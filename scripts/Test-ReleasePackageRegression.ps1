#Requires -Version 7.4
$ErrorActionPreference = 'Stop'

$scratch = (New-Item -ItemType Directory -Path (Join-Path ([System.IO.Path]::GetTempPath()) "release-preflight-$([guid]::NewGuid())")).FullName
try {
    $commit = 'a' * 40
    $archive = 'frontend-42.zip'
    $archivePath = Join-Path $scratch $archive
    $manifestPath = Join-Path $scratch 'manifest.json'
    $metadataPath = Join-Path $scratch 'build.json'
    Set-Content -LiteralPath $archivePath -Value 'synthetic package bytes'
    $digest = (Get-FileHash -LiteralPath $archivePath -Algorithm SHA256).Hash
    $build = @{
        id = 42; definition = @{ id = 2 }; sourceVersion = $commit
        status = 'completed'; result = 'succeeded'; sourceBranch = 'refs/heads/main'
    }
    $manifest = @{
        application = 'frontend'; buildId = '42'; sourceVersion = $commit
        archive = $archive; releaseEligible = $true; sha256 = $digest
    }
    $parameters = @{
        Application = 'frontend'; PipelineId = 2; BuildId = 42; Commit = $commit
        BuildMetadataPath = $metadataPath; PackageDirectory = $scratch
    }
    $verifier = Join-Path $PSScriptRoot 'Test-ReleasePackage.ps1'
    $build | ConvertTo-Json | Set-Content -LiteralPath $metadataPath
    $manifest | ConvertTo-Json | Set-Content -LiteralPath $manifestPath
    $result = & $verifier @parameters
    if ($result.application -cne 'frontend' -or $result.pipelineId -cne 2 -or
        $result.buildId -cne 42 -or $result.sourceVersion -cne $commit -or
        $result.archive -cne $archive -or $result.sha256 -cne $digest.ToLowerInvariant()) {
        throw 'The eligible main fixture did not return the expected provenance.'
    }

    function Assert-Rejected([string] $ExpectedMessage) {
        try {
            $null = & $verifier @parameters
        }
        catch {
            if ($_.Exception.Message -cne $ExpectedMessage) { throw }
            return
        }
        throw "Verifier accepted a fixture that should fail: $ExpectedMessage"
    }

    $build.sourceBranch = 'refs/pull/2/merge'
    $build | ConvertTo-Json | Set-Content -LiteralPath $metadataPath
    Assert-Rejected 'Promotion requires a successful, completed main build.'
    $build.sourceBranch = 'refs/heads/main'
    $build.definition.id = 3
    $build | ConvertTo-Json | Set-Content -LiteralPath $metadataPath
    Assert-Rejected 'Build metadata does not match the selected pipeline, build, and commit.'
    $build.definition.id = 2
    $build | ConvertTo-Json | Set-Content -LiteralPath $metadataPath

    $manifest.sourceVersion = 'b' * 40
    $manifest | ConvertTo-Json | Set-Content -LiteralPath $manifestPath
    Assert-Rejected 'Package manifest does not match the selected application, build, commit, and archive.'
    $manifest.sourceVersion = $commit

    foreach ($eligibility in @($false, 'true')) {
        $manifest.releaseEligible = $eligibility
        $manifest | ConvertTo-Json | Set-Content -LiteralPath $manifestPath
        Assert-Rejected 'Package is not marked release eligible.'
    }
    $manifest.releaseEligible = $true
    $manifest | ConvertTo-Json | Set-Content -LiteralPath $manifestPath
    Add-Content -LiteralPath $archivePath -Value 'tampered bytes'
    Assert-Rejected 'Package SHA-256 does not match the manifest.'

    Write-Output 'Release package regression passed: eligible main, PR build, wrong pipeline, wrong commit, boolean and string eligibility, and altered archive.'
}
finally {
    Remove-Item -LiteralPath $archivePath, $manifestPath, $metadataPath -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $scratch
}
