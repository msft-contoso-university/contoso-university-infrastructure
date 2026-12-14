#requires -Version 7.4
# Dependency-free mocks. No az executable, HTTP request, SQL connection or deployment
# can escape this fixture. Only the two sibling helper boundaries are stubbed; their
# own suites own artifact verification and SCM network restoration coverage.
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$subject = Join-Path $PSScriptRoot '../scripts/Invoke-DevApplicationRelease.ps1'
function Assert-True {
    param([bool] $Condition, [string] $Message)
    if (-not $Condition) { throw "ASSERTION FAILED: $Message" }
}
foreach ($file in @($subject, $PSCommandPath)) {
    $tokens = $null
    $parseErrors = $null
    $null = [System.Management.Automation.Language.Parser]::ParseFile($file, [ref]$tokens, [ref]$parseErrors)
    Assert-True ($parseErrors.Count -eq 0) "PowerShell parser: $file"
}
$temp = Join-Path ([IO.Path]::GetTempPath()) "dev-release-tests-$([guid]::NewGuid())"
$null = New-Item -ItemType Directory -Path $temp
$testSubject = Join-Path $temp 'Invoke-DevApplicationRelease.ps1'
Copy-Item -LiteralPath $subject -Destination $testSubject
# Put mocks next to a temporary copy, never overwrite the real helper scripts.
@'
[CmdletBinding()]
param($Application, $PipelineId, $BuildId, $CollectionUri, $ProjectId, $AccessToken, $PackageDirectory, [switch]$Dev)
Invoke-FixturePreflight @PSBoundParameters
'@ | Set-Content -LiteralPath (Join-Path $temp 'Invoke-ReleasePackagePreflight.ps1')
@'
[CmdletBinding()]
param($AppName, $ZipPath, $RunnerIpv4)
Invoke-FixtureScm @PSBoundParameters
'@ | Set-Content -LiteralPath (Join-Path $temp 'Invoke-HostedScmDeployment.ps1')
$environmentNames = @('BUILD_SOURCEBRANCH', 'SYSTEM_DEFINITIONID', 'BUILD_BUILDID',
    'SYSTEM_COLLECTIONURI', 'SYSTEM_TEAMPROJECTID', 'SYSTEM_ACCESSTOKEN')
$savedEnvironment = @{}
foreach ($name in $environmentNames) { $savedEnvironment[$name] = [Environment]::GetEnvironmentVariable($name) }
$global:devReleaseTest = @{ Passed = 0 }

function Reset-Fixture {
    $t = $global:devReleaseTest
    $t.Root = '/subscriptions/b6f10878-9f8a-4b3f-8bc5-3464cdd79c77/resourceGroups/rg-contoso-university-dev-wus3'
    $t.Tenant = '16b3c013-d300-468d-ac64-7eda0820b6d3'
    $t.Release = '66666666-6666-4666-8666-666666666666'
    $t.ReleaseIdentity = "$($t.Root)/providers/Microsoft.ManagedIdentity/userAssignedIdentities/id-contoso-university-dev-release"
    $t.FrontendClient = '11111111-1111-4111-8111-111111111111'
    $t.FrontendPrincipal = '22222222-2222-4222-8222-222222222222'
    $t.SqlClient = '33333333-3333-4333-8333-333333333333'
    $t.SqlPrincipal = '44444444-4444-4444-8444-444444444444'
    $t.Web = "$($t.Root)/providers/Microsoft.Web/sites/app-contoso-university-web-dev-wus3"
    $t.Api = "$($t.Root)/providers/Microsoft.Web/sites/app-contoso-university-api-dev-wus3"
    $t.Sql = "$($t.Root)/providers/Microsoft.Sql/servers/sql-contosouniversity-dev-wus3"
    $t.Identity = "$($t.Root)/providers/Microsoft.ManagedIdentity/userAssignedIdentities/id-contoso-university-api-dev"
    $t.Profile = "$($t.Root)/providers/Microsoft.Cdn/profiles/afd-dev"
    $t.Rule = 'ContosoHostedReleaseRunner-99'
    $t.Events = [Collections.Generic.List[string]]::new()
    $t.Writes = [Collections.Generic.List[string]]::new()
    $t.Failure = ''
    $t.Ip = '20.30.40.50'
    $t.ModulePresent = $true
    $t.Repo = $null
    $t.Rules = @{}
    $t.Account = @{ id = 'b6f10878-9f8a-4b3f-8bc5-3464cdd79c77'; tenantId = $t.Tenant; environmentName = 'AzureCloud' }
    $payload = @{ tid = $t.Tenant; oid = $t.Release } | ConvertTo-Json -Compress
    $t.ArmToken = 'e30.' + [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($payload)).TrimEnd('=').Replace('+', '-').Replace('/', '_') + '.credential-marker'
    $t.Resources = @{}
    $t.Resources[$t.ReleaseIdentity] = @{ id = $t.ReleaseIdentity; type = 'Microsoft.ManagedIdentity/userAssignedIdentities'
        location = 'westus3'; properties = @{ principalId = $t.Release; tenantId = $t.Tenant } }
    foreach ($id in @($t.Web, $t.Api)) {
        $isWeb = $id -eq $t.Web
        $t.Resources[$id] = @{
            id = $id; type = 'Microsoft.Web/sites'; kind = 'app,linux'
            properties = @{ publicNetworkAccess = 'Disabled'; defaultHostName = "$(if ($isWeb) { 'web' } else { 'api' })-hash.westus3-01.azurewebsites.net" }
            identity = @{ type = $(if ($isWeb) { 'SystemAssigned' } else { 'SystemAssigned, UserAssigned' })
                tenantId = $t.Tenant
                principalId = $(if ($isWeb) { $t.FrontendPrincipal } else { '55555555-5555-4555-8555-555555555555' })
                userAssignedIdentities = @{} }
        }
        $t.Resources["$id/config/web"] = @{ properties = @{ linuxFxVersion = 'DOTNETCORE|10.0' } }
        $t.Resources["$id/config/appsettings/list"] = @{ properties = @{
            APPLICATIONINSIGHTS_CONNECTION_STRING = 'credential-marker-telemetry'
            APPLICATIONINSIGHTS_AUTHENTICATION_STRING = 'Authorization=AAD'
            UnknownSetting = 'preserve-me'; URLAPI = 'legacy'
        } }
        foreach ($policy in @('scm', 'ftp')) {
            $t.Resources["$id/basicPublishingCredentialsPolicies/$policy"] = @{ properties = @{ allow = $false } }
        }
    }
    $liveShapedIdentityKey = $t.Identity.Replace('/resourceGroups/', '/resourcegroups/')
    $t.Resources[$t.Api].identity.userAssignedIdentities[$liveShapedIdentityKey] = @{}
    $t.Resources[$t.Identity] = @{ id = $t.Identity; type = 'Microsoft.ManagedIdentity/userAssignedIdentities'
        properties = @{ clientId = $t.SqlClient; principalId = $t.SqlPrincipal; tenantId = $t.Tenant } }
    $t.Resources[$t.Sql] = @{ id = $t.Sql; type = 'Microsoft.Sql/servers'
        properties = @{ publicNetworkAccess = 'Disabled'; fullyQualifiedDomainName = 'sql-contosouniversity-dev-wus3.database.windows.net'
            administrators = @{ sid = $t.Release; tenantId = $t.Tenant; principalType = 'Application' } } }
    $t.Resources["$($t.Sql)/databases/sqldb-university-dev"] = @{
        id = "$($t.Sql)/databases/sqldb-university-dev"; type = 'Microsoft.Sql/servers/databases'
    }
    $t.Resources["$($t.Sql)/administrators/ActiveDirectory"] = @{ properties = @{
        sid = $t.Release; tenantId = $t.Tenant; administratorType = 'ActiveDirectory'
    } }
    $t.Resources["$($t.Sql)/azureADOnlyAuthentications/Default"] = @{ properties = @{ azureADOnlyAuthentication = $true } }
    $t.Resources["$($t.Root)/providers/Microsoft.Cdn/profiles"] = @{ value = @(
        @{ id = $t.Profile; type = 'Microsoft.Cdn/profiles'; name = 'afd-dev' }
    ) }
    $t.Resources["$($t.Profile)/afdEndpoints"] = @{ value = @(
        @{ id = "$($t.Profile)/afdEndpoints/edge"; type = 'Microsoft.Cdn/profiles/afdEndpoints'; name = 'afd-dev/edge'
            properties = @{ hostName = 'contoso-unique.generated.b01.azurefd.net' } }
    ) }
    $env:BUILD_SOURCEBRANCH = 'refs/heads/main'
    $env:SYSTEM_DEFINITIONID = '7'
    $env:BUILD_BUILDID = '99'
    $env:SYSTEM_COLLECTIONURI = 'https://dev.azure.com/contoso-uni/'
    $env:SYSTEM_TEAMPROJECTID = 'cc42152b-659c-4559-abc5-0da15b8e02fd'
    $env:SYSTEM_ACCESSTOKEN = 'credential-marker-ado'
}
function Invoke-FixturePreflight {
    [CmdletBinding()]
    param($Application, $PipelineId, $BuildId, $CollectionUri, $ProjectId, $AccessToken, $PackageDirectory, [switch]$Dev)
    $t = $global:devReleaseTest
    $t.Events.Add("preflight:$Application")
    Assert-True ($Dev -and $CollectionUri -ceq $env:SYSTEM_COLLECTIONURI -and
        $ProjectId -ceq $env:SYSTEM_TEAMPROJECTID -and $AccessToken -ceq $env:SYSTEM_ACCESSTOKEN) 'Dev preflight uses exact ADO context'
    $pipeline = if ($Application -ceq 'frontend') { 2 } else { 3 }
    $build = if ($Application -ceq 'frontend') { 11 } else { 12 }
    Assert-True ($PipelineId -eq $pipeline -and $BuildId -eq $build -and
        $PackageDirectory -eq (Join-Path $temp "$Application-package")) 'Exact package directory and runtime selected build'
    if ($t.Failure -eq "preflight-$Application") { throw 'credential-marker-provenance-error' }
    [pscustomobject]@{
        application = $Application; pipelineId = $PipelineId; buildId = $BuildId
        sourceVersion = 'a' * 40; sha256 = 'b' * 64
        archive = $(if ($t.Failure -eq 'bad-verifier-result') { '../escape.zip' } else { "$Application-$BuildId.zip" })
    }
}
function Invoke-FixtureScm {
    param($AppName, $ZipPath, $RunnerIpv4)
    $t = $global:devReleaseTest
    $t.Events.Add("scm:$AppName")
    Assert-True ($RunnerIpv4 -ceq $t.Ip) 'SCM receives actual runner public IPv4'
    Assert-True ($t.Resources[$t.Sql].properties.publicNetworkAccess -ceq 'Disabled' -and
        -not $t.Rules.ContainsKey($t.Rule)) 'SQL ingress is cleaned before either deployment'
    $app = if ($AppName -ceq 'app-contoso-university-api-dev-wus3') { 'backend' } else { 'frontend' }
    $build = if ($app -ceq 'backend') { 12 } else { 11 }
    Assert-True ($ZipPath -eq (Join-Path $temp "$app-package/$app-$build.zip")) 'Immutable verifier archive used'
    if ($t.Failure -eq "scm-$app") { throw 'credential-marker-scm-error' }
    [pscustomobject]@{ AppName = $AppName; DeploymentStatus = 'Succeeded'; PublicNetworkAccess = 'Disabled'; RestrictionsRestored = $true }
}
function az {
    $t = $global:devReleaseTest
    $global:LASTEXITCODE = 0
    $t.Events.Add('az')
    if ($t.Failure -eq 'az') {
        $global:LASTEXITCODE = 1
        Write-Error 'credential-marker-native-error' -ErrorAction Continue
        return 'credential-marker-json'
    }
    Assert-True ('--only-show-errors' -in $args -and '--output' -in $args -and
        '--subscription' -in $args) 'CLI scoped JSON and suppressed diagnostics'
    if (($args[0..1] -join ' ') -ceq 'account show') { return ($t.Account | ConvertTo-Json) }
    Assert-True (($args[0..1] -join ' ') -ceq 'account get-access-token') 'No other CLI commands permitted'
    $index = [array]::IndexOf($args, '--resource')
    Assert-True ($index -ge 0 -and $args[$index + 1] -in @('https://management.azure.com/', 'https://database.windows.net/')) 'Only ARM and SQL resource tokens'
    @{ accessToken = $(if ($args[$index + 1] -ceq 'https://management.azure.com/') { $t.ArmToken } else { 'credential-marker-sql-token' }) } | ConvertTo-Json
}
function Invoke-WebRequest {
    [CmdletBinding()]
    param($Uri, $Method, $Authentication, $Token, $MaximumRedirection, $TimeoutSec, [switch]$SkipHttpErrorCheck, $Body, $ContentType)
    $t = $global:devReleaseTest
    Assert-True ($MaximumRedirection -eq 0 -and $TimeoutSec -gt 0 -and $TimeoutSec -le 60) 'Finite HTTP without redirects'
    $url = [uri]$Uri
    if ($url.AbsoluteUri -ceq 'https://api.ipify.org/') {
        Assert-True (-not $Token -and -not $Authentication) 'No bearer sent to public IP service'
        $t.Events.Add('runner-ip')
        if ($t.Failure -ceq 'ip-http') { return @{ StatusCode = 503; Content = 'credential-marker-ip-error' } }
        return @{ StatusCode = 200; Content = $t.Ip }
    }
    if ($url.AbsolutePath -like "$($t.Root)/providers/Microsoft.Sql/locations/westus3/serverAzureAsyncOperation/*") {
        Assert-True ($Method -ceq 'GET' -and $Authentication -ceq 'Bearer' -and
            $Token -is [securestring]) 'Pinned SQL operation polling'
        $t.Events.Add('sql-operation-succeeded')
        return @{ StatusCode = 200; Content = $(if ($t.Failure -eq 'operation-failed') {
            '{"status":"Failed"}'
        } else { '{"status":"Succeeded"}' }) }
    }
    Assert-True ($url.Host -ceq 'management.azure.com' -and $url.Scheme -ceq 'https' -and
        $url.AbsolutePath.StartsWith("$($t.Root)/") -and $Authentication -ceq 'Bearer' -and $Token -is [securestring]) 'Only pinned ARM bearer destinations'
    if ($t.Failure -ceq 'arm-http') { return @{ StatusCode = 403; Content = 'credential-marker-arm-error' } }
    $id = $url.AbsolutePath
    $properties = if ($Body) { ($Body | ConvertFrom-Json -AsHashtable).properties } else { $null }
    $result = @{}
    if ($Method -in @('PATCH', 'PUT', 'DELETE')) {
        $t.Writes.Add("$Method $id")
        if ($id -eq $t.Sql -and $Method -ceq 'PATCH') {
            $state = $properties.publicNetworkAccess
            Assert-True ($properties.Count -eq 1) 'SQL patch modifies only PNA'
            $t.Events.Add("sql-pna:$state")
            if ($state -ceq 'Disabled' -and $t.Failure -in @('cleanup', 'schema-and-cleanup')) { throw 'credential-marker-cleanup' }
            if ($state -ceq 'Enabled') {
                Assert-True (-not $t.Rules.ContainsKey($t.Rule)) 'No firewall rule exists before PNA opens'
            }
            if (-not ($state -ceq 'Disabled' -and $t.Failure -eq 'cleanup-readback')) {
                $t.Resources[$id].properties.publicNetworkAccess = $state
            }
            $headerOwner = [System.Net.Http.HttpResponseMessage]::new()
            $headers = $headerOwner.Headers
            [void]$headers.TryAddWithoutValidation('Azure-AsyncOperation',
                $(if ($t.Failure -eq 'operation-url') { 'https://example.com/operation' } else {
                    "https://management.azure.com$($t.Root)/providers/Microsoft.Sql/locations/westus3/serverAzureAsyncOperation/fixture?api-version=2023-08-01"
                }))
            return @{
                StatusCode = 202
                Content = '{"operation":"UpsertLogicalServer"}'
                Headers = $headers
                HeaderOwner = $headerOwner
            }
        }
        elseif ($id -ceq "$($t.Sql)/firewallRules/$($t.Rule)") {
            if ($Method -ceq 'PUT') {
                $t.Events.Add('rule-put')
                $t.Rules[$t.Rule] = @{ id = $id; name = $t.Rule; type = 'Microsoft.Sql/servers/firewallRules'; properties = $properties }
                if ($t.Failure -eq 'rule-put-ambiguous') { throw 'credential-marker-after-put' }
            }
            elseif ($Method -ceq 'DELETE') {
                Assert-True ($t.Resources[$t.Sql].properties.publicNetworkAccess -ceq 'Disabled' -and
                    'sql-disabled-readback' -in $t.Events) 'Readback confirms Disabled before own rule deletion'
                $t.Events.Add('rule-delete')
                if ($t.Failure -eq 'rule-delete') { throw 'credential-marker-delete' }
                $t.Rules.Remove($t.Rule)
            }
            else { throw 'Unexpected firewall mutation' }
        }
        elseif ($id -in @("$($t.Web)/config/appsettings", "$($t.Api)/config/appsettings") -and $Method -ceq 'PUT') {
            Assert-True ($properties.UnknownSetting -ceq 'preserve-me' -and
                $properties.APPLICATIONINSIGHTS_CONNECTION_STRING -ceq 'credential-marker-telemetry') 'Unknown and telemetry settings preserved'
            $t.Events.Add('settings-put')
            $t.Resources["$id/list"] = @{ properties = $properties }
            if ($t.Failure -ceq 'settings-readback') {
                $t.Resources["$id/list"].properties['UnknownSetting'] = 'credential-marker-wrong-setting'
            }
        }
        else { throw 'Unexpected mutation; fixture forbids real cloud access' }
    }
    elseif ($Method -ceq 'GET' -and $id -ceq "$($t.Sql)/firewallRules") {
        $result = @{ value = @($t.Rules.Values) }
    }
    elseif ($Method -ceq 'GET' -and $id -ceq "$($t.Sql)/firewallRules/$($t.Rule)") { $result = $t.Rules[$t.Rule] }
    else {
        Assert-True ($Method -ceq 'GET' -or
            ($Method -ceq 'POST' -and $id.EndsWith('/config/appsettings/list'))) 'Read-only ARM discovery'
        Assert-True ($t.Resources.ContainsKey($id)) "Known ARM resource: $id"
        $result = $t.Resources[$id]
        if ($id -ceq $t.Sql -and $result.properties.publicNetworkAccess -ceq 'Disabled' -and
            'sql-pna:Disabled' -in $t.Events) { $t.Events.Add('sql-disabled-readback') }
    }
    return @{ StatusCode = 200; Content = ConvertTo-Json -InputObject $result -Depth 30 -Compress }
}
function Start-Sleep { param($Seconds) }
function Get-Module {
    param([switch]$ListAvailable, $Name)
    Assert-True ($ListAvailable -and $Name -ceq 'SqlServer') 'Only module presence discovery'
    if ($global:devReleaseTest.ModulePresent) { [pscustomobject]@{ Version = [version]'22.4.5.1' } }
}
function Get-PSRepository {
    [CmdletBinding()] param($Name)
    $global:devReleaseTest.Repo
}
function Register-PSRepository {
    [CmdletBinding()] param($Name, $SourceLocation, $InstallationPolicy)
    Assert-True ($SourceLocation -ceq 'https://packagefeedproxy.microsoft.io/powershell/v2') 'Approved module feed only'
    $global:devReleaseTest.Events.Add('module-register')
}
function Unregister-PSRepository {
    [CmdletBinding()] param($Name)
    $global:devReleaseTest.Events.Add('module-unregister')
}
function Install-Module {
    [CmdletBinding()] param($Name, $RequiredVersion, $Repository, $Scope, [switch]$Force, [switch]$AllowClobber)
    Assert-True ($Name -ceq 'SqlServer' -and $RequiredVersion -eq [version]'22.4.5.1' -and
        $Repository -ceq 'ContosoDevReleaseApproved' -and $Scope -ceq 'CurrentUser') 'Exact module version/source/scope'
    $global:devReleaseTest.Events.Add('module-install')
}
function Import-Module {
    [CmdletBinding()] param($FullyQualifiedName, [switch]$Force)
    Assert-True ($FullyQualifiedName.ModuleName -ceq 'SqlServer' -and
        $FullyQualifiedName.RequiredVersion -eq [version]'22.4.5.1') 'Exact module import'
    $global:devReleaseTest.Events.Add('module-import')
}
function Invoke-Sqlcmd {
    [CmdletBinding()]
    param($ServerInstance, $Database, $AccessToken, [switch]$AbortOnError, $ConnectionTimeout,
        $QueryTimeout, $InputFile, $Variable, $Query)
    $t = $global:devReleaseTest
    Assert-True ($ServerInstance -ceq 'sql-contosouniversity-dev-wus3.database.windows.net' -and
        $Database -ceq 'sqldb-university-dev' -and $AccessToken -ceq 'credential-marker-sql-token' -and
        $AbortOnError -and $ConnectionTimeout -eq 30 -and $QueryTimeout -eq 120) 'In-memory token, explicit database and bounded aborting SQL'
    Assert-True ($t.Resources[$t.Sql].properties.publicNetworkAccess -ceq 'Enabled') 'SQL executes only inside narrow ingress window'
    Assert-True ($Variable[0] -ceq 'DatabaseName=sqldb-university-dev') 'Explicit SQLCMD database'
    if ($InputFile) {
        $name = Split-Path $InputFile -Leaf
        $t.Events.Add("schema:$name")
        Assert-True ($InputFile -eq (Join-Path $temp "backend-package/database/$name")) 'Verified package schema path'
        if ($name -ceq '003-dev-runtime-access.sql') {
            Assert-True ($Variable.Count -eq 2 -and $Variable[1] -ceq "BackendClientId=$($t.SqlClient)") 'Runtime SID uses client ID, not principal ID'
        }
        else { Assert-True ($Variable.Count -eq 1) 'Baseline/fixture receive only database variable' }
        if ($t.Failure -eq $name -or $t.Failure -eq 'schema-and-cleanup') { throw 'credential-marker-schema' }
    }
    else {
        $t.Events.Add('sql-verify')
        Assert-True ($Query.Contains('sys.database_permissions') -and $Query.Contains('sys.database_role_members') -and
            $Query.Contains("type = 'E'") -and $Query.Contains('sid = CONVERT') -and
            $Query.Contains('CREATE TABLE') -and $Query.Contains('ALTER ANY SCHEMA') -and
            $Variable[1] -ceq "BackendClientId=$($t.SqlClient)") 'Runtime permission and SID verification'
        if ($t.Failure -eq 'sql-verify') { throw 'credential-marker-runtime-permissions' }
        [pscustomobject]@{ Verified = 1 }
    }
}
function Invoke-Fixture {
    param([hashtable] $Overrides = @{})
    $parameters = @{ FrontendBuildId = 11L; BackendBuildId = 12L; PackageRoot = $temp
        FrontendClientId = $global:devReleaseTest.FrontendClient }
    foreach ($key in $Overrides.Keys) { $parameters[$key] = $Overrides[$key] }
    & $testSubject @parameters
}
function Assert-Failure {
    param([string] $Stage, [switch] $BeforeWrites, [switch] $Cleanup, [hashtable] $Overrides = @{})
    $message = ''
    $output = [Collections.Generic.List[object]]::new()
    try { Invoke-Fixture $Overrides *>&1 | ForEach-Object { $output.Add($_) } }
    catch { $message = $_.Exception.Message }
    Assert-True ($message -like "*$Stage*") "Expected failure at $Stage, got $message"
    Assert-True (($message + ($output | Out-String)) -notlike '*credential-marker*') 'No credential-bearing output or raw remote errors'
    Assert-True ($output.Count -eq 0) 'No partial success object or extra streams'
    if ($BeforeWrites) { Assert-True ($global:devReleaseTest.Writes.Count -eq 0) 'Rejected before cloud mutation' }
    if ($Cleanup) { Assert-True ($message -like '*SQL ingress cleanup failed*') 'Cleanup failure is independently surfaced' }
}
function Test-Case {
    param([string] $Name, [scriptblock] $Test)
    Reset-Fixture
    & $Test
    $global:devReleaseTest.Passed++
    Write-Output "PASS: $Name"
}
try {
    Test-Case 'success: preflight both, schema order, cleanup, settings, backend then frontend; safe provenance only' {
        $t = $global:devReleaseTest
        $output = @(Invoke-Fixture)
        Assert-True ($output.Count -eq 1 -and $output[0].DeploymentStatus -ceq 'Succeeded' -and
            $output[0].Frontend.buildId -eq 11 -and $output[0].Backend.buildId -eq 12) 'One safe provenance result'
        Assert-True (($output | ConvertTo-Json -Depth 10) -notmatch 'credential-marker|ConnectionStrings|Acceptance') 'No secrets or acceptance claims'
        $ordered = @($t.Events | Where-Object { $_ -match '^(preflight:|schema:|sql-verify$|sql-pna:|rule-|settings-put$|scm:)' })
        Assert-True (($ordered -join '|') -ceq (
            'preflight:frontend|preflight:backend|sql-pna:Enabled|rule-put|' +
            'schema:001-dev-baseline.sql|schema:002-dev-synthetic-records.sql|schema:003-dev-runtime-access.sql|' +
            'sql-verify|sql-pna:Disabled|rule-delete|settings-put|settings-put|' +
            'scm:app-contoso-university-api-dev-wus3|scm:app-contoso-university-web-dev-wus3')) 'Exact orchestration order'
        $web = $t.Resources["$($t.Web)/config/appsettings/list"].properties
        $api = $t.Resources["$($t.Api)/config/appsettings/list"].properties
        Assert-True (-not $web.ContainsKey('URLAPI') -and
            $web.AllowedHosts -ceq 'contoso-unique.generated.b01.azurefd.net;web-hash.westus3-01.azurewebsites.net' -and
            $web.Api__BaseUrl -ceq 'https://api-hash.westus3-01.azurewebsites.net/' -and
            $web.Api__Scope -ceq 'api://db36f240-838a-4ef2-839a-ed3fb19eab0e/.default') 'Frontend exact ARM-resolved hosting contract'
        Assert-True ($api.Authentication__FrontendClientId -ceq $t.FrontendClient -and
            $api.AZURE_CLIENT_ID -ceq $t.SqlClient -and $api.Authentication__TenantId -ceq $t.Tenant -and
            $api.Authentication__Audience -ceq 'db36f240-838a-4ef2-839a-ed3fb19eab0e' -and
            $api.Database__ExpectedName -ceq 'sqldb-university-dev' -and
            $api.ConnectionStrings__ContosoUniversityAPIContext -ceq
                "Server=tcp:sql-contosouniversity-dev-wus3.database.windows.net,1433;Database=sqldb-university-dev;Authentication=Active Directory Managed Identity;User Id=$($t.SqlClient);Encrypt=True;TrustServerCertificate=False") 'API exact client IDs and token-only SQL connection'
        foreach ($s in @($api, $web)) {
            Assert-True ($s.ASPNETCORE_ENVIRONMENT -ceq 'AzureDev' -and $s.Hosting__Mode -ceq 'AzureDev') 'AzureDev profile'
        }
        Assert-True ('module-install' -notin $t.Events) 'No module install when exact version present'
    }
    Test-Case 'invalid parameters and release context fail before discovery or mutation' {
        foreach ($invalid in @(@{ FrontendBuildId = 0 }, @{ BackendBuildId = -1 },
            @{ FrontendClientId = [guid]::Empty }, @{ PackageRoot = (Join-Path $temp 'absent') })) {
            Reset-Fixture
            Assert-Failure 'input validation' -BeforeWrites -Overrides $invalid
            Assert-True ($global:devReleaseTest.Events.Count -eq 0) 'No network on invalid inputs'
        }
        foreach ($name in $environmentNames) {
            Reset-Fixture
            [Environment]::SetEnvironmentVariable($name, $(if ($name -eq 'SYSTEM_ACCESSTOKEN') { '' } else { 'invalid' }))
            Assert-Failure 'input validation' -BeforeWrites
        }
        Reset-Fixture
        $env:BUILD_BUILDID = '999999999999999999999999'
        Assert-Failure 'input validation' -BeforeWrites
    }
    Test-Case 'both package provenance gates run before Azure and reject unsafe verifier results' {
        foreach ($failure in @('preflight-frontend', 'preflight-backend', 'bad-verifier-result')) {
            Reset-Fixture
            $global:devReleaseTest.Failure = $failure
            Assert-Failure 'package provenance' -BeforeWrites
            Assert-True ('az' -notin $global:devReleaseTest.Events) 'No Azure before both immutable packages verified'
        }
    }
    Test-Case 'wrong Azure account, resources, identity, Linux, SQL admin and publishing fail before writes' {
        foreach ($case in @('tenant', 'resource-id', 'resource-type', 'identity', 'binding', 'pna', 'linux', 'basic', 'admin', 'sql-auth')) {
            Reset-Fixture
            $t = $global:devReleaseTest
            switch ($case) {
                'tenant' { $t.Account.tenantId = $t.SqlClient }
                'resource-id' { $t.Resources[$t.Web].id = $t.Api }
                'resource-type' { $t.Resources[$t.Api].type = 'Microsoft.Web/serverfarms' }
                'identity' { $t.Resources[$t.Identity].properties.principalId = $t.Release }
                'binding' { $t.Resources[$t.Api].identity.userAssignedIdentities.Clear() }
                'pna' { $t.Resources[$t.Sql].properties.publicNetworkAccess = 'Enabled' }
                'linux' { $t.Resources["$($t.Api)/config/web"].properties.linuxFxVersion = 'DOTNETCORE|8.0' }
                'basic' { $t.Resources["$($t.Web)/basicPublishingCredentialsPolicies/scm"].properties.allow = $true }
                'admin' { $t.Resources["$($t.Sql)/administrators/ActiveDirectory"].properties.administratorType = 'Sql' }
                'sql-auth' { $t.Resources["$($t.Sql)/azureADOnlyAuthentications/Default"].properties.azureADOnlyAuthentication = $false }
            }
            Assert-Failure 'Azure target and identity validation' -BeforeWrites
        }
    }
    Test-Case 'wrong Dev release identity and stale SQL administrator fail before writes' {
        foreach ($case in @('token-oid', 'identity-id', 'identity-location', 'sql-admin-sid')) {
            Reset-Fixture
            $t = $global:devReleaseTest
            switch ($case) {
                'token-oid' { $t.Resources[$t.ReleaseIdentity].properties.principalId = $t.FrontendPrincipal }
                'identity-id' { $t.Resources[$t.ReleaseIdentity].id = $t.ReleaseIdentity.Replace('wus3', 'wus2') }
                'identity-location' { $t.Resources[$t.ReleaseIdentity].location = 'westus2' }
                'sql-admin-sid' { $t.Resources["$($t.Sql)/administrators/ActiveDirectory"].properties.sid = $t.FrontendPrincipal }
            }
            Assert-Failure 'Azure target and identity validation' -BeforeWrites
        }
    }
    Test-Case 'SQL schema and permission-verification failures close SQL before deleting own rule; no SCM' {
        foreach ($failure in @('001-dev-baseline.sql', '002-dev-synthetic-records.sql', '003-dev-runtime-access.sql',
            'sql-verify', 'rule-put-ambiguous', 'operation-url', 'operation-failed')) {
            Reset-Fixture
            $t = $global:devReleaseTest
            $t.Failure = $failure
            Assert-Failure 'SQL schema'
            Assert-True ($t.Resources[$t.Sql].properties.publicNetworkAccess -ceq 'Disabled' -and
                -not $t.Rules.ContainsKey($t.Rule) -and
                @($t.Events | Where-Object { $_ -like 'scm:*' -or $_ -eq 'settings-put' }).Count -eq 0) 'Fail-closed SQL, no deployments or settings after failed schema'
            if ($failure -notin @('operation-url', 'operation-failed')) {
                Assert-True ('rule-delete' -in $t.Events) 'Owned rule removed after post-open failure'
            }
        }
    }
    Test-Case 'backend and frontend SCM failures propagate after SQL was closed' {
        foreach ($app in @('backend', 'frontend')) {
            Reset-Fixture
            $t = $global:devReleaseTest
            $t.Failure = "scm-$app"
            Assert-Failure "$app SCM deployment"
            Assert-True ($t.Resources[$t.Sql].properties.publicNetworkAccess -ceq 'Disabled' -and $t.Rules.Count -eq 0) 'SQL stays closed after SCM failure'
            if ($app -ceq 'backend') {
                Assert-True ('scm:app-contoso-university-web-dev-wus3' -notin $t.Events) 'No frontend after API failure'
            }
        }
    }
    Test-Case 'SQL cleanup failures, including combined schema failure, never return success or remove rule before closure' {
        foreach ($failure in @('cleanup', 'cleanup-readback', 'schema-and-cleanup', 'rule-delete')) {
            Reset-Fixture
            $t = $global:devReleaseTest
            $t.Failure = $failure
            Assert-Failure 'SQL schema' -Cleanup
            Assert-True ($t.Rules.ContainsKey($t.Rule) -and
                @($t.Events | Where-Object { $_ -like 'scm:*' }).Count -eq 0) 'Owned rule remains for independent recovery; no deployment'
            if ($failure -ne 'rule-delete') { Assert-True ('rule-delete' -notin $t.Events) 'Never delete until Disabled readback' }
        }
    }
    Test-Case 'unrelated narrow rule is preserved; broad, Azure-wide, stale owned rules and pagination fail closed' {
        $t = $global:devReleaseTest
        $t.Rules['unrelated'] = @{ id = "$($t.Sql)/firewallRules/unrelated"; name = 'unrelated'
            type = 'Microsoft.Sql/servers/firewallRules'; properties = @{ startIpAddress = '20.40.50.60'; endIpAddress = '20.40.50.60' } }
        $null = Invoke-Fixture
        Assert-True ($t.Rules.Count -eq 1 -and $t.Rules.ContainsKey('unrelated')) 'Unrelated narrow exception untouched'
        foreach ($case in @('range', 'azure', 'owned')) {
            Reset-Fixture
            $t = $global:devReleaseTest
            $name = if ($case -ceq 'owned') { $t.Rule } else { 'unrelated' }
            $start = if ($case -ceq 'azure') { '0.0.0.0' } else { '20.40.50.60' }
            $end = if ($case -ceq 'range') { '20.40.50.61' } else { $start }
            $t.Rules[$name] = @{ id = "$($t.Sql)/firewallRules/$name"; name = $name; type = 'Microsoft.Sql/servers/firewallRules'
                properties = @{ startIpAddress = $start; endIpAddress = $end } }
            Assert-Failure 'Azure target and identity validation' -BeforeWrites
            Assert-True ($t.Rules.Count -eq 1) 'Never delete unrelated or preexisting owned rules'
        }
        Reset-Fixture
        $t.Resources["$($t.Root)/providers/Microsoft.Cdn/profiles"].nextLink = 'https://untrusted.invalid/credential-marker'
        Assert-Failure 'Front Door discovery' -BeforeWrites
        foreach ($hostName in @('azurefd.net', 'edge.azurefd.net.example.com', '-edge.azurefd.net',
            'edge-.azurefd.net', 'edge..azurefd.net', 'edge_unsafe.azurefd.net')) {
            Reset-Fixture
            $global:devReleaseTest.Resources["$($global:devReleaseTest.Profile)/afdEndpoints"].value[0].properties.hostName = $hostName
            Assert-Failure 'Front Door discovery' -BeforeWrites
        }
    }
    Test-Case 'nonpublic/noncanonical runner addresses rejected before any cloud writes' {
        foreach ($ip in @('127.0.0.1', '10.0.0.1', '100.64.0.1', '192.0.2.1', '198.51.100.1',
            '203.0.113.1', '224.0.0.1', '20.030.40.50', '20.30.40.50/32', '::1')) {
            Reset-Fixture
            $global:devReleaseTest.Ip = $ip
            Assert-Failure 'runner discovery' -BeforeWrites
        }
    }
    Test-Case 'missing SQL module installs exact version from approved source only; wrong feed fails before mutation' {
        $t = $global:devReleaseTest
        $t.ModulePresent = $false
        $null = Invoke-Fixture
        Assert-True ('module-install' -in $t.Events -and 'module-unregister' -in $t.Events) 'Temporary repository removed after pinned install'
        Reset-Fixture
        $t.ModulePresent = $false
        $t.Repo = @{ SourceLocation = 'https://untrusted.invalid/' }
        Assert-Failure 'SQL module and token preparation' -BeforeWrites
        Assert-True ('module-install' -notin $t.Events) 'Unapproved feed never used'
    }
    Test-Case 'native errors are sanitized; source forbids credential deployment, directory grants and live acceptance claims' {
        $global:devReleaseTest.Failure = 'az'
        Assert-Failure 'Azure target and identity validation' -BeforeWrites
        $source = Get-Content -LiteralPath $subject -Raw
        Assert-True ($source -notmatch 'graph\.microsoft\.com|Get-AzAD|az\s+ad\s|list-publishing|publishing-profiles|role\s+assignment\s+create|config/connectionstrings') 'No Graph, grants, publishing credentials or SQL-type settings'
        Assert-True ($source -match 'Invoke-ReleasePackagePreflight\.ps1' -and
            $source -match 'Invoke-HostedScmDeployment\.ps1' -and
            $source -notmatch '_apis/build|Get-FileHash|Expand-Archive|zipdeploy') 'Delegate provenance and SCM rather than duplicating their implementations'
        Assert-True ($source -match 'for \(\$i = 0; \$i -lt 60; \$i\+\+\)' -and
            $source -match '\$i -lt 59.*Start-Sleep -Seconds 5') 'SQL network transitions have a bounded five-minute readback window'
        Assert-True ($source.Contains("Headers.TryGetValues('Azure-AsyncOperation'")) 'Operation header uses the real HTTP header collection API'
        Assert-True ($source -notmatch 'Start-Transcript|Write-Host|Write-Verbose|Write-Debug|Write-Output') 'No diagnostic data output'
    }
    Test-Case 'HTTP errors suppress remote bodies; settings readback failure stops deployment with SQL closed' {
        $t = $global:devReleaseTest
        $t.Failure = 'arm-http'
        Assert-Failure 'Azure target and identity validation' -BeforeWrites
        Reset-Fixture
        $t.Failure = 'ip-http'
        Assert-Failure 'runner discovery' -BeforeWrites
        Reset-Fixture
        $t.Failure = 'settings-readback'
        Assert-Failure 'AzureDev settings'
        Assert-True ($t.Resources[$t.Sql].properties.publicNetworkAccess -ceq 'Disabled' -and
            $t.Rules.Count -eq 0 -and @($t.Events | Where-Object { $_ -like 'scm:*' }).Count -eq 0) 'No SCM following configuration verification failure; SQL remains closed'
    }
    Write-Output "Passed $($global:devReleaseTest.Passed) focused Dev application release groups plus both parser checks; no live calls."
}
finally {
    foreach ($name in $environmentNames) { [Environment]::SetEnvironmentVariable($name, $savedEnvironment[$name]) }
    Remove-Item -LiteralPath $temp -Recurse -Force -ErrorAction SilentlyContinue
    Remove-Variable devReleaseTest -Scope Global -ErrorAction SilentlyContinue
}
