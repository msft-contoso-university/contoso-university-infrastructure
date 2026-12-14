import json
import sys

with open(sys.argv[1], encoding="utf-8") as template_file:
    resources = json.load(template_file)["resources"]


def only(items, resource_type, name=None):
    matches = [
        item for item in items
        if item["type"] == resource_type and (name is None or item["name"] == name)
    ]
    if len(matches) != 1:
        raise SystemExit(f"Expected one compiled {name or resource_type}, found {len(matches)}.")
    return matches[0]


plan = only(resources, "Microsoft.Web/serverfarms")
if plan.get("dependsOn") or "condition" in plan:
    raise SystemExit("Dev App Service plan must be independently provider-validated at the ARM root.")

edge = only(resources, "Microsoft.Resources/deployments", "contosoUniversityFrontendEdge")
edge_resources = edge["properties"]["template"]["resources"]
origin_type = "Microsoft.Cdn/profiles/originGroups/origins"
origin = only(edge_resources, origin_type)
route = only(edge_resources, "Microsoft.Cdn/profiles/afdEndpoints/routes")
origin_id = (
    f"[resourceId('{origin_type}', 'afd-contoso-university-dev-wus3', "
    "'origin-group-contoso-university-web', 'origin-contoso-university-web')]"
)
if origin_id not in route.get("dependsOn", []) or origin["properties"]["enabledState"] != "Enabled":
    raise SystemExit("Dev Front Door route must wait for its enabled origin.")

data = only(resources, "Microsoft.Resources/deployments", "contosoUniversityData")
data_properties = data["properties"]
database = only(data_properties["template"]["resources"], "Microsoft.Sql/servers/databases")
sku_name = "sqlDatabaseSkuName"
zone_redundant_name = "sqlDatabaseZoneRedundant"
if data_properties["parameters"].get(sku_name, {}).get("value") != "P1":
    raise SystemExit("Dev SQL must explicitly select Premium P1.")
if database["sku"].get("name") != f"[parameters('{sku_name}')]":
    raise SystemExit("Dev SQL database must use the selected SKU.")
if data_properties["template"]["parameters"][sku_name].get("defaultValue") != "GP_Gen5_2":
    raise SystemExit("Shared SQL default must remain provisioned General Purpose.")
if data_properties["parameters"].get(zone_redundant_name, {}).get("value") != f"[parameters('{zone_redundant_name}')]":
    raise SystemExit("Dev SQL zone redundancy must propagate the environment parameter.")
if database["properties"].get("zoneRedundant") != f"[parameters('{zone_redundant_name}')]":
    raise SystemExit("SQL zone redundancy must use the selected environment parameter.")
if data_properties["template"]["parameters"][zone_redundant_name].get("defaultValue") is not True:
    raise SystemExit("Shared SQL default must preserve zone redundancy.")

print("Dev provider preflight, Front Door origin ordering and SQL capacity checks passed.")
