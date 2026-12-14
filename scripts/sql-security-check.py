#!/usr/bin/env python3
"""Check compiled ARM SQL auditing, alert and Express assessment controls.

Usage: python scripts\\sql-security-check.py compiled.json
       az bicep build --file infra\\main.bicep --stdout | python scripts\\sql-security-check.py -

This is not a general ARM evaluator or a replacement for a complete security
baseline. Relationships are checked within each inline template. Supported SQL
names are literals or format() with literal string arguments, and diagnostic
scopes are literal-argument resourceId() expressions. Unrecognized forms fail.
Master diagnostics are required even when master is an existing Bicep resource.
The check does not validate diagnostic destinations, retention, actual deployment
state, inherited policies, or other controls. It does not evaluate parameters.
"""

import argparse
import json
import re
import sys

SERVER = "microsoft.sql/servers"
DATABASE = SERVER + "/databases"
DIAGNOSTIC = "microsoft.insights/diagnosticsettings"
DEPLOYMENT = "microsoft.resources/deployments"
AUDIT = "/auditingsettings"
ALERT = "/securityalertpolicies"
EXPRESS_VA = SERVER + "/sqlvulnerabilityassessments"
CHECKED = {SERVER, DATABASE, SERVER + AUDIT, DATABASE + AUDIT,
           SERVER + ALERT, DATABASE + ALERT, EXPRESS_VA}
STRING = r"'(?:[^']|'')*'"
ARGUMENTS = re.compile(rf"^\s*{STRING}(?:\s*,\s*{STRING})*\s*$")


class Unsupported(ValueError):
    pass


def arguments(text):
    if not ARGUMENTS.fullmatch(text):
        raise Unsupported("expected literal string arguments")
    return [s[1:-1].replace("''", "'") for s in re.findall(STRING, text)]


def name(value):
    if not isinstance(value, str) or not value:
        raise Unsupported("name must be a nonempty string")
    if not value.startswith("["):
        return value
    match = re.fullmatch(r"\[format\((.*)\)\]", value, re.IGNORECASE)
    if not match:
        raise Unsupported("unsupported name expression")
    parts = arguments(match.group(1))
    if not re.fullmatch(r"(?:[^{}]|\{[0-9]+\})*", parts[0]):
        raise Unsupported("unsupported format string")
    try:
        result = parts[0].format(*parts[1:])
    except (ValueError, IndexError, KeyError) as exc:
        raise Unsupported("unsupported format expression") from exc
    if not result:
        raise Unsupported("empty formatted name")
    return result


def diagnostic_scope(value):
    if not isinstance(value, str):
        raise Unsupported("diagnostic scope is missing or not a string")
    match = re.fullmatch(r"\[resourceId\((.*)\)\]", value, re.IGNORECASE)
    if not match:
        raise Unsupported("unsupported diagnostic scope expression")
    parts = arguments(match.group(1))
    resource_type = parts[0].lower()
    if resource_type == DATABASE:
        if len(parts) != 3 or not all(parts[1:]) or any("/" in p for p in parts[1:]):
            raise Unsupported("invalid database diagnostic scope")
        return tuple(p.lower() for p in parts[1:])
    if not resource_type.startswith("microsoft."):
        raise Unsupported("unsupported diagnostic scope resource type")
    return None


def check(template):
    errors = []
    sql_count = 0

    def fail(where, message):
        errors.append(f"{where}: {message}")

    def inspect(document, where):
        nonlocal sql_count
        if not isinstance(document, dict) or not isinstance(document.get("resources"), list):
            fail(where, "template must contain a resources array")
            return
        controls = {}
        diagnostics = {}
        servers = set()
        databases = set()
        for index, resource in enumerate(document["resources"]):
            loc = f"{where}/resources[{index}]"
            if not isinstance(resource, dict) or not isinstance(resource.get("type"), str):
                fail(loc, "resource type must be a literal string")
                continue
            kind = resource["type"].lower()
            if kind.startswith("["):
                fail(loc, "dynamic resource types are unsupported")
                continue
            if kind == DEPLOYMENT:
                if "condition" in resource or "copy" in resource:
                    fail(loc, "conditional or repeated deployments are unsupported")
                    continue
                props = resource.get("properties")
                if not isinstance(props, dict) or not isinstance(props.get("template"), dict):
                    fail(loc, "linked or missing deployment templates are unsupported")
                    continue
                inspect(props["template"], loc + "/template")
                continue
            if "resources" in resource:
                fail(loc, "nested resource declarations are unsupported; compile to flat ARM resources")
            if kind not in CHECKED and kind != DIAGNOSTIC:
                continue
            if "condition" in resource or "copy" in resource:
                fail(loc, "conditional or repeated checked resources are unsupported")
                continue
            try:
                if kind == DIAGNOSTIC:
                    scope = diagnostic_scope(resource.get("scope"))
                    if scope is not None:
                        if "/" in name(resource.get("name")):
                            raise Unsupported("invalid diagnostic setting name")
                        diagnostics.setdefault(scope, []).append((resource, loc))
                    continue
                if "scope" in resource:
                    raise Unsupported("explicit SQL resource scope is unsupported")
                resource_name = name(resource.get("name"))
                segments = resource_name.lower().split("/")
                expected = {SERVER: 1, DATABASE: 2, SERVER + AUDIT: 2,
                            SERVER + ALERT: 2, DATABASE + AUDIT: 3,
                            DATABASE + ALERT: 3, EXPRESS_VA: 2}[kind]
                if len(segments) != expected or not all(segments):
                    raise Unsupported("resource name has an invalid number of segments")
                key = tuple(segments)
                if kind == SERVER:
                    sql_count += 1
                    if key in servers:
                        fail(loc, "duplicate SQL server")
                    servers.add(key)
                elif kind == DATABASE:
                    if key in databases:
                        fail(loc, "duplicate SQL database")
                    databases.add(key)
                else:
                    controls.setdefault((kind, key), []).append((resource, loc))
            except Unsupported as exc:
                fail(loc, str(exc))

        def verify_control(kind, parent, label):
            matches = controls.get((kind, parent + ("default",)), [])
            if len(matches) != 1:
                fail(where, f"{label} {'/'.join(parent)} requires exactly one default {kind.rsplit('/', 1)[-1]}")
                return
            resource, loc = matches[0]
            props = resource.get("properties")
            if not isinstance(props, dict):
                fail(loc, "properties must be an object")
                return
            if not isinstance(props.get("state"), str) or props["state"].lower() != "enabled":
                fail(loc, "state must be Enabled")
            if kind.endswith(AUDIT):
                if props.get("isAzureMonitorTargetEnabled") is not True:
                    fail(loc, "isAzureMonitorTargetEnabled must be true")
            elif kind.endswith(ALERT):
                if props.get("disabledAlerts") != []:
                    fail(loc, "disabledAlerts must be an empty array")
                if props.get("emailAccountAdmins") is not True:
                    fail(loc, "emailAccountAdmins must be true")
            elif kind == EXPRESS_VA:
                # The compiler emits resourceId() with literal arguments for the alert policy.
                dependencies = resource.get("dependsOn")
                alert_id = f"[resourceid('{SERVER + ALERT}', '{parent[0]}', 'default')]"
                if not isinstance(dependencies, list) or not any(
                        isinstance(item, str) and item.lower() == alert_id for item in dependencies):
                    fail(loc, "Express VA must depend on the same server's default security alert policy")

        def verify_diagnostic(scope):
            matches = diagnostics.get(scope, [])
            if len(matches) != 1:
                fail(where, f"{'/'.join(scope)} requires exactly one diagnostic setting")
                return
            resource, loc = matches[0]
            props = resource.get("properties")
            logs = props.get("logs") if isinstance(props, dict) else None
            audit_logs = [entry for entry in logs if isinstance(entry, dict)
                          and isinstance(entry.get("category"), str)
                          and entry["category"].lower() == "sqlsecurityauditevents"] if isinstance(logs, list) else []
            if len(audit_logs) != 1 or audit_logs[0].get("enabled") is not True:
                fail(loc, "SQLSecurityAuditEvents must occur exactly once and be enabled")

        for server in sorted(servers):
            verify_control(SERVER + AUDIT, server, "server")
            verify_control(SERVER + ALERT, server, "server")
            verify_control(EXPRESS_VA, server, "server")
            verify_diagnostic(server + ("master",))
        for database in sorted(databases):
            if database[:1] not in servers:
                fail(where, f"database {'/'.join(database)} has no server in this template")
            verify_control(DATABASE + AUDIT, database, "database")
            verify_control(DATABASE + ALERT, database, "database")
            verify_diagnostic(database)
        for kind, key in controls:
            parents = servers if kind.startswith(SERVER + "/") and not kind.startswith(DATABASE + "/") else databases
            if key[-1] != "default" or key[:-1] not in parents:
                fail(where, f"unmatched SQL control {kind} {'/'.join(key)}")

    inspect(template, "root")
    if not sql_count:
        fail("root", "no SQL servers found")
    return errors


def main():
    parser = argparse.ArgumentParser(description=__doc__, epilog=(
        "Checks inline compiled templates only. Unsupported expressions, linked templates, "
        "conditions and resource loops fail closed. No deployment state is inspected."))
    parser.add_argument("template", help="compiled ARM JSON path, or - for stdin")
    args = parser.parse_args()
    try:
        if args.template == "-":
            template = json.load(sys.stdin)
        else:
            with open(args.template, encoding="utf-8-sig") as source:
                template = json.load(source)
        errors = check(template)
    except (OSError, ValueError, RecursionError) as exc:
        print(f"ERROR: cannot inspect template: {exc}", file=sys.stderr)
        return 2
    if errors:
        for error in errors:
            print(f"FAIL: {error}", file=sys.stderr)
        print(f"SQL security checks failed: {len(errors)} finding(s)", file=sys.stderr)
        return 1
    print("SQL security checks passed")
    return 0


if __name__ == "__main__":
    sys.exit(main())
