import copy
import importlib.util
import json
import pathlib
import subprocess
import sys
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts" / "sql-security-check.py"
spec = importlib.util.spec_from_file_location("sql_security", SCRIPT)
checker = importlib.util.module_from_spec(spec)
spec.loader.exec_module(checker)


def fixture():
    def control(kind, resource_name, properties):
        return {"type": kind, "name": resource_name, "properties": properties}

    audit = {"state": "Enabled", "isAzureMonitorTargetEnabled": True}
    alert = {"state": "Enabled", "disabledAlerts": [], "emailAccountAdmins": True}

    def diagnostic(database):
        return control("Microsoft.Insights/diagnosticSettings", "diagnostic", {
            "workspaceId": "[parameters('workspace')]",
            "logs": [{"category": "SQLSecurityAuditEvents", "enabled": True}],
        }) | {"scope": f"[resourceId('Microsoft.Sql/servers/databases', 'school', '{database}')]"}

    module = {"resources": [
        control("Microsoft.Sql/servers", "school", {}),
        control("Microsoft.Sql/servers/databases", "[format('{0}/{1}', 'school', 'students')]", {}),
        control("Microsoft.Sql/servers/auditingSettings", "[format('{0}/{1}', 'school', 'default')]", copy.deepcopy(audit)),
        control("Microsoft.Sql/servers/securityAlertPolicies", "school/Default", copy.deepcopy(alert)),
        control("Microsoft.Sql/servers/databases/auditingSettings", "school/students/default", copy.deepcopy(audit)),
        control("Microsoft.Sql/servers/databases/securityAlertPolicies", "school/students/Default", copy.deepcopy(alert)),
        diagnostic("master"),
        diagnostic("students"),
        control("Microsoft.Sql/servers/sqlVulnerabilityAssessments", "school/default", {"state": "Enabled"})
        | {"dependsOn": ["[resourceId('Microsoft.Sql/servers/securityAlertPolicies', 'school', 'Default')]"]},
    ]}
    return {"resources": [{"type": "Microsoft.Resources/deployments", "name": "data",
                           "properties": {"template": module}}]}


def resources(document):
    return document["resources"][0]["properties"]["template"]["resources"]


class SqlSecurityTests(unittest.TestCase):
    def test_positive_nested_compiled_template_and_existing_master(self):
        self.assertEqual([], checker.check(fixture()))

    def test_each_security_control_mutation_fails_independently(self):
        cases = [
            (2, "state", "Disabled", "state must be Enabled"),
            (2, "isAzureMonitorTargetEnabled", False, "isAzureMonitorTargetEnabled"),
            (4, "state", "Disabled", "state must be Enabled"),
            (4, "isAzureMonitorTargetEnabled", False, "isAzureMonitorTargetEnabled"),
            (3, "state", "Disabled", "state must be Enabled"),
            (3, "disabledAlerts", ["Sql_Injection"], "disabledAlerts"),
            (3, "emailAccountAdmins", False, "emailAccountAdmins"),
            (5, "state", "Disabled", "state must be Enabled"),
            (5, "disabledAlerts", ["Sql_Injection"], "disabledAlerts"),
            (5, "emailAccountAdmins", False, "emailAccountAdmins"),
            (8, "state", "Disabled", "state must be Enabled"),
        ]
        for index, key, value, expected in cases:
            with self.subTest(resource=index, property=key):
                document = fixture()
                resources(document)[index]["properties"][key] = value
                self.assertIn(expected, "\n".join(checker.check(document)))

    def test_each_diagnostic_mutation_fails_independently(self):
        for index in (6, 7):
            for operation in ("disabled", "wrong-category", "missing", "wrong-scope"):
                with self.subTest(resource=index, operation=operation):
                    document = fixture()
                    items = resources(document)
                    if operation == "disabled":
                        items[index]["properties"]["logs"][0]["enabled"] = False
                    elif operation == "wrong-category":
                        items[index]["properties"]["logs"][0]["category"] = "Other"
                    elif operation == "missing":
                        del items[index]
                    else:
                        items[index]["scope"] = "[resourceId('Microsoft.Sql/servers/databases', 'other', 'students')]"
                    self.assertTrue(checker.check(document))

    def test_missing_and_unrelated_policies_do_not_satisfy_parent(self):
        for index in (2, 3, 4, 5, 8):
            for operation in ("missing", "wrong-server", "wrong-name"):
                with self.subTest(resource=index, operation=operation):
                    document = fixture()
                    items = resources(document)
                    if operation == "missing":
                        del items[index]
                    else:
                        raw = checker.name(items[index]["name"]).split("/")
                        raw[0 if operation == "wrong-server" else -1] = "other"
                        items[index]["name"] = "/".join(raw)
                    self.assertTrue(checker.check(document))

    def test_express_assessment_requires_same_server_alert_dependency(self):
        for dependencies in ([], ["[resourceId('Microsoft.Sql/servers/securityAlertPolicies', 'other', 'Default')]"]):
            with self.subTest(dependencies=dependencies):
                document = fixture()
                resources(document)[8]["dependsOn"] = dependencies
                self.assertIn("Express VA must depend", "\n".join(checker.check(document)))

    def test_wrong_database_policy_does_not_satisfy_database(self):
        document = fixture()
        resources(document)[5]["name"] = "school/other/Default"
        self.assertIn("requires exactly one", "\n".join(checker.check(document)))

    def test_module_boundaries_do_not_satisfy_relationships(self):
        document = fixture()
        items = resources(document)
        second = {"type": "Microsoft.Resources/deployments", "name": "other",
                  "properties": {"template": {"resources": [items.pop(5)]}}}
        document["resources"].append(second)
        self.assertTrue(checker.check(document))

    def test_unsupported_forms_fail_closed(self):
        for mutation in ("condition", "copy", "dynamic-name", "dynamic-scope",
                         "missing-properties", "duplicate-policy", "linked-template",
                         "nested-resources", "empty"):
            with self.subTest(mutation=mutation):
                document = fixture()
                items = resources(document)
                if mutation == "condition":
                    items[5]["condition"] = True
                elif mutation == "copy":
                    items[0]["copy"] = {"name": "loop", "count": 1}
                elif mutation == "dynamic-name":
                    items[1]["name"] = "[parameters('databaseName')]"
                elif mutation == "dynamic-scope":
                    items[7]["scope"] = "[parameters('scope')]"
                elif mutation == "missing-properties":
                    del items[5]["properties"]
                elif mutation == "duplicate-policy":
                    items.append(copy.deepcopy(items[5]))
                elif mutation == "linked-template":
                    document["resources"][0]["properties"] = {"templateLink": {"uri": "example"}}
                elif mutation == "nested-resources":
                    items[0]["resources"] = []
                else:
                    items.clear()
                self.assertTrue(checker.check(document))

    def test_cli_exit_codes(self):
        for document, expected in ((fixture(), 0), ({"resources": []}, 1)):
            with self.subTest(expected=expected):
                result = subprocess.run([sys.executable, str(SCRIPT), "-"],
                                        input=json.dumps(document), text=True, capture_output=True)
                self.assertEqual(expected, result.returncode, result.stderr)
        result = subprocess.run([sys.executable, str(SCRIPT), "-"],
                                input="{", text=True, capture_output=True)
        self.assertEqual(2, result.returncode)


if __name__ == "__main__":
    unittest.main()
