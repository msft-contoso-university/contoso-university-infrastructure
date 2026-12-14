#requires -Version 7.4
<#
.SYNOPSIS
Reverify two immutable Dev packages, apply the reviewed SQL scripts, deploy API then web.
.DESCRIPTION
Requires definition 7 on protected main, an existing federated Azure CLI login,
the separately bootstrapped frontend client ID, and an exclusive Dev environment
lock. The parent must capture the network snapshot BEFORE invoking this script and
run independent always/fresh-job network recovery, including after cancellation.
Never enable tracing, transcripts or HTTP diagnostics around this script.
Success is deployment provenance, NOT application, SQL data or telemetry acceptance.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][long] $FrontendBuildId,
    [Parameter(Mandatory)][long] $BackendBuildId,
    [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string] $PackageRoot,
    [Parameter(Mandatory)][guid] $FrontendClientId
)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
# The shared preflight owns metadata HTTP timeout/redirect policy and verification.
$subscription = 'b6f10878-9f8a-4b3f-8bc5-3464cdd79c77'
$tenant = '16b3c013-d300-468d-ac64-7eda0820b6d3'
$group = 'rg-contoso-university-dev-wus3'
$root = "/subscriptions/$subscription/resourceGroups/$group"
$webName = 'app-contoso-university-web-dev-wus3'
$apiName = 'app-contoso-university-api-dev-wus3'
$webId = "$root/providers/Microsoft.Web/sites/$webName"
$apiId = "$root/providers/Microsoft.Web/sites/$apiName"
$releaseIdentityId = "$root/providers/Microsoft.ManagedIdentity/userAssignedIdentities/id-contoso-university-dev-release"
$identityId = "$root/providers/Microsoft.ManagedIdentity/userAssignedIdentities/id-contoso-university-api-dev"
$sqlName = 'sql-contosouniversity-dev-wus3'
$sqlId = "$root/providers/Microsoft.Sql/servers/$sqlName"
$sqlHost = "$sqlName.database.windows.net"
$database = 'sqldb-university-dev'
$dbId = "$sqlId/databases/$database"
$armToken = $null
$sqlToken = $null
$sqlChanged = $false
$ruleAttempted = $false
$failure = $null
$cleanupFailure = $null
$stage = 'input validation'

function Invoke-DevAz {
    param([string[]] $Arguments)
    $PSNativeCommandUseErrorActionPreference = $false
    try { $text = & az @Arguments --only-show-errors --output json 2>$null }
    catch { throw 'Azure CLI invocation failed; details suppressed.' }
    if ($LASTEXITCODE -ne 0) { throw 'Azure CLI operation failed; details suppressed.' }
    try { return ($text -join "`n" | ConvertFrom-Json -AsHashtable) }
    catch { throw 'Azure CLI response invalid; details suppressed.' }
}
function Invoke-DevArm {
    param([string] $Id, [string] $Version, [string] $Method = 'GET', [hashtable] $Properties,
        [switch] $ExpandAdministrators)
    # Never accept nextLink or an arbitrary remote URL as an authenticated destination.
    if (-not $Id.StartsWith("$root/", [StringComparison]::OrdinalIgnoreCase) -or
        $Id -match '[?#]' -or $Id.Contains('..')) { throw 'Unauthorized ARM destination.' }
    $request = @{
        Uri = "https://management.azure.com${Id}?api-version=$Version"
        Method = $Method; Authentication = 'Bearer'; Token = $armToken
        MaximumRedirection = 0; TimeoutSec = 60; SkipHttpErrorCheck = $true
        ErrorAction = 'Stop'; Verbose = $false; Debug = $false
    }
    if ($ExpandAdministrators) { $request.Uri += '&$expand=administrators' }
    if ($PSBoundParameters.ContainsKey('Properties')) {
        $request.Body = @{ properties = $Properties } | ConvertTo-Json -Depth 40 -Compress
        $request.ContentType = 'application/json'
    }
    try { $response = Invoke-WebRequest @request }
    catch { throw 'ARM transport failed; details suppressed.' }
    if ([int]$response.StatusCode -notin @(200, 201, 202, 204)) {
        throw "ARM operation returned HTTP $([int]$response.StatusCode)."
    }
    if ([int]$response.StatusCode -eq 202) {
        $operationValues = $null
        if (-not $response.Headers.TryGetValues('Azure-AsyncOperation', [ref]$operationValues)) {
            throw 'ARM operation URL missing.'
        }
        $operationUrl = [string](@($operationValues)[0])
        $operationUri = $null
        if (-not [uri]::TryCreate($operationUrl, [UriKind]::Absolute, [ref]$operationUri) -or
            $operationUri.Scheme -cne 'https' -or $operationUri.Host -cne 'management.azure.com' -or
            -not $operationUri.AbsolutePath.StartsWith(
                "/subscriptions/$subscription/resourceGroups/$group/providers/Microsoft.Sql/",
                [StringComparison]::OrdinalIgnoreCase)) {
            throw 'Untrusted ARM operation URL.'
        }
        for ($i = 0; $i -lt 60; $i++) {
            try {
                $operation = Invoke-WebRequest -Uri $operationUri.AbsoluteUri -Method GET `
                    -Authentication Bearer -Token $armToken -MaximumRedirection 0 -TimeoutSec 60 `
                    -SkipHttpErrorCheck -ErrorAction Stop -Verbose:$false -Debug:$false
            }
            catch { throw 'ARM operation polling failed; details suppressed.' }
            if ([int]$operation.StatusCode -ne 200) { throw "ARM operation polling returned HTTP $([int]$operation.StatusCode)." }
            try { $operationState = ($operation.Content | ConvertFrom-Json -AsHashtable).status }
            catch { throw 'ARM operation response invalid; details suppressed.' }
            if ($operationState -ceq 'Succeeded') { break }
            if ($operationState -in @('Failed', 'Canceled')) { throw 'ARM operation did not succeed.' }
            if ($i -eq 59) { throw 'ARM operation polling timed out.' }
            Start-Sleep -Seconds 5
        }
    }
    if ([string]::IsNullOrWhiteSpace($response.Content) -or [int]$response.StatusCode -eq 202) { return @{} }
    try { $result = $response.Content | ConvertFrom-Json -AsHashtable }
    catch { throw 'ARM JSON invalid; details suppressed.' }
    if ($result.ContainsKey('nextLink') -and $result.nextLink) {
        throw 'Incomplete ARM enumeration rejected.'
    }
    return $result
}
function Assert-DevResource {
    param($Resource, [string] $Id, [string] $Type)
    if ($Resource.id -ine $Id -or $Resource.type -ine $Type) {
        throw 'ARM resource identity/type mismatch.'
    }
}
function Assert-DevGuid {
    param($Value)
    $parsed = [guid]::Empty
    if (-not [guid]::TryParse([string]$Value, [ref]$parsed) -or $parsed -eq [guid]::Empty) {
        throw 'Missing or invalid identity GUID.'
    }
}
function Assert-DevPublicIpv4 {
    param([string] $Value)
    $ip = $null
    if ($Value -cnotmatch '^(0|[1-9]\d{0,2})(\.(0|[1-9]\d{0,2})){3}$' -or
        -not [Net.IPAddress]::TryParse($Value, [ref]$ip) -or
        $ip.AddressFamily -ne [Net.Sockets.AddressFamily]::InterNetwork) {
        throw 'Expected canonical public IPv4.'
    }
    $b = $ip.GetAddressBytes()
    if ($b[0] -in @(0, 10, 127) -or $b[0] -ge 224 -or
        ($b[0] -eq 100 -and $b[1] -ge 64 -and $b[1] -le 127) -or
        ($b[0] -eq 169 -and $b[1] -eq 254) -or
        ($b[0] -eq 172 -and $b[1] -ge 16 -and $b[1] -le 31) -or
        ($b[0] -eq 192 -and ($b[1] -in @(0, 168) -or ($b[1] -eq 88 -and $b[2] -eq 99))) -or
        ($b[0] -eq 198 -and ($b[1] -in @(18, 19) -or ($b[1] -eq 51 -and $b[2] -eq 100))) -or
        ($b[0] -eq 203 -and $b[1] -eq 0 -and $b[2] -eq 113)) {
        throw 'Expected public unicast IPv4.'
    }
}
function Assert-DevFirewall {
    $rules = Invoke-DevArm "$sqlId/firewallRules" '2023-08-01'
    foreach ($rule in $rules.value) {
        if ($rule.name -ieq $ruleName) { throw 'Owned firewall rule already exists; recover before retrying.' }
        Assert-DevResource $rule "$sqlId/firewallRules/$($rule.name)" 'Microsoft.Sql/servers/firewallRules'
        if ($rule.properties.startIpAddress -cne $rule.properties.endIpAddress) {
            throw 'Preexisting SQL address range makes public ingress unsafe.'
        }
        Assert-DevPublicIpv4 $rule.properties.startIpAddress
    }
}
function Wait-DevSqlNetwork {
    param([string] $Expected)
    for ($i = 0; $i -lt 60; $i++) {
        if ((Invoke-DevArm $sqlId '2023-08-01').properties.publicNetworkAccess -ceq $Expected) { return }
        if ($i -lt 59) { Start-Sleep -Seconds 5 }
    }
    throw 'SQL network readback failed.'
}
function Import-DevSqlModule {
    $required = [version]'22.4.5.1'
    if (-not @(Get-Module -ListAvailable -Name SqlServer | Where-Object Version -EQ $required).Count) {
        $source = 'https://packagefeedproxy.microsoft.io/powershell/v2'
        $repoName = 'ContosoDevReleaseApproved'
        $repo = Get-PSRepository -Name $repoName -ErrorAction SilentlyContinue
        if ($repo -and $repo.SourceLocation.TrimEnd('/') -cne $source) {
            throw 'SQL module repository does not match the approved source.'
        }
        $registered = $false
        try {
            if (-not $repo) {
                Register-PSRepository -Name $repoName -SourceLocation $source -InstallationPolicy Trusted -ErrorAction Stop
                $registered = $true
            }
            Install-Module -Name SqlServer -RequiredVersion $required -Repository $repoName `
                -Scope CurrentUser -Force -AllowClobber -ErrorAction Stop | Out-Null
        }
        finally {
            if ($registered) { Unregister-PSRepository -Name $repoName -ErrorAction Stop }
        }
    }
    Import-Module -FullyQualifiedName @{ ModuleName = 'SqlServer'; RequiredVersion = $required } -Force -ErrorAction Stop
}
function Set-DevSettings {
    param([string] $Id, [hashtable] $Settings)
    Invoke-DevArm "$Id/config/appsettings" '2024-11-01' PUT $Settings | Out-Null
    $actual = (Invoke-DevArm "$Id/config/appsettings/list" '2024-11-01' POST).properties
    foreach ($key in $Settings.Keys) {
        if (-not $actual.ContainsKey($key) -or $actual[$key] -cne $Settings[$key]) {
            throw 'App settings readback mismatch; values suppressed.'
        }
    }
    if ($Id -eq $webId -and $actual.ContainsKey('URLAPI')) { throw 'Legacy URLAPI was not removed.' }
}

try {
    $releaseBuild = 0L
    if ($env:BUILD_SOURCEBRANCH -cne 'refs/heads/main' -or $env:SYSTEM_DEFINITIONID -cne '7' -or
        $env:BUILD_BUILDID -cnotmatch '^[1-9][0-9]*$' -or
        -not [long]::TryParse($env:BUILD_BUILDID, [ref]$releaseBuild) -or
        $FrontendBuildId -lt 1 -or $BackendBuildId -lt 1 -or $FrontendClientId -eq [guid]::Empty -or
        $env:SYSTEM_COLLECTIONURI -cne 'https://dev.azure.com/contoso-uni/' -or
        $env:SYSTEM_TEAMPROJECTID -cne 'cc42152b-659c-4559-abc5-0da15b8e02fd' -or
        [string]::IsNullOrWhiteSpace($env:SYSTEM_ACCESSTOKEN)) {
        throw 'Release requires authorized protected-main definition 7, positive IDs and reviewed frontend client ID.'
    }
    $ruleName = "ContosoHostedReleaseRunner-$releaseBuild"
    $packageDirectory = (Get-Item -LiteralPath $PackageRoot).FullName
    if (-not (Test-Path -LiteralPath $packageDirectory -PathType Container)) { throw 'PackageRoot must be a directory.' }
    $stage = 'package provenance'
    $packages = @{}
    foreach ($app in @('frontend', 'backend')) {
        $pipeline = if ($app -eq 'frontend') { 2 } else { 3 }
        $build = if ($app -eq 'frontend') { $FrontendBuildId } else { $BackendBuildId }
        $directory = Join-Path $packageDirectory "$app-package"
        $verified = @(& (Join-Path $PSScriptRoot 'Invoke-ReleasePackagePreflight.ps1') `
            -Application $app -PipelineId $pipeline -BuildId $build -Dev `
            -PackageDirectory $directory -CollectionUri $env:SYSTEM_COLLECTIONURI `
            -ProjectId $env:SYSTEM_TEAMPROJECTID -AccessToken $env:SYSTEM_ACCESSTOKEN)
        if ($verified.Count -ne 1) { throw 'Package verifier must return exactly one result.' }
        $p = $verified[0]
        # Current helper returns archive (a canonical filename), not archivePath.
        if ($p.application -cne $app -or $p.pipelineId -ne $pipeline -or $p.buildId -ne $build -or
            $p.sourceVersion -cnotmatch '^[0-9a-f]{40}$' -or $p.sha256 -cnotmatch '^[0-9a-f]{64}$' -or
            $p.archive -cne "$app-$build.zip") { throw 'Invalid package verifier result.' }
        # Explicit output allowlist: future helper diagnostics must not leak into
        # the release result. Do not copy metadata/repository/token objects here.
        $packages[$app] = @{
            Provenance = [pscustomobject]@{
                application = $p.application; pipelineId = $p.pipelineId; buildId = $p.buildId
                sourceVersion = $p.sourceVersion; archive = $p.archive; sha256 = $p.sha256
            }
            Zip = Join-Path $directory $p.archive
        }
    }

    $stage = 'Azure target and identity validation'
    $account = Invoke-DevAz @('account', 'show', '--subscription', $subscription)
    if ($account.id -ine $subscription -or $account.tenantId -ine $tenant -or
        $account.environmentName -cne 'AzureCloud') { throw 'Unauthorized Azure account.' }
    $credential = Invoke-DevAz -Arguments @('account', 'get-access-token', '--subscription', $subscription,
        '--resource', 'https://management.azure.com/')
    # Bind the authenticated token to the release identity in the new Dev group.
    $segment = $credential.accessToken.Split('.')[1].Replace('-', '+').Replace('_', '/')
    $segment = $segment.PadRight($segment.Length + (4 - $segment.Length % 4) % 4, '=')
    $claims = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($segment)) | ConvertFrom-Json -AsHashtable
    if ($claims.tid -ine $tenant) { throw 'Unexpected release identity tenant.' }
    Assert-DevGuid $claims.oid
    $armToken = ConvertTo-SecureString $credential.accessToken -AsPlainText -Force
    $credential.Clear()
    $releaseIdentity = Invoke-DevArm $releaseIdentityId '2023-01-31'
    Assert-DevResource $releaseIdentity $releaseIdentityId 'Microsoft.ManagedIdentity/userAssignedIdentities'
    $releasePrincipal = $releaseIdentity.properties.principalId
    Assert-DevGuid $releasePrincipal
    if ($releaseIdentity.location -cne 'westus3' -or $releaseIdentity.properties.tenantId -ine $tenant -or
        $claims.oid -ine $releasePrincipal) { throw 'Unexpected release identity.' }

    $sites = @{}
    $settings = @{}
    foreach ($id in @($webId, $apiId)) {
        $site = Invoke-DevArm $id '2024-11-01'
        Assert-DevResource $site $id 'Microsoft.Web/sites'
        if ($site.properties.publicNetworkAccess -cne 'Disabled' -or
            'linux' -cnotin $site.kind.Split(',') -or $site.identity.tenantId -ine $tenant) {
            throw 'Unexpected app network/platform/identity state.'
        }
        Assert-DevGuid $site.identity.principalId
        if ($site.identity.principalId -ieq $releasePrincipal -or
            $site.properties.defaultHostName -cnotmatch '^[a-z0-9-]+(?:\.[a-z0-9-]+)?\.azurewebsites\.net$') {
            throw 'Unexpected app principal or hostname.'
        }
        if ($id -eq $webId -and $site.identity.type -cne 'SystemAssigned') { throw 'Frontend requires SAMI.' }
        if ($id -eq $apiId -and $site.identity.type -cne 'SystemAssigned, UserAssigned') {
            throw 'Unexpected API identity bindings.'
        }
        foreach ($policyName in @('scm', 'ftp')) {
            $policy = Invoke-DevArm "$id/basicPublishingCredentialsPolicies/$policyName" '2024-11-01'
            if ($policy.properties.allow -isnot [bool] -or $policy.properties.allow) { throw 'Basic publishing must be false.' }
        }
        $config = Invoke-DevArm "$id/config/web" '2024-11-01'
        if ($config.properties.linuxFxVersion -cne 'DOTNETCORE|10.0') { throw 'Expected Linux .NET 10.' }
        $settings[$id] = (Invoke-DevArm "$id/config/appsettings/list" '2024-11-01' POST).properties
        if ($settings[$id] -isnot [hashtable]) { throw 'Missing app settings.' }
        $sites[$id] = $site
    }
    $identity = Invoke-DevArm $identityId '2023-01-31'
    Assert-DevResource $identity $identityId 'Microsoft.ManagedIdentity/userAssignedIdentities'
    Assert-DevGuid $identity.properties.clientId
    Assert-DevGuid $identity.properties.principalId
    $sqlClientId = ([guid]$identity.properties.clientId).ToString()
    $identityBindingKey = @($sites[$apiId].identity.userAssignedIdentities.Keys |
        Where-Object { $_ -ieq $identityId })
    if ($identity.properties.tenantId -ine $tenant -or
        $identity.properties.principalId -ieq $releasePrincipal -or
        $sqlClientId -ieq $FrontendClientId.ToString() -or
        $identityBindingKey.Count -ne 1) {
        throw 'Unexpected SQL runtime identity.'
    }
    $sql = Invoke-DevArm $sqlId '2023-08-01'
    Assert-DevResource $sql $sqlId 'Microsoft.Sql/servers'
    if ($sql.properties.publicNetworkAccess -cne 'Disabled' -or
        $sql.properties.fullyQualifiedDomainName -cne $sqlHost) {
        throw 'Unsafe SQL server network or hostname.'
    }
    $admin = (Invoke-DevArm "$sqlId/administrators/ActiveDirectory" '2023-08-01').properties
    $entraOnly = (Invoke-DevArm "$sqlId/azureADOnlyAuthentications/Default" '2023-08-01').properties
    if ($admin.sid -ine $releasePrincipal -or $admin.tenantId -ine $tenant -or
        $admin.administratorType -cne 'ActiveDirectory' -or
        $entraOnly.azureADOnlyAuthentication -isnot [bool] -or -not $entraOnly.azureADOnlyAuthentication) {
        throw 'SQL requires the approved Entra-only application administrator.'
    }
    $db = Invoke-DevArm $dbId '2023-08-01'
    Assert-DevResource $db $dbId 'Microsoft.Sql/servers/databases'
    Assert-DevFirewall
    $stage = 'Front Door discovery'
    $profiles = Invoke-DevArm "$root/providers/Microsoft.Cdn/profiles" '2024-02-01'
    $hosts = @(
        foreach ($profile in $profiles.value) {
            Assert-DevResource $profile "$root/providers/Microsoft.Cdn/profiles/$($profile.name)" 'Microsoft.Cdn/profiles'
            $endpoints = Invoke-DevArm "$($profile.id)/afdEndpoints" '2024-02-01'
            foreach ($endpoint in $endpoints.value) {
                Assert-DevResource $endpoint "$($profile.id)/afdEndpoints/$($endpoint.name.Split('/')[-1])" 'Microsoft.Cdn/profiles/afdEndpoints'
                if ($endpoint.properties.hostName -cnotmatch '^(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+azurefd\.net$') {
                    throw 'Untrusted Front Door hostname.'
                }
                $endpoint.properties.hostName
            }
        }
    )
    if ($hosts.Count -ne 1) { throw 'Expected exactly one authorized Front Door endpoint.' }
    $stage = 'runner discovery'
    try {
        $ipResponse = Invoke-WebRequest -Uri 'https://api.ipify.org/' -Method GET -TimeoutSec 30 `
            -MaximumRedirection 0 -SkipHttpErrorCheck -ErrorAction Stop -Verbose:$false -Debug:$false
    }
    catch { throw 'Runner address discovery failed.' }
    if ([int]$ipResponse.StatusCode -ne 200) { throw 'Runner address discovery failed.' }
    $runnerIp = $ipResponse.Content.Trim()
    Assert-DevPublicIpv4 $runnerIp

    $stage = 'SQL module and token preparation'
    Import-DevSqlModule
    $credential = Invoke-DevAz -Arguments @('account', 'get-access-token', '--subscription', $subscription,
        '--resource', 'https://database.windows.net/')
    if ([string]::IsNullOrWhiteSpace($credential.accessToken)) { throw 'Missing SQL access token.' }
    $sqlToken = $credential.accessToken
    $credential.Clear()
    $sqlArguments = @{
        ServerInstance = $sqlHost
        Database = $database; AccessToken = $sqlToken; AbortOnError = $true
        ErrorAction = 'Stop'; ConnectionTimeout = 30; QueryTimeout = 120
        Verbose = $false; Debug = $false; WarningAction = 'SilentlyContinue'; InformationAction = 'SilentlyContinue'
    }
    # Everything above this point is validation, discovery or local module setup.
    $stage = 'SQL schema'
    try {
        # Recheck just before opening; the parent must hold the exclusive Dev lock.
        Wait-DevSqlNetwork 'Disabled'
        Assert-DevFirewall
        $sqlChanged = $true
        Invoke-DevArm $sqlId '2023-08-01' PATCH @{ publicNetworkAccess = 'Enabled' } | Out-Null
        Wait-DevSqlNetwork 'Enabled'
        $ruleAttempted = $true
        Invoke-DevArm "$sqlId/firewallRules/$ruleName" '2023-08-01' PUT @{
            startIpAddress = $runnerIp; endIpAddress = $runnerIp
        } | Out-Null
        $rule = Invoke-DevArm "$sqlId/firewallRules/$ruleName" '2023-08-01'
        if ($rule.properties.startIpAddress -cne $runnerIp -or $rule.properties.endIpAddress -cne $runnerIp) {
            throw 'Runner firewall readback failed.'
        }
        foreach ($file in @('001-dev-baseline.sql', '002-dev-synthetic-records.sql', '003-dev-runtime-access.sql')) {
            $variables = @("DatabaseName=$database")
            if ($file -ceq '003-dev-runtime-access.sql') { $variables += "BackendClientId=$sqlClientId" }
            Invoke-Sqlcmd @sqlArguments -InputFile (Join-Path $packageDirectory "backend-package/database/$file") `
                -Variable $variables | Out-Null
        }
        # Metadata verification: exact SID/type, five object SELECTs, five database
        # DENYs, no elevated memberships or extra grants (CONNECT is harmless).
        $verifyQuery = @'
SET NOCOUNT ON;
IF DB_NAME() <> N'$(DatabaseName)' THROW 51100, 'Wrong database.', 1;
DECLARE @id int = DATABASE_PRINCIPAL_ID(N'contoso-university-backend-runtime');
IF @id IS NULL OR NOT EXISTS (
    SELECT 1 FROM sys.database_principals WHERE principal_id = @id AND type = 'E'
    AND sid = CONVERT(binary(16), CONVERT(uniqueidentifier, N'$(BackendClientId)')))
    THROW 51101, 'Runtime identity mismatch.', 1;
IF EXISTS (SELECT 1 FROM sys.database_role_members WHERE member_principal_id = @id)
    THROW 51102, 'Runtime role membership is not allowed.', 1;
IF EXISTS (SELECT 1 FROM sys.schemas WHERE principal_id = @id)
    OR EXISTS (SELECT 1 FROM sys.objects WHERE principal_id = @id)
    THROW 51106, 'Runtime ownership is not allowed.', 1;
IF (SELECT COUNT(*) FROM sys.database_permissions WHERE grantee_principal_id = @id
    AND class = 1 AND minor_id = 0 AND permission_name = 'SELECT' AND state = 'G'
    AND major_id IN (OBJECT_ID(N'dbo.tbl_Student'), OBJECT_ID(N'dbo.tbl_Instructor'),
        OBJECT_ID(N'dbo.tbl_Department'), OBJECT_ID(N'dbo.tbl_Course'), OBJECT_ID(N'dbo.tbl_StudentCourse'))) <> 5
    THROW 51103, 'Expected exactly five runtime SELECT grants.', 1;
IF (SELECT COUNT(*) FROM sys.database_permissions WHERE grantee_principal_id = @id
    AND class = 0 AND state = 'D' AND permission_name IN
    ('INSERT', 'UPDATE', 'DELETE', 'CREATE TABLE', 'ALTER ANY SCHEMA')) <> 5
    THROW 51104, 'Runtime write and DDL denies missing.', 1;
IF EXISTS (SELECT 1 FROM sys.database_permissions WHERE grantee_principal_id = @id AND NOT (
    (class = 1 AND minor_id = 0 AND state = 'G' AND permission_name = 'SELECT' AND major_id IN
        (OBJECT_ID(N'dbo.tbl_Student'), OBJECT_ID(N'dbo.tbl_Instructor'), OBJECT_ID(N'dbo.tbl_Department'),
         OBJECT_ID(N'dbo.tbl_Course'), OBJECT_ID(N'dbo.tbl_StudentCourse')))
    OR (class = 0 AND state = 'D' AND permission_name IN
        ('INSERT', 'UPDATE', 'DELETE', 'CREATE TABLE', 'ALTER ANY SCHEMA'))
    OR (class = 0 AND state = 'G' AND permission_name = 'CONNECT')))
    THROW 51105, 'Unexpected runtime permission.', 1;
SELECT CAST(1 AS int) AS Verified;
'@
        $verifiedSql = @(Invoke-Sqlcmd @sqlArguments -Query $verifyQuery `
            -Variable @("DatabaseName=$database", "BackendClientId=$sqlClientId"))
        if ($verifiedSql.Count -ne 1 -or $verifiedSql[0].Verified -ne 1) { throw 'Runtime verification returned no evidence.' }
    }
    finally {
        if ($sqlChanged) {
            try {
                # Disable and read back FIRST. Never remove our rule while PNA is
                # enabled or unknown. Independent recovery handles interruptions.
                Invoke-DevArm $sqlId '2023-08-01' PATCH @{ publicNetworkAccess = 'Disabled' } | Out-Null
                Wait-DevSqlNetwork 'Disabled'
                if ($ruleAttempted) {
                    Invoke-DevArm "$sqlId/firewallRules/$ruleName" '2023-08-01' DELETE | Out-Null
                    $remaining = Invoke-DevArm "$sqlId/firewallRules" '2023-08-01'
                    if (@($remaining.value | Where-Object name -IEQ $ruleName).Count) { throw 'Owned rule remains.' }
                }
            }
            catch { $cleanupFailure = 'SQL ingress cleanup failed; independent fail-closed recovery required.' }
        }
    }
    if ($cleanupFailure) { throw $cleanupFailure }

    $stage = 'AzureDev settings'
    $webSettings = $settings[$webId]
    $webSettings['ASPNETCORE_ENVIRONMENT'] = 'AzureDev'
    $webSettings['Hosting__Mode'] = 'AzureDev'
    $webSettings['Api__BaseUrl'] = "https://$($sites[$apiId].properties.defaultHostName)/"
    $webSettings['Api__Scope'] = 'api://db36f240-838a-4ef2-839a-ed3fb19eab0e/.default'
    $webSettings['AllowedHosts'] = "$($hosts[0]);$($sites[$webId].properties.defaultHostName)"
    $webSettings.Remove('URLAPI')
    $apiSettings = $settings[$apiId]
    $apiSettings['ASPNETCORE_ENVIRONMENT'] = 'AzureDev'
    $apiSettings['Hosting__Mode'] = 'AzureDev'
    $apiSettings['Authentication__TenantId'] = $tenant
    $apiSettings['Authentication__Audience'] = 'db36f240-838a-4ef2-839a-ed3fb19eab0e'
    $apiSettings['Authentication__FrontendClientId'] = $FrontendClientId.ToString()
    $apiSettings['Database__ExpectedName'] = $database
    $apiSettings['AZURE_CLIENT_ID'] = $sqlClientId
    $apiSettings['ConnectionStrings__ContosoUniversityAPIContext'] = "Server=tcp:$sqlHost,1433;Database=$database;Authentication=Active Directory Managed Identity;User Id=$sqlClientId;Encrypt=True;TrustServerCertificate=False"
    Set-DevSettings $apiId $apiSettings
    Set-DevSettings $webId $webSettings
    foreach ($app in @('backend', 'frontend')) {
        $stage = "$app SCM deployment"
        $name = if ($app -ceq 'backend') { $apiName } else { $webName }
        $result = @(& (Join-Path $PSScriptRoot 'Invoke-HostedScmDeployment.ps1') `
            -AppName $name -ZipPath $packages[$app].Zip -RunnerIpv4 $runnerIp)
        if ($result.Count -ne 1 -or $result[0].AppName -cne $name -or $result[0].DeploymentStatus -cne 'Succeeded' -or
            $result[0].PublicNetworkAccess -cne 'Disabled' -or $result[0].RestrictionsRestored -ne $true) {
            throw 'SCM helper did not return verified deployment/cleanup evidence.'
        }
    }
}
catch {
    # Even helper exceptions may contain a remote body. Only our stage is emitted.
    $failure = "Dev application release failed at '$stage'; remote details suppressed."
    if ($stage -like '* SCM deployment') {
        $failure += ' SCM deployment/ingress cleanup is not verified; independent fail-closed recovery is required.'
    }
}
finally {
    if ($null -ne $armToken) { $armToken.Dispose(); $armToken = $null }
    $sqlToken = $null
    if (Get-Variable sqlArguments -ErrorAction SilentlyContinue) { $sqlArguments.Clear() }
}
if ($cleanupFailure) { throw "$failure $cleanupFailure No overall deployment success." }
if ($failure) { throw $failure }
[pscustomobject]@{
    Environment = 'Dev'
    ReleaseBuildId = $releaseBuild
    Frontend = $packages.frontend.Provenance
    Backend = $packages.backend.Provenance
    DeploymentStatus = 'Succeeded'
}
