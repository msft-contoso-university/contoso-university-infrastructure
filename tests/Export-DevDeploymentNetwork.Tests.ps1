#requires -Version 7.4
$ErrorActionPreference = 'Stop'
$script = Join-Path $PSScriptRoot '..\scripts\Export-DevDeploymentNetwork.ps1'
$scratch = Join-Path ([IO.Path]::GetTempPath()) "dev-network-export-$([guid]::NewGuid())"
$saved = @{}
foreach ($key in 'BUILD_SOURCEBRANCH', 'SYSTEM_DEFINITIONID', 'BUILD_BUILDID') {
    $saved[$key] = [Environment]::GetEnvironmentVariable($key)
}
New-Item -ItemType Directory -Path $scratch | Out-Null
$global:snapshotFixture = @{}
function global:az {
    param([Parameter(ValueFromRemainingArguments)][string[]] $Arguments)
    $global:LASTEXITCODE = 0
    $command = $Arguments -join ' '
    if ($Arguments -match '^(PATCH|PUT|POST|DELETE)$') { throw 'Snapshot attempted an Azure mutation.' }
    if ($Arguments[0] -eq 'account') {
        return (@{
            id = 'b6f10878-9f8a-4b3f-8bc5-3464cdd79c77'
            tenantId = $global:snapshotFixture.tenant
            environmentName = 'AzureCloud'
        } | ConvertTo-Json)
    }
    if ($command -like '*basicPublishingCredentialsPolicies*') {
        return (@{ properties = @{ allow = $global:snapshotFixture.basic } } | ConvertTo-Json)
    }
    if ($command -like '*/config/web?*') {
        $fields = @{
            ipSecurityRestrictions = @(@{ action = 'Deny'; ipAddress = 'Any'; priority = 2147483647 })
            ipSecurityRestrictionsDefaultAction = 'Deny'
            scmIpSecurityRestrictions = @()
            scmIpSecurityRestrictionsDefaultAction = 'Deny'
            scmIpSecurityRestrictionsUseMain = $false
            unrelatedSetting = 'must-not-be-exported'
        }
        if ($global:snapshotFixture.omit) { $fields.Remove('scmIpSecurityRestrictionsUseMain') }
        return (@{ properties = $fields } | ConvertTo-Json -Depth 10)
    }
    return (@{ properties = @{ publicNetworkAccess = $global:snapshotFixture.pna } } | ConvertTo-Json)
}
try {
    $env:BUILD_SOURCEBRANCH = 'refs/heads/main'
    $env:SYSTEM_DEFINITIONID = '7'
    $env:BUILD_BUILDID = '172'
    foreach ($case in 'valid', 'public-site', 'basic-enabled', 'missing-field', 'wrong-tenant', 'untrusted-branch') {
        $global:snapshotFixture = @{
            tenant = '16b3c013-d300-468d-ac64-7eda0820b6d3'
            basic = $false; pna = 'Disabled'; omit = $false
        }
        switch ($case) {
            public-site { $global:snapshotFixture.pna = 'Enabled' }
            basic-enabled { $global:snapshotFixture.basic = $true }
            missing-field { $global:snapshotFixture.omit = $true }
            wrong-tenant { $global:snapshotFixture.tenant = '00000000-0000-0000-0000-000000000001' }
            untrusted-branch { $env:BUILD_SOURCEBRANCH = 'refs/heads/unreviewed' }
        }
        $path = Join-Path $scratch "$case.json"
        $failure = $null
        try { & $script -SnapshotPath $path | Out-Null } catch { $failure = $_ }
        if ($case -eq 'valid') {
            if ($failure) { throw $failure }
            $text = Get-Content -LiteralPath $path -Raw
            $snapshot = $text | ConvertFrom-Json -AsHashtable
            if ($snapshot.Count -ne 2 -or $text.Contains('must-not-be-exported') -or
                $snapshot['app-contoso-university-web-dev-wus3'].Count -ne 5) {
                throw 'Snapshot did not preserve exactly the two required restriction sets.'
            }
        } elseif (-not $failure -or (Test-Path -LiteralPath $path)) {
            throw "Unsafe snapshot fixture $case was accepted or persisted."
        }
        $env:BUILD_SOURCEBRANCH = 'refs/heads/main'
    }
    Write-Output 'Passed 6 Dev network snapshot scenarios; no Azure writes.'
}
finally {
    Remove-Item Function:\az
    Remove-Variable snapshotFixture -Scope Global
    foreach ($key in $saved.Keys) { [Environment]::SetEnvironmentVariable($key, $saved[$key]) }
    Remove-Item -LiteralPath $scratch -Recurse -Force
}
