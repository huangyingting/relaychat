import unittest

from tools.environment_inspector import sanitized_environment


class EnvironmentRedactionTest(unittest.TestCase):
    def test_exports_origins_and_presence_without_secrets(self):
        result = sanitized_environment(
            {
                "ENV": "production",
                "VERSION": 1,
                "BASE_DOMAIN": "https://api.example.com/path?token=private",
                "API_KEY": "never-export-this",
                "CLIENT_KEY": "also-private",
                "WALLET_SECRET_KEY": "wallet-secret",
                "ENCRYPTED_FILE_SALT": "file-salt",
                "ENV_NODE_URLS": ["https://secret@example.com/path"],
                "MOSS_KINDS": [4, 1059],
            }
        )
        self.assertEqual(result["base_origin"], "https://api.example.com")
        self.assertEqual(result["configured_event_kinds"], [4, 1059])
        self.assertEqual(result["environment_node_origins"], [])
        self.assertTrue(result["redacted_fields_present"]["API_KEY"])
        for value in [
            "never-export-this",
            "also-private",
            "wallet-secret",
            "file-salt",
            "token=private",
        ]:
            self.assertNotIn(value, str(result))
