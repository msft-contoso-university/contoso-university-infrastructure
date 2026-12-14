#requires -Version 7.4
<#
.SYNOPSIS
Independent, fail-closed Dev recovery for a fresh hosted cleanup job.
.DESCRIPTION
Run in release definition 7 on protected main, using its existing federated Azure
CLI login. The pipeline must serialize Dev network writers with an exclusive
environment lock. No dependency on the deployment job's process or local files.
Closes and verifies BOTH App Services and SQL before any rule cleanup. Each
resource/operation gets bounded retries; failures are aggregated, not ignored.
SCM basic publishing is verified (and disabled if necessary) independently.

Existing App Service restrictions are left untouched by default. To restore a
pre-deployment baseline after a terminated deployment, supply a TRUSTED pipeline
artifact with -AccessRestrictionsSnapshotPath. JSON must map exactly the two app
names to their five config/web access restriction properties (arrays, default
actions and SCM inheritance). Only those properties are restored, only after
that app's publicNetworkAccess is verified Disabled; VNet/runtime/auth settings
are never patched. A fresh runner cannot reconstruct an unavailable baseline.
An invalid snapshot still allows all authorized resource closure attempts.

Only SQL rule names matching case-sensitive
^ContosoHostedReleaseRunner-[1-9][0-9]*$ are deleted, including stale runs. The
deployment producer MUST use this exact prefix plus a positive Azure build ID;
near-matches and unrelated firewall rules are preserved. No broad rule deletion.

Target names come from infra/modules/apps.bicep and data.bicep. ARM versions:
Microsoft.Web 2024-11-01; Microsoft.Sql 2023-08-01. All HTTP requests use Entra
bearer auth, finite timeouts and no redirects. Raw HTTP/CLI responses, credentials
and exception details are never logged. Do not enable external HTTP tracing.
Successful network recovery is NOT application deployment/health evidence.

References:
https://learn.microsoft.com/rest/api/appservice/web-apps/update?view=rest-appservice-2024-11-01
https://learn.microsoft.com/rest/api/appservice/web-apps/update-scm-allowed?view=rest-appservice-2024-11-01
https://learn.microsoft.com/rest/api/sql/servers/update?view=rest-sql-2023-08-01
https://learn.microsoft.com/rest/api/sql/firewall-rules/list-by-server?view=rest-sql-2023-08-01
.EXAMPLE
pwsh -NoProfile -File scripts\Restore-DevDeploymentNetwork.ps1
#>
[CmdletBinding()]
param(
    [ValidateSet('16b3c013-d300-468d-ac64-7eda0820b6d3')]
    [string] $TenantId = '16b3c013-d300-468d-ac64-7eda0820b6d3',
    [ValidateSet('b6f10878-9f8a-4b3f-8bc5-3464cdd79c77')]
    [string] $SubscriptionId = 'b6f10878-9f8a-4b3f-8bc5-3464cdd79c77',
    [ValidateSet('rg-contoso-university-dev-wus3')]
    [string] $ResourceGroup = 'rg-contoso-university-dev-wus3',
    [string] $AccessRestrictionsSnapshotPath,
    [ValidateRange(1, 12)][int] $MaxAttempts = 6,
    [ValidateRange(0, 30)][int] $RetryDelaySeconds = 5
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
if ($env:BUILD_SOURCEBRANCH -cne 'refs/heads/main' -or
    $env:SYSTEM_DEFINITIONID -cne '7' -or $env:BUILD_BUILDID -notmatch '^[1-9][0-9]*$') {
    throw 'Dev network recovery requires protected main in release definition 7.'
}
$fields = @('ipSecurityRestrictions', 'ipSecurityRestrictionsDefaultAction',
    'scmIpSecurityRestrictions', 'scmIpSecurityRestrictionsDefaultAction',
    'scmIpSecurityRestrictionsUseMain')
$temporarySqlRulePattern = '^ContosoHostedReleaseRunner-[1-9][0-9]*$'
$scope = "/subscriptions/$SubscriptionId/resourceGroups/$ResourceGroup/providers"
$apps = @('app-contoso-university-web-dev-wus3', 'app-contoso-university-api-dev-wus3') |
    ForEach-Object { @{ Name = $_; Id = "$scope/Microsoft.Web/sites/$_"; Version = '2024-11-01' } }
$sql = @{ Name = 'sql-contosouniversity-dev-wus3'; Id = "$scope/Microsoft.Sql/servers/sql-contosouniversity-dev-wus3"; Version = '2023-08-01' }
$targets = @($apps) + @($sql)
$failures = [Collections.Generic.List[string]]::new()
$closed = @{}
$token = $null

function Invoke-RecoveryAzJson {
    param([string[]] $Arguments)
    $PSNativeCommandUseErrorActionPreference = $false
    try { $text = & az @Arguments --only-show-errors --output json 2>$null }
    catch { throw 'Azure CLI invocation failed (details suppressed).' }
    if ($LASTEXITCODE -ne 0) { throw "Azure CLI failed with exit code $LASTEXITCODE." }
    try { return ($text -join "`n" | ConvertFrom-Json -AsHashtable) }
    catch { throw 'Azure CLI returned invalid JSON (details suppressed).' }
}

function Invoke-RecoveryHttp {
    param([string] $Uri, [string] $Method = 'GET', [hashtable] $Properties)
    $request = @{
        Uri = $Uri; Method = $Method; Authentication = 'Bearer'; Token = $token
        MaximumRedirection = 0; SkipHttpErrorCheck = $true; TimeoutSec = 30
        ErrorAction = 'Stop'; Verbose = $false; Debug = $false
    }
    if ($PSBoundParameters.ContainsKey('Properties')) {
        $request.Body = @{ properties = $Properties } | ConvertTo-Json -Depth 50 -Compress
        $request.ContentType = 'application/json'
    }
    try { $response = Invoke-WebRequest @request }
    catch { throw "HTTP $Method failed or timed out (details suppressed)." }
    if ([int]$response.StatusCode -notin @(200, 201, 202, 204)) {
        throw "HTTP $Method returned status $([int]$response.StatusCode)."
    }
    if (-not [string]::IsNullOrWhiteSpace($response.Content)) {
        try { return ($response.Content | ConvertFrom-Json -AsHashtable -Depth 100) }
        catch { throw 'ARM returned invalid JSON (details suppressed).' }
    }
}

function Invoke-RecoveryArm {
    param([hashtable] $Target, [string] $Suffix = '', [string] $Method = 'GET', [hashtable] $Properties)
    $request = @{
        Uri = "https://management.azure.com$($Target.Id)$Suffix`?api-version=$($Target.Version)"
        Method = $Method
    }
    if ($PSBoundParameters.ContainsKey('Properties')) { $request.Properties = $Properties }
    Invoke-RecoveryHttp @request
}

function Invoke-RecoveryStep {
    param([string] $Name, [scriptblock] $Action)
    for ($attempt = 1; $attempt -le $MaxAttempts; $attempt++) {
        try { & $Action | Out-Null; return $true }
        catch {
            # Only our sanitized exceptions reach the aggregate; do not emit $_.
            if ($attempt -eq $MaxAttempts) {
                $failures.Add("$Name failed after $MaxAttempts attempts: $($_.Exception.Message)")
                return $false
            }
            if ($RetryDelaySeconds -gt 0) { Start-Sleep -Seconds $RetryDelaySeconds }
        }
    }
}

function Assert-RecoveryClosed {
    param([hashtable] $Target)
    $resource = Invoke-RecoveryArm -Target $Target
    if ($null -eq $resource -or $resource.properties.publicNetworkAccess -cne 'Disabled') {
        throw 'Public network access is not verified Disabled.'
    }
}

function Assert-RecoveryBasicDisabled {
    param([hashtable] $Target)
    $policy = Invoke-RecoveryArm -Target $Target -Suffix '/basicPublishingCredentialsPolicies/scm'
    if ($null -eq $policy -or $policy.properties.allow -isnot [bool] -or $policy.properties.allow) {
        throw 'SCM basic publishing is not verified false.'
    }
}

function ConvertTo-RecoveryCanonical {
    param($Value)
    if ($null -eq $Value) { return $null }
    if ($Value -is [Collections.IDictionary]) {
        $result = [ordered]@{}
        foreach ($key in @($Value.Keys | Sort-Object)) { $result[$key] = ConvertTo-RecoveryCanonical $Value[$key] }
        return $result
    }
    if ($Value -is [array]) { return ,@($Value | ForEach-Object { ConvertTo-RecoveryCanonical $_ }) }
    return $Value
}

function Get-RecoverySqlRules {
    $rules = [Collections.Generic.List[object]]::new()
    $next = "https://management.azure.com$($sql.Id)/firewallRules?api-version=$($sql.Version)"
    for ($page = 0; $page -lt 20; $page++) {
        $uri = $null
        if (-not [uri]::TryCreate($next, [UriKind]::Absolute, [ref]$uri) -or
            $uri.Scheme -cne 'https' -or $uri.Host -ine 'management.azure.com' -or
            $uri.Port -ne 443 -or $uri.UserInfo -or $uri.Fragment -or
            $uri.AbsolutePath -ine "$($sql.Id)/firewallRules") {
            throw 'Untrusted SQL firewall pagination destination rejected.'
        }
        $list = Invoke-RecoveryHttp -Uri $uri.AbsoluteUri
        if ($null -eq $list -or $list.value -isnot [array]) { throw 'Invalid SQL firewall rule list.' }
        foreach ($rule in $list.value) {
            if ($rule -isnot [Collections.IDictionary] -or $rule.name -isnot [string]) {
                throw 'Invalid SQL firewall rule entry.'
            }
            $rules.Add($rule)
        }
        if (-not $list.ContainsKey('nextLink') -or [string]::IsNullOrEmpty($list.nextLink)) { return ,$rules.ToArray() }
        $next = $list.nextLink
    }
    throw 'SQL firewall pagination exceeded the bounded page limit.'
}

try {
    $account = Invoke-RecoveryAzJson -Arguments @('account', 'show', '--subscription', $SubscriptionId)
    if ($account.id -ine $SubscriptionId -or $account.tenantId -ine $TenantId -or
        $account.environmentName -cne 'AzureCloud') {
        throw 'Azure context does not match the authorized tenant/subscription/cloud.'
    }
    $credential = Invoke-RecoveryAzJson -Arguments @('account', 'get-access-token',
        '--subscription', $SubscriptionId, '--tenant', $TenantId, '--resource', 'https://management.azure.com/')
    if ([string]::IsNullOrWhiteSpace($credential.accessToken)) { throw 'Azure CLI returned no access token.' }
    $token = ConvertTo-SecureString $credential.accessToken -AsPlainText -Force
    $credential.Clear()

    # Finish all closure attempts before any restriction restoration or SQL removal.
    foreach ($target in $targets) {
        $closed[$target.Name] = Invoke-RecoveryStep -Name "Close $($target.Name)" -Action {
            Invoke-RecoveryArm -Target $target -Method PATCH -Properties @{ publicNetworkAccess = 'Disabled' } | Out-Null
            Assert-RecoveryClosed -Target $target
        }
    }
    foreach ($app in $apps) {
        Invoke-RecoveryStep -Name "Disable SCM basic publishing $($app.Name)" -Action {
            $policy = Invoke-RecoveryArm -Target $app -Suffix '/basicPublishingCredentialsPolicies/scm'
            if ($null -eq $policy -or $policy.properties.allow -isnot [bool]) {
                throw 'SCM basic publishing policy is invalid.'
            }
            if ($policy.properties.allow) {
                Invoke-RecoveryArm -Target $app -Suffix '/basicPublishingCredentialsPolicies/scm' `
                    -Method PUT -Properties @{ allow = $false } | Out-Null
            }
            Assert-RecoveryBasicDisabled -Target $app
        } | Out-Null
    }

    if ($AccessRestrictionsSnapshotPath) {
        $baseline = @{ Apps = $null }
        $valid = Invoke-RecoveryStep -Name 'Validate trusted restriction snapshot' -Action {
            try { $snapshot = Get-Content -LiteralPath $AccessRestrictionsSnapshotPath -Raw | ConvertFrom-Json -AsHashtable -Depth 100 }
            catch { throw 'Cannot read valid restriction snapshot JSON (details suppressed).' }
            if ($snapshot -isnot [Collections.IDictionary] -or $snapshot.Count -ne 2) {
                throw 'Restriction snapshot must contain exactly the two authorized apps.'
            }
            foreach ($app in $apps) {
                if (-not $snapshot.ContainsKey($app.Name) -or
                    $snapshot[$app.Name] -isnot [Collections.IDictionary] -or $snapshot[$app.Name].Count -ne $fields.Count) {
                    throw 'Restriction snapshot has missing or unauthorized app properties.'
                }
                $settings = $snapshot[$app.Name]
                foreach ($field in $fields) {
                    if (-not $settings.ContainsKey($field)) { throw 'Restriction snapshot field set is invalid.' }
                }
                foreach ($field in @('ipSecurityRestrictions', 'scmIpSecurityRestrictions')) {
                    if ($settings[$field] -isnot [array]) { throw 'Restriction snapshot rule arrays are invalid.' }
                }
                foreach ($field in @('ipSecurityRestrictionsDefaultAction', 'scmIpSecurityRestrictionsDefaultAction')) {
                    if ($null -ne $settings[$field] -and $settings[$field] -cnotin @('Allow', 'Deny')) {
                        throw 'Restriction snapshot default actions are invalid.'
                    }
                }
                if ($settings.scmIpSecurityRestrictionsUseMain -isnot [bool]) {
                    throw 'Restriction snapshot SCM inheritance is invalid.'
                }
            }
            $baseline.Apps = $snapshot
        }
        if ($valid) {
            foreach ($app in $apps) {
                if (-not $closed[$app.Name]) { continue }
                Invoke-RecoveryStep -Name "Restore restrictions $($app.Name)" -Action {
                    Assert-RecoveryClosed -Target $app
                    Invoke-RecoveryArm -Target $app -Suffix '/config/web' -Method PATCH -Properties $baseline.Apps[$app.Name] | Out-Null
                    $actual = (Invoke-RecoveryArm -Target $app -Suffix '/config/web').properties
                    $selected = @{}
                    foreach ($field in $fields) {
                        if (-not $actual.ContainsKey($field)) { throw 'Restriction readback omitted a required field.' }
                        $selected[$field] = $actual[$field]
                    }
                    $expectedJson = ConvertTo-Json (ConvertTo-RecoveryCanonical $baseline.Apps[$app.Name]) -Depth 50 -Compress
                    $actualJson = ConvertTo-Json (ConvertTo-RecoveryCanonical $selected) -Depth 50 -Compress
                    if ($actualJson -cne $expectedJson) { throw 'Restriction snapshot restoration readback mismatch.' }
                } | Out-Null
            }
        }
    }

    if ($closed[$sql.Name]) {
        $ruleState = @{ Rules = @() }
        $listed = Invoke-RecoveryStep -Name 'Enumerate hosted SQL deployment rules' -Action {
            Assert-RecoveryClosed -Target $sql
            $ruleState.Rules = Get-RecoverySqlRules
        }
        if ($listed) {
            foreach ($rule in @($ruleState.Rules | Where-Object { $_.name -cmatch $temporarySqlRulePattern })) {
                # Names are never used as URLs: rebuild the exact whitelisted resource path.
                Invoke-RecoveryStep -Name "Remove hosted SQL rule $($rule.name)" -Action {
                    Assert-RecoveryClosed -Target $sql
                    Invoke-RecoveryArm -Target $sql -Suffix "/firewallRules/$($rule.name)" -Method DELETE | Out-Null
                } | Out-Null
            }
            Invoke-RecoveryStep -Name 'Verify hosted SQL rules removed' -Action {
                Assert-RecoveryClosed -Target $sql
                if (@((Get-RecoverySqlRules) | Where-Object { $_.name -cmatch $temporarySqlRulePattern }).Count -ne 0) {
                    throw 'Hosted SQL deployment rules remain.'
                }
            } | Out-Null
        }
    }
    foreach ($target in $targets) {
        Invoke-RecoveryStep -Name "Final network verification $($target.Name)" -Action {
            Assert-RecoveryClosed -Target $target
        } | Out-Null
    }
    foreach ($app in $apps) {
        Invoke-RecoveryStep -Name "Final SCM verification $($app.Name)" -Action {
            Assert-RecoveryBasicDisabled -Target $app
        } | Out-Null
    }
}
finally {
    if ($null -ne $token) { $token.Dispose(); $token = $null }
}
if ($failures.Count -gt 0) { throw "Dev network recovery failed: $($failures -join ' | ')" }
Write-Output 'Dev network recovery verified: both apps and SQL PNA Disabled; SCM basic publishing false; owned SQL temporary rules removed.'
