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
    [string] $PackageDirectory
)

$ErrorActionPreference = 'Stop'
$build = Get-Content -LiteralPath $BuildMetadataPath -Raw | ConvertFrom-Json -AsHashtable
if ($build.id -cne $BuildId -or $build.definition.id -cne $PipelineId -or
    $build.sourceVersion -ine $Commit) {
    throw 'Build metadata does not match the selected pipeline, build, and commit.'
}
if ($build.status -cne 'completed' -or $build.result -cne 'succeeded' -or
    $build.sourceBranch -cne 'refs/heads/main') {
    throw 'Promotion requires a successful, completed main build.'
}

$manifest = Get-Content -LiteralPath (Join-Path $PackageDirectory 'manifest.json') -Raw |
    ConvertFrom-Json -AsHashtable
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

[pscustomobject]@{
    application = $Application.ToLowerInvariant()
    pipelineId = $PipelineId
    buildId = $BuildId
    sourceVersion = $Commit.ToLowerInvariant()
    archive = $archiveName
    sha256 = $digest.ToLowerInvariant()
}
