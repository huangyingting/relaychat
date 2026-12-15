#!/usr/bin/env python3
"""Validate design artifacts, not service implementations or cryptography."""

import json
import re
import sqlite3
import sys
import xml.etree.ElementTree as ET
from pathlib import Path
from urllib.parse import unquote, urlsplit

import yaml
from jsonschema import Draft202012Validator, FormatChecker
from openapi_spec_validator import validate
from pglast import parse_sql

ROOT = Path(__file__).resolve().parents[1]
METHODS = {"get", "post", "put", "patch", "delete", "head", "options"}


def local_ref(document, ref):
    if not ref.startswith("#/"):
        raise ValueError(f"External schema reference is not supported: {ref}")
    value = document
    for part in ref[2:].split("/"):
        value = value[part.replace("~1", "/").replace("~0", "~")]
    return value


def walk(value):
    if isinstance(value, dict):
        yield value
        for child in value.values():
            yield from walk(child)
    elif isinstance(value, list):
        for child in value:
            yield from walk(child)


def schema_validator(document, schema):
    root = {
        "allOf": [schema],
        "components": document.get("components", {}),
        "$defs": document.get("$defs", {}),
    }
    return Draft202012Validator(root, format_checker=FormatChecker())


def validate_openapi(path):
    document = yaml.safe_load(path.read_text())
    validate(document)
    operation_ids = []
    for node in walk(document):
        if "$ref" in node:
            local_ref(document, node["$ref"])
    for route, path_item in document["paths"].items():
        for method, operation in path_item.items():
            if method not in METHODS:
                continue
            operation_ids.append(operation["operationId"])
            parameters = path_item.get("parameters", []) + operation.get("parameters", [])
            parameters = [
                local_ref(document, p["$ref"]) if "$ref" in p else p
                for p in parameters
            ]
            declared = {p["name"] for p in parameters if p["in"] == "path" and p["required"]}
            if declared != set(re.findall(r"\{([^}]+)\}", route)):
                raise ValueError(f"Path parameter mismatch: {method} {route}")
            for requirement in operation.get("security", document.get("security", [])):
                for name in requirement:
                    if name not in document["components"]["securitySchemes"]:
                        raise ValueError(f"Undefined security scheme: {name}")
    if len(operation_ids) != len(set(operation_ids)):
        raise ValueError(f"Duplicate operationId in {path.name}")
    for schema in document["components"]["schemas"].values():
        Draft202012Validator.check_schema(schema)
        for example in schema.get("examples", []):
            schema_validator(document, schema).validate(example)
    return operation_ids


def parse_safe_xml(path):
    raw = path.read_text(encoding="utf-8")
    if re.search(r"<!(?:DOCTYPE|ENTITY)\b", raw, re.IGNORECASE):
        raise ValueError(f"XML DTD/entity declarations are prohibited: {path}")
    return ET.fromstring(raw)


def validate_links(root):
    paths = []
    for extra_dir in (
        "docs/user-guide",
        "docs/architecture",
        "docs/developer",
        "docs/operations",
        "docs/security",
    ):
        candidate = root / extra_dir
        if candidate.is_dir():
            paths += list(candidate.glob("*.md"))
    for extra_file in (
        root / "README.md",
        root / "SECURITY.md",
        root / "docs/README.md",
        root / "docs/mosavi-reverse-engineering.md",
        root / "apps/relaychat/README.md",
    ):
        if extra_file.is_file():
            paths.append(extra_file)
    for path in paths:
        text = path.read_text(encoding="utf-8")
        targets = re.findall(r"\[[^\]]*\]\(([^)\s]+)\)", text)
        targets += re.findall(r'<img\b[^>]*\bsrc="([^"]+)"', text)
        for target in targets:
            parsed = urlsplit(target)
            if parsed.scheme or parsed.netloc or not parsed.path:
                continue
            resolved = (path.parent / unquote(parsed.path)).resolve()
            if not resolved.is_relative_to(root.resolve()) or not resolved.exists():
                raise ValueError(f"Broken local link in {path.relative_to(root)}: {target}")
        for target in re.findall(r"`((?:api|schema|research|tools)/[^`\s]+\.(?:json|yaml|sql|py|txt))`", text):
            if not (root / target).is_file():
                raise ValueError(f"Missing contract in {path.relative_to(root)}: {target}")


def validate_doc_hub_coverage(root):
    hub = root / "docs/README.md"
    if not hub.is_file():
        raise ValueError("Missing documentation hub docs/README.md")
    text = hub.read_text(encoding="utf-8")
    linked = set()
    for target in re.findall(r"\[[^\]]*\]\(([^)\s]+)\)", text):
        parsed = urlsplit(target)
        if parsed.scheme or parsed.netloc or not parsed.path:
            continue
        resolved = (hub.parent / unquote(parsed.path)).resolve()
        if resolved.is_relative_to(root.resolve()):
            linked.add(resolved)

    expected = {p.resolve() for p in (root / "docs").rglob("*.md") if p.resolve() != hub.resolve()}
    security_md = root / "SECURITY.md"
    if security_md.is_file():
        expected.add(security_md.resolve())
    orphans = sorted(str(p.relative_to(root.resolve())) for p in expected - linked)
    if orphans:
        raise ValueError(f"Orphaned documentation files not linked from docs/README.md: {orphans}")


def validate_relaychatd_openapi_parity(root):
    server_rs = root / "services/relaychatd/src/server.rs"
    if not server_rs.is_file():
        return
    src = server_rs.read_text(encoding="utf-8")
    rust_routes = set()
    idx = 0
    while True:
        pos = src.find(".route(", idx)
        if pos == -1:
            break
        start = pos + len(".route(")
        depth = 1
        end = start
        while end < len(src) and depth > 0:
            if src[end] == "(":
                depth += 1
            elif src[end] == ")":
                depth -= 1
            end += 1
        call_body = src[start : end - 1]
        idx = end
        m_route = re.match(r'\s*"([^"]+)"\s*,(.*)', call_body, re.S)
        if not m_route:
            continue
        route, chain = m_route.group(1), m_route.group(2)
        for method in re.findall(r'\b(get|head|post|put|patch|delete)\s*\(', chain):
            rust_routes.add((method.lower(), route))
            if method.lower() == "get" and route == "/{sha256}":
                rust_routes.add(("head", route))

    spec_routes = set()
    for path in sorted((root / "api").glob("*.openapi.yaml")):
        document = yaml.safe_load(path.read_text(encoding="utf-8"))
        for route, path_item in document["paths"].items():
            for method in path_item:
                if method in METHODS:
                    spec_routes.add((method, route))

    missing_in_spec = sorted(rust_routes - spec_routes)
    missing_in_rust = sorted(spec_routes - rust_routes)
    if missing_in_spec or missing_in_rust:
        raise ValueError(
            f"relaychatd/OpenAPI route drift: missing_in_spec={missing_in_spec}, missing_in_rust={missing_in_rust}"
        )


def validate_rust_bridge_events(root, declared_events):
    engine_rs = root / "native/relaychat_nostr/src/engine.rs"
    if not engine_rs.is_file():
        return
    emitted = set(
        re.findall(
            r'\.emit\(\s*[^\n,]+,\s*[^\n,]+,\s*"([A-Za-z0-9_]+)"',
            engine_rs.read_text(encoding="utf-8"),
        )
    )
    undeclared = sorted(emitted - set(declared_events))
    if undeclared:
        raise ValueError(f"Rust engine emits undeclared BridgeEvent types: {undeclared}")


def validate_design(root=ROOT):
    failures = []

    def check(name, action):
        try:
            action()
        except Exception as error:
            failures.append(f"{name}: {error}")

    check("documentation links", lambda: validate_links(root))
    check("documentation hub coverage", lambda: validate_doc_hub_coverage(root))
    for path in [*sorted((root / "api").glob("*.json")), *sorted((root / "research").glob("*.json"))]:
        check(str(path.relative_to(root)), lambda path=path: json.loads(path.read_text()))
    operation_ids = []
    for path in sorted((root / "api").glob("*.openapi.yaml")):
        check(path.name, lambda path=path: operation_ids.extend(validate_openapi(path)))
    if len(operation_ids) != len(set(operation_ids)):
        failures.append("OpenAPI operationIds overlap across services")

    def sqlite_schema():
        with sqlite3.connect(":memory:") as database:
            database.executescript((root / "schema/client.sql").read_text())
            if database.execute("PRAGMA foreign_key_check").fetchall():
                raise ValueError("SQLite foreign key errors")

    check("SQLite migration", sqlite_schema)
    for name in ["services.sql", "calls.sql"]:
        check(f"PostgreSQL syntax {name}", lambda name=name: parse_sql((root / "schema" / name).read_text()))

    def native_contract():
        schema = json.loads((root / "api/native-types.schema.json").read_text())
        Draft202012Validator.check_schema(schema)
        for node in walk(schema):
            if "$ref" in node:
                local_ref(schema, node["$ref"])
        bridge = json.loads((root / "api/native-bridge.json").read_text())
        ids = [command["id"] for command in bridge["commands"]]
        if len(ids) != len(set(ids)):
            raise ValueError("Duplicate native command")
        id_set = set(ids)
        for boot_cmd in bridge["envelope"]["bootstrap_commands"]:
            if boot_cmd not in id_set:
                raise ValueError(f"Undeclared bootstrap command: {boot_cmd}")
        for command in bridge["commands"]:
            if command["plane"] not in [*bridge["planes"], "all", "online"]:
                raise ValueError(f"Unknown plane: {command['id']}")
        if set(bridge["types"].keys()) != set(schema["$defs"].keys()):
            raise ValueError("DTO type keys diverged between native-bridge.json and native-types.schema.json")
        for name, definition in bridge["types"].items():
            if definition["required"] != schema["$defs"][name]["required"]:
                raise ValueError(f"DTO required fields diverged: {name}")
        bridge_events = bridge["events"]
        if len(bridge_events) != len(set(bridge_events)):
            raise ValueError("Duplicate event name in native-bridge.json")
        schema_events = schema["$defs"]["BridgeEvent"]["properties"]["type"]["enum"]
        if bridge_events != schema_events:
            raise ValueError("BridgeEvent enum diverged between native-bridge.json and native-types.schema.json")
        validate_rust_bridge_events(root, bridge_events)

    check("relaychatd/OpenAPI route parity", lambda: validate_relaychatd_openapi_parity(root))
    check("native DTO/command contracts", native_contract)
    check(
        "SVG syntax (system-architecture)",
        lambda: parse_safe_xml(root / "docs/architecture/system-architecture.svg"),
    )
    return failures


if __name__ == "__main__":
    errors = validate_design()
    if errors:
        print("\n".join(errors), file=sys.stderr)
        sys.exit(1)
    print("Design contracts valid: OpenAPI/JSON/DTOs, local links, SQLite migration, PostgreSQL syntax, SVG.")
    print("Not evaluated: live endpoints, PostgreSQL execution, mobile BLE, interop or encryption.")
