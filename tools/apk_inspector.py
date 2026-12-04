"""Inspect APK metadata and identifiers, never decompile or export source/assets."""

import argparse
import hashlib
import json
import re
import zipfile
from pathlib import Path
from urllib.parse import urlsplit


MAX_DEX_ENTRY_BYTES = 128 * 1024 * 1024
MAX_META_ENTRY_BYTES = 4 * 1024 * 1024


def read_bounded_zip_entry(archive, name, max_bytes):
    info = archive.getinfo(name)
    if info.file_size < 0 or info.file_size > max_bytes:
        raise ValueError(f"Archive entry exceeds size cap ({info.file_size} > {max_bytes}): {name}")
    with archive.open(info) as stream:
        data = stream.read(max_bytes + 1)
    if len(data) > max_bytes:
        raise ValueError(f"Archive stream exceeds size cap ({max_bytes}): {name}")
    return data


def endpoint_origin(value):
    """Discard credentials, paths, queries and fragments from endpoint evidence."""
    try:
        url = urlsplit(value)
        if (
            url.scheme not in {"https", "http", "wss", "ws"}
            or not url.hostname
            or url.username is not None
            or url.password is not None
            or not re.fullmatch(r"[a-zA-Z0-9.-]+", url.hostname)
        ):
            return None
        port = f":{url.port}" if url.port is not None else ""
        return f"{url.scheme}://{url.hostname.lower()}{port}"
    except ValueError:
        return None


def inspect_apk(path):
    from loguru import logger

    logger.remove()
    from androguard.core.apk import APK
    from androguard.core.dex import DEX

    apk = APK(str(path))
    feature_patterns = {
        "private_groups": r"/contact/group/(Group|admins/)",
        "group_administration_api": r"/sdk/model/req/(Group|ModifyGroup|JoinGroup)",
        "calls": r"/call/(presentation/|model/req/|model/res/)",
        "identity_management": r"/login/(Register|Login|ShowKeys|SwitchAccount)",
        "message_recall": r"/.*Recall",
        "disappearing_messages": r"/sdk/model/req/BurnChat",
    }
    feature_evidence = {key: set() for key in feature_patterns}
    encryption_evidence = set()
    origins = set()
    dex_files = []
    with zipfile.ZipFile(path) as archive:
        names = archive.namelist()
        native_libraries = sorted(n for n in names if n.startswith("lib/"))
        for name in sorted(n for n in names if n.endswith(".dex")):
            dex = DEX(read_bounded_zip_entry(archive, name, MAX_DEX_ENTRY_BYTES))
            dex_files.append(name)
            for value in dex.get_strings():
                if re.match(r"^(https?|wss?)://", value):
                    origin = endpoint_origin(value)
                    if origin:
                        origins.add(origin)
                lower = value.lower()
                for label, pattern in {
                    "NIP-04": r"\bnip[-_ ]?04\b",
                    "NIP-44 v2": r"\bnip[-_ ]?44(?:v2|-v2)\b",
                    "gift-wrap identifiers": r"gift.?wrap",
                    "AES-GCM": r"aes/gcm/nopadding",
                }.items():
                    if re.search(pattern, lower):
                        encryption_evidence.add(label)
            for cls in dex.get_classes():
                name = cls.get_name()
                if not name.startswith("Lcom/freefromcoltd/moss/"):
                    continue
                for feature, pattern in feature_patterns.items():
                    if re.search(pattern, name):
                        feature_evidence[feature].add(name)
        modules = []
        module_file = "assets/sentry-external-modules.txt"
        if module_file in names:
            modules = sorted(
                line
                for line in read_bounded_zip_entry(archive, module_file, MAX_META_ENTRY_BYTES).decode().splitlines()
                if re.search(
                    r"^(io\.getstream:|com\.google\.firebase:firebase-messaging:|"
                    r"com\.tencent\.(wcdb|mmkv):|com\.goterl:lazysodium|"
                    r"fr\.acinq\.secp256k1:|com\.squareup\.(okhttp3|retrofit2):|"
                    r"androidx\.compose\.material3:|org\.jetbrains\.kotlin:)",
                    line,
                )
            )
    manifest = apk.get_android_manifest_xml()
    android = "{http://schemas.android.com/apk/res/android}"
    application = manifest.find("application")
    return {
        "inspection": {
            "method": "static manifest, library metadata and DEX identifiers only",
            "runtime_verified": False,
            "wire_compatibility_verified": False,
            "limitations": [
                "Packaged libraries and identifiers do not prove active behavior.",
                "No proprietary source, assets or credential values are exported.",
                "No login, server authentication or network interception was performed.",
                "No end-to-end encryption or privacy guarantee has been audited.",
            ],
        },
        "artifact": {
            "filename": path.name,
            "sha256": hashlib.sha256(path.read_bytes()).hexdigest(),
            "bytes": path.stat().st_size,
            "package": apk.get_package(),
            "app_name": apk.get_app_name(),
            "version_name": apk.get_androidversion_name(),
            "version_code": apk.get_androidversion_code(),
            "min_sdk": apk.get_min_sdk_version(),
            "target_sdk": apk.get_target_sdk_version(),
            "main_activity": apk.get_main_activity(),
        },
        "signing": {
            "v1": apk.is_signed_v1(),
            "v2": apk.is_signed_v2(),
            "v3": apk.is_signed_v3(),
            "certificate_sha256": sorted(
                hashlib.sha256(certificate.dump()).hexdigest()
                for certificate in apk.get_certificates()
            ),
        },
        "manifest": {
            "permissions": sorted(apk.get_permissions()),
            "services": sorted(apk.get_services()),
            "providers": sorted(apk.get_providers()),
            "allow_backup": application.get(android + "allowBackup"),
            "uses_cleartext_traffic": application.get(android + "usesCleartextTraffic"),
            "link_schemes": sorted(
                {
                    node.get(android + "scheme")
                    for node in manifest.iter("data")
                    if node.get(android + "scheme")
                }
            ),
        },
        "native_libraries": native_libraries,
        "packaged_dependencies": modules,
        "dex_files": dex_files,
        "encryption_indicators": sorted(encryption_evidence),
        "endpoint_origins": sorted(origins),
        "feature_identifiers": {
            key: sorted(values)[:12] for key, values in feature_evidence.items()
        },
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("apk", type=Path)
    parser.add_argument("--output", type=Path)
    args = parser.parse_args()
    result = json.dumps(inspect_apk(args.apk), indent=2, sort_keys=True) + "\n"
    if args.output:
        args.output.parent.mkdir(parents=True, exist_ok=True)
        args.output.write_text(result, encoding="utf-8")
    else:
        print(result, end="")


if __name__ == "__main__":
    main()
