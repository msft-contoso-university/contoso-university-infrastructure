#requires -Version 7.4
# Standalone deterministic mocks; no Pester dependency and no real CLI/HTTP calls.
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$recoveryScript = Join-Path $PSScriptRoot '..\scripts\Restore-DevDeploymentNetwork.ps1'
$web = 'app-contoso-university-web-dev-wus3'
$api = 'app-contoso-university-api-dev-wus3'
$sql = 'sql-contosouniversity-dev-wus3'
$savedEnvironment = @{}
foreach ($key in @('BUILD_SOURCEBRANCH', 'SYSTEM_DEFINITIONID', 'BUILD_BUILDID')) {
    $savedEnvironment[$key] = [Environment]::GetEnvironmentVariable($key)
}
$global:devRecoveryTest = @{ Passed = 0 }

function Assert-RecoveryTest {
    param([bool] $Condition, [string] $Message)
    if (-not $Condition) { throw "ASSERTION FAILED: $Message" }
}
function Copy-RecoveryTestJson { param($Value) return ($Value | ConvertTo-Json -Depth 50 | ConvertFrom-Json -AsHashtable) }
function Reset-RecoveryTest {
    $env:BUILD_SOURCEBRANCH = 'refs/heads/main'
    $env:SYSTEM_DEFINITIONID = '7'
    $env:BUILD_BUILDID = '901'
    $global:devRecoveryTest.Scenario = ''
    $global:devRecoveryTest.WebName = $web
    $global:devRecoveryTest.ApiName = $api
    $global:devRecoveryTest.SqlName = $sql
    $global:devRecoveryTest.Events = [Collections.Generic.List[string]]::new()
    $global:devRecoveryTest.Attempts = @{}
    $global:devRecoveryTest.Network = @{ $web = 'Enabled'; $api = 'Enabled'; $sql = 'Enabled' }
    $global:devRecoveryTest.Basic = @{ $web = $false; $api = $false }
    $global:devRecoveryTest.Rules = @('ContosoHostedReleaseRunner-900', 'ContosoHostedReleaseRunner-901',
        'ContosoHostedReleaseRunner-', 'ContosoHostedReleaseRunner-0', 'ContosoHostedReleaseRunner-901-extra',
        'contosohostedreleaserunner-902', 'AllowUniversityVPN', 'AllowAllWindowsAzureIps')
    $settings = @{
        ipSecurityRestrictions = @(@{ name = 'RuntimeFrontend'; action = 'Allow'; ipAddress = '10.20.0.0/16'; priority = 100 })
        ipSecurityRestrictionsDefaultAction = 'Deny'
        scmIpSecurityRestrictions = @(@{ name = 'ExistingOperations'; action = 'Allow'; ipAddress = '10.30.0.0/16'; priority = 100 })
        scmIpSecurityRestrictionsDefaultAction = 'Deny'
        scmIpSecurityRestrictionsUseMain = $true
    }
    $global:devRecoveryTest.Config = @{ $web = Copy-RecoveryTestJson $settings; $api = Copy-RecoveryTestJson $settings }
}
function az {
    $global:devRecoveryTest.Events.Add('az')
    $global:LASTEXITCODE = 0
    if ($global:devRecoveryTest.Scenario -eq 'cli-failure') { $global:LASTEXITCODE = 23; return '{}' }
    if ($args[1] -eq 'show') {
        $account = @{
            id = 'b6f10878-9f8a-4b3f-8bc5-3464cdd79c77'
            tenantId = '16b3c013-d300-468d-ac64-7eda0820b6d3'; environmentName = 'AzureCloud'
        }
        switch ($global:devRecoveryTest.Scenario) {
            'tenant-mismatch' { $account.tenantId = 'different' }
            'subscription-mismatch' { $account.id = 'different' }
            'cloud-mismatch' { $account.environmentName = 'AzureChinaCloud' }
        }
        return ($account | ConvertTo-Json)
    }
    if ($args[1] -eq 'get-access-token') { return '{"accessToken":"mock-sensitive-value"}' }
    throw 'Unexpected CLI call; test forbids real execution.'
}
function Start-Sleep { param($Seconds) }
function Invoke-WebRequest {
    [CmdletBinding()]
    param($Uri, $Method, $Authentication, $Token, $MaximumRedirection,
        $SkipHttpErrorCheck, $TimeoutSec, $Body, $ContentType)
    $state = $global:devRecoveryTest
    $web = $state.WebName
    $api = $state.ApiName
    $sql = $state.SqlName
    Assert-RecoveryTest ($Authentication -eq 'Bearer' -and $Token -is [securestring]) 'Secure bearer authentication'
    Assert-RecoveryTest ($MaximumRedirection -eq 0 -and $TimeoutSec -eq 30) 'Finite timeout and no redirects'
    $url = [uri]$Uri
    Assert-RecoveryTest ($url.Host -eq 'management.azure.com') 'Only ARM host'
    Assert-RecoveryTest ($url.AbsolutePath.StartsWith('/subscriptions/b6f10878-9f8a-4b3f-8bc5-3464cdd79c77/resourceGroups/rg-contoso-university-dev-wus3/providers/')) 'Exact authorized scope'
    $parts = $url.AbsolutePath.Split('/')
    $name = $parts[8]
    Assert-RecoveryTest ($name -in @($web, $api, $sql)) 'Exact target whitelist'
    $suffix = ($parts | Select-Object -Skip 9) -join '/'
    $event = "$Method $name $suffix".TrimEnd()
    $state.Events.Add($event)
    if (-not $state.Attempts.ContainsKey($event)) { $state.Attempts[$event] = 0 }
    $state.Attempts[$event]++
    $payload = if ($Body) { $Body | ConvertFrom-Json -AsHashtable } else { $null }
    $response = @{ StatusCode = 200; Content = '{}' }
    if (-not $suffix) {
        if ($Method -eq 'PATCH') {
            Assert-RecoveryTest ($payload.properties.Count -eq 1 -and $payload.properties.publicNetworkAccess -ceq 'Disabled') 'Patch only PNA Disabled'
            if (($state.Scenario -eq 'web-close-failure' -and $name -eq $web) -or
                ($state.Scenario -eq 'all-transient' -and $state.Attempts[$event] -eq 1)) {
                $response.StatusCode = 503
                return [pscustomobject]$response
            }
            if (-not ($state.Scenario -eq 'sql-close-mismatch' -and $name -eq $sql)) {
                $state.Network[$name] = 'Disabled'
            }
        }
        $response.Content = @{ properties = @{ publicNetworkAccess = $state.Network[$name] } } | ConvertTo-Json
    }
    elseif ($suffix -eq 'basicPublishingCredentialsPolicies/scm') {
        if ($Method -eq 'PUT') {
            Assert-RecoveryTest ($payload.properties.Count -eq 1 -and $payload.properties.allow -ceq $false) 'Never enable basic publishing'
            $state.Basic[$name] = $false
        }
        $allow = if ($state.Scenario -eq 'basic-mismatch' -and $name -eq $web) { $true } else { $state.Basic[$name] }
        $response.Content = @{ properties = @{ allow = $allow } } | ConvertTo-Json
    }
    elseif ($suffix -eq 'config/web') {
        Assert-RecoveryTest ($state.Network[$name] -eq 'Disabled') 'Restore restrictions only after PNA disabled'
        if ($Method -eq 'PATCH') {
            Assert-RecoveryTest ($payload.properties.Count -eq 5) 'Patch only five access restriction properties'
            if ($state.Scenario -ne 'restore-mismatch') { $state.Config[$name] = Copy-RecoveryTestJson $payload.properties }
        }
        $response.Content = @{ properties = $state.Config[$name] } | ConvertTo-Json -Depth 50
    }
    elseif ($suffix -eq 'firewallRules') {
        Assert-RecoveryTest ($state.Network[$sql] -eq 'Disabled') 'Enumerate SQL rules only after verified close'
        if ($state.Scenario -eq 'list-failure') { $response.StatusCode = 500 }
        else {
            $list = @{ value = @($state.Rules | ForEach-Object { @{ name = $_ } }) }
            if ($state.Scenario -eq 'pagination-escape') { $list.nextLink = 'https://evil.example/steal' }
            $response.Content = $list | ConvertTo-Json -Depth 20
        }
    }
    elseif ($suffix.StartsWith('firewallRules/')) {
        Assert-RecoveryTest ($Method -eq 'DELETE' -and $state.Network[$sql] -eq 'Disabled') 'Delete only after SQL closed'
        $ruleName = $parts[-1]
        Assert-RecoveryTest ($ruleName -cmatch '^ContosoHostedReleaseRunner-[1-9][0-9]*$') 'Strict owned rule naming'
        if ($state.Scenario -eq 'delete-failure' -and $ruleName -eq 'ContosoHostedReleaseRunner-900') {
            $response.StatusCode = 500
        }
        elseif ($state.Scenario -ne 'delete-mismatch') {
            $state.Rules = @($state.Rules | Where-Object { $_ -cne $ruleName })
            $response.StatusCode = 204
            $response.Content = ''
        }
    }
    else { throw 'Unexpected HTTP call; test forbids real network access.' }
    return [pscustomobject]$response
}
function Invoke-RecoveryFixture {
    param([hashtable] $Extra = @{})
    & $recoveryScript -MaxAttempts 3 -RetryDelaySeconds 0 @Extra
}
function Assert-RecoveryFailure {
    param([string] $Expected, [hashtable] $Extra = @{})
    $message = ''
    try { Invoke-RecoveryFixture -Extra $Extra | Out-Null } catch { $message = $_.Exception.Message }
    Assert-RecoveryTest ($message -like "*$Expected*") "Expected '$Expected', got '$message'"
    Assert-RecoveryTest ($message -notlike '*mock-sensitive-value*') 'No credential output'
}
function Test-RecoveryCase {
    param([string] $Name, [scriptblock] $Test)
    Reset-RecoveryTest
    & $Test
    $global:devRecoveryTest.Passed++
    Write-Output "PASS: $Name"
}

$snapshotPath = Join-Path $PSScriptRoot "recovery-snapshot-$([guid]::NewGuid().ToString('N')).json"
try {
    Test-RecoveryCase 'all resources close; unrelated SQL and app runtime rules preserved' {
        $before = $global:devRecoveryTest.Config | ConvertTo-Json -Depth 50 -Compress
        $output = Invoke-RecoveryFixture
        Assert-RecoveryTest ($output -like 'Dev network recovery verified:*') 'Only verified success emitted'
        foreach ($name in @($web, $api, $sql)) { Assert-RecoveryTest ($global:devRecoveryTest.Network[$name] -eq 'Disabled') "Closed $name" }
        Assert-RecoveryTest (($global:devRecoveryTest.Config | ConvertTo-Json -Depth 50 -Compress) -ceq $before) 'Runtime restrictions untouched'
        Assert-RecoveryTest ($global:devRecoveryTest.Rules.Count -eq 6 -and $global:devRecoveryTest.Rules -ccontains 'AllowUniversityVPN') 'Only two owned rules removed'
    }
    Test-RecoveryCase 'all resource closure readbacks precede SQL rule cleanup' {
        Invoke-RecoveryFixture | Out-Null
        $events = $global:devRecoveryTest.Events
        $cleanup = $events.IndexOf("GET $sql firewallRules")
        foreach ($name in @($web, $api, $sql)) {
            Assert-RecoveryTest ($events.IndexOf("PATCH $name") -lt $events.IndexOf("GET $name")) 'Close before readback'
            Assert-RecoveryTest ($events.IndexOf("GET $name") -lt $cleanup) 'Readback before any rule cleanup'
        }
    }
    Test-RecoveryCase 'transient failure on each resource is independently retried' {
        $global:devRecoveryTest.Scenario = 'all-transient'
        Invoke-RecoveryFixture | Out-Null
        foreach ($name in @($web, $api, $sql)) { Assert-RecoveryTest ($global:devRecoveryTest.Attempts["PATCH $name"] -eq 2) 'Each target retried' }
    }
    Test-RecoveryCase 'exhausted web closure does not skip API SQL or SQL cleanup' {
        $global:devRecoveryTest.Scenario = 'web-close-failure'
        Assert-RecoveryFailure 'Dev network recovery failed'
        Assert-RecoveryTest ($global:devRecoveryTest.Attempts["PATCH $web"] -eq 3) 'Bounded retries exhausted'
        Assert-RecoveryTest ($global:devRecoveryTest.Network[$api] -eq 'Disabled' -and $global:devRecoveryTest.Network[$sql] -eq 'Disabled') 'Continue other closures'
        Assert-RecoveryTest ($global:devRecoveryTest.Rules.Count -eq 6) 'Independent SQL cleanup continued'
    }
    Test-RecoveryCase 'SQL close readback mismatch fails and skips firewall cleanup' {
        $global:devRecoveryTest.Scenario = 'sql-close-mismatch'
        Assert-RecoveryFailure 'Public network access is not verified Disabled'
        Assert-RecoveryTest (-not $global:devRecoveryTest.Events.Contains("GET $sql firewallRules")) 'Never clean rules on open SQL'
        Assert-RecoveryTest ($global:devRecoveryTest.Network[$web] -eq 'Disabled' -and $global:devRecoveryTest.Network[$api] -eq 'Disabled') 'Apps still closed'
    }
    Test-RecoveryCase 'SCM basic publishing is repaired without enabling PNA' {
        $global:devRecoveryTest.Basic[$web] = $true
        Invoke-RecoveryFixture | Out-Null
        Assert-RecoveryTest (-not $global:devRecoveryTest.Basic[$web]) 'Basic repaired to false'
    }
    foreach ($scenario in @('basic-mismatch', 'list-failure', 'delete-mismatch', 'pagination-escape')) {
        Test-RecoveryCase "$scenario is reported after all closure attempts" {
            $global:devRecoveryTest.Scenario = $scenario
            Assert-RecoveryFailure 'Dev network recovery failed'
            foreach ($name in @($web, $api, $sql)) { Assert-RecoveryTest ($global:devRecoveryTest.Network[$name] -eq 'Disabled') 'All closed despite cleanup error' }
        }
    }
    Test-RecoveryCase 'one SQL delete failure does not skip the next owned rule' {
        $global:devRecoveryTest.Scenario = 'delete-failure'
        Assert-RecoveryFailure 'Remove hosted SQL rule ContosoHostedReleaseRunner-900'
        Assert-RecoveryTest ($global:devRecoveryTest.Rules -ccontains 'ContosoHostedReleaseRunner-900') 'Failed deletion remains reported'
        Assert-RecoveryTest ($global:devRecoveryTest.Rules -cnotcontains 'ContosoHostedReleaseRunner-901') 'Next deletion attempted'
    }
    Test-RecoveryCase 'trusted snapshot restores only network fields after closure' {
        $baseline = Copy-RecoveryTestJson $global:devRecoveryTest.Config
        $baseline[$web].ipSecurityRestrictions[0].name = 'OriginalRuntime'
        $baseline | ConvertTo-Json -Depth 50 | Set-Content -LiteralPath $snapshotPath
        Invoke-RecoveryFixture -Extra @{ AccessRestrictionsSnapshotPath = $snapshotPath } | Out-Null
        Assert-RecoveryTest ($global:devRecoveryTest.Config[$web].ipSecurityRestrictions[0].name -eq 'OriginalRuntime') 'Baseline restored'
    }
    Test-RecoveryCase 'snapshot restore mismatch is an explicit aggregate failure' {
        $baseline = Copy-RecoveryTestJson $global:devRecoveryTest.Config
        $baseline[$web].ipSecurityRestrictions[0].name = 'OriginalRuntime'
        $baseline | ConvertTo-Json -Depth 50 | Set-Content -LiteralPath $snapshotPath
        $global:devRecoveryTest.Scenario = 'restore-mismatch'
        Assert-RecoveryFailure 'restoration readback mismatch' -Extra @{ AccessRestrictionsSnapshotPath = $snapshotPath }
        Assert-RecoveryTest ($global:devRecoveryTest.Rules.Count -eq 6) 'SQL cleanup still attempted'
    }
    Test-RecoveryCase 'invalid snapshot cannot change settings or prevent hard closure' {
        '{"unauthorized-app":{}}' | Set-Content -LiteralPath $snapshotPath
        Assert-RecoveryFailure 'Restriction snapshot' -Extra @{ AccessRestrictionsSnapshotPath = $snapshotPath }
        foreach ($name in @($web, $api, $sql)) { Assert-RecoveryTest ($global:devRecoveryTest.Network[$name] -eq 'Disabled') 'All closed' }
        Assert-RecoveryTest (-not $global:devRecoveryTest.Events.Contains("PATCH $web config/web")) 'No invalid restoration'
    }
    foreach ($scenario in @('cli-failure', 'tenant-mismatch', 'subscription-mismatch', 'cloud-mismatch')) {
        Test-RecoveryCase "$scenario blocks before ARM mutation" {
            $global:devRecoveryTest.Scenario = $scenario
            Assert-RecoveryFailure $(if ($scenario -eq 'cli-failure') { 'Azure CLI failed' } else { 'Azure context does not match' })
            Assert-RecoveryTest (@($global:devRecoveryTest.Events | Where-Object { $_ -ne 'az' }).Count -eq 0) 'No ARM calls'
        }
    }
    foreach ($guard in @('branch', 'definition', 'build')) {
        Test-RecoveryCase "invalid $guard guard rejected before Azure calls" {
            switch ($guard) {
                'branch' { $env:BUILD_SOURCEBRANCH = 'refs/pull/9/merge' }
                'definition' { $env:SYSTEM_DEFINITIONID = '8' }
                'build' { $env:BUILD_BUILDID = '0' }
            }
            Assert-RecoveryFailure 'protected main in release definition 7'
            Assert-RecoveryTest ($global:devRecoveryTest.Events.Count -eq 0) 'No calls'
        }
    }
    foreach ($parameter in @('TenantId', 'SubscriptionId', 'ResourceGroup')) {
        Test-RecoveryCase "unauthorized $parameter rejected at binding" {
            Assert-RecoveryFailure 'ValidateSet' -Extra @{ $parameter = 'unauthorized' }
            Assert-RecoveryTest ($global:devRecoveryTest.Events.Count -eq 0) 'Whitelist blocks before calls'
        }
    }
    Write-Output "Passed $($global:devRecoveryTest.Passed) deterministic Dev network recovery tests; no Azure calls."
}
finally {
    Remove-Item -LiteralPath $snapshotPath -Force -ErrorAction SilentlyContinue
    foreach ($key in $savedEnvironment.Keys) { [Environment]::SetEnvironmentVariable($key, $savedEnvironment[$key]) }
    Remove-Variable -Name devRecoveryTest -Scope Global -ErrorAction SilentlyContinue
}
