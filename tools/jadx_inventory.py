"""Export technical contracts from local JADX output, not implementation code."""

import argparse
import json
import re
from collections import Counter
from pathlib import Path
from xml.etree import ElementTree


HTTP_METHODS = {
    "b": "DELETE",
    "f": "GET",
    "g": "HEAD",
    "m": "OPTIONS",
    "n": "PATCH",
    "o": "POST",
    "p": "PUT",
}


def api_contracts(text, source):
    imports = dict(
        (name, f"t90.{name}")
        for name in re.findall(r"import t90\.([a-z]+);", text)
    )
    contracts = []
    lines = text.splitlines()
    for index, line in enumerate(lines):
        match = re.match(
            r'\s*@(?P<annotation>(?:t90\.)?[a-z]+)\("(?P<route>[^"]*)"\)',
            line,
        )
        if not match:
            continue
        annotation = match["annotation"]
        qualified = imports.get(annotation, annotation)
        if not qualified.startswith("t90."):
            continue
        method = HTTP_METHODS.get(qualified.split(".")[-1])
        route = match["route"]
        if method is None or not re.fullmatch(r"[A-Za-z0-9_/{}.,-]*", route):
            continue
        signature = ""
        for next_line in lines[index + 1 : index + 12]:
            if next_line.strip().startswith("@"):
                continue
            signature += " " + next_line.strip()
            if ";" in next_line:
                break
        method_name = re.search(r"\b(\w+)\(", signature)
        body = re.search(r"@(?:t90\.)?a\s+([\w.<>?, ]+?)\s+\w+[,)]", signature)
        response = re.search(r"\? super (.+)> \w+\);", signature)
        parameters = []
        for param in re.finditer(
            r'@(?P<annotation>(?:t90\.)?[stiju])(?![\w.])(?:\("(?P<name>[^"]*)"\))?',
            signature,
        ):
            name = param["name"]
            kind = {
                "s": "path",
                "t": "query",
                "u": "query_map",
                "i": "header",
                "j": "header_map",
            }.get(param["annotation"].split(".")[-1])
            if kind and (name is None or re.fullmatch(r"[\w.-]+", name)):
                parameters.append({"location": kind, "name": name})
        contracts.append(
            {
                "method": method,
                "route": route,
                "method_alias": method_name[1] if method_name else None,
                "body_type": body[1].strip() if body else None,
                "response_type": response[1] if response else None,
                "parameters": parameters,
                "evidence": {"source": source, "line": index + 1},
                "runtime_verified": False,
            }
        )
    return contracts


def model_contract(text, source):
    fields = []
    for match in re.finditer(
        r"^    private(?: final)? ([\w.<>?, ]+) (\w+);$", text, re.MULTILINE
    ):
        fields.append({"name": match[2], "java_type": match[1]})
    tables = re.findall(r'public static final String TABLE_NAME = "(\w+)";', text)
    wire_names = sorted(
        set(re.findall(r'@(?:[\w.]+)\(name = "([\w.-]+)"\)', text))
    )
    constants = {
        name: int(value)
        for name, value in re.findall(
            r"public static final int ([A-Z][A-Z_0-9]*) = (-?\d+);", text
        )
    }
    return {
        "model": Path(source).stem,
        "source": source,
        "table_names": tables,
        "fields": fields,
        "wire_field_names": wire_names,
        "integer_constants": constants,
    }


def parse_safe_xml(path):
    raw = path.read_text(encoding="utf-8", errors="replace")
    if re.search(r"<!(?:DOCTYPE|ENTITY)\b", raw, re.IGNORECASE):
        raise ValueError(f"XML DTD/entity declarations are prohibited: {path}")
    return ElementTree.fromstring(raw)


def inventory(sources, resources, log):
    apis = []
    models = []
    java_files = list(sources.rglob("*.java"))
    app_modules = Counter()
    failed_sources = []
    for path in sorted(java_files):
        relative = path.relative_to(sources).as_posix()
        text = path.read_text(encoding="utf-8", errors="replace")
        if "com.freefromcoltd.moss" in text and (
            "import t90." in text or "@t90." in text
        ):
            contracts = api_contracts(text, relative)
            for contract in contracts:
                contract["component"] = (
                    "third_party"
                    if relative.startswith(("com/crowdin/", "io/getstream/"))
                    else "application"
                )
            apis.extend(contracts)
        if relative.startswith("com/freefromcoltd/moss/"):
            parts = relative.split("/")
            app_modules[parts[3] if len(parts) > 4 else "(root)"] += 1
            if "/model/" in relative and not path.stem.endswith("JsonAdapter"):
                models.append(model_contract(text, relative))
        if "Method not decompiled:" in text:
            failed_sources.append(relative)
    activities = []
    android = "{http://schemas.android.com/apk/res/android}"
    manifest_path = resources / "AndroidManifest.xml"
    if manifest_path.exists():
        root = parse_safe_xml(manifest_path)
        for kind in ("activity", "receiver", "service", "provider"):
            for node in root.findall(f"application/{kind}"):
                activities.append(
                    {
                        "type": kind,
                        "name": node.get(android + "name"),
                        "exported": node.get(android + "exported"),
                        "permission": node.get(android + "permission"),
                        "foreground_service_type": node.get(
                            android + "foregroundServiceType"
                        ),
                        "actions": [
                            action.get(android + "name")
                            for action in node.findall("intent-filter/action")
                        ],
                        "link_schemes": [
                            data.get(android + "scheme")
                            for data in node.findall("intent-filter/data")
                            if data.get(android + "scheme")
                        ],
                    }
                )
    resource_names = {}
    resource_root = resources / "res"
    for category in ("layout", "xml", "navigation"):
        resource_names[category] = sorted(
            path.stem for path in resource_root.glob(f"{category}/*.xml")
        )
    strings_path = resource_root / "values/strings.xml"
    if strings_path.exists():
        resource_names["string_identifiers"] = sorted(
            node.get("name")
            for node in parse_safe_xml(strings_path)
            if node.get("name")
        )
    resource_names["value_qualifiers"] = sorted(
        path.name for path in resource_root.glob("values*") if path.is_dir()
    )
    log_text = log.read_text(encoding="utf-8", errors="replace") if log else ""
    count = re.search(r"finished with errors, count: (\d+)", log_text)
    summary = {
        "method": "Local JADX source/resource inventory; no implementation exported",
        "java_source_files": len(java_files),
        "application_module_source_counts": dict(sorted(app_modules.items())),
        "retrofit_contract_count": len(apis),
        "model_count": len(models),
        "components": activities,
        "resource_identifiers": resource_names,
        "decompiler_error_count": int(count[1]) if count else None,
        "sources_with_undecompiled_methods": failed_sources,
        "coverage_limitations": [
            "Source-file counts differ from DEX class counts because of inner classes.",
            "Obfuscated aliases and reconstructed types may differ from original source.",
            "Annotation inventories describe client contracts, not server implementation.",
            "Model fields do not establish database encryption or runtime data contents.",
            "Third-party native libraries have not been fully disassembled.",
        ],
    }
    return {"architecture": summary, "api-contracts": apis, "model-contracts": models}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--sources", required=True, type=Path)
    parser.add_argument("--resources", required=True, type=Path)
    parser.add_argument("--jadx-log", type=Path)
    parser.add_argument("--output-dir", required=True, type=Path)
    args = parser.parse_args()
    results = inventory(args.sources, args.resources, args.jadx_log)
    args.output_dir.mkdir(parents=True, exist_ok=True)
    for name, value in results.items():
        (args.output_dir / f"mosavi-{name}.json").write_text(
            json.dumps(value, indent=2, sort_keys=True) + "\n", encoding="utf-8"
        )
    print(
        json.dumps(
            {
                "java_files": results["architecture"]["java_source_files"],
                "api_contracts": len(results["api-contracts"]),
                "models": len(results["model-contracts"]),
                "decompiler_errors": results["architecture"]["decompiler_error_count"],
            }
        )
    )


if __name__ == "__main__":
    main()
