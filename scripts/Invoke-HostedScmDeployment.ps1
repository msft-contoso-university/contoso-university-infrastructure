#requires -Version 7.4
<#
.SYNOPSIS
Deploys one authorized Dev ZIP through runner-only SCM ingress, then closes it.
.DESCRIPTION
Run under the existing Azure Pipelines federated Azure CLI login. Serialize all
network/configuration writers with an exclusive environment lock. Normal private
endpoints, VNet integration and Entra application authentication are not changed.
Requires site/config read+write and SCM publish authorization; never uses publishing
credentials. This is not a health check, rollback, migration or artifact eligibility
gate. Finally cannot run after agent termination: the pipeline needs independent
always-cleanup/monitoring that disables publicNetworkAccess after interruption.

ARM interface (2024-11-01): PATCH sites/{app}.properties.publicNetworkAccess;
PATCH config/web with only the five captured access restriction properties;
GET basicPublishingCredentialsPolicies/scm (allow must be false).
SCM: POST api/zipdeploy?isAsync=true, then GET the validated Location; Kudu
deployment statuses 0/1/2 pending, 3 failed, 4 succeeded. No redirects/replays.
All requests have finite timeouts; cleanup has its own bounded verification.
Do not enable PowerShell tracing, HTTP diagnostics or transcript parameter logging
around authenticated requests. Tokens and remote error bodies are never emitted.

References (reviewed 2026-12-14):
https://learn.microsoft.com/azure/app-service/deploy-zip
https://learn.microsoft.com/azure/app-service/deploy-configure-credentials
https://learn.microsoft.com/rest/api/appservice/web-apps/update-configuration?view=rest-appservice-2024-11-01
https://github.com/projectkudu/kudu/wiki/Deploying-from-a-zip-file-or-url
https://github.com/projectkudu/kudu/wiki/REST-API#deployment
.EXAMPLE
pwsh -NoProfile -File scripts\Invoke-HostedScmDeployment.ps1 -AppName app-contoso-university-web-dev-wus3 -ZipPath artifacts\web.zip -RunnerIpv4 20.30.40.50
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [ValidateSet('app-contoso-university-web-dev-wus3', 'app-contoso-university-api-dev-wus3')]
    [string] $AppName,
    [Parameter(Mandatory)][string] $ZipPath,
    [Parameter(Mandatory)][string] $RunnerIpv4,
    [ValidateRange(1, 1800)][int] $UploadTimeoutSeconds = 300,
    [ValidateRange(1, 1800)][int] $PollTimeoutSeconds = 600,
    [ValidateRange(1, 30)][int] $PollIntervalSeconds = 5
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$subscription = 'b6f10878-9f8a-4b3f-8bc5-3464cdd79c77'
$tenant = '16b3c013-d300-468d-ac64-7eda0820b6d3'
$group = 'rg-contoso-university-dev-wus3'
$siteUrl = "https://management.azure.com/subscriptions/$subscription/resourceGroups/$group/providers/Microsoft.Web/sites/$AppName"
$version = '?api-version=2024-11-01'
$fields = @('ipSecurityRestrictions', 'ipSecurityRestrictionsDefaultAction',
    'scmIpSecurityRestrictions', 'scmIpSecurityRestrictionsDefaultAction',
    'scmIpSecurityRestrictionsUseMain')
$token = $null

function Invoke-HostedAzJson {
    param([string[]] $Arguments)
    # Suppress native stderr as it may contain credential-bearing diagnostics.
    $PSNativeCommandUseErrorActionPreference = $false
    try { $text = & az @Arguments --only-show-errors --output json 2>$null }
    catch { throw 'Azure CLI invocation failed (details suppressed).' }
    if ($LASTEXITCODE -ne 0) { throw "Azure CLI failed: $($Arguments[0..1] -join ' ')." }
    try { return ($text -join "`n" | ConvertFrom-Json -AsHashtable) }
    catch { throw 'Azure CLI returned invalid JSON (details suppressed).' }
}

function Invoke-HostedHttp {
    param([string] $Uri, [string] $Method = 'GET', [hashtable] $Body,
        [string] $InFile, [int] $TimeoutSeconds = 60)
    $request = @{
        Uri = $Uri; Method = $Method; Authentication = 'Bearer'; Token = $token
        MaximumRedirection = 0; SkipHttpErrorCheck = $true
        TimeoutSec = $TimeoutSeconds; ErrorAction = 'Stop'
        Verbose = $false; Debug = $false
    }
    if ($PSBoundParameters.ContainsKey('Body')) {
        $request.Body = ConvertTo-Json $Body -Depth 50 -Compress
        $request.ContentType = 'application/json'
    }
    if ($InFile) { $request.InFile = $InFile; $request.ContentType = 'application/zip' }
    try { $response = Invoke-WebRequest @request }
    catch { throw "HTTP $Method failed or timed out (details suppressed)." }
    if ([int]$response.StatusCode -notin @(200, 201, 202, 204)) {
        throw "HTTP $Method returned status $([int]$response.StatusCode)."
    }
    return $response
}

function Invoke-HostedArm {
    param([string] $Path = '', [string] $Method = 'GET', [hashtable] $Properties)
    $request = @{ Uri = "$siteUrl$Path$version"; Method = $Method }
    if ($PSBoundParameters.ContainsKey('Properties')) {
        $request.Body = @{ properties = $Properties }
    }
    $response = Invoke-HostedHttp @request
    try { return ($response.Content | ConvertFrom-Json -AsHashtable) }
    catch { throw 'ARM returned missing or invalid JSON (details suppressed).' }
}

function Get-HostedRestrictions {
    $config = (Invoke-HostedArm -Path '/config/web').properties
    $result = @{}
    foreach ($field in $fields) {
        if (-not $config.ContainsKey($field)) { throw "ARM omitted required restriction property $field." }
        $result[$field] = $config[$field]
    }
    return $result
}

function Assert-HostedBasicDisabled {
    $policy = Invoke-HostedArm -Path '/basicPublishingCredentialsPolicies/scm'
    if ($policy.properties.allow -isnot [bool] -or $policy.properties.allow) {
        throw 'SCM basic publishing must remain explicitly false.'
    }
}

function Wait-HostedNetwork {
    param([string] $Expected)
    for ($attempt = 0; $attempt -lt 12; $attempt++) {
        if ((Invoke-HostedArm).properties.publicNetworkAccess -ceq $Expected) { return }
        if ($attempt -lt 11) { Start-Sleep -Seconds 5 }
    }
    throw "Network verification failed: expected $Expected."
}

function ConvertTo-HostedCanonical {
    param($Value)
    if ($null -eq $Value) { return $null }
    if ($Value -is [System.Collections.IDictionary]) {
        $normalized = [ordered]@{}
        foreach ($key in @($Value.Keys | Sort-Object)) {
            $normalized[$key] = ConvertTo-HostedCanonical $Value[$key]
        }
        return $normalized
    }
    if ($Value -is [array]) {
        $normalized = @($Value | ForEach-Object { ConvertTo-HostedCanonical $_ })
        return ,$normalized
    }
    return $Value
}

function Assert-HostedIsolated {
    $current = Get-HostedRestrictions
    if ($current.ipSecurityRestrictionsDefaultAction -cne 'Deny' -or
        @($current.ipSecurityRestrictions | Where-Object { $_.action -cne 'Deny' }).Count -ne 0 -or
        $current.scmIpSecurityRestrictionsDefaultAction -cne 'Deny' -or
        $current.scmIpSecurityRestrictionsUseMain -isnot [bool] -or
        $current.scmIpSecurityRestrictionsUseMain) {
        throw 'Deployment ingress isolation verification failed.'
    }
    $allows = @($current.scmIpSecurityRestrictions | Where-Object { $_.action -ceq 'Allow' })
    if ($allows.Count -ne 1 -or $allows[0].ipAddress -cne "$RunnerIpv4/32" -or
        $allows[0].name -cne 'ContosoHostedReleaseRunner' -or
        ($allows[0].ContainsKey('headers') -and $null -ne $allows[0].headers -and $allows[0].headers.Count -gt 0) -or
        ($allows[0].ContainsKey('tag') -and $allows[0].tag -cne 'Default') -or
        @($current.scmIpSecurityRestrictions | Where-Object { $_.action -cnotin @('Allow', 'Deny') }).Count -gt 0) {
        throw 'SCM must allow only the actual runner /32.'
    }
}

function Get-HostedPollingUri {
    param($Location, [uri] $ScmBase)
    $values = @($Location)
    if ($values.Count -ne 1 -or [string]::IsNullOrWhiteSpace([string]$values[0])) {
        throw 'SCM did not return exactly one polling Location.'
    }
    $uri = $null
    if (-not [uri]::TryCreate($ScmBase, [string]$values[0], [ref]$uri) -or
        $uri.Scheme -cne 'https' -or $uri.DnsSafeHost -ine $ScmBase.DnsSafeHost -or
        $uri.Port -ne 443 -or $uri.UserInfo -or $uri.Fragment -or
        $uri.AbsolutePath -cnotmatch '^/api/deployments/[a-zA-Z0-9_-]+/?$' -or $uri.Query) {
        throw 'Untrusted SCM polling destination rejected.'
    }
    return $uri.AbsoluteUri
}

# Require canonical dotted-decimal public unicast IPv4, not a CIDR, DNS name or
# permissive IPAddress.Parse shorthand. The caller must discover its actual egress.
$address = $null
if ($RunnerIpv4 -cnotmatch '^(0|[1-9]\d{0,2})(\.(0|[1-9]\d{0,2})){3}$' -or
    -not [Net.IPAddress]::TryParse($RunnerIpv4, [ref]$address) -or
    $address.AddressFamily -ne [Net.Sockets.AddressFamily]::InterNetwork) {
    throw 'RunnerIpv4 must be a canonical public IPv4 address.'
}
$octets = $address.GetAddressBytes()
if ($octets[0] -in @(0, 10, 127) -or $octets[0] -ge 224 -or
    ($octets[0] -eq 169 -and $octets[1] -eq 254) -or
    ($octets[0] -eq 172 -and $octets[1] -ge 16 -and $octets[1] -le 31) -or
    ($octets[0] -eq 192 -and $octets[1] -eq 168) -or
    ($octets[0] -eq 100 -and $octets[1] -ge 64 -and $octets[1] -le 127)) {
    throw 'RunnerIpv4 must be public unicast IPv4.'
}
$zip = Get-Item -LiteralPath $ZipPath
if ($zip.PSIsContainer -or $zip.Extension -ine '.zip' -or $zip.Length -eq 0) {
    throw 'ZipPath must be an existing nonempty ZIP file.'
}
$archive = [IO.Compression.ZipFile]::OpenRead($zip.FullName)
try { if ($archive.Entries.Count -eq 0) { throw 'Deployment ZIP is empty.' } }
finally { $archive.Dispose() }

$changed = $false
$original = $null
$failure = $null
$cleanupFailure = $null
try {
    $account = Invoke-HostedAzJson -Arguments @('account', 'show', '--subscription', $subscription)
    if ($account.id -ine $subscription -or $account.tenantId -ine $tenant -or
        $account.environmentName -cne 'AzureCloud') {
        throw 'Azure account does not match the authorized tenant/subscription/cloud.'
    }
    $credential = Invoke-HostedAzJson -Arguments @('account', 'get-access-token',
        '--subscription', $subscription, '--tenant', $tenant, '--resource', 'https://management.azure.com/')
    if ([string]::IsNullOrWhiteSpace($credential.accessToken)) { throw 'Azure CLI returned no access token.' }
    $token = ConvertTo-SecureString $credential.accessToken -AsPlainText -Force
    $credential.Clear()
    $site = Invoke-HostedArm
    if ($site.properties.publicNetworkAccess -cne 'Disabled') {
        throw 'Site publicNetworkAccess must initially be Disabled.'
    }
    Assert-HostedBasicDisabled
    $original = Get-HostedRestrictions
    $hosts = @($site.properties.enabledHostNames | Where-Object {
        $_ -cmatch '^[a-z0-9-]+\.scm(?:\.[a-z0-9-]+)?\.azurewebsites\.net$'
    })
    if ($hosts.Count -ne 1) { throw 'ARM must return exactly one trusted SCM hostname.' }
    $scmBase = [uri]"https://$($hosts[0])/"
    $isolated = @{
        ipSecurityRestrictions = @()
        ipSecurityRestrictionsDefaultAction = 'Deny'
        scmIpSecurityRestrictions = @(@{
            ipAddress = "$RunnerIpv4/32"; action = 'Allow'; priority = 100
            name = 'ContosoHostedReleaseRunner'; tag = 'Default'
        })
        scmIpSecurityRestrictionsDefaultAction = 'Deny'
        scmIpSecurityRestrictionsUseMain = $false
    }
    # Mark before the first write: an ambiguous response still requires cleanup.
    $changed = $true
    Invoke-HostedArm -Path '/config/web' -Method PATCH -Properties $isolated | Out-Null
    Assert-HostedIsolated
    Assert-HostedBasicDisabled
    Invoke-HostedArm -Method PATCH -Properties @{ publicNetworkAccess = 'Enabled' } | Out-Null
    Wait-HostedNetwork -Expected 'Enabled'
    Assert-HostedIsolated
    Assert-HostedBasicDisabled
    $upload = Invoke-HostedHttp -Uri "${scmBase}api/zipdeploy?isAsync=true" -Method POST `
        -InFile $zip.FullName -TimeoutSeconds $UploadTimeoutSeconds
    if ([int]$upload.StatusCode -ne 202) { throw 'SCM asynchronous ZIP upload must return HTTP 202.' }
    $pollUri = Get-HostedPollingUri -Location $upload.Headers['Location'] -ScmBase $scmBase
    $clock = [Diagnostics.Stopwatch]::StartNew()
    $succeeded = $false
    while ($clock.Elapsed.TotalSeconds -lt $PollTimeoutSeconds) {
        $remaining = [Math]::Max(1, [Math]::Ceiling($PollTimeoutSeconds - $clock.Elapsed.TotalSeconds))
        $poll = Invoke-HostedHttp -Uri $pollUri -TimeoutSeconds ([Math]::Min(60, $remaining))
        if ([int]$poll.StatusCode -ne 200) { throw 'SCM deployment status must return HTTP 200.' }
        try { $deployment = $poll.Content | ConvertFrom-Json -AsHashtable }
        catch { throw 'SCM returned invalid deployment status JSON.' }
        if (-not $deployment.ContainsKey('status') -or $deployment.status -isnot [long] -and
            $deployment.status -isnot [int]) { throw 'SCM returned a nonnumeric deployment status.' }
        switch ($deployment.status) {
            4 { $succeeded = $true }
            3 { throw 'SCM reported deployment failure (status 3).' }
            { $_ -in @(0, 1, 2) } { }
            default { throw 'SCM returned an unknown deployment status.' }
        }
        if ($succeeded) { break }
        $remaining = $PollTimeoutSeconds - $clock.Elapsed.TotalSeconds
        if ($remaining -gt 0) { Start-Sleep -Seconds ([Math]::Min($PollIntervalSeconds, $remaining)) }
    }
    if (-not $succeeded) { throw 'SCM deployment polling timed out; remote deployment outcome is unknown.' }
}
catch { $failure = $_.Exception.Message }
finally {
    if ($changed) {
        try {
            # Never restore previous public allows until PNA is confirmed Disabled.
            Invoke-HostedArm -Method PATCH -Properties @{ publicNetworkAccess = 'Disabled' } | Out-Null
            Wait-HostedNetwork -Expected 'Disabled'
            Invoke-HostedArm -Path '/config/web' -Method PATCH -Properties $original | Out-Null
            $restored = Get-HostedRestrictions
            $expectedJson = ConvertTo-Json (ConvertTo-HostedCanonical $original) -Depth 50 -Compress
            $actualJson = ConvertTo-Json (ConvertTo-HostedCanonical $restored) -Depth 50 -Compress
            if ($actualJson -cne $expectedJson) { throw 'Original access restrictions were not restored.' }
            Wait-HostedNetwork -Expected 'Disabled'
            Assert-HostedBasicDisabled
        }
        catch { $cleanupFailure = $_.Exception.Message }
    }
    if ($null -ne $token) { $token.Dispose(); $token = $null }
}
if ($cleanupFailure) {
    throw "Hosted SCM cleanup failed: $cleanupFailure Deployment outcome: $(if ($failure) { $failure } else { 'SCM succeeded' }). Manual fail-closed recovery required."
}
if ($failure) { throw "Hosted SCM deployment failed: $failure" }
[pscustomobject]@{ AppName = $AppName; DeploymentStatus = 'Succeeded'; PublicNetworkAccess = 'Disabled'; RestrictionsRestored = $true }
