import json
import sys

with open(sys.argv[1], encoding="utf-8") as template_file:
    resources = json.load(template_file)["resources"]

plans = [resource for resource in resources if resource["type"] == "Microsoft.Web/serverfarms"]
if len(plans) != 1 or plans[0].get("dependsOn") or "condition" in plans[0]:
    raise SystemExit("Dev App Service plan must be independently provider-validated at the ARM root.")

print("Dev App Service plan is eligible for independent ARM provider validation.")
