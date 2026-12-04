"""Decode packaged environment configuration and export only non-secret facts."""

import argparse
import base64
import hashlib
import json
import re
import zipfile
from pathlib import Path
from urllib.parse import urlsplit

try:
    from .apk_inspector import MAX_META_ENTRY_BYTES, endpoint_origin, read_bounded_zip_entry
except ImportError:
    from apk_inspector import MAX_META_ENTRY_BYTES, endpoint_origin, read_bounded_zip_entry


def provider_parameters(source):
    key_method = re.search(r"byte\[\] n\(\) \{(.*?)\n    \}", source, re.DOTALL)
    iv_method = re.search(r"byte\[\] o\(\) \{(.*?)\n    \}", source, re.DOTALL)
    if not key_method or not iv_method:
        raise ValueError("The inspected provider does not expose n/o parameters.")
    seed = re.search(r'"([^"]+)"\.getBytes\(', key_method[1])
    iv = re.search(r'getDecoder\(\)\.decode\("([^"]+)"\)', iv_method[1])
    if not seed or '"SHA-256"' not in key_method[1]:
        raise ValueError("Unsupported environment parameter derivation.")
    if iv:
        iv_bytes = base64.b64decode(iv[1])
    elif "return new byte[16];" in iv_method[1]:
        iv_bytes = bytes(16)
    else:
        raise ValueError("Unsupported environment IV derivation.")
    return hashlib.sha256(seed[1].encode()).digest(), iv_bytes


def sanitized_environment(config):
    def origin(value):
        if not isinstance(value, str):
            return None
        return endpoint_origin(value)

    def hostname(value):
        if not isinstance(value, str):
            return None
        try:
            parsed = urlsplit(value if "://" in value else "//" + value)
            if (
                parsed.username is None
                and parsed.password is None
                and parsed.hostname
                and re.fullmatch(r"[a-zA-Z0-9.-]+", parsed.hostname)
            ):
                return parsed.hostname.lower()
        except ValueError:
            pass
        return None

    return {
        "method": "Locally decoded packaged config; credential values omitted",
        "runtime_configuration_verified": False,
        "environment": config.get("ENV"),
        "version": config.get("VERSION"),
        "base_origin": origin(config.get("BASE_DOMAIN")),
        "base_host": hostname(config.get("BASE_DOMAIN")),
        "overseas_base_origin": origin(config.get("OVERSEA_BASE_DOMAIN")),
        "overseas_base_host": hostname(config.get("OVERSEA_BASE_DOMAIN")),
        "base_hosts": [
            item
            for value in config.get("BASE_DOMAINS") or []
            if (item := hostname(value))
        ],
        "base_origins": [
            item
            for value in config.get("BASE_DOMAINS") or []
            if (item := origin(value))
        ],
        "environment_node_origins": [
            item
            for value in config.get("ENV_NODE_URLS") or []
            if (item := origin(value))
        ],
        "configured_event_kinds": config.get("MOSS_KINDS"),
        "redacted_fields_present": {
            name: bool(value)
            for name, value in config.items()
            if any(
                marker in name.upper()
                for marker in ("KEY", "SECRET", "SALT", "TOKEN", "PASSWORD", "PRIV", "SEED")
            )
        },
        "limitations": [
            "Runtime configuration can supersede this packaged snapshot.",
            "No service was contacted using recovered configuration.",
            "Secrets and encryption parameter values are intentionally excluded.",
        ],
    }


def main():
    from cryptography.hazmat.primitives import padding
    from cryptography.hazmat.primitives.ciphers import Cipher, algorithms, modes

    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--apk", required=True, type=Path)
    parser.add_argument("--provider-source", required=True, type=Path)
    parser.add_argument("--output", required=True, type=Path)
    args = parser.parse_args()
    key, iv = provider_parameters(args.provider_source.read_text(encoding="utf-8"))
    with zipfile.ZipFile(args.apk) as archive:
        envelope = json.loads(read_bounded_zip_entry(archive, "assets/env_data.json", MAX_META_ENTRY_BYTES))
    payload = json.loads(envelope["messages"][0]["text"])["hex"]
    decryptor = Cipher(algorithms.AES(key), modes.CBC(iv)).decryptor()
    padded = decryptor.update(base64.b64decode(payload)) + decryptor.finalize()
    unpadder = padding.PKCS7(128).unpadder()
    config = json.loads(unpadder.update(padded) + unpadder.finalize())
    result = sanitized_environment(config)
    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_text(
        json.dumps(result, indent=2, sort_keys=True) + "\n", encoding="utf-8"
    )
    print("Exported environment origins and event kinds; credentials redacted.")


if __name__ == "__main__":
    main()
