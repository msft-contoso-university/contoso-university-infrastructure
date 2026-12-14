# contoso-university-infrastructure
Contoso University shared Azure infrastructure and deployment automation

## Development infrastructure review

The Azure Pipelines validation checks the Bicep template with a blocking
PSRule security baseline and compiled SQL regressions. The CI parameter file
contains synthetic inputs and must not be used for deployment.

- Provide approved private runner subnet CIDRs through
  `privateRunnerSubnetCidrs` when runner networking is ready. Verify API and SCM
  private DNS and HTTPS, SQL Proxy connectivity on TCP 1433, and Key Vault HTTPS
  from the intended clients. The Front Door managed private endpoint requires
  separate origin-side approval; it does not provide frontend SCM access to a
  pipeline runner.
- The two App Service identities send telemetry with Microsoft Entra
  authentication. Applying the template requires role-assignment permission
  for Monitoring Metrics Publisher scoped to Application Insights. After
  deployment, verify authenticated requests from each app arrive in the
  workspace; the static gate does not prove ingestion.
- Verify Defender for Azure SQL is enabled before deploying Express
  vulnerability assessment. Confirm the effective assessment is enabled and
  that a scheduled scan produces results. Verify audit data reaches Log
  Analytics and the applicable table retains it for at least 90 days.
