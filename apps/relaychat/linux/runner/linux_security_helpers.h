#ifndef RELAYCHAT_LINUX_SECURITY_HELPERS_H_
#define RELAYCHAT_LINUX_SECURITY_HELPERS_H_

#include <fcntl.h>
#include <gio/gio.h>
#include <glib.h>
#include <string.h>
#include <unistd.h>

namespace relaychat_linux {

inline bool has_no_control_chars(const gchar* s) {
  if (s == nullptr) return false;
  if (!g_utf8_validate(s, -1, nullptr)) return false;
  for (const unsigned char* p = reinterpret_cast<const unsigned char*>(s);
       *p != '\0'; ++p) {
    if (*p < 0x20 || *p == 0x7F) return false;
  }
  return true;
}

inline bool has_dotdot_segment(const gchar* s) {
  if (s == nullptr) return true;
  return strstr(s, "/../") != nullptr || g_str_has_suffix(s, "/..") ||
         g_strcmp0(s, "..") == 0;
}

inline bool is_valid_account_key(const gchar* s) {
  if (s == nullptr) return false;
  size_t len = strlen(s);
  if (len == 0 || len > 128 || s[0] == '-' || g_str_has_prefix(s, "__")) {
    return false;
  }
  for (size_t i = 0; i < len; ++i) {
    unsigned char c = static_cast<unsigned char>(s[i]);
    bool ok = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
              (c >= '0' && c <= '9') || c == '-' || c == '_' || c == '.';
    if (!ok) return false;
  }
  return true;
}

// Issue #40: Store/retrieve a 32-byte hardware/OS-keyring Vault KEK via Linux
// Secret Service (`secret-tool` backed by GNOME Keyring / KWallet) with zero
// plaintext fallback on disk.
inline gchar* keyring_get_or_create_vault_kek() {
  g_autofree gchar* tool = g_find_program_in_path("secret-tool");
  if (tool == nullptr) return nullptr;
  const gchar* lookup_argv[] = {
      tool,      "lookup",
      "service", "io.relaychat.app",
      "kind",    "vault_kek",
      nullptr,
  };
  {
    g_autoptr(GSubprocess) proc = g_subprocess_newv(
        lookup_argv,
        static_cast<GSubprocessFlags>(G_SUBPROCESS_FLAGS_STDOUT_PIPE |
                                      G_SUBPROCESS_FLAGS_STDERR_SILENCE),
        nullptr);
    gchar* existing = nullptr;
    if (proc != nullptr &&
        g_subprocess_communicate_utf8(proc, nullptr, nullptr, &existing,
                                      nullptr, nullptr) &&
        g_subprocess_get_successful(proc) && existing != nullptr) {
      g_strchomp(existing);
      if (strlen(existing) >= 40) {
        return existing;
      }
    }
    g_free(existing);
  }

  unsigned char raw[32];
  int fd = open("/dev/urandom", O_RDONLY | O_CLOEXEC);
  if (fd < 0) return nullptr;
  size_t filled = 0;
  while (filled < sizeof(raw)) {
    ssize_t n = read(fd, raw + filled, sizeof(raw) - filled);
    if (n <= 0) {
      close(fd);
      memset(raw, 0, sizeof(raw));
      return nullptr;
    }
    filled += static_cast<size_t>(n);
  }
  close(fd);
  gchar* b64 = g_base64_encode(raw, sizeof(raw));
  memset(raw, 0, sizeof(raw));
  if (b64 == nullptr) return nullptr;

  const gchar* store_argv[] = {
      tool,      "store",
      "--label=RelayChat Vault Master KEK",
      "service", "io.relaychat.app",
      "kind",    "vault_kek",
      nullptr,
  };
  g_autoptr(GSubprocess) proc = g_subprocess_newv(
      store_argv,
      static_cast<GSubprocessFlags>(G_SUBPROCESS_FLAGS_STDIN_PIPE |
                                    G_SUBPROCESS_FLAGS_STDOUT_SILENCE |
                                    G_SUBPROCESS_FLAGS_STDERR_SILENCE),
      nullptr);
  if (proc == nullptr ||
      !g_subprocess_communicate_utf8(proc, b64, nullptr, nullptr, nullptr,
                                     nullptr) ||
      !g_subprocess_get_successful(proc)) {
    g_free(b64);
    return nullptr;
  }
  return b64;
}

}  // namespace relaychat_linux

#endif  // RELAYCHAT_LINUX_SECURITY_HELPERS_H_
