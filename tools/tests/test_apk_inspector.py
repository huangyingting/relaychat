import unittest

from tools.apk_inspector import endpoint_origin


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
