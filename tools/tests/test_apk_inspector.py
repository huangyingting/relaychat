import io
from pathlib import Path
import tempfile
import unittest
import zipfile

from tools.apk_inspector import endpoint_origin, read_bounded_zip_entry
from tools.jadx_inventory import parse_safe_xml


class EndpointOriginTest(unittest.TestCase):
    def test_removes_sensitive_paths_queries_and_fragments(self):
        self.assertEqual(
            endpoint_origin("https://api.example.com:8443/token/secret?key=private#x"),
            "https://api.example.com:8443",
        )

    def test_discards_embedded_credentials_and_invalid_urls(self):
        for value in [
            "https://secret@sentry.example.com/project",
            "https://user:password@example.com",
            "file:///private/data",
            "https://example.com:invalid",
            "https://${API_HOST}/",
            "https://[invalid/",
        ]:
            with self.subTest(value=value):
                self.assertIsNone(endpoint_origin(value))

    def test_preserves_websocket_transport(self):
        self.assertEqual(
            endpoint_origin("wss://relay.example.com/events?auth=secret"),
            "wss://relay.example.com",
        )

    def test_parse_safe_xml_and_bounded_zip_entry_hardening(self):
        with tempfile.TemporaryDirectory() as tmp:
            xxe_file = Path(tmp) / "xxe.xml"
            xxe_file.write_bytes(
                b'<?xml version="1.0"?>'
                b'<!DOCTYPE lolz [<!ENTITY lol "lol">]>'
                b"<manifest/>"
            )
            with self.assertRaises(ValueError):
                parse_safe_xml(xxe_file)

            ok_file = Path(tmp) / "ok.xml"
            ok_file.write_bytes(b'<?xml version="1.0"?><manifest package="io.relaychat.app"/>')
            root = parse_safe_xml(ok_file)
            self.assertEqual(root.attrib["package"], "io.relaychat.app")

        buf = io.BytesIO()
        with zipfile.ZipFile(buf, "w", compression=zipfile.ZIP_DEFLATED) as zf:
            zf.writestr("small.bin", b"A" * 64)
            zf.writestr("bomb.bin", b"B" * 2048)
        buf.seek(0)
        with zipfile.ZipFile(buf, "r") as zf:
            self.assertEqual(len(read_bounded_zip_entry(zf, "small.bin", 128)), 64)
            with self.assertRaises(ValueError):
                read_bounded_zip_entry(zf, "bomb.bin", 256)


