"""Read a compiled ARM template from stdin and mutate each SQL control independently."""

import copy
import importlib.util
import json
import pathlib
import sys

root = pathlib.Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("sql_security", root / "scripts" / "sql-security-check.py")
checker = importlib.util.module_from_spec(spec)
spec.loader.exec_module(checker)
template = json.load(sys.stdin)
baseline = checker.check(template)
if baseline:
    raise SystemExit("Baseline failed: " + "; ".join(baseline))

module_index = next(i for i, resource in enumerate(template["resources"])
                    if resource.get("name") == "contosoUniversityData")
items = template["resources"][module_index]["properties"]["template"]["resources"]
by_type = {resource["type"].lower(): i for i, resource in enumerate(items)
           if resource["type"].lower() in checker.CHECKED}
server_audit = by_type[checker.SERVER + checker.AUDIT]
database_audit = by_type[checker.DATABASE + checker.AUDIT]
server_alert = by_type[checker.SERVER + checker.ALERT]
database_alert = by_type[checker.DATABASE + checker.ALERT]
express_va = by_type[checker.EXPRESS_VA]
diagnostics = {checker.diagnostic_scope(resource["scope"]): i
               for i, resource in enumerate(items)
               if resource["type"].lower() == checker.DIAGNOSTIC}
server = checker.name(items[by_type[checker.SERVER]]["name"]).lower()
database = tuple(checker.name(items[by_type[checker.DATABASE]]["name"]).lower().split("/"))
master_diag = diagnostics[(server, "master")]
database_diag = diagnostics[database]

cases = []
for index, label in ((server_audit, "server audit"), (database_audit, "database audit")):
    cases.extend([(index, label + " disabled", "state", "Disabled"),
                  (index, label + " monitor disabled", "isAzureMonitorTargetEnabled", False)])
for index, label in ((server_alert, "server alert"), (database_alert, "database alert")):
    cases.extend([(index, label + " disabled", "state", "Disabled"),
                  (index, label + " disabled alert", "disabledAlerts", ["Sql_Injection"]),
                  (index, label + " admin email disabled", "emailAccountAdmins", False)])
for index, label in ((master_diag, "master diagnostic"), (database_diag, "database diagnostic")):
    cases.extend([(index, label + " disabled", "diagnostic", False),
                  (index, label + " wrong scope", "scope", "[resourceId('Microsoft.Sql/servers/databases', 'unrelated', 'other')]")])
cases.extend([(database_alert, "database alert missing", "remove", None),
              (database_alert, "database alert wrong parent", "name", "unrelated/other/Default"),
              (express_va, "Express VA missing", "remove", None),
              (express_va, "Express VA disabled", "state", "Disabled"),
              (express_va, "Express VA alert dependency missing", "dependsOn",
               [item for item in items[express_va]["dependsOn"] if checker.ALERT not in item.lower()])])

for index, label, key, value in cases:
    mutated = copy.deepcopy(template)
    target_items = mutated["resources"][module_index]["properties"]["template"]["resources"]
    target = target_items[index]
    if key == "remove":
        del target_items[index]
    elif key in ("scope", "name", "dependsOn"):
        target[key] = value
    elif key == "diagnostic":
        next(log for log in target["properties"]["logs"]
             if log.get("category") == "SQLSecurityAuditEvents")["enabled"] = value
    else:
        target["properties"][key] = value
    findings = checker.check(mutated)
    if not findings:
        raise SystemExit(f"Mutation escaped detection: {label}")
    print(f"PASS: {label}")
print(f"Detected {len(cases)} independent mutations")
