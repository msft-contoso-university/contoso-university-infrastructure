# contoso-university-infrastructure
Contoso University shared Azure infrastructure and deployment automation

## Dev release connection

Dev releases use Microsoft-hosted `ubuntu-24.04` agents and the
`Contoso University Dev Azure` workload-identity connection. The repeatable
`scripts/Initialize-DevFederation.ps1` bootstrap creates no passwords and
grants Contributor only on the dedicated Dev resource group. It does not
grant subscription roles or authorize all pipelines. Restrict the connection
to the existing release definition 7 explicitly. Its `azure-pipelines.dev.yml`
stage template verifies actual federation from protected main before deployment
functionality is added; no duplicate release definition is required.

Reference: [Microsoft's manual federated connection setup](https://learn.microsoft.com/azure/devops/pipelines/release/automate-service-connections?view=azure-devops).

## Development infrastructure review

The Azure Pipelines validation checks the Bicep template with a blocking
PSRule security baseline and compiled SQL regressions. The CI parameter file
contains synthetic inputs and must not be used for deployment.

- Provide approved private runner subnet CIDRs through
  `privateRunnerSubnetCidrs` when runner networking is ready. Both App Service
  private endpoints use the linked App Service DNS zone so the runner can reach
  each app and its `<app>.scm.azurewebsites.net` endpoint. Verify all four
  names resolve to the expected private IPs and accept HTTPS from the runner
  before attempting deployment. Verify SQL Proxy on TCP 1433 and Key Vault
  HTTPS from the intended clients. Front Door uses a separate managed private
  endpoint for origin traffic and requires origin-side approval.
- The two App Service identities send telemetry with Microsoft Entra
  authentication. Applying the template requires role-assignment permission
  for Monitoring Metrics Publisher scoped to Application Insights. After
  deployment, verify authenticated requests from each app arrive in the
  workspace; the static gate does not prove ingestion.
- Verify Defender for Azure SQL is enabled before deploying Express
  vulnerability assessment. Confirm the effective assessment is enabled and
  that a scheduled scan produces results. Verify audit data reaches Log
  Analytics and the applicable table retains it for at least 90 days.
