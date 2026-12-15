// Compile & run:
//   clang++ -std=c++17 -Wall -Wextra -Werror test/linux_security_helpers_test.cc \
//     $(pkg-config --cflags --libs gio-2.0 glib-2.0) -o linux_sec_test && ./linux_sec_test
#include <glib/gstdio.h>
#include <stdlib.h>
#include <sys/stat.h>

#include "../runner/linux_security_helpers.h"

int main() {
  using namespace relaychat_linux;

  // 1. Control-char & path-traversal validators
  g_assert_true(has_no_control_chars("hello_world.png"));
  g_assert_false(has_no_control_chars(nullptr));
  g_assert_false(has_no_control_chars("bad\nline"));
  g_assert_false(has_no_control_chars("bad\x7f" "del"));

  g_assert_false(has_dotdot_segment("/home/user/vault/file.png"));
  g_assert_true(has_dotdot_segment(nullptr));
  g_assert_true(has_dotdot_segment(".."));
  g_assert_true(has_dotdot_segment("/tmp/../etc/passwd"));
  g_assert_true(has_dotdot_segment("/tmp/.."));

  // 2. Account key sanitizer (blocks flag injection and reserved prefixes)
  g_assert_true(is_valid_account_key("acct_alice-01.main"));
  g_assert_false(is_valid_account_key(nullptr));
  g_assert_false(is_valid_account_key(""));
  g_assert_false(is_valid_account_key("--label=evil"));
  g_assert_false(is_valid_account_key("__reserved"));
  g_assert_false(is_valid_account_key("bad/slash"));
  g_assert_false(is_valid_account_key("bad space"));

  // 3. End-to-end Secret Service KEK flow with isolated mock `secret-tool`
  gchar dir_tmpl[] = "/tmp/rc_linux_kek_test_XXXXXX";
  gchar* tmpdir = g_mkdtemp(dir_tmpl);
  g_assert_nonnull(tmpdir);

  g_autofree gchar* store_file = g_build_filename(tmpdir, "keyring.val", nullptr);
  g_autofree gchar* mock_tool = g_build_filename(tmpdir, "secret-tool", nullptr);
  g_autofree gchar* script = g_strdup_printf(
      "#!/bin/sh\n"
      "if [ \"$1\" = \"lookup\" ]; then\n"
      "  [ -f \"%s\" ] && cat \"%s\" || exit 1\n"
      "elif [ \"$1\" = \"store\" ]; then\n"
      "  cat > \"%s\"\n"
      "else\n"
      "  exit 1\n"
      "fi\n",
      store_file, store_file, store_file);
  g_assert_true(g_file_set_contents(mock_tool, script, -1, nullptr));
  g_assert_cmpint(chmod(mock_tool, 0700), ==, 0);

  const gchar* orig_path = g_getenv("PATH");
  g_autofree gchar* test_path = g_strdup_printf("%s:%s", tmpdir, orig_path ? orig_path : "");
  g_setenv("PATH", test_path, TRUE);

  // First call creates a 32-byte base64 KEK (44 chars) and stores it.
  g_autofree gchar* kek1 = keyring_get_or_create_vault_kek();
  g_assert_nonnull(kek1);
  g_assert_cmpuint(strlen(kek1), ==, 44);
  gsize decoded_len = 0;
  g_autofree guchar* decoded = g_base64_decode(kek1, &decoded_len);
  g_assert_cmpuint(decoded_len, ==, 32);

  // Second call returns the exact same persisted KEK.
  g_autofree gchar* kek2 = keyring_get_or_create_vault_kek();
  g_assert_nonnull(kek2);
  g_assert_cmpstr(kek1, ==, kek2);

  // When secret-tool is absent from PATH, fail closed (nullptr, never plaintext fallback).
  g_setenv("PATH", "/nonexistent", TRUE);
  g_assert_null(keyring_get_or_create_vault_kek());

  if (orig_path != nullptr) {
    g_setenv("PATH", orig_path, TRUE);
  }
  g_unlink(store_file);
  g_unlink(mock_tool);
  g_rmdir(tmpdir);
  g_print("linux_security_helpers_test passed\n");
  return 0;
}
