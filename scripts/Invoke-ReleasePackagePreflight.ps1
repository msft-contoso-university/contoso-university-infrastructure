#Requires -Version 7.4
[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [ValidateSet('frontend', 'backend')]
    [string] $Application,

    [Parameter(Mandatory)]
    [int] $PipelineId,

    [Parameter(Mandatory)]
    [long] $BuildId,

    [Parameter(Mandatory)]
    [uri] $CollectionUri,

    [Parameter(Mandatory)]
    [guid] $ProjectId,

    [Parameter(Mandatory)]
    [string] $AccessToken,

    [Parameter(Mandatory)]
    [string] $PackageDirectory,

    [switch] $Dev
)

$ErrorActionPreference = 'Stop'

$expectedPipelineId = switch ($Application) {
    'frontend' { 2 }
    'backend' { 3 }
}
if ($PipelineId -ne $expectedPipelineId) {
    throw "Application '$Application' must use pipeline definition $expectedPipelineId."
}
if ($BuildId -lt 1) {
    throw 'BuildId must be a positive Azure Pipelines build ID.'
}
if ([string]::IsNullOrWhiteSpace($AccessToken)) {
    throw 'Azure DevOps access token is required to verify build provenance.'
}
if (-not $CollectionUri.IsAbsoluteUri -or $CollectionUri.Scheme -cne 'https') {
    throw 'Azure DevOps collection URI must be an absolute HTTPS URI.'
}

$collectionBase = $CollectionUri.AbsoluteUri.TrimEnd('/')
if ($Dev -and ($collectionBase -cne 'https://dev.azure.com/contoso-uni' -or
    $ProjectId -ne [guid]'cc42152b-659c-4559-abc5-0da15b8e02fd')) {
    throw 'Dev provenance verification requires the authorized Azure DevOps project.'
}
$metadataUri = "$collectionBase/$ProjectId/_apis/build/builds/${BuildId}?api-version=7.1"
$headers = @{
    Authorization = "Bearer $AccessToken"
    Accept = 'application/json'
}
$build = Invoke-RestMethod -Uri $metadataUri -Method Get -Headers $headers `
    -TimeoutSec 60 -MaximumRedirection 0 -Verbose:$false -Debug:$false
if ($build.id -isnot [long] -or $build.definition.id -isnot [long] -or
    $build.sourceVersion -isnot [string] -or $build.status -isnot [string] -or
    $build.result -isnot [string] -or $build.sourceBranch -isnot [string]) {
    throw 'Azure DevOps returned build metadata with an invalid shape or field type.'
}

$metadata = @{
    id = $build.id
    definition = @{ id = $build.definition.id }
    sourceVersion = $build.sourceVersion
    status = $build.status
    result = $build.result
    sourceBranch = $build.sourceBranch
}
if ($Dev) { $metadata.repository = $build.repository }
$metadataPath = Join-Path ([System.IO.Path]::GetTempPath()) "release-build-$BuildId-$([guid]::NewGuid()).json"
try {
    $metadata | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $metadataPath -Encoding utf8
    & (Join-Path $PSScriptRoot 'Test-ReleasePackage.ps1') `
        -Application $Application `
        -PipelineId $PipelineId `
        -BuildId $BuildId `
        -Commit $build.sourceVersion `
        -BuildMetadataPath $metadataPath `
        -PackageDirectory $PackageDirectory -Dev:$Dev
}
finally {
    Remove-Item -LiteralPath $metadataPath -ErrorAction SilentlyContinue
}
