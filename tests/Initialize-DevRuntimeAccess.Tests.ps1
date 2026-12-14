#Requires -Version 7.4
# Dependency-free CLI mocks. Every CLI command is allowlisted; no cloud access.
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$runtimeScript = Join-Path $PSScriptRoot '..\scripts\Initialize-DevRuntimeAccess.ps1'
$global:runtimeAccessTest = @{ Passed = 0 }

function Assert-True {
    param([bool] $Condition, [string] $Message)
    if (-not $Condition) { throw "ASSERTION FAILED: $Message" }
}
function Reset-Fixture {
    $t = $global:runtimeAccessTest
    $t.Tenant = '16b3c013-d300-468d-ac64-7eda0820b6d3'
    $t.Subscription = 'b6f10878-9f8a-4b3f-8bc5-3464cdd79c77'
    $t.Root = "/subscriptions/$($t.Subscription)/resourceGroups/rg-contoso-university-dev-wus3"
    $t.Site = "$($t.Root)/providers/Microsoft.Web/sites/app-contoso-university-web-dev-wus3"
    $t.Identity = "$($t.Root)/providers/Microsoft.ManagedIdentity/userAssignedIdentities/id-contoso-university-api-dev"
    $t.Insights = "$($t.Root)/providers/Microsoft.Insights/components/appi-contoso-university-dev-wus3"
    $t.Role = '3913510d-42f4-4e42-8a64-420c390055eb'
    $t.RoleDefinition = "/subscriptions/$($t.Subscription)/providers/Microsoft.Authorization/roleDefinitions/$($t.Role)"
    $t.Frontend = '11111111-1111-4111-8111-111111111111'
    $t.Managed = '22222222-2222-4222-8222-222222222222'
    $t.Client = '33333333-3333-4333-8333-333333333333'
    $t.Api = '7bce2f8c-fcfe-44aa-9c2a-17d17207c7db'
    $t.ApiApp = 'db36f240-838a-4ef2-839a-ed3fb19eab0e'
    $t.ApiRole = 'c78b4dab-deb5-4323-9bc5-1c9254ce0859'
    $t.Account = @{ id = $t.Subscription; tenantId = $t.Tenant; environmentName = 'AzureCloud' }
    $t.Organization = @{ value = @(@{ id = $t.Tenant }) }
    $t.Resources = @{
        $t.Site = @{ id = $t.Site; type = 'Microsoft.Web/sites'; identity = @{
            tenantId = $t.Tenant; type = 'SystemAssigned'; principalId = $t.Frontend
        } }
        $t.Identity = @{ id = $t.Identity; type = 'Microsoft.ManagedIdentity/userAssignedIdentities'; properties = @{
            tenantId = $t.Tenant; principalId = $t.Managed; clientId = $t.Client
        } }
        $t.Insights = @{ id = $t.Insights; type = 'Microsoft.Insights/components' }
    }
    $t.Principals = @{
        $t.Frontend = @{ id = $t.Frontend; appId = '44444444-4444-4444-8444-444444444444'; servicePrincipalType = 'ManagedIdentity'; accountEnabled = $true }
        $t.Managed = @{ id = $t.Managed; appId = $t.Client; servicePrincipalType = 'ManagedIdentity'; accountEnabled = $true }
        $t.Api = @{ id = $t.Api; appId = $t.ApiApp; appOwnerOrganizationId = $t.Tenant
            servicePrincipalType = 'Application'; accountEnabled = $true; appRoleAssignmentRequired = $true
            appRoles = @(@{ id = $t.ApiRole; value = 'University.Read'; isEnabled = $true; allowedMemberTypes = @('Application') })
        }
    }
    $t.Rbac = [Collections.Generic.List[object]]::new()
    $t.Graph = [Collections.Generic.List[object]]::new()
    $t.Writes = [Collections.Generic.List[string]]::new()
    $t.Reads = [Collections.Generic.List[string]]::new()
    $t.Failure = ''
    $t.NextLink = $false
}
function Add-MetricAssignment {
    param([string] $Principal, [string] $Scope = $global:runtimeAccessTest.Insights)
    $t = $global:runtimeAccessTest
    $t.Rbac.Add(@{ id = "$Scope/providers/Microsoft.Authorization/roleAssignments/55555555-5555-4555-8555-555555555555"
        scope = $Scope; principalId = $Principal; principalType = 'ServicePrincipal'; roleDefinitionId = $t.RoleDefinition })
}
function Add-ApiAssignment {
    $t = $global:runtimeAccessTest
    $t.Graph.Add(@{ id = 'a_realistic-Graph_assignment_id'; principalId = $t.Frontend; resourceId = $t.Api; appRoleId = $t.ApiRole })
}
function Get-Argument {
    param([object[]] $Arguments, [string] $Name)
    $i = [array]::IndexOf($Arguments, $Name)
    Assert-True ($i -ge 0 -and $i + 1 -lt $Arguments.Count) "Required CLI argument: $Name"
    return $Arguments[$i + 1]
}
function az {
    $a = $args
    $t = $global:runtimeAccessTest
    $global:LASTEXITCODE = 0
    Assert-True ((Get-Argument $a '--output') -eq 'json' -and '--only-show-errors' -in $a) 'Bounded JSON CLI output'
    if ($t.Failure -eq 'cli') {
        $global:LASTEXITCODE = 23
        Write-Error 'credential-marker-DO-NOT-EMIT' -ErrorAction Continue
        return '{"connectionString":"credential-marker-DO-NOT-EMIT"}'
    }
    if ($t.Failure -eq 'transport') { throw 'credential-marker-DO-NOT-EMIT' }
    if ($t.Failure -eq 'json') { return 'credential-marker-DO-NOT-EMIT-not-json' }
    $response = $null
    if (($a[0..1] -join ' ') -eq 'account show') { $response = $t.Account }
    elseif (($a[0..2] -join ' ') -in @('role assignment list', 'role assignment create')) {
        Assert-True ((Get-Argument $a '--subscription') -eq $t.Subscription) 'Only authorized subscription'
        Assert-True ((Get-Argument $a '--scope') -eq $t.Insights) 'Only exact AppInsights scope queried/written'
        if ($a[2] -eq 'list') {
            Assert-True ('--all' -notin $a -and '--assignee' -notin $a -and '--include-inherited' -notin $a) 'List only at the specified resource scope'
            Assert-True ((Get-Argument $a '--fill-principal-name') -eq 'false' -and
                (Get-Argument $a '--fill-role-definition-name') -eq 'false') 'Read assignment IDs without principal or role name lookups'
            $t.Reads.Add('rbac')
            $response = $t.Rbac.ToArray()
        }
        else {
            Assert-True ((Get-Argument $a '--assignee-principal-type') -eq 'ServicePrincipal') 'Explicit SP type'
            Assert-True ((Get-Argument $a '--role') -eq $t.Role) 'Only Monitoring Metrics Publisher'
            $principal = Get-Argument $a '--assignee-object-id'
            Assert-True ($principal -in @($t.Frontend, $t.Managed)) 'Only authorized runtime principals'
            Assert-True ('graph' -in $t.Reads -and 'rbac' -in $t.Reads) 'All grant discovery precedes writes'
            $t.Writes.Add("rbac:$principal")
            if ($t.Failure -ne 'rbac-readback') { Add-MetricAssignment $principal }
            $response = @{}
        }
    }
    elseif ($a[0] -eq 'rest') {
        $method = Get-Argument $a '--method'
        $uri = [uri](Get-Argument $a '--uri')
        if ($uri.Host -eq 'management.azure.com') {
            Assert-True ($method -eq 'GET') 'ARM discovery is read-only'
            Assert-True ((Get-Argument $a '--subscription') -eq $t.Subscription) 'ARM subscription pinned'
            Assert-True ($t.Resources.ContainsKey($uri.AbsolutePath)) 'Only three authorized ARM resources'
            $response = $t.Resources[$uri.AbsolutePath]
        }
        elseif ($uri.Host -eq 'graph.microsoft.com') {
            if ($uri.AbsolutePath -eq '/v1.0/organization') {
                Assert-True ($method -eq 'GET') 'Tenant discovery read only'
                $response = $t.Organization
            }
            elseif ($uri.AbsolutePath -eq "/v1.0/servicePrincipals/$($t.Frontend)/appRoleAssignments") {
                if ($method -eq 'GET') {
                    $t.Reads.Add('graph')
                    $response = @{ value = $t.Graph.ToArray() }
                    if ($t.NextLink) { $response['@odata.nextLink'] = 'https://untrusted.invalid/credential-marker-DO-NOT-EMIT' }
                }
                elseif ($method -eq 'POST') {
                    $body = Get-Argument $a '--body' | ConvertFrom-Json -AsHashtable
                    Assert-True ($body.Count -eq 3 -and $body.principalId -eq $t.Frontend -and
                        $body.resourceId -eq $t.Api -and $body.appRoleId -eq $t.ApiRole) 'Only exact frontend/API/University.Read triple'
                    Assert-True ((Get-Argument $a '--headers') -eq 'Content-Type=application/json') 'Graph JSON body'
                    $t.Writes.Add('graph')
                    if ($t.Failure -eq 'graph-cli') {
                        $global:LASTEXITCODE = 31
                        return '{"error":"credential-marker-DO-NOT-EMIT"}'
                    }
                    if ($t.Failure -ne 'graph-readback') { Add-ApiAssignment }
                    if ($t.Failure -eq 'verify-pagination') { $t.NextLink = $true }
                    $response = @{}
                }
                else { throw 'Unexpected Graph assignment method' }
            }
            elseif ($uri.AbsolutePath -match '^/v1.0/servicePrincipals/([0-9a-f-]+)$') {
                Assert-True ($method -eq 'GET' -and $t.Principals.ContainsKey($Matches[1])) 'Only three known Graph SP reads'
                $response = $t.Principals[$Matches[1]]
            }
            else { throw 'Unexpected Graph route' }
        }
        else { throw 'Unexpected authority' }
    }
    else { throw 'Unexpected command; fixture forbids real CLI/cloud access' }
    ConvertTo-Json -InputObject $response -Depth 30 -Compress
}
function Assert-Failure {
    param([string] $Expected, [int] $Writes = 0)
    $message = ''
    $output = @()
    try { $output = @(& $runtimeScript) } catch { $message = $_.Exception.Message }
    Assert-True ($message -like "*$Expected*") "Expected safe failure '$Expected'; got '$message'"
    Assert-True ($message -notlike '*credential-marker*') 'No remote credential-bearing error details'
    Assert-True ($output.Count -eq 0) 'No partial success object'
    Assert-True ($global:runtimeAccessTest.Writes.Count -eq $Writes) 'No unexpected writes after failure'
}
function Test-Case {
    param([string] $Name, [scriptblock] $Test)
    Reset-Fixture
    & $Test
    $global:runtimeAccessTest.Passed++
    Write-Output "PASS: $Name"
}

try {
    Test-Case 'creates exactly three grants, verifies, then reruns without writes' {
        $t = $global:runtimeAccessTest
        $first = @(& $runtimeScript)
        Assert-True ($first.Count -eq 1 -and $first[0].Status -eq 'Verified') 'Single aggregate verified result'
        Assert-True ($first[0].Created.Count -eq 3 -and $t.Writes.Count -eq 3) 'Exactly three writes'
        Assert-True ($first[0].FrontendPrincipalId -eq $t.Frontend -and $first[0].ApplicationInsightsScope -eq $t.Insights) 'Nonsecret result identities'
        Assert-True ($first[0].FrontendClientId -eq $t.Principals[$t.Frontend].appId -and
            $first[0].FrontendClientId -ne $first[0].FrontendPrincipalId) 'JWT caller allowlist receives client ID, not object ID'
        $second = & $runtimeScript
        Assert-True ($second.Status -eq 'Verified' -and $second.Created.Count -eq 0 -and $t.Writes.Count -eq 3) 'Idempotent second invocation'
    }
    Test-Case 'existing exact grants and unrelated grants are preserved without extra permissions' {
        $t = $global:runtimeAccessTest
        Add-MetricAssignment $t.Frontend
        Add-MetricAssignment $t.Managed
        Add-ApiAssignment
        $t.Graph.Add(@{ id = 'unrelated'; principalId = $t.Frontend; resourceId = $t.Managed; appRoleId = $t.ApiRole })
        $before = ConvertTo-Json -InputObject @($t.Rbac.ToArray(), $t.Graph.ToArray()) -Depth 10
        $result = & $runtimeScript
        Assert-True ($result.Status -eq 'Verified' -and $t.Writes.Count -eq 0) 'No writes for existing grants'
        Assert-True ($before -eq (ConvertTo-Json -InputObject @($t.Rbac.ToArray(), $t.Graph.ToArray()) -Depth 10)) 'Unrelated grants unchanged'
    }
    Test-Case 'inherited RBAC and wrong Graph triple do not satisfy exact grants' {
        $t = $global:runtimeAccessTest
        Add-MetricAssignment $t.Frontend $t.Root
        Add-MetricAssignment $t.Managed $t.Root
        $t.Graph.Add(@{ id = 'wrong-role'; principalId = $t.Frontend; resourceId = $t.Api; appRoleId = $t.Role })
        $result = & $runtimeScript
        Assert-True ($result.Created.Count -eq 3 -and $t.Rbac.Count -eq 4 -and $t.Graph.Count -eq 2) 'Missing exact grants added, broad/unrelated grants untouched'
    }
    Test-Case 'wrong Azure or Graph tenant, ARM scope/type and runtime principal fail before writes' {
        foreach ($case in @('account', 'graph-tenant', 'arm-scope', 'arm-type', 'runtime-tenant', 'runtime-type', 'uami-appid', 'missing-principal')) {
            Reset-Fixture
            $t = $global:runtimeAccessTest
            switch ($case) {
                'account' { $t.Account.tenantId = $t.Frontend }
                'graph-tenant' { $t.Organization.value[0].id = $t.Frontend }
                'arm-scope' { $t.Resources[$t.Insights].id = $t.Root }
                'arm-type' { $t.Resources[$t.Site].type = 'Microsoft.Web/serverfarms' }
                'runtime-tenant' { $t.Resources[$t.Identity].properties.tenantId = $t.Frontend }
                'runtime-type' { $t.Principals[$t.Frontend].servicePrincipalType = 'Application' }
                'uami-appid' { $t.Principals[$t.Managed].appId = $t.ApiApp }
                'missing-principal' { $t.Resources[$t.Site].identity.principalId = $null }
            }
            Assert-Failure 'Dev runtime access failed'
        }
    }
    Test-Case 'unexpected API identity, tenant, assignmentRequired or application role fails closed' {
        foreach ($case in @('appid', 'tenant', 'required', 'disabled', 'delegated', 'roleid', 'type')) {
            Reset-Fixture
            $t = $global:runtimeAccessTest
            $api = $t.Principals[$t.Api]
            switch ($case) {
                'appid' { $api.appId = $t.Client }
                'tenant' { $api.appOwnerOrganizationId = $t.Client }
                'required' { $api.appRoleAssignmentRequired = $false }
                'disabled' { $api.appRoles[0].isEnabled = $false }
                'delegated' { $api.appRoles[0].allowedMemberTypes = @('Application', 'User') }
                'roleid' { $api.appRoles[0].id = $t.Role }
                'type' { $api.servicePrincipalType = 'ManagedIdentity' }
            }
            Assert-Failure 'API'
        }
    }
    Test-Case 'pagination is rejected before any writes or following an untrusted link' {
        $global:runtimeAccessTest.NextLink = $true
        Assert-Failure 'pagination'
    }
    Test-Case 'missing readback never reports aggregate success and does not continue granting' {
        foreach ($case in @('rbac-readback', 'graph-readback', 'graph-cli', 'verify-pagination')) {
            Reset-Fixture
            $global:runtimeAccessTest.Failure = $case
            $writes = if ($case -eq 'rbac-readback') { 1 } else { 3 }
            Assert-Failure 'no overall verified success' $writes
        }
    }
    Test-Case 'native failure, transport exception and malformed JSON suppress remote detail' {
        foreach ($case in @('cli', 'transport', 'json')) {
            Reset-Fixture
            $global:runtimeAccessTest.Failure = $case
            Assert-Failure 'remote details suppressed'
        }
    }
    Write-Output "Passed $($global:runtimeAccessTest.Passed) focused runtime access test groups."
}
finally {
    Remove-Item Function:\az -ErrorAction SilentlyContinue
    Remove-Variable runtimeAccessTest -Scope Global -ErrorAction SilentlyContinue
}
