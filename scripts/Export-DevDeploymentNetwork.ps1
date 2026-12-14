#requires -Version 7.4
[CmdletBinding()]
param([Parameter(Mandatory)][string] $SnapshotPath)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
if ($env:BUILD_SOURCEBRANCH -cne 'refs/heads/main' -or
    $env:SYSTEM_DEFINITIONID -cne '7' -or $env:BUILD_BUILDID -notmatch '^[1-9][0-9]*$') {
    throw 'Network snapshots require protected-main release definition 7.'
}
$subscription = 'b6f10878-9f8a-4b3f-8bc5-3464cdd79c77'
$tenant = '16b3c013-d300-468d-ac64-7eda0820b6d3'
$group = 'rg-contoso-university-dev-wus2'
function Invoke-SnapshotAz {
    param([string[]] $Arguments)
    $PSNativeCommandUseErrorActionPreference = $false
    $text = & az @Arguments --only-show-errors --output json 2>$null
    if ($LASTEXITCODE -ne 0) { throw 'Network snapshot Azure read failed.' }
    try { return ($text -join "`n" | ConvertFrom-Json -AsHashtable) }
    catch { throw 'Network snapshot Azure response was invalid.' }
}
$account = Invoke-SnapshotAz @('account', 'show')
if ($account.id -ine $subscription -or $account.tenantId -ine $tenant -or
    $account.environmentName -cne 'AzureCloud') {
    throw 'Network snapshot account does not match the authorized Azure target.'
}
$fields = @('ipSecurityRestrictions', 'ipSecurityRestrictionsDefaultAction',
    'scmIpSecurityRestrictions', 'scmIpSecurityRestrictionsDefaultAction',
    'scmIpSecurityRestrictionsUseMain')
$snapshot = @{}
foreach ($name in 'app-contoso-university-web-dev-wus2', 'app-contoso-university-api-dev-wus2') {
    $base = "https://management.azure.com/subscriptions/$subscription/resourceGroups/$group/providers/Microsoft.Web/sites/$name"
    $site = Invoke-SnapshotAz @('rest', '--method', 'GET', '--uri', "${base}?api-version=2024-11-01")
    $basic = Invoke-SnapshotAz @('rest', '--method', 'GET', '--uri', "$base/basicPublishingCredentialsPolicies/scm?api-version=2024-11-01")
    if ($site.properties.publicNetworkAccess -cne 'Disabled' -or
        $basic.properties.allow -isnot [bool] -or $basic.properties.allow) {
        throw "Unsafe initial network or publishing state for $name."
    }
    $config = Invoke-SnapshotAz @('rest', '--method', 'GET', '--uri', "$base/config/web?api-version=2024-11-01")
    $snapshot[$name] = @{}
    foreach ($field in $fields) {
        if (-not $config.properties.ContainsKey($field)) {
            throw "Snapshot response omitted $field for $name."
        }
        $snapshot[$name][$field] = $config.properties[$field]
    }
}
$snapshot | ConvertTo-Json -Depth 30 | Set-Content -LiteralPath $SnapshotPath -Encoding utf8
Write-Output 'Captured both original Dev restriction sets before any deployment network mutation.'
