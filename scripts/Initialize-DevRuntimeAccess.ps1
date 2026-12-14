#Requires -Version 7.4
<#
.SYNOPSIS
Reconcile only the three authorized Contoso University Dev runtime grants.
.DESCRIPTION
Run after review with an existing Azure CLI login as a separately authorized
bootstrap caller, NOT the release WIF identity. Select the authorized tenant and
subscription first. This script neither acquires credentials nor expands caller
permissions. It requires resource-scoped RBAC assignment rights and authority to
assign the existing API application role; it grants no Graph directory permissions.

All discovery and configuration checks precede writes. Pagination is rejected
before mutation rather than trusting an incomplete Graph assignment list.
Failures can leave already-verified grants in place: reconcile by rerunning, not
by blindly repeating a failed POST. No rollback deletes existing permissions.
Only the final object signifies overall verified success, not telemetry ingestion
or application acceptance. No remote error bodies are emitted.
.EXAMPLE
pwsh -File scripts\Initialize-DevRuntimeAccess.ps1
.LINK
https://learn.microsoft.com/graph/api/serviceprincipal-post-approleassignments
.LINK
https://learn.microsoft.com/cli/azure/role/assignment
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

function Stop-RuntimeAccess {
    param([string] $Message)
    $failure = [InvalidOperationException]::new($Message)
    $failure.Data['RuntimeAccessSafe'] = $true
    throw $failure
}

function Assert-RuntimeAccess {
    param([bool] $Condition, [string] $Message)
    if (-not $Condition) { Stop-RuntimeAccess $Message }
}

function Invoke-RuntimeAzureJson {
    param([string] $Operation, [string[]] $Arguments)
    # Native stderr can contain request bodies or credential-bearing diagnostics.
    $PSNativeCommandUseErrorActionPreference = $false
    try { $raw = & az @Arguments --only-show-errors --output json 2>$null }
    catch { Stop-RuntimeAccess "Azure CLI could not execute '$Operation'; remote details suppressed." }
    if ($LASTEXITCODE -ne 0) {
        Stop-RuntimeAccess "Azure CLI failed '$Operation' (exit $LASTEXITCODE); remote details suppressed. Verify bootstrap caller access before rerunning."
    }
    try {
        $data = ($raw -join "`n") | ConvertFrom-Json -AsHashtable -NoEnumerate
        if ($null -eq $data) { throw 'Empty JSON' }
        return ,$data
    }
    catch { Stop-RuntimeAccess "Azure CLI returned invalid JSON for '$Operation'; remote details suppressed." }
}

function Get-RuntimeGraph {
    param([string] $Path, [string] $Operation)
    Invoke-RuntimeAzureJson $Operation @('rest', '--method', 'GET', '--uri', "https://graph.microsoft.com/v1.0/$Path")
}

function Assert-RuntimeGuid {
    param($Value, [string] $Label)
    $parsed = [guid]::Empty
    Assert-RuntimeAccess ([guid]::TryParse([string]$Value, [ref]$parsed) -and $parsed -ne [guid]::Empty) "$Label is missing or invalid."
}

function Get-RuntimeResource {
    param([string] $Id, [string] $Type, [string] $Version)
    $resource = Invoke-RuntimeAzureJson "read ARM $Type" @(
        'rest', '--method', 'GET', '--uri', "https://management.azure.com${Id}?api-version=$Version",
        '--subscription', $subscriptionId
    )
    Assert-RuntimeAccess ($resource.id -eq $Id -and $resource.type -eq $Type) "ARM resource identity/type mismatch for $Type."
    return $resource
}

function Get-RuntimeMetricAssignments {
    param([string] $PrincipalId)
    $assignments = Invoke-RuntimeAzureJson 'list exact-scope telemetry RBAC' @(
        'role', 'assignment', 'list', '--scope', $insightsId, '--subscription', $subscriptionId,
        '--fill-principal-name', 'false', '--fill-role-definition-name', 'false'
    )
    Assert-RuntimeAccess ($assignments -is [array]) 'Telemetry RBAC response is not a complete assignment array.'
    $matches = @($assignments | Where-Object {
        $_.principalId -eq $PrincipalId -and $_.scope -eq $insightsId -and $_.roleDefinitionId -eq $roleDefinitionId
    })
    Assert-RuntimeAccess ($matches.Count -le 1) 'Duplicate exact telemetry assignments require reconciliation.'
    foreach ($assignment in $matches) {
        Assert-RuntimeAccess ($assignment.principalType -eq 'ServicePrincipal' -and
            $assignment.id -like "$insightsId/providers/Microsoft.Authorization/roleAssignments/*") 'Exact telemetry assignment identity/type mismatch.'
    }
    return ,$matches
}

function Get-RuntimeApiAssignments {
    $page = Get-RuntimeGraph "servicePrincipals/$frontendPrincipalId/appRoleAssignments" 'list frontend API role assignments'
    Assert-RuntimeAccess ($page -is [System.Collections.IDictionary] -and $page.Contains('value') -and
        $page.value -is [array]) 'Graph assignment response is not a complete collection.'
    Assert-RuntimeAccess (-not $page['@odata.nextLink']) 'Graph assignment pagination detected; no incomplete-list reconciliation is permitted.'
    $matches = @($page.value | Where-Object {
        $_.principalId -eq $frontendPrincipalId -and $_.resourceId -eq $apiPrincipalId -and $_.appRoleId -eq $apiRoleId
    })
    Assert-RuntimeAccess ($matches.Count -le 1) 'Duplicate exact API role assignments require reconciliation.'
    foreach ($assignment in $matches) {
        Assert-RuntimeAccess ($assignment.id -is [string] -and [regex]::IsMatch($assignment.id, '^[A-Za-z0-9_-]+$')) 'API role assignment ID is missing or invalid.'
    }
    return ,$matches
}

$tenantId = '16b3c013-d300-468d-ac64-7eda0820b6d3'
$subscriptionId = 'b6f10878-9f8a-4b3f-8bc5-3464cdd79c77'
$resourceGroupId = "/subscriptions/$subscriptionId/resourceGroups/rg-contoso-university-dev-wus3"
$frontendId = "$resourceGroupId/providers/Microsoft.Web/sites/app-contoso-university-web-dev-wus3"
$identityId = "$resourceGroupId/providers/Microsoft.ManagedIdentity/userAssignedIdentities/id-contoso-university-api-dev"
$insightsId = "$resourceGroupId/providers/Microsoft.Insights/components/appi-contoso-university-dev-wus3"
$metricsRoleId = '3913510d-42f4-4e42-8a64-420c390055eb'
$roleDefinitionId = "/subscriptions/$subscriptionId/providers/Microsoft.Authorization/roleDefinitions/$metricsRoleId"
$apiPrincipalId = '7bce2f8c-fcfe-44aa-9c2a-17d17207c7db'
$apiAppId = 'db36f240-838a-4ef2-839a-ed3fb19eab0e'
$apiRoleId = 'c78b4dab-deb5-4323-9bc5-1c9254ce0859'
$stage = 'validate caller and resource identities'

try {
    $account = Invoke-RuntimeAzureJson 'read selected Azure account' @('account', 'show')
    Assert-RuntimeAccess ($account.tenantId -eq $tenantId -and $account.id -eq $subscriptionId -and
        $account.environmentName -eq 'AzureCloud') 'Select the authorized AzureCloud Dev tenant/subscription first.'
    $organization = Get-RuntimeGraph 'organization?$select=id' 'verify Graph tenant'
    Assert-RuntimeAccess ($organization.value -is [array] -and $organization.value.Count -eq 1 -and
        $organization.value[0].id -eq $tenantId -and -not $organization['@odata.nextLink']) 'Graph tenant mismatch or ambiguous organization response.'

    $frontend = Get-RuntimeResource $frontendId 'Microsoft.Web/sites' '2023-12-01'
    $identity = Get-RuntimeResource $identityId 'Microsoft.ManagedIdentity/userAssignedIdentities' '2023-01-31'
    $null = Get-RuntimeResource $insightsId 'Microsoft.Insights/components' '2020-02-02'
    Assert-RuntimeAccess ($frontend.identity.tenantId -eq $tenantId -and
        'SystemAssigned' -in @($frontend.identity.type -split ',\s*')) 'Frontend must have a system-assigned identity in the authorized tenant.'
    Assert-RuntimeAccess ($identity.properties.tenantId -eq $tenantId) 'API managed identity tenant mismatch.'
    $frontendPrincipalId = [string]$frontend.identity.principalId
    $managedPrincipalId = [string]$identity.properties.principalId
    Assert-RuntimeGuid $frontendPrincipalId 'Frontend principal ID'
    Assert-RuntimeGuid $managedPrincipalId 'API managed principal ID'
    Assert-RuntimeGuid $identity.properties.clientId 'API managed identity client ID'
    Assert-RuntimeAccess ($frontendPrincipalId -ne $managedPrincipalId -and
        $apiPrincipalId -notin @($frontendPrincipalId, $managedPrincipalId)) 'Runtime and API resource principals must be distinct.'

    $stage = 'validate Graph service principals and API role contract'
    $frontendSp = Get-RuntimeGraph "servicePrincipals/${frontendPrincipalId}?`$select=id,appId,servicePrincipalType,accountEnabled" 'verify frontend managed service principal'
    $managedSp = Get-RuntimeGraph "servicePrincipals/${managedPrincipalId}?`$select=id,appId,servicePrincipalType,accountEnabled" 'verify API managed service principal'
    foreach ($pair in @(@($frontendSp, $frontendPrincipalId), @($managedSp, $managedPrincipalId))) {
        Assert-RuntimeAccess ($pair[0].id -eq $pair[1] -and $pair[0].servicePrincipalType -eq 'ManagedIdentity' -and
            $pair[0].accountEnabled -eq $true) 'Runtime Graph service principal identity/type/enabled mismatch.'
    }
    Assert-RuntimeGuid $frontendSp.appId 'Frontend managed identity client ID'
    Assert-RuntimeAccess ($managedSp.appId -eq $identity.properties.clientId) 'API UAMI Graph application ID mismatch.'
    $api = Get-RuntimeGraph "servicePrincipals/${apiPrincipalId}?`$select=id,appId,appOwnerOrganizationId,servicePrincipalType,accountEnabled,appRoleAssignmentRequired,appRoles" 'verify API resource service principal'
    Assert-RuntimeAccess ($api.id -eq $apiPrincipalId -and $api.appId -eq $apiAppId -and
        $api.appOwnerOrganizationId -eq $tenantId -and $api.servicePrincipalType -eq 'Application' -and
        $api.accountEnabled -eq $true -and $api.appRoleAssignmentRequired -eq $true) 'API identity, tenant, type, enabled state or assignmentRequired mismatch.'
    $roles = @($api.appRoles | Where-Object { $_.id -eq $apiRoleId -or $_.value -eq 'University.Read' })
    Assert-RuntimeAccess ($roles.Count -eq 1 -and $roles[0].id -eq $apiRoleId -and
        $roles[0].value -eq 'University.Read' -and $roles[0].isEnabled -eq $true -and
        @($roles[0].allowedMemberTypes).Count -eq 1 -and
        $roles[0].allowedMemberTypes[0] -eq 'Application') 'API University.Read role must match the enabled Application-only contract.'

    $stage = 'discover all exact grants before writes'
    $frontendMetrics = Get-RuntimeMetricAssignments $frontendPrincipalId
    $managedMetrics = Get-RuntimeMetricAssignments $managedPrincipalId
    $apiAssignments = Get-RuntimeApiAssignments
    $created = [Collections.Generic.List[string]]::new()
    foreach ($grant in @(
        @{ PrincipalId = $frontendPrincipalId; Existing = $frontendMetrics; Label = 'FrontendTelemetry' },
        @{ PrincipalId = $managedPrincipalId; Existing = $managedMetrics; Label = 'ApiTelemetry' }
    )) {
        $stage = "reconcile $($grant.Label)"
        if ($grant.Existing.Count -eq 0) {
            $null = Invoke-RuntimeAzureJson "create $($grant.Label) exact-scope RBAC" @(
                'role', 'assignment', 'create', '--assignee-object-id', $grant.PrincipalId,
                '--assignee-principal-type', 'ServicePrincipal', '--role', $metricsRoleId,
                '--scope', $insightsId, '--subscription', $subscriptionId
            )
            $created.Add($grant.Label)
        }
        $verified = Get-RuntimeMetricAssignments $grant.PrincipalId
        Assert-RuntimeAccess ($verified.Count -eq 1) "$($grant.Label) exact-scope RBAC failed readback verification."
    }
    $stage = 'reconcile frontend University.Read assignment'
    if ($apiAssignments.Count -eq 0) {
        $body = @{ principalId = $frontendPrincipalId; resourceId = $apiPrincipalId; appRoleId = $apiRoleId } | ConvertTo-Json -Compress
        $null = Invoke-RuntimeAzureJson 'create frontend University.Read assignment' @(
            'rest', '--method', 'POST', '--uri', "https://graph.microsoft.com/v1.0/servicePrincipals/$frontendPrincipalId/appRoleAssignments",
            '--headers', 'Content-Type=application/json', '--body', $body
        )
        $created.Add('FrontendApiRead')
    }

    $stage = 'verify aggregate runtime grants'
    $frontendMetrics = Get-RuntimeMetricAssignments $frontendPrincipalId
    $managedMetrics = Get-RuntimeMetricAssignments $managedPrincipalId
    $apiAssignments = Get-RuntimeApiAssignments
    Assert-RuntimeAccess ($frontendMetrics.Count -eq 1 -and $managedMetrics.Count -eq 1 -and
        $apiAssignments.Count -eq 1) 'Aggregate runtime grant readback failed; no overall success.'
    [pscustomobject]@{
        Status = 'Verified'
        TenantId = $tenantId
        SubscriptionId = $subscriptionId
        ApplicationInsightsScope = $insightsId
        MetricsRoleId = $metricsRoleId
        FrontendPrincipalId = $frontendPrincipalId
        FrontendClientId = $frontendSp.appId
        ApiManagedPrincipalId = $managedPrincipalId
        ApiResourcePrincipalId = $apiPrincipalId
        ApiApplicationId = $apiAppId
        ApiRoleId = $apiRoleId
        FrontendMetricsAssignmentId = $frontendMetrics[0].id
        ApiMetricsAssignmentId = $managedMetrics[0].id
        FrontendApiAssignmentId = $apiAssignments[0].id
        Created = $created.ToArray()
    }
}
catch {
    $detail = if ($_.Exception.Data['RuntimeAccessSafe']) { $_.Exception.Message } else { 'Unexpected response or execution failure; remote details suppressed.' }
    throw [InvalidOperationException]::new("Dev runtime access failed at '$stage': $detail Already-applied grants may remain; no overall verified success. Reconcile with a rerun after resolving the failure.")
}
