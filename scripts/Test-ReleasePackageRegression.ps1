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

    $preflight = Join-Path $PSScriptRoot 'Invoke-ReleasePackagePreflight.ps1'
    $projectId = [guid]'cc42152b-659c-4559-abc5-0da15b8e02fd'
    $preflightParameters = @{
        Application = 'frontend'
        PipelineId = 2
        BuildId = 42
        CollectionUri = [uri]'https://dev.azure.com/contoso-uni'
        ProjectId = $projectId
        AccessToken = 'test-token'
        PackageDirectory = $scratch
    }
    $global:requestedMetadataUri = $null
    function Invoke-RestMethod {
        param(
            [uri] $Uri,
            [string] $Method,
            [hashtable] $Headers
        )

        $global:requestedMetadataUri = $Uri.AbsoluteUri
        [pscustomobject]@{
            id = [long]42
            definition = [pscustomobject]@{ id = [long]2 }
            sourceVersion = $commit
            status = 'completed'
            result = 'succeeded'
            sourceBranch = 'refs/heads/main'
        }
    }
    try {
        $preflightResult = & $preflight @preflightParameters
        $expectedMetadataUri = "https://dev.azure.com/contoso-uni/$projectId/_apis/build/builds/42?api-version=7.1"
        if ($global:requestedMetadataUri -cne $expectedMetadataUri) {
            throw "Preflight requested unexpected build metadata URI '$global:requestedMetadataUri'."
        }
        if ($preflightResult.buildId -ne 42 -or $preflightResult.sourceVersion -cne $commit) {
            throw 'Preflight did not verify and return the expected package provenance.'
        }
    }
    finally {
        Remove-Item Function:\Invoke-RestMethod -ErrorAction SilentlyContinue
        Remove-Variable requestedMetadataUri -Scope Global -ErrorAction SilentlyContinue
    }

    function Assert-Rejected([string] $ExpectedMessage, [string] $Fixture = $ExpectedMessage) {
        try {
            $null = & $verifier @parameters
        }
        catch {
            if ($_.Exception.Message -cne $ExpectedMessage) {
                throw "Fixture '$Fixture' failed unexpectedly: $($_.Exception.Message)"
            }
            return
        }
        throw "Verifier accepted fixture '$Fixture'."
    }

    foreach ($field in @('id', 'sourceVersion', 'status', 'result', 'sourceBranch')) {
        $original = $build[$field]
        $build[$field] = @()
        $build | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $metadataPath
        Assert-Rejected 'Build metadata has an invalid shape or field type.'
        $build[$field] = $original
    }
    $build.definition.id = @()
    $build | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $metadataPath
    Assert-Rejected 'Build metadata has an invalid shape or field type.'
    $build.definition.id = 2
    $build.definition = @(@{ id = 2 })
    $build | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $metadataPath
    Assert-Rejected 'Build metadata has an invalid shape or field type.'
    $build.definition = @{ id = 2 }
    $build.id = '42'
    $build | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $metadataPath
    Assert-Rejected 'Build metadata has an invalid shape or field type.'
    $build.id = 42
    ConvertTo-Json -InputObject @($build) -Depth 5 | Set-Content -LiteralPath $metadataPath
    Assert-Rejected 'Build metadata has an invalid shape or field type.'
    $build | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $metadataPath
    ConvertTo-Json -InputObject @($manifest) -Depth 5 | Set-Content -LiteralPath $manifestPath
    Assert-Rejected 'Package manifest must be a JSON object.'
    $manifest | ConvertTo-Json | Set-Content -LiteralPath $manifestPath

    $build.sourceBranch = 'refs/pull/2/merge'
    $build | ConvertTo-Json | Set-Content -LiteralPath $metadataPath
    Assert-Rejected 'Promotion requires a successful, completed main build.'
    $build.sourceBranch = 'refs/heads/main'
    $build.definition.id = 3
    $build | ConvertTo-Json | Set-Content -LiteralPath $metadataPath
    Assert-Rejected 'Build metadata does not match the selected pipeline, build, and commit.'
    $build.definition.id = 2
    $build | ConvertTo-Json | Set-Content -LiteralPath $metadataPath

    foreach ($fixture in @(
        @{ field = 'id'; value = 43 }
        @{ field = 'sourceVersion'; value = ('b' * 40) }
    )) {
        $original = $build[$fixture.field]
        $build[$fixture.field] = $fixture.value
        $build | ConvertTo-Json | Set-Content -LiteralPath $metadataPath
        Assert-Rejected 'Build metadata does not match the selected pipeline, build, and commit.' "build $($fixture.field)"
        $build[$fixture.field] = $original
    }
    foreach ($fixture in @(
        @{ field = 'status'; value = 'inProgress' }
        @{ field = 'result'; value = 'failed' }
        @{ field = 'result'; value = 'partiallySucceeded' }
    )) {
        $original = $build[$fixture.field]
        $build[$fixture.field] = $fixture.value
        $build | ConvertTo-Json | Set-Content -LiteralPath $metadataPath
        Assert-Rejected 'Promotion requires a successful, completed main build.' "build $($fixture.field)=$($fixture.value)"
        $build[$fixture.field] = $original
    }
    $build | ConvertTo-Json | Set-Content -LiteralPath $metadataPath

    $manifest.sourceVersion = 'b' * 40
    $manifest | ConvertTo-Json | Set-Content -LiteralPath $manifestPath
    Assert-Rejected 'Package manifest does not match the selected application, build, commit, and archive.'
    $manifest.sourceVersion = $commit

    foreach ($fixture in @(
        @{ field = 'application'; value = 'backend' }
        @{ field = 'buildId'; value = '43' }
        @{ field = 'archive'; value = 'frontend-43.zip' }
    )) {
        $original = $manifest[$fixture.field]
        $manifest[$fixture.field] = $fixture.value
        $manifest | ConvertTo-Json | Set-Content -LiteralPath $manifestPath
        Assert-Rejected 'Package manifest does not match the selected application, build, commit, and archive.' "manifest $($fixture.field)"
        $manifest[$fixture.field] = $original
    }
    foreach ($field in @('application', 'buildId', 'sourceVersion', 'archive')) {
        $original = $manifest[$field]
        foreach ($invalid in @(@{ value = @() }, @{ value = @($original) }, @{ value = $null })) {
            $manifest[$field] = $invalid.value
            $manifest | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $manifestPath
            Assert-Rejected 'Package manifest does not match the selected application, build, commit, and archive.' "non-string manifest $field"
        }
        $manifest[$field] = $original
    }
    foreach ($invalid in @(
        @{ value = 'not-a-sha256' }
        @{ value = ('0' * 64) }
        @{ value = @() }
        @{ value = @($digest) }
        @{ value = 123 }
        @{ value = $null }
    )) {
        $manifest.sha256 = $invalid.value
        $manifest | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $manifestPath
        Assert-Rejected 'Package SHA-256 does not match the manifest.' 'invalid manifest sha256'
    }
    $manifest.sha256 = $digest

    foreach ($eligibility in @($false, 'true')) {
        $manifest.releaseEligible = $eligibility
        $manifest | ConvertTo-Json | Set-Content -LiteralPath $manifestPath
        Assert-Rejected 'Package is not marked release eligible.'
    }
    $manifest.releaseEligible = $true
    $manifest | ConvertTo-Json | Set-Content -LiteralPath $manifestPath
    Add-Content -LiteralPath $archivePath -Value 'tampered bytes'
    Assert-Rejected 'Package SHA-256 does not match the manifest.'

    $preflightParameters.PipelineId = 3
    try {
        & $preflight @preflightParameters
        throw 'Preflight accepted a mismatched application pipeline.'
    }
    catch {
        if ($_.Exception.Message -cne "Application 'frontend' must use pipeline definition 2.") {
            throw
        }
    }

    $preflightParameters.PipelineId = 2
    $preflightParameters.BuildId = 0
    try {
        & $preflight @preflightParameters
        throw 'Preflight accepted a non-positive build ID.'
    }
    catch {
        if ($_.Exception.Message -cne 'BuildId must be a positive Azure Pipelines build ID.') {
            throw
        }
    }

    $preflightParameters.BuildId = 42
    $preflightParameters.CollectionUri = [uri]'http://dev.azure.com/contoso-uni'
    try {
        & $preflight @preflightParameters
        throw 'Preflight accepted a non-HTTPS collection URI.'
    }
    catch {
        if ($_.Exception.Message -cne 'Azure DevOps collection URI must be an absolute HTTPS URI.') {
            throw
        }
    }

    Write-Output 'Release package regression passed: package provenance, eligibility, SHA-256 integrity, application-to-pipeline mapping, positive build IDs, and HTTPS metadata access.'
}
finally {
    Remove-Item -LiteralPath $archivePath, $manifestPath, $metadataPath -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $scratch
}
