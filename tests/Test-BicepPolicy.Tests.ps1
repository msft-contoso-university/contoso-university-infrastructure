$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

function Invoke-PSRule {
    [CmdletBinding()]
    param($InputPath, $Module, $Baseline, $Format, $Outcome)
    if ($global:policyTestScannerError) {
        throw 'Scanner failed'
    }
    return $global:policyTestResults
}

$policyScript = Join-Path $PSScriptRoot '..\scripts\Test-BicepPolicy.ps1'
$pass = @(
    [pscustomobject]@{ RuleName = 'Azure.SQL.Auditing'; Outcome = 'Pass' }
    [pscustomobject]@{ RuleName = 'Azure.SQL.AADOnly'; Outcome = 'Pass' }
    [pscustomobject]@{ RuleName = 'Azure.SQL.VAScan'; Outcome = 'Pass' }
    [pscustomobject]@{ RuleName = 'Azure.VNET.UseNSGs'; Outcome = 'Pass' }
    [pscustomobject]@{ RuleName = 'Azure.VNET.PrivateSubnet'; Outcome = 'Pass' }
    [pscustomobject]@{ RuleName = 'Azure.NSG.LateralTraversal'; Outcome = 'Pass' }
    [pscustomobject]@{ RuleName = 'Azure.AppInsights.LocalAuth'; Outcome = 'Pass' }
)

function Test-PolicyCase {
    param([string] $Name, [object[]] $Results, [bool] $ShouldFail, [bool] $ScannerError = $false)
    $global:policyTestResults = $Results
    $global:policyTestScannerError = $ScannerError
    $failed = $false
    $failure = $null
    try {
        & $policyScript | Out-Null
    }
    catch {
        $failed = $true
        $failure = $_
    }
    if ($failed -ne $ShouldFail) {
        throw "Unexpected policy outcome for ${Name}: $failure"
    }
    Write-Output "PASS: $Name"
}

Test-PolicyCase -Name 'all required rules pass' -Results $pass -ShouldFail $false
Test-PolicyCase -Name 'failing rule blocks' -Results ($pass + @(
    [pscustomobject]@{ RuleName = 'Azure.Example'; Outcome = 'Fail'; TargetName = 'example'; Reason = 'example' }
)) -ShouldFail $true
Test-PolicyCase -Name 'no results blocks' -Results @() -ShouldFail $true
foreach ($rule in $pass.RuleName) {
    Test-PolicyCase -Name "missing $rule blocks" -Results @($pass | Where-Object RuleName -ne $rule) -ShouldFail $true
}
Test-PolicyCase -Name 'scanner error blocks' -Results @() -ShouldFail $true -ScannerError $true
