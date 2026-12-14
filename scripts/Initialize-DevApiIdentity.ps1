#Requires -Version 7.4
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

function Invoke-AzureJson {
    param([Parameter(ValueFromRemainingArguments)][string[]] $Arguments)
    $result = & az @Arguments --only-show-errors --output json
    if ($LASTEXITCODE -ne 0) { throw "Azure CLI failed: $($Arguments[0..1] -join ' ')." }
    if ($result) { $result | ConvertFrom-Json }
}

$account = Invoke-AzureJson account show
if ($account.tenantId -ne '16b3c013-d300-468d-ac64-7eda0820b6d3' -or
    $account.id -ne 'b6f10878-9f8a-4b3f-8bc5-3464cdd79c77') {
    throw 'Select the authorized Contoso University Dev tenant/subscription first.'
}

$name = 'Contoso University Dev API'
$apps = @(Invoke-AzureJson ad app list --display-name $name)
if ($apps.Count -gt 1) { throw 'Duplicate Dev API registrations require reconciliation.' }
$roleId = 'c78b4dab-deb5-4323-9bc5-1c9254ce0859'
$scratch = [IO.Path]::GetTempFileName()
try {
    if ($apps.Count -eq 0) {
        $roles = @(@{
            id = $roleId
            allowedMemberTypes = @('Application')
            description = 'Read Contoso University synthetic Dev records.'
            displayName = 'University.Read'
            value = 'University.Read'
            isEnabled = $true
        })
        ConvertTo-Json -InputObject $roles -Depth 5 | Set-Content -LiteralPath $scratch
        $app = Invoke-AzureJson ad app create --display-name $name --sign-in-audience AzureADMyOrg --app-roles "@$scratch"
    }
    else {
        $app = $apps[0]
        if ($app.signInAudience -ne 'AzureADMyOrg' -or
            -not @($app.appRoles | Where-Object { $_.id -eq $roleId -and $_.value -eq 'University.Read' -and $_.isEnabled }).Count) {
            throw 'Existing Dev API registration does not match the reviewed role contract.'
        }
    }

    $uri = "api://$($app.appId)"
    @{ identifierUris = @($uri); api = @{ requestedAccessTokenVersion = 2 } } |
        ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $scratch
    Invoke-AzureJson rest --method PATCH --uri "https://graph.microsoft.com/v1.0/applications/$($app.id)" --body "@$scratch" | Out-Null
    $principals = @(Invoke-AzureJson ad sp list --filter "appId eq '$($app.appId)'")
    if ($principals.Count -gt 1) { throw 'Duplicate Dev API service principals require reconciliation.' }
    $principal = if ($principals.Count -eq 0) {
        Invoke-AzureJson ad sp create --id $app.appId
    } else { $principals[0] }
    @{ appRoleAssignmentRequired = $true } | ConvertTo-Json | Set-Content -LiteralPath $scratch
    Invoke-AzureJson rest --method PATCH --uri "https://graph.microsoft.com/v1.0/servicePrincipals/$($principal.id)" --body "@$scratch" | Out-Null
    $verified = Invoke-AzureJson ad app show --id $app.id
    $verifiedPrincipal = Invoke-AzureJson ad sp show --id $principal.id
    if ($verified.api.requestedAccessTokenVersion -ne 2 -or
        $uri -notin $verified.identifierUris -or -not $verifiedPrincipal.appRoleAssignmentRequired) {
        throw 'Dev API identity configuration failed readback verification.'
    }
    [pscustomobject]@{
        ApplicationId = $app.appId
        ApplicationObjectId = $app.id
        ServicePrincipalId = $principal.id
        Audience = $app.appId
        Scope = "$uri/.default"
        ReadRoleId = $roleId
    }
}
finally {
    Remove-Item -LiteralPath $scratch -Force
}
