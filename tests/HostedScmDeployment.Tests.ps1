#requires -Version 7.4
# Dependency-free deterministic command mocks; no Pester installation or Azure calls.
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$deploymentScript = Join-Path $PSScriptRoot '..\scripts\Invoke-HostedScmDeployment.ps1'
$app = 'app-contoso-university-web-dev-wus3'
$scm = "$app.scm.azurewebsites.net"
$global:hostedScmTest = @{ passed = 0 }

function Assert-True {
    param([bool] $Condition, [string] $Message)
    if (-not $Condition) { throw "ASSERTION FAILED: $Message" }
}
function Copy-Json { param($Value) return ($Value | ConvertTo-Json -Depth 50 | ConvertFrom-Json -AsHashtable) }
function Reset-Fixture {
    $global:hostedScmTest.scenario = 'success'
    $global:hostedScmTest.events = [Collections.Generic.List[string]]::new()
    $global:hostedScmTest.original = @{
        ipSecurityRestrictions = @(@{ name = 'ExistingPrivateRuntime'; ipAddress = '10.20.0.0/16'; action = 'Allow'; priority = 200 })
        ipSecurityRestrictionsDefaultAction = 'Deny'
        scmIpSecurityRestrictions = @(@{ name = 'OldRule'; ipAddress = '20.50.60.70/32'; action = 'Allow'; priority = 200 })
        scmIpSecurityRestrictionsDefaultAction = 'Deny'
        scmIpSecurityRestrictionsUseMain = $true
    }
    $global:hostedScmTest.config = Copy-Json $global:hostedScmTest.original
    $global:hostedScmTest.pna = 'Disabled'
    $global:hostedScmTest.polls = 0
    $global:hostedScmTest.basic = $false
}
function az {
    $global:hostedScmTest.events.Add('az')
    $global:LASTEXITCODE = 0
    if ($global:hostedScmTest.scenario -eq 'cli-failure') { $global:LASTEXITCODE = 17; return '{}' }
    if ($args[1] -eq 'show') {
        return '{"id":"b6f10878-9f8a-4b3f-8bc5-3464cdd79c77","tenantId":"16b3c013-d300-468d-ac64-7eda0820b6d3","environmentName":"AzureCloud"}'
    }
    if ($args[1] -eq 'get-access-token') { return '{"accessToken":"mock-token-not-a-real-credential"}' }
    throw 'Unexpected native CLI invocation.'
}
function Start-Sleep { param($Seconds) }
function Invoke-WebRequest {
    [CmdletBinding()]
    param($Uri, $Method, $Authentication, $Token, $MaximumRedirection,
        $SkipHttpErrorCheck, $TimeoutSec, $Body, $ContentType, $InFile)
    Assert-True ($Authentication -eq 'Bearer' -and $Token -is [securestring]) 'Bearer SecureString required'
    Assert-True ($MaximumRedirection -eq 0 -and $TimeoutSec -gt 0) 'No redirects and finite timeout'
    $url = [uri]$Uri
    $payload = $null
    if ($Body) { $payload = $Body | ConvertFrom-Json -AsHashtable }
    $result = @{ StatusCode = 200; Headers = @{}; Content = '{}' }
    if ($url.Host -eq 'management.azure.com') {
        if ($url.AbsolutePath.EndsWith('/basicPublishingCredentialsPolicies/scm')) {
            $global:hostedScmTest.events.Add('basic-check')
            $result.Content = @{ properties = @{ allow = $global:hostedScmTest.basic } } | ConvertTo-Json
        }
        elseif ($url.AbsolutePath.EndsWith('/config/web')) {
            if ($Method -eq 'PATCH') {
                Assert-True ($payload.properties.Count -eq 5) 'Patch only restrictions, preserving VNet/runtime config'
                if ($payload.properties.scmIpSecurityRestrictionsUseMain) {
                    $global:hostedScmTest.events.Add('restore')
                    Assert-True ($global:hostedScmTest.pna -eq 'Disabled') 'Restore only after network disabled'
                    if ($global:hostedScmTest.scenario -ne 'restore-mismatch') { $global:hostedScmTest.config = Copy-Json $payload.properties }
                }
                else {
                    $global:hostedScmTest.events.Add('isolate')
                    Assert-True ($global:hostedScmTest.pna -eq 'Disabled') 'Isolate while network closed'
                    $global:hostedScmTest.config = Copy-Json $payload.properties
                    # ARM commonly expands optional fields to null on readback.
                    $global:hostedScmTest.config.scmIpSecurityRestrictions[0].headers = $null
                }
            }
            else { $global:hostedScmTest.events.Add('config-check') }
            $result.Content = @{ properties = $global:hostedScmTest.config } | ConvertTo-Json -Depth 50
        }
        else {
            if ($Method -eq 'PATCH') {
                Assert-True ($payload.properties.Count -eq 1) 'Site patch changes only PNA'
                if ($payload.properties.publicNetworkAccess -eq 'Enabled') {
                    $global:hostedScmTest.events.Add('enable')
                    Assert-True ($global:hostedScmTest.config.ipSecurityRestrictionsDefaultAction -eq 'Deny') 'Deny main before enable'
                    Assert-True ($global:hostedScmTest.config.ipSecurityRestrictions.Count -eq 0) 'No main allows before enable'
                    Assert-True (-not $global:hostedScmTest.config.scmIpSecurityRestrictionsUseMain) 'SCM isolated'
                    Assert-True ($global:hostedScmTest.config.scmIpSecurityRestrictions.Count -eq 1) 'Only one SCM rule'
                    Assert-True ($global:hostedScmTest.config.scmIpSecurityRestrictions[0].ipAddress -eq '20.30.40.50/32') 'Runner only'
                }
                else {
                    $global:hostedScmTest.events.Add('disable')
                    if ($global:hostedScmTest.scenario -eq 'disable-failure') { throw 'Simulated network close failure' }
                }
                $global:hostedScmTest.pna = $payload.properties.publicNetworkAccess
            }
            else { $global:hostedScmTest.events.Add("network-$($global:hostedScmTest.pna)") }
            $result.Content = @{ properties = @{ publicNetworkAccess = $global:hostedScmTest.pna; enabledHostNames = @($scm) } } | ConvertTo-Json
        }
    }
    elseif ($url.Host -eq $scm) {
        if ($Method -eq 'POST') {
            $global:hostedScmTest.events.Add('upload')
            Assert-True ($InFile -and $ContentType -eq 'application/zip') 'ZIP bytes uploaded'
            if ($global:hostedScmTest.scenario -eq 'upload-exception') { throw 'Simulated transport timeout' }
            $result.StatusCode = if ($global:hostedScmTest.scenario -eq 'upload-failure') { 500 } else { 202 }
            $result.Headers.Location = "https://$scm/api/deployments/fixture-1"
            if ($global:hostedScmTest.scenario -eq 'untrusted-location') { $result.Headers.Location = 'https://evil.example/api/deployments/fixture-1' }
            if ($global:hostedScmTest.scenario -eq 'http-location') { $result.Headers.Location = "http://$scm/api/deployments/fixture-1" }
            if ($global:hostedScmTest.scenario -eq 'userinfo-location') { $result.Headers.Location = "https://user@$scm/api/deployments/fixture-1" }
            if ($global:hostedScmTest.scenario -eq 'missing-location') { $result.Headers.Remove('Location') }
        }
        else {
            $global:hostedScmTest.events.Add('poll')
            $global:hostedScmTest.polls++
            $status = if ($global:hostedScmTest.polls -eq 1) { 2 } else { 4 }
            if ($global:hostedScmTest.scenario -eq 'deployment-failure') { $status = 3 }
            if ($global:hostedScmTest.scenario -eq 'unknown-status') { $status = 5 }
            if ($global:hostedScmTest.scenario -eq 'poll-timeout') { $status = 2 }
            if ($global:hostedScmTest.scenario -eq 'poll-redirect') { $result.StatusCode = 302 }
            $result.Content = @{ status = $status } | ConvertTo-Json
        }
    }
    else { throw 'Unexpected destination: mock forbids network access.' }
    return [pscustomobject]$result
}
function Test-Case {
    param([string] $Name, [scriptblock] $Test)
    Reset-Fixture
    & $Test
    $global:hostedScmTest.passed++
    Write-Output "PASS: $Name"
}
function Invoke-Fixture {
    param([string] $AppName = $app, [string] $Runner = '20.30.40.50')
    & $deploymentScript -AppName $AppName -ZipPath $script:zipPath -RunnerIpv4 $Runner -PollTimeoutSeconds 1
}
function Assert-Restored {
    Assert-True ($global:hostedScmTest.pna -eq 'Disabled') 'PNA disabled'
    Assert-True ($global:hostedScmTest.config.scmIpSecurityRestrictionsUseMain) 'Original SCM inheritance restored'
    Assert-True ($global:hostedScmTest.config.scmIpSecurityRestrictions[0].name -eq 'OldRule') 'Runner rule removed'
    Assert-True ($global:hostedScmTest.config.ipSecurityRestrictions[0].name -eq 'ExistingPrivateRuntime') 'Private runtime rule restored'
    Assert-True (-not $global:hostedScmTest.basic) 'Basic publishing remains disabled'
}
function Assert-DeploymentFailure {
    param([string] $Expected)
    $message = ''
    try { Invoke-Fixture | Out-Null } catch { $message = $_.Exception.Message }
    Assert-True ($message -like "*$Expected*") "Failure must contain '$Expected', got '$message'"
    Assert-True ($message -notlike '*mock-token*') 'No credential in failure'
}

# Keep the disposable archive inside this repository, never a system temp path.
$script:zipPath = Join-Path $PSScriptRoot "hosted-scm-fixture-$([guid]::NewGuid().ToString('N')).zip"
try {
    $archive = [IO.Compression.ZipFile]::Open($script:zipPath, [IO.Compression.ZipArchiveMode]::Create)
    try {
        $entry = $archive.CreateEntry('index.html')
        $writer = [IO.StreamWriter]::new($entry.Open())
        try { $writer.Write('fixture') } finally { $writer.Dispose() }
    }
    finally { $archive.Dispose() }

    Test-Case 'successful upload and pending-to-success polling restores configuration' {
        $result = Invoke-Fixture
        Assert-True ($result.DeploymentStatus -eq 'Succeeded' -and $global:hostedScmTest.polls -eq 2) 'Real success status required'
        Assert-Restored
    }
    Test-Case 'network opening and closing have fail-closed ordering' {
        Invoke-Fixture | Out-Null
        $events = $global:hostedScmTest.events
        Assert-True ($events.IndexOf('isolate') -lt $events.IndexOf('enable')) 'Isolate before open'
        Assert-True ($events.IndexOf('config-check') -lt $events.IndexOf('enable')) 'Read isolation back before open'
        Assert-True ($events.IndexOf('enable') -lt $events.IndexOf('upload')) 'Open before upload'
        Assert-True ($events.IndexOf('disable') -lt $events.IndexOf('restore')) 'Close before restore'
        $closedRead = $events.LastIndexOf('network-Disabled')
        Assert-True ($closedRead -gt $events.IndexOf('restore')) 'Final closed readback'
    }
    foreach ($scenario in @('upload-failure', 'upload-exception', 'deployment-failure',
        'unknown-status', 'poll-redirect', 'poll-timeout')) {
        Test-Case "$scenario reports failure and cleans up" {
            $global:hostedScmTest.scenario = $scenario
            Assert-DeploymentFailure 'Hosted SCM deployment failed'
            Assert-Restored
        }
    }
    foreach ($scenario in @('untrusted-location', 'http-location', 'userinfo-location', 'missing-location')) {
        Test-Case "$scenario rejected before bearer polling" {
            $global:hostedScmTest.scenario = $scenario
            Assert-DeploymentFailure 'polling'
            Assert-True ($global:hostedScmTest.polls -eq 0) 'Untrusted location never requested'
            Assert-Restored
        }
    }
    Test-Case 'cleanup close failure is reported and never restores public allows' {
        $global:hostedScmTest.scenario = 'disable-failure'
        Assert-DeploymentFailure 'cleanup failed'
        Assert-True (-not $global:hostedScmTest.events.Contains('restore')) 'Do not restore after failed close'
        Assert-True ($global:hostedScmTest.config.ipSecurityRestrictions.Count -eq 0) 'Main remains deny-only'
        Assert-True ($global:hostedScmTest.config.scmIpSecurityRestrictions.Count -eq 1) 'SCM remains runner-only'
    }
    Test-Case 'cleanup restore mismatch is reported' {
        $global:hostedScmTest.scenario = 'restore-mismatch'
        Assert-DeploymentFailure 'cleanup failed'
        Assert-True ($global:hostedScmTest.pna -eq 'Disabled') 'Still closed'
    }
    Test-Case 'native CLI nonzero exit fails before mutation' {
        $global:hostedScmTest.scenario = 'cli-failure'
        Assert-DeploymentFailure 'Azure CLI failed'
        Assert-True (-not $global:hostedScmTest.events.Contains('isolate')) 'No writes on CLI failure'
    }
    Test-Case 'initially public site is rejected without writes' {
        $global:hostedScmTest.pna = 'Enabled'
        Assert-DeploymentFailure 'initially be Disabled'
        Assert-True (-not $global:hostedScmTest.events.Contains('isolate')) 'No writes'
    }
    Test-Case 'initial basic publishing enabled is rejected without writes' {
        $global:hostedScmTest.basic = $true
        Assert-DeploymentFailure 'basic publishing'
        Assert-True (-not $global:hostedScmTest.events.Contains('isolate')) 'No writes'
    }
    foreach ($runner in @('0.0.0.0', '127.0.0.1', '10.0.0.1', '20.30.40.50/32',
        '20.30.40.050', '999.1.1.1', '::1', '224.0.0.1', 'localhost')) {
        Test-Case "invalid runner $runner rejected before Azure calls" {
            $failed = $false
            try { Invoke-Fixture -Runner $runner | Out-Null } catch { $failed = $true }
            Assert-True ($failed -and $global:hostedScmTest.events.Count -eq 0) 'Input rejected before CLI/HTTP'
        }
    }
    Test-Case 'unauthorized application rejected before Azure calls' {
        $failed = $false
        try { Invoke-Fixture -AppName 'app-contoso-university-web-prod-wus3' | Out-Null } catch { $failed = $true }
        Assert-True ($failed -and $global:hostedScmTest.events.Count -eq 0) 'App allowlist enforced'
    }
    Write-Output "Passed $($global:hostedScmTest.passed) deterministic hosted SCM tests; no Azure calls."
}
finally {
    Remove-Item -LiteralPath $script:zipPath -Force -ErrorAction SilentlyContinue
    Remove-Variable -Name hostedScmTest -Scope Global -ErrorAction SilentlyContinue
}
