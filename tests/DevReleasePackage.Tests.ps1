#requires -Version 7.4
$ErrorActionPreference = 'Stop'
$verifier = Join-Path $PSScriptRoot '..\scripts\Test-ReleasePackage.ps1'
$scratch = Join-Path ([IO.Path]::GetTempPath()) "dev-release-package-$([guid]::NewGuid())"
New-Item -ItemType Directory -Path (Join-Path $scratch 'database') -Force | Out-Null
try {
    $commit = 'a' * 40
    Set-Content -LiteralPath (Join-Path $scratch 'backend-42.zip') -Value 'immutable synthetic archive'
    $scripts = @('001-dev-baseline.sql', '002-dev-synthetic-records.sql', '003-dev-runtime-access.sql')
    $hashes = @($scripts | ForEach-Object {
        $path = Join-Path $scratch "database/$_"
        Set-Content -LiteralPath $path -Value "synthetic $_"
        @{ path = "database/$_"; sha256 = (Get-FileHash $path).Hash.ToLowerInvariant() }
    })
    $baseline = @{
        application = 'backend'; buildId = '42'; sourceVersion = $commit
        archive = 'backend-42.zip'; sha256 = (Get-FileHash (Join-Path $scratch 'backend-42.zip')).Hash
        releaseEligible = $true; allowedEnvironment = 'Dev'; productionEligible = $false
        repository = 'TeplrGuy/contoso-university-backend'; sourceBranch = 'refs/heads/main'
        schemaScripts = $hashes
    } | ConvertTo-Json -Depth 10
    $metadataPath = Join-Path $scratch 'build.json'
    $parameters = @{
        Application = 'backend'; PipelineId = 3; BuildId = 42; Commit = $commit
        BuildMetadataPath = $metadataPath; PackageDirectory = $scratch; Dev = $true
    }
    foreach ($case in 'valid', 'wrong-repository', 'missing-repository', 'production', 'wrong-environment',
        'wrong-source', 'duplicate-script', 'extra-script', 'changed-schema', 'missing-schema') {
        $manifest = $baseline | ConvertFrom-Json -AsHashtable
        $build = @{
            id = 42; definition = @{ id = 3 }; sourceVersion = $commit
            status = 'completed'; result = 'succeeded'; sourceBranch = 'refs/heads/main'
            repository = @{ type = 'GitHub'; id = 'TeplrGuy/contoso-university-backend' }
        }
        foreach ($name in $scripts) {
            Set-Content -LiteralPath (Join-Path $scratch "database/$name") -Value "synthetic $name"
        }
        switch ($case) {
            wrong-repository { $build.repository.id = 'other/university' }
            missing-repository { $build.Remove('repository') }
            production { $manifest.productionEligible = $true }
            wrong-environment { $manifest.allowedEnvironment = 'Production' }
            wrong-source { $manifest.sourceBranch = 'refs/pull/8/merge' }
            duplicate-script { $manifest.schemaScripts[1] = $manifest.schemaScripts[0] }
            extra-script { $manifest.schemaScripts += @{ path = 'database/unreviewed.sql'; sha256 = ('a' * 64) } }
            changed-schema { Add-Content -LiteralPath (Join-Path $scratch 'database/001-dev-baseline.sql') -Value 'tampered' }
            missing-schema { Remove-Item -LiteralPath (Join-Path $scratch 'database/003-dev-runtime-access.sql') }
        }
        $build | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $metadataPath
        $manifest | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath (Join-Path $scratch 'manifest.json')
        $failure = $null
        try { $result = & $verifier @parameters } catch { $failure = $_ }
        if ($case -eq 'valid') {
            if ($failure) { throw $failure }
            if ($result.buildId -ne 42) { throw 'Valid candidate returned wrong provenance.' }
        } elseif (-not $failure) { throw "Dev candidate incorrectly accepted $case." }
    }
    $frontend = @{
        application = 'frontend'; buildId = '43'; sourceVersion = $commit
        archive = 'frontend-43.zip'; sha256 = (Get-FileHash (Join-Path $scratch 'backend-42.zip')).Hash
        releaseEligible = $true
    }
    Copy-Item -LiteralPath (Join-Path $scratch 'backend-42.zip') -Destination (Join-Path $scratch 'frontend-43.zip')
    $frontend | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $scratch 'manifest.json')
    $global:devPackageMetadataCalls = 0
    function Invoke-RestMethod {
        param([uri] $Uri, [string] $Method, [hashtable] $Headers, [int] $TimeoutSec,
            [int] $MaximumRedirection, [bool] $Verbose, [bool] $Debug)
        if ($TimeoutSec -ne 60 -or $MaximumRedirection -ne 0) { throw 'Unbounded metadata request.' }
        $global:devPackageMetadataCalls++
        [pscustomobject]@{
            id = [long]43; definition = [pscustomobject]@{ id = [long]2 }
            sourceVersion = $commit; status = 'completed'; result = 'succeeded'
            sourceBranch = 'refs/heads/main'
            repository = [pscustomobject]@{ type = 'GitHub'; id = 'TeplrGuy/contoso-university-frontend' }
        }
    }
    $preflight = Join-Path $PSScriptRoot '..\scripts\Invoke-ReleasePackagePreflight.ps1'
    $input = @{
        Application = 'frontend'; PipelineId = 2; BuildId = 43; Dev = $true
        CollectionUri = 'https://dev.azure.com/contoso-uni/'
        ProjectId = 'cc42152b-659c-4559-abc5-0da15b8e02fd'
        AccessToken = 'synthetic-test-token'; PackageDirectory = $scratch
    }
    $result = & $preflight @input
    if ($result.buildId -ne 43 -or $global:devPackageMetadataCalls -ne 1) {
        throw 'Dev metadata did not preserve the actual repository provenance.'
    }
    foreach ($case in 'collection', 'project') {
        $invalid = $input.Clone()
        if ($case -eq 'collection') { $invalid.CollectionUri = 'https://untrusted.invalid/' }
        else { $invalid.ProjectId = '11111111-1111-4111-8111-111111111111' }
        $failure = $null
        try { $null = & $preflight @invalid } catch { $failure = $_ }
        if (-not $failure -or $global:devPackageMetadataCalls -ne 1) {
            throw 'Dev provenance guard sent a credential to an unauthorized collection/project.'
        }
    }
    Write-Output 'Passed 13 Dev-only release provenance and schema-integrity scenarios.'
}
finally { Remove-Item -LiteralPath $scratch -Recurse -Force }
