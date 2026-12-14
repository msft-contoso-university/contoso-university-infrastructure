#requires -Version 7.4
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$subject = Join-Path $PSScriptRoot '../scripts/Invoke-DevInfrastructure.ps1'
$parameters = Join-Path $PSScriptRoot '../infra/dev.bicepparam'
$names = 'BUILD_SOURCEBRANCH', 'SYSTEM_DEFINITIONID', 'BUILD_BUILDID', 'CONTOSO_DEV_RELEASE_PRINCIPAL_ID'
$saved = @{}
foreach ($name in $names) { $saved[$name] = [Environment]::GetEnvironmentVariable($name) }
$callerExitCode = Get-Variable -Name LASTEXITCODE -Scope Global -ErrorAction Ignore
if ($null -ne $callerExitCode) { $savedExitCode = $callerExitCode.Value }

function Assert-ProvisionTest {
    param([bool] $Condition, [string] $Message)
    if (-not $Condition) { throw "ASSERTION FAILED: $Message" }
}

$devFixture = @{
    Group = 'rg-contoso-university-dev-wus3'
    Subscription = 'b6f10878-9f8a-4b3f-8bc5-3464cdd79c77'
    Tenant = '16b3c013-d300-468d-ac64-7eda0820b6d3'
    PrincipalId = '66666666-6666-4666-8666-666666666666'
    ClientId = '99999999-9999-4999-8999-999999999999'
    DeploymentCalls = [Collections.Generic.List[string]]::new()
    Failure = ''
}

function az {
    $t = $devFixture
    $global:LASTEXITCODE = 0
    switch ($args[0..1] -join ' ') {
        'account show' {
            return (@{ id = $t.Subscription; tenantId = $t.Tenant; environmentName = 'AzureCloud'
                user = @{ type = 'servicePrincipal'; name = $t.ClientId } } | ConvertTo-Json)
        }
        'identity show' {
            $expected = "identity show --subscription $($t.Subscription) --resource-group $($t.Group) --name id-contoso-university-dev-release --only-show-errors --output json"
            Assert-ProvisionTest (($args -join ' ') -ceq $expected) 'Read only the fixed new RG release UAMI'
            $group = if ($t.Failure -eq 'old-rg') { 'rg-contoso-university-dev-wus2' } else { $t.Group }
            $clientId = if ($t.Failure -eq 'wrong-client') { $t.PrincipalId } else { $t.ClientId }
            $principalId = if ($t.Failure -eq 'missing-principal') { '' } else { $t.PrincipalId }
            return (@{ id = "/subscriptions/$($t.Subscription)/resourceGroups/$group/providers/Microsoft.ManagedIdentity/userAssignedIdentities/id-contoso-university-dev-release"
                type = 'Microsoft.ManagedIdentity/userAssignedIdentities'; location = 'westus3'
                tenantId = $t.Tenant; clientId = $clientId; principalId = $principalId } | ConvertTo-Json)
        }
        'deployment group' {
            $operation = $args[2]
            Assert-ProvisionTest ($operation -in @('validate', 'what-if', 'create') -and
                $args[[array]::IndexOf($args, '--subscription') + 1] -ceq $t.Subscription -and
                $args[[array]::IndexOf($args, '--resource-group') + 1] -ceq $t.Group -and
                '--parameters' -in $args -and
                $args[[array]::IndexOf($args, '--parameters') + 1] -match '[/\\]infra[/\\]dev\.bicepparam$' -and
                '--template-file' -notin $args -and
                $env:CONTOSO_DEV_RELEASE_PRINCIPAL_ID -ceq $t.PrincipalId) 'Same exact target and live principal across operations'
            if ($operation -eq 'validate') {
                Assert-ProvisionTest ($args[-2] -ceq '--validation-level' -and $args[-1] -ceq 'Provider') 'Run the full ARM provider preflight'
            }
            $t.DeploymentCalls.Add($operation)
            if ($t.Failure -eq $operation) { $global:LASTEXITCODE = 1 }
            return '{"name":"test-deployment","properties":{"provisioningState":"Succeeded"}}'
        }
        default { throw 'Unexpected Azure CLI call' }
    }
}

try {
    $parameterText = Get-Content -Raw $parameters
    Assert-ProvisionTest ($parameterText -match '(?m)^param appServicePlanZoneRedundant = false\s*$') 'Dev App Service plan must be non-zone-redundant'
    Assert-ProvisionTest ($parameterText -match '(?m)^param sqlDatabaseZoneRedundant = false\s*$') 'Dev SQL database must be non-zone-redundant'

    $env:BUILD_SOURCEBRANCH = 'refs/heads/main'
    $env:SYSTEM_DEFINITIONID = '7'
    $env:BUILD_BUILDID = '42'
    $env:CONTOSO_DEV_RELEASE_PRINCIPAL_ID = 'stale-principal-input'
    $null = & $subject -WhatIfOnly
    Assert-ProvisionTest (($devFixture.DeploymentCalls -join ',') -ceq 'validate,what-if') 'Preview never applies'
    Assert-ProvisionTest ($env:CONTOSO_DEV_RELEASE_PRINCIPAL_ID -ceq 'stale-principal-input') 'Scoped principal override is restored'

    $devFixture.DeploymentCalls.Clear()
    $null = & $subject
    Assert-ProvisionTest (($devFixture.DeploymentCalls -join ',') -ceq 'validate,what-if,create') 'Apply runs only after both preflights'

    foreach ($case in 'old-rg', 'wrong-client', 'missing-principal', 'validate', 'what-if') {
        $devFixture.DeploymentCalls.Clear()
        $devFixture.Failure = $case
        $message = ''
        try { $null = & $subject } catch { $message = $_.Exception.Message }
        $expected = if ($case -in 'validate', 'what-if') { '*no apply attempted*' } else { '*must use the West US 3 Dev release identity*' }
        $operations = switch ($case) {
            'validate' { 'validate' }
            'what-if' { 'validate,what-if' }
            default { '' }
        }
        Assert-ProvisionTest ($message -like $expected -and ($devFixture.DeploymentCalls -join ',') -ceq $operations) "$case blocks apply"
        Assert-ProvisionTest ($env:CONTOSO_DEV_RELEASE_PRINCIPAL_ID -ceq 'stale-principal-input') "$case cannot leak scoped state"
    }
    Write-Output 'All 7 Dev infrastructure provisioning cases passed.'
} finally {
    foreach ($name in $names) { [Environment]::SetEnvironmentVariable($name, $saved[$name]) }
    if ($null -ne $callerExitCode) {
        $global:LASTEXITCODE = $savedExitCode
    } else {
        Remove-Variable -Name LASTEXITCODE -Scope Global -ErrorAction Ignore
    }
}
