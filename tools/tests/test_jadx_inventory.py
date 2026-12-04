import unittest

from tools.jadx_inventory import api_contracts, model_contract


class ContractInventoryTest(unittest.TestCase):
    def test_recovers_aliases_without_exporting_method_implementation(self):
        text = """
import t90.o;
    @o("/v1/groups/{groupId}/member/invite")
    Object a(@t90.s("groupId") String id, @t90.a InviteReq body, d<? super ApiResponse<InviteRes>> continuation);
"""
        result = api_contracts(text, "api/Groups.java")
        self.assertEqual(result[0]["method"], "POST")
        self.assertEqual(result[0]["body_type"], "InviteReq")
        self.assertEqual(result[0]["response_type"], "ApiResponse<InviteRes>")
        self.assertEqual(
            result[0]["parameters"], [{"location": "path", "name": "groupId"}]
        )

    def test_ignores_non_retrofit_annotations_and_query_secrets(self):
        self.assertEqual(
            api_contracts('    @o("/api?token=secret")\n    Object a();', "x.java"),
            [],
        )
        self.assertEqual(
            api_contracts('    @n("json-field")\n    Object a();', "x.java"), []
        )

    def test_exports_schema_names_and_types_but_not_field_values(self):
        result = model_contract(
            """
    public static final String TABLE_NAME = "message";
    private String plaintext;
    private String secret = "not-exported";
    public Model(@n(name = "created_at") long timestamp) {}
""",
            "schema/Message.java",
        )
        self.assertEqual(result["table_names"], ["message"])
        self.assertEqual(
            result["fields"], [{"name": "plaintext", "java_type": "String"}]
        )
        self.assertEqual(result["wire_field_names"], ["created_at"])
        self.assertNotIn("not-exported", str(result))
