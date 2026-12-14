#Requires -Version 7.4
[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [ValidateSet('frontend', 'backend')]
    [string] $Application,

    [Parameter(Mandatory)]
    [int] $PipelineId,

    [Parameter(Mandatory)]
    [int] $BuildId,

    [Parameter(Mandatory)]
    [ValidatePattern('^[0-9a-f]{40}$')]
    [string] $Commit,

    [Parameter(Mandatory)]
    [string] $BuildMetadataPath,

    [Parameter(Mandatory)]
    [string] $PackageDirectory,

    [switch] $Dev
)

$ErrorActionPreference = 'Stop'
$build = Get-Content -LiteralPath $BuildMetadataPath -Raw | ConvertFrom-Json -AsHashtable -NoEnumerate
if ($build -isnot [System.Collections.IDictionary] -or
    $build.id -isnot [long] -or
    $build.definition -isnot [System.Collections.IDictionary] -or
    $build.definition.id -isnot [long] -or
    $build.sourceVersion -isnot [string] -or
    $build.status -isnot [string] -or $build.result -isnot [string] -or
    $build.sourceBranch -isnot [string]) {
    throw 'Build metadata has an invalid shape or field type.'
}
if ($build.id -cne $BuildId -or $build.definition.id -cne $PipelineId -or
    $build.sourceVersion -ine $Commit) {
    throw 'Build metadata does not match the selected pipeline, build, and commit.'
}
if ($build.status -cne 'completed' -or $build.result -cne 'succeeded' -or
    $build.sourceBranch -cne 'refs/heads/main') {
    throw 'Promotion requires a successful, completed main build.'
}
if ($Dev -and ($build.repository -isnot [System.Collections.IDictionary] -or
    $build.repository.type -cne 'GitHub' -or
    $build.repository.id -ine "TeplrGuy/contoso-university-$Application")) {
    throw 'Dev candidate build does not belong to the authorized GitHub repository.'
}

$manifest = Get-Content -LiteralPath (Join-Path $PackageDirectory 'manifest.json') -Raw |
    ConvertFrom-Json -AsHashtable -NoEnumerate
if ($manifest -isnot [System.Collections.IDictionary]) {
    throw 'Package manifest must be a JSON object.'
}
$archiveName = "$($Application.ToLowerInvariant())-$BuildId.zip"
if ($manifest.application -isnot [string] -or $manifest.application -ine $Application -or
    $manifest.buildId -isnot [string] -or $manifest.buildId -cne "$BuildId" -or
    $manifest.sourceVersion -isnot [string] -or $manifest.sourceVersion -ine $Commit -or
    $manifest.archive -isnot [string] -or $manifest.archive -cne $archiveName) {
    throw 'Package manifest does not match the selected application, build, commit, and archive.'
}
if ($manifest.releaseEligible -isnot [bool] -or -not $manifest.releaseEligible) {
    throw 'Package is not marked release eligible.'
}

$archivePath = Join-Path $PackageDirectory $archiveName
$digest = (Get-FileHash -LiteralPath $archivePath -Algorithm SHA256).Hash
if ($manifest.sha256 -isnot [string] -or $manifest.sha256 -ine $digest) {
    throw 'Package SHA-256 does not match the manifest.'
}
if ($Dev -and $Application -eq 'backend') {
    if ($manifest.allowedEnvironment -cne 'Dev' -or
        $manifest.productionEligible -isnot [bool] -or $manifest.productionEligible -or
        $manifest.repository -cne 'TeplrGuy/contoso-university-backend' -or
        $manifest.sourceBranch -cne 'refs/heads/main') {
        throw 'Backend candidate is not an explicit protected-main Dev-only release.'
    }
    $paths = @('database/001-dev-baseline.sql', 'database/002-dev-synthetic-records.sql',
        'database/003-dev-runtime-access.sql')
    if ($manifest.schemaScripts -isnot [array] -or $manifest.schemaScripts.Count -ne $paths.Count) {
        throw 'Backend candidate must contain exactly the three reviewed schema script hashes.'
    }
    foreach ($path in $paths) {
        $entries = @($manifest.schemaScripts | Where-Object { $_.path -ceq $path })
        if ($entries.Count -ne 1 -or $entries[0].sha256 -isnot [string] -or
            $entries[0].sha256 -cnotmatch '^[0-9a-f]{64}$') {
            throw 'Backend schema manifest contains missing, duplicate or invalid entries.'
        }
        $file = Get-Item -LiteralPath (Join-Path $PackageDirectory $path)
        if ($file.PSIsContainer -or $file.LinkType -or
            (Get-FileHash -LiteralPath $file.FullName -Algorithm SHA256).Hash -ine $entries[0].sha256) {
            throw 'Backend schema script does not match its immutable manifest hash.'
        }
    }
}

[pscustomobject]@{
    application = $Application.ToLowerInvariant()
    pipelineId = $PipelineId
    buildId = $BuildId
    sourceVersion = $Commit.ToLowerInvariant()
    archive = $archiveName
    sha256 = $digest.ToLowerInvariant()
}
