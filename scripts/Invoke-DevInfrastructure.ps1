#Requires -Version 7.4
[CmdletBinding()]
param([switch] $WhatIfOnly)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$subscription = 'b6f10878-9f8a-4b3f-8bc5-3464cdd79c77'
$tenant = '16b3c013-d300-468d-ac64-7eda0820b6d3'
$group = 'rg-contoso-university-dev-wus3'
$identityName = 'id-contoso-university-dev-release'
$identityId = "/subscriptions/$subscription/resourceGroups/$group/providers/Microsoft.ManagedIdentity/userAssignedIdentities/$identityName"
if ($env:BUILD_SOURCEBRANCH -cne 'refs/heads/main' -or
    $env:SYSTEM_DEFINITIONID -cne '7' -or $env:BUILD_BUILDID -notmatch '^[1-9][0-9]*$') {
    throw 'Dev infrastructure requires protected main in release definition 7.'
}
$account = az account show --output json | ConvertFrom-Json
if ($LASTEXITCODE -ne 0 -or
    $account.id -ine $subscription -or $account.tenantId -ine $tenant -or
    $account.environmentName -cne 'AzureCloud' -or $account.user.type -cne 'servicePrincipal') {
    throw 'Unexpected Azure deployment target.'
}
$identity = az identity show --subscription $subscription --resource-group $group --name $identityName `
    --only-show-errors --output json | ConvertFrom-Json
$principalId = [guid]::Empty
if ($LASTEXITCODE -ne 0 -or $identity.id -ine $identityId -or
    $identity.type -ine 'Microsoft.ManagedIdentity/userAssignedIdentities' -or
    $identity.location -cne 'westus3' -or $identity.tenantId -ine $tenant -or
    $identity.clientId -ine $account.user.name -or
    -not [guid]::TryParse($identity.principalId, [ref]$principalId) -or $principalId -eq [guid]::Empty) {
    throw 'The Azure connection must use the West US 3 Dev release identity.'
}
$parameters = Join-Path $PSScriptRoot '..\infra\dev.bicepparam'
$arguments = @('--name', "contoso-university-dev-$env:BUILD_BUILDID",
    '--subscription', $subscription, '--resource-group', $group,
    '--parameters', $parameters,
    '--only-show-errors', '--output', 'json')
$previousPrincipalId = $env:CONTOSO_DEV_RELEASE_PRINCIPAL_ID
try {
    $env:CONTOSO_DEV_RELEASE_PRINCIPAL_ID = $principalId.ToString()
    az deployment group validate @arguments --validation-level Provider | Out-Null
    if ($LASTEXITCODE -ne 0) { throw 'Dev ARM provider validation failed; no apply attempted.' }
    az deployment group what-if @arguments --no-pretty-print --result-format ResourceIdOnly
    if ($LASTEXITCODE -ne 0) { throw 'Dev infrastructure what-if failed; no apply attempted.' }
    if (-not $WhatIfOnly) {
        $deployment = az deployment group create @arguments | ConvertFrom-Json
        if ($LASTEXITCODE -ne 0 -or $deployment.properties.provisioningState -cne 'Succeeded') {
            throw 'Dev infrastructure deployment did not succeed.'
        }
        Write-Output "Dev infrastructure provisioned in deployment $($deployment.name). Application acceptance remains separate."
    }
} finally {
    $env:CONTOSO_DEV_RELEASE_PRINCIPAL_ID = $previousPrincipalId
}
