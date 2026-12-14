param(
    [string] $InputPath = 'infra/main.psrule.bicepparam'
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$results = @(Invoke-PSRule -InputPath $InputPath `
    -Module PSRule.Rules.Azure -Baseline Azure.Pillar.Security -Format File `
    -Outcome Processed -ErrorAction Stop)

if ($results.Count -eq 0) {
    throw 'PSRule returned no processed results for the infrastructure template.'
}

foreach ($requiredRule in @(
    'Azure.SQL.Auditing'
    'Azure.SQL.AADOnly'
    'Azure.SQL.VAScan'
    'Azure.VNET.UseNSGs'
    'Azure.VNET.PrivateSubnet'
    'Azure.NSG.LateralTraversal'
    'Azure.AppInsights.LocalAuth'
)) {
    if (-not @($results | Where-Object { $_.RuleName -eq $requiredRule }).Count) {
        throw "PSRule did not evaluate required rule $requiredRule."
    }
}

$failures = @($results | Where-Object { $_.Outcome -ne 'Pass' })
$results | Group-Object Outcome | Select-Object Name, Count | Format-Table
if ($failures.Count -gt 0) {
    $failures | Select-Object RuleName, TargetName, Outcome, Reason | Format-List
    throw "Azure infrastructure security validation found $($failures.Count) failing or errored results."
}
