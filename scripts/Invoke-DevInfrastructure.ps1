#Requires -Version 7.4
[CmdletBinding()]
param([switch] $WhatIfOnly)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
if ($env:BUILD_SOURCEBRANCH -cne 'refs/heads/main' -or
    $env:SYSTEM_DEFINITIONID -cne '7' -or $env:BUILD_BUILDID -notmatch '^[1-9][0-9]*$') {
    throw 'Dev infrastructure requires protected main in release definition 7.'
}
$account = az account show --output json | ConvertFrom-Json
if ($LASTEXITCODE -ne 0 -or
    $account.id -ne 'b6f10878-9f8a-4b3f-8bc5-3464cdd79c77' -or
    $account.tenantId -ne '16b3c013-d300-468d-ac64-7eda0820b6d3') {
    throw 'Unexpected Azure deployment target.'
}
$template = Join-Path $PSScriptRoot '..\infra\dev.bicep'
$parameters = Join-Path $PSScriptRoot '..\infra\dev.bicepparam'
$arguments = @('--name', "contoso-university-dev-$env:BUILD_BUILDID",
    '--resource-group', 'rg-contoso-university-dev-wus2',
    '--template-file', $template, '--parameters', $parameters,
    '--only-show-errors', '--output', 'json')
az deployment group validate @arguments | Out-Null
if ($LASTEXITCODE -ne 0) { throw 'Dev ARM provider validation failed.' }
az deployment group what-if @arguments --no-pretty-print --result-format ResourceIdOnly
if ($LASTEXITCODE -ne 0) { throw 'Dev infrastructure what-if failed; no apply attempted.' }
if (-not $WhatIfOnly) {
    $deployment = az deployment group create @arguments | ConvertFrom-Json
    if ($LASTEXITCODE -ne 0 -or $deployment.properties.provisioningState -cne 'Succeeded') {
        throw 'Dev infrastructure deployment did not succeed.'
    }
    Write-Output "Dev infrastructure provisioned in deployment $($deployment.name). Application acceptance remains separate."
}
