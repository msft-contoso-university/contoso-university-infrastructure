# contoso-university-infrastructure
Contoso University shared Azure infrastructure and deployment automation

## West US 3 Dev release connection

Dev releases target `rg-contoso-university-dev-wus3` using Microsoft-hosted agents and the
`Contoso University Dev Azure West US 3` workload-identity connection. The repeatable
`scripts/Initialize-DevFederation.ps1` bootstrap creates no passwords and
grants Contributor only on the new Dev resource group. It does not grant
subscription roles or authorize all pipelines. Leave the West US 2 group and
connection untouched. Restrict the new connection
to the existing release definition 7 explicitly. Its `azure-pipelines.dev.yml`
stage template verifies actual federation from protected main. Application
deployment uses Windows hosted agents; federation and independent recovery use
Ubuntu hosted agents. No duplicate release definition is required.

Reference: [Microsoft's manual federated connection setup](https://learn.microsoft.com/azure/devops/pipelines/release/automate-service-connections?view=azure-devops).

## Hosted Dev provisioning

The existing release definition 7 accepts `provisionDev=true` for a dedicated
infrastructure-only wave through the `Development` environment. The default
remains package preflight. This wave validates and previews `infra/dev.bicep`
before apply; its resource-group scope fits the new RG-only Contributor
connection. The Dev App Service plan is declared at the root so ARM can
check the exact plan before evaluating nested app dependencies. The release
stops on provider validation failure before what-if or apply. It does not
deploy or accept application packages.

All regional Dev resources, including Azure Load Testing and Front Door's
managed Private Link origin, use West US 3. Front Door itself and private DNS
zones remain global. Dev keeps two Linux `P1v3` workers without App Service
zone redundancy because West US 3 denies the zonal allocation. This Dev
exception does not tolerate a zone outage or change SQL zone redundancy,
private access, or later environment requirements.

The `id-contoso-university-dev-release` identity in the new group is the Dev SQL
Entra administrator for explicit schema deployment, never the API runtime
identity. Provisioning resolves its new principal ID and verifies it matches
the connected workload identity before compiling the deployment parameters.
Do not copy the West US 2 principal or set a pipeline variable for it. API SQL access uses
`id-contoso-university-api-dev`; runtime receives only contained database data
permissions during the schema release. `Initialize-DevApiIdentity.ps1`
creates/reconciles the dedicated single-tenant API audience and application-only
`University.Read` role without credentials or Graph directory permissions.

The RG deployment deliberately cannot create role assignments. A separately
authorized bootstrap must grant Monitoring Metrics Publisher to the frontend
system identity and API user-assigned identity **at the Application Insights
resource**, and grant only API `University.Read` to the frontend identity.
Complete and verify those grants before application acceptance; do not make
the release connection Owner or subscription Contributor.

`Invoke-HostedScmDeployment.ps1 -AppName <authorized-app> -ZipPath <verified.zip>
-RunnerIpv4 <actual-agent-egress>` isolates deployment ingress, uses a bearer
token and restores the captured restrictions after closing public networking.
It requires serialized configuration writers. A terminated agent cannot execute
`finally`: the application-release stage provides independent always-run
cleanup on a fresh agent. Run the helper's
27-case local suite with `pwsh -File tests/HostedScmDeployment.Tests.ps1`.

## Hosted Dev application release

Use the existing definition 7 with `deployDev=true`, exact successful
`frontendBuildId` and `backendBuildId`, and `frontendClientId` returned by
`scripts/Initialize-DevRuntimeAccess.ps1`. Provisioning and application deployment
are mutually exclusive. Leave both switches false for package preflight only.
All deployment jobs require protected `main` and the checked `Development`
environment. Authorize only definition 7 for that environment and connection.

After infrastructure succeeds, run the runtime-access bootstrap using an
independently authorized operator. It reconciles exactly two telemetry publisher
assignments at Application Insights and frontend `University.Read` on the dedicated
API service principal. Telemetry readback lists only the Application Insights
resource's role assignments and uses IDs without resolving names. The bootstrap
does not grant Graph or role-assignment privileges to
the release connection. Reuse the same API audience and `University.Read` role.
Use the **new** frontend **client ID**, not its principal/object ID, as the
application-release input.

The application job downloads exact immutable artifacts, checks their actual ADO
build/repository metadata and archive hashes, and requires backend Dev-only
eligibility plus the three canonical SQL asset hashes. Schema and synthetic seed
deployment are explicit, not application-startup side effects. API runtime SQL
access is SELECT-only. Existing unrelated application settings and Entra telemetry
configuration must be preserved; tokens and connection settings must not be logged.

Before any network mutation, the job publishes a protected same-run
`DevNetworkSnapshot`. Both local cleanup and a fresh-agent `always()` recovery job
close and read back app/SQL public access, keep basic publishing disabled, and
restore the five captured app restriction properties. Recovery downloads only
the current run's snapshot; an expected missing snapshot fails closed. Keep
serialized configuration writers and the Development exclusive lock.

Azure subscription capacity is a real prerequisite: SKU catalogs and quota
listings are not deployment admission checks, and even successful provider
validation does not reserve capacity. Do not retry a denied capacity request
indefinitely or report package preflight as a successful deployment. Live
acceptance additionally requires Front Door private-origin approval, real
UI-to-API-to-SQL requests, negative authorization tests, restricted ingress
readback and correlated telemetry. Production requires separate authorization.

The dedicated Dev entry point selects zone-redundant Premium P1 (125 DTUs,
2 GiB) after Azure refused both zonal General Purpose configurations at
allocation. The shared data-module default remains zone-redundant provisioned
General Purpose. Provider validation does not reserve capacity; read back the
live SKU and zones after apply. Front Door creates the route only after its
private origin exists; the deployment does not approve the managed endpoint.

## Development infrastructure review

The Azure Pipelines validation checks the Bicep template with a blocking
PSRule security baseline and compiled SQL regressions. The CI parameter file
contains synthetic inputs and must not be used for deployment.

- Hosted Dev release does not require a private runner or runner subnet CIDRs.
  Private runners remain an option for later environments. Both App Service
  private endpoints use the linked App Service DNS zone; verify app and SCM
  resolution from intended private clients. Hosted deployment uses bounded
  runner-specific authenticated access and verified cleanup instead. Verify SQL
  Proxy on TCP 1433 and Key Vault HTTPS from intended clients. Front Door uses a
  separate managed private endpoint and requires origin-side approval.
- The two App Service identities send telemetry with Microsoft Entra
  authentication. The active RG template leaves Monitoring Metrics Publisher
  assignments to the separate runtime-access bootstrap. After deployment,
  verify authenticated requests from each app arrive in the workspace; the
  static gate does not prove ingestion.
- Verify Defender for Azure SQL is enabled before deploying Express
  vulnerability assessment. Confirm the effective assessment is enabled and
  that a scheduled scan produces results. Verify audit data reaches Log
  Analytics and the applicable table retains it for at least 90 days.
