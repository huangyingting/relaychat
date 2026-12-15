import json
import sqlite3
import unittest

import yaml
from jsonschema import ValidationError

from tools.validate_design import (
    ROOT,
    schema_validator,
    validate_design,
    validate_doc_hub_coverage,
    validate_relaychatd_openapi_parity,
)


class ClientSchemaTest(unittest.TestCase):
    def setUp(self):
        self.db = sqlite3.connect(":memory:")
        self.addCleanup(self.db.close)
        self.db.executescript((ROOT / "schema/client.sql").read_text())
        self.db.executemany(
            "INSERT INTO accounts(account_id,kind,nostr_public_key,key_ref,created_at_ms) "
            "VALUES (?,'nostr',?,'test-key-reference',1)",
            [("a", "1" * 64), ("b", "2" * 64)],
        )
        self.db.executemany(
            "INSERT INTO conversations(account_id,conversation_id,plane,external_id,"
            "crypto_suite,kind,privacy,encryption_enabled) VALUES (?,?,?,?,?,'direct','private',1)",
            [
                ("a", "na", "nostr", "peer-a", "nip17"),
                ("a", "ma", "marmot", "group-a", "marmot"),
                ("a", "ra", "relaymesh", "mesh-a", "noise"),
                ("b", "nb", "nostr", "peer-b", "nip17"),
            ],
        )
        self.db.executemany(
            "INSERT INTO peers(account_id,peer_id,plane,external_id) VALUES (?,?,?,?)",
            [("a", "pn", "nostr", "npub-peer"), ("a", "pm", "marmot", "mls-peer"),
             ("b", "pb", "nostr", "other-account-peer")],
        )

    def insert_message(self, account="a", plane="nostr", conversation="na",
                       message_id="message", event_id="event", client_id="client"):
        self.db.execute(
            "INSERT INTO messages(account_id,message_id,plane,conversation_id,"
            "provider_event_id,client_id,sender_external_id,kind,body_cipher,"
            "content_state,created_at_ms,received_at_ms,delivery_state) "
            "VALUES (?,?,?,?,?,?,'sender','text',?,'available',1,2,'queued')",
            (account, message_id, plane, conversation, event_id, client_id, b"x" * 16),
        )

    def test_rejects_cross_account_and_cross_plane_references(self):
        for plane, conversation in [("nostr", "nb"), ("marmot", "na")]:
            with self.subTest(plane=plane, conversation=conversation):
                with self.assertRaises(sqlite3.IntegrityError):
                    self.insert_message(plane=plane, conversation=conversation)
        for peer in ["pm", "pb"]:
            with self.subTest(peer=peer):
                with self.assertRaises(sqlite3.IntegrityError):
                    self.db.execute(
                        "INSERT INTO participants VALUES ('a','nostr','na',?,'join','member',NULL)",
                        (peer,),
                    )
        self.insert_message()

    def test_private_conversation_cannot_disable_encryption_or_mix_suites(self):
        for change in ["encryption_enabled=0", "crypto_suite='public'", "crypto_suite='noise'"]:
            with self.subTest(change=change):
                with self.assertRaises(sqlite3.IntegrityError):
                    self.db.execute(f"UPDATE conversations SET {change} WHERE conversation_id='na'")

    def test_deduplicates_provider_and_client_ids_without_merging_accounts(self):
        self.insert_message()
        for event_id, client_id in [("event", "new-client"), ("new-event", "client")]:
            with self.subTest(event_id=event_id):
                with self.assertRaises(sqlite3.IntegrityError):
                    self.insert_message(message_id="second", event_id=event_id, client_id=client_id)
        self.insert_message(account="b", conversation="nb")

    def test_each_plane_has_one_queue_owner(self):
        for plane, conversation, owner in [("nostr", "na", "nostr"), ("marmot", "ma", "mdk"),
                                           ("relaymesh", "ra", "mesh")]:
            sql = (
                "INSERT INTO outbox(account_id,operation_id,plane,conversation_id,"
                "client_id,payload_cipher,owner,state,created_at_ms) "
                "VALUES ('a',?,?,?,?,? ,?,'queued',1)"
            )
            with self.subTest(plane=plane):
                with self.assertRaises(sqlite3.IntegrityError):
                    self.db.execute(sql, (plane, plane, conversation, "c", b"x" * 16,
                                          "nostr" if owner != "nostr" else "mdk"))
                self.db.execute(sql, (plane, plane, conversation, "c", b"x" * 16, owner))

    def test_courier_budget_size_and_expiry_are_bounded(self):
        sql = (
            "INSERT INTO mesh_couriers VALUES "
            "('a','envelope','relaymesh',?,?,?,1,?)"
        )
        for size, copies, expiry in [(15, 1, 2), (16385, 1, 2), (16, 0, 2),
                                     (16, 9, 2), (16, 1, 1)]:
            with self.subTest(size=size, copies=copies, expiry=expiry):
                with self.assertRaises(sqlite3.IntegrityError):
                    self.db.execute(sql, (b"route", b"x" * size, copies, expiry))
        self.db.execute(sql, (b"route", b"x" * 16, 1, 2))

    def test_verified_binding_requires_proof_and_consent(self):
        sql = (
            "INSERT INTO identity_bindings(account_id,binding_id,peer_id,linked_plane,"
            "linked_identity_cipher,proof_kind,proof_cipher,consented_at_ms) "
            "VALUES ('a','binding','pn','nostr',?,'nostr_key_verified',?,?)"
        )
        for proof, consent in [(None, 1), (b"x" * 16, None)]:
            with self.subTest(consent=consent):
                with self.assertRaises(sqlite3.IntegrityError):
                    self.db.execute(sql, (b"identity", proof, consent))
        self.db.execute(sql, (b"identity", b"x" * 16, 1))

    def test_receipt_cannot_claim_proof_from_another_plane(self):
        self.insert_message()
        sql = "INSERT INTO receipts VALUES ('a','nostr','message','peer','read',?,2)"
        with self.assertRaises(sqlite3.IntegrityError):
            self.db.execute(sql, ("noise",))
        self.db.execute(sql, ("nip59_seal",))

    def test_v9_message_timestamp_and_expiry_bounds(self):
        sql = (
            "INSERT INTO messages(account_id,message_id,plane,conversation_id,"
            "sender_external_id,kind,body_cipher,content_state,created_at_ms,"
            "received_at_ms,delivery_state,expires_at_ms) "
            "VALUES ('a',?,'nostr','na','sender','text',?,'available',?,2,'accepted',?)"
        )
        with self.assertRaises(sqlite3.IntegrityError):
            self.db.execute(sql, ("neg-ts", b"x" * 16, -1, None))
        with self.assertRaises(sqlite3.IntegrityError):
            self.db.execute(sql, ("bad-exp", b"x" * 16, 100, 100))
        self.db.execute(sql, ("ok-exp", b"x" * 16, 100, 101))


class DesignContractTest(unittest.TestCase):
    def test_design_package_is_consistent(self):
        self.assertEqual(validate_design(), [])

    def test_native_dto_rejects_protocol_confusion_and_oversized_compat_capability(self):
        document = json.loads((ROOT / "api/native-types.schema.json").read_text())
        validator = schema_validator(document, {"$ref": "#/$defs/ConversationRef"})
        conversation = {"conversation_id": "00000000-0000-4000-8000-000000000001",
                        "plane": "nostr", "external_id": "peer", "crypto_suite": "marmot"}
        with self.assertRaises(ValidationError):
            validator.validate(conversation)
        conversation["crypto_suite"] = "nip17"
        validator.validate(conversation)
        capabilities = {"plane": "bitchat", "authenticated": True, "features": [],
                        "max_text_utf8_bytes": 4096, "max_attachment_bytes": 0}
        with self.assertRaises(ValidationError):
            schema_validator(document, {"$ref": "#/$defs/CapabilitySet"}).validate(capabilities)

    def test_diagnostics_rejects_content_or_missing_consent(self):
        document = yaml.safe_load((ROOT / "api/relaychat-services.openapi.yaml").read_text())
        validator = schema_validator(document, {"$ref": "#/components/schemas/Diagnostics"})
        data = {"consent": True, "consented_at": "2026-11-29T00:00:00Z",
                "platform": "android", "app_version": "design-test", "counters": {}}
        validator.validate(data)
        for changed in [{**data, "message": "must-not-upload"}, {**data, "consent": False},
                        {**data, "counters": {"message_text": "must-not-upload"}}]:
            with self.subTest(changed=changed):
                with self.assertRaises(ValidationError):
                    validator.validate(changed)

    def test_call_contract_rejects_media_downgrade_and_duplicate_invitees(self):
        document = yaml.safe_load((ROOT / "api/relaychat-calls.openapi.yaml").read_text())
        validator = schema_validator(document, {"$ref": "#/components/schemas/CreateCall"})
        call = {"client_call_id": "00000000-0000-4000-8000-000000000001",
                "invitees": ["1" * 64], "join_capability_digest": "2" * 64,
                "video": False, "media_e2ee_required": True}
        validator.validate(call)
        for changed in [{**call, "media_e2ee_required": False},
                        {**call, "invitees": ["1" * 64, "1" * 64]}]:
            with self.subTest(changed=changed):
                with self.assertRaises(ValidationError):
                    validator.validate(changed)

    def test_push_requires_consent_and_rejects_identity_secrets(self):
        document = yaml.safe_load((ROOT / "api/relaychat-services.openapi.yaml").read_text())
        validator = schema_validator(document, {"$ref": "#/components/schemas/PushRegistration"})
        data = {"provider": "apns", "token": "design-only-placeholder-token",
                "consent": True, "consented_at": "2026-11-29T00:00:00Z"}
        validator.validate(data)
        for changed in [{**data, "consent": False}, {**data, "nsec": "must-not-upload"}]:
            with self.subTest(changed=changed):
                with self.assertRaises(ValidationError):
                    validator.validate(changed)

    def test_doc_hub_coverage_and_observability_openapi_routes(self):
        # Every maintained doc under docs/ plus SECURITY.md must be linked from docs/README.md.
        validate_doc_hub_coverage(ROOT)
        validate_relaychatd_openapi_parity(ROOT)
        services_spec = yaml.safe_load((ROOT / "api/relaychat-services.openapi.yaml").read_text())
        self.assertIn("/metrics", services_spec["paths"])
        self.assertIn("/v1/diagnostics/summary", services_spec["paths"])


if __name__ == "__main__":
    unittest.main()
