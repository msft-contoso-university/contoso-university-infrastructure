param(
    [string] $SubscriptionId = 'b6f10878-9f8a-4b3f-8bc5-3464cdd79c77',
    [string] $TenantId = '16b3c013-d300-468d-ac64-7eda0820b6d3',
    [ValidateSet('rg-contoso-university-dev-wus3')]
    [string] $ResourceGroup = 'rg-contoso-university-dev-wus3',
    [string] $Organization = 'https://dev.azure.com/contoso-uni',
    [string] $Project = 'Contoso University',
    [ValidateSet('Contoso University Dev Azure West US 3')]
    [string] $ConnectionName = 'Contoso University Dev Azure West US 3'
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

function Invoke-AzJson {
    param([Parameter(ValueFromRemainingArguments)][string[]] $Arguments)
    $result = & az @Arguments --only-show-errors --output json
    if ($LASTEXITCODE -ne 0) {
        throw "Azure CLI operation failed: $($Arguments[0..1] -join ' ')"
    }
    if ($result) { $result | ConvertFrom-Json }
}

$account = Invoke-AzJson @('account', 'show', '--subscription', $SubscriptionId)
if ($account.tenantId -ne $TenantId -or $account.id -ne $SubscriptionId) {
    throw 'Signed-in Azure context does not match the authorized Dev target.'
}
$group = Invoke-AzJson @('group', 'create', '--subscription', $SubscriptionId,
    '--name', $ResourceGroup, '--location', 'westus3',
    '--tags', 'application=Contoso University', 'environment=dev', 'managedBy=platform-engineering')
$identityName = 'id-contoso-university-dev-release'
$identity = Invoke-AzJson @('identity', 'create', '--subscription', $SubscriptionId,
    '--resource-group', $ResourceGroup, '--name', $identityName, '--location', 'westus3')
$projectInfo = Invoke-AzJson @('devops', 'project', 'show', '--organization', $Organization, '--project', $Project)
$connections = @(Invoke-AzJson @('devops', 'service-endpoint', 'list',
    '--organization', $Organization, '--project', $Project) |
    Where-Object name -eq $ConnectionName)
if ($connections.Count -gt 1) { throw 'Duplicate Dev Azure service connections require reconciliation.' }

if ($connections.Count -eq 0) {
    $configuration = @{
        name = $ConnectionName
        type = 'AzureRM'
        url = 'https://management.azure.com/'
        data = @{
            subscriptionId = $SubscriptionId
            subscriptionName = $account.name
            resourceGroupName = $ResourceGroup
            scopeLevel = 'Subscription'
            environment = 'AzureCloud'
            creationMode = 'Manual'
        }
        authorization = @{
            scheme = 'WorkloadIdentityFederation'
            parameters = @{ tenantid = $TenantId; serviceprincipalid = $identity.clientId }
        }
        isShared = $false
        isReady = $true
        serviceEndpointProjectReferences = @(@{
            projectReference = @{ id = $projectInfo.id; name = $Project }
            name = $ConnectionName
        })
    }
    $file = Join-Path ([IO.Path]::GetTempPath()) "contoso-endpoint-$([guid]::NewGuid()).json"
    try {
        $configuration | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $file
        $endpoint = Invoke-AzJson @('devops', 'service-endpoint', 'create',
            '--organization', $Organization, '--project', $Project,
            '--service-endpoint-configuration', $file)
    } finally {
        Remove-Item -LiteralPath $file
    }
} else {
    $endpoint = $connections[0]
}
if ($endpoint.authorization.scheme -ne 'WorkloadIdentityFederation' -or
    $endpoint.authorization.parameters.serviceprincipalid -ne $identity.clientId) {
    throw 'Existing service connection is not bound to the intended Dev federated identity.'
}
$issuer = $endpoint.authorization.parameters.workloadIdentityFederationIssuer
$subject = $endpoint.authorization.parameters.workloadIdentityFederationSubject
if (-not $issuer -or -not $subject) { throw 'Azure DevOps did not return federation issuer and subject.' }
$null = Invoke-AzJson @('identity', 'federated-credential', 'create',
    '--subscription', $SubscriptionId, '--resource-group', $ResourceGroup,
    '--identity-name', $identityName, '--name', 'azure-pipelines-dev',
    '--issuer', $issuer, '--subject', $subject, '--audiences', 'api://AzureADTokenExchange')
$assignments = @(Invoke-AzJson @('role', 'assignment', 'list',
    '--subscription', $SubscriptionId, '--scope', $group.id,
    '--assignee', $identity.principalId) |
    Where-Object { $_.scope -ieq $group.id -and $_.roleDefinitionName -eq 'Contributor' })
if ($assignments.Count -eq 0) {
    $null = Invoke-AzJson @('role', 'assignment', 'create', '--subscription', $SubscriptionId,
        '--scope', $group.id, '--role', 'Contributor', '--assignee-object-id', $identity.principalId,
        '--assignee-principal-type', 'ServicePrincipal')
}
[pscustomobject]@{
    ResourceGroupId = $group.id
    IdentityId = $identity.id
    ClientId = $identity.clientId
    PrincipalId = $identity.principalId
    ConnectionId = $endpoint.id
    ConnectionName = $ConnectionName
    Issuer = $issuer
    Subject = $subject
    RoleScope = $group.id
}
