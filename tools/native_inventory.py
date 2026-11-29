"""Inventory packaged ELF metadata without executing or exporting native code."""

import argparse
import hashlib
import json
import re
import subprocess
import tempfile
import zipfile
from pathlib import Path


def inventory(apk):
    result = []
    with zipfile.ZipFile(apk) as archive, tempfile.TemporaryDirectory(
        prefix="relaychat-elf-"
    ) as temporary:
        for name in sorted(archive.namelist()):
            if not re.fullmatch(r"lib/[^/]+/[^/]+\.so", name):
                continue
            data = archive.read(name)
            path = Path(temporary) / "library.so"
            path.write_bytes(data)
            header = subprocess.check_output(
                ["readelf", "-h", str(path)], text=True
            )
            dynamic = subprocess.check_output(
                ["readelf", "-d", str(path)], text=True
            )
            symbols = subprocess.check_output(
                ["readelf", "--dyn-syms", "--wide", str(path)], text=True
            )
            exports = []
            for line in symbols.splitlines():
                parts = line.split()
                if (
                    len(parts) >= 8
                    and parts[4] in {"GLOBAL", "WEAK"}
                    and parts[6] != "UND"
                ):
                    exports.append(parts[7])
            machine = re.search(r"Machine:\s*(.*)", header)
            result.append(
                {
                    "path": name,
                    "bytes": len(data),
                    "sha256": hashlib.sha256(data).hexdigest(),
                    "machine": machine[1] if machine else None,
                    "needed_libraries": re.findall(
                        r"\(NEEDED\).*?\[([^\]]+)\]", dynamic
                    ),
                    "exported_symbol_count": len(exports),
                    "java_bridge_symbols": sorted(
                        symbol
                        for symbol in exports
                        if symbol.startswith(("Java_", "JNI_On"))
                    ),
                }
            )
    return {
        "method": "ELF headers, dynamic dependencies and JNI export names only",
        "native_implementation_decompiled": False,
        "libraries": result,
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("apk", type=Path)
    parser.add_argument("--output", type=Path, required=True)
    args = parser.parse_args()
    result = inventory(args.apk)
    args.output.write_text(
        json.dumps(result, indent=2, sort_keys=True) + "\n", encoding="utf-8"
    )
    print(f"Inventoried {len(result['libraries'])} native libraries.")


if __name__ == "__main__":
    main()
