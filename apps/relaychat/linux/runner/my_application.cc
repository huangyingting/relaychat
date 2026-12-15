#include "my_application.h"
#include "system_tray.h"

#include <fcntl.h>
#include <flutter_linux/flutter_linux.h>
#include <gio/gio.h>
#include <glib/gstdio.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>
#ifdef GDK_WINDOWING_X11
#include <gdk/gdkx.h>
#endif

#include "flutter/generated_plugin_registrant.h"

namespace {
constexpr gint64 kMaxPickedFileBytes = 20LL * 1024LL * 1024LL;
constexpr size_t kMaxFilePathLen = 4096;
static gboolean g_pick_in_progress = FALSE;
static gchar* g_initial_deep_link = nullptr;

static bool has_no_control_chars(const gchar* s) {
  if (s == nullptr) return false;
  if (!g_utf8_validate(s, -1, nullptr)) return false;
  for (const unsigned char* p = reinterpret_cast<const unsigned char*>(s);
       *p != '\0'; ++p) {
    if (*p < 0x20 || *p == 0x7F) return false;
  }
  return true;
}

static bool has_dotdot_segment(const gchar* s) {
  if (s == nullptr) return true;
  return strstr(s, "/../") != nullptr || g_str_has_suffix(s, "/..") ||
         g_strcmp0(s, "..") == 0;
}

static bool is_valid_account_key(const gchar* s) {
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

static gchar* find_bundled_icon_path() {
  g_autofree gchar* exe_path = g_file_read_link("/proc/self/exe", nullptr);
  if (exe_path == nullptr) return nullptr;
  g_autofree gchar* exe_dir = g_path_get_dirname(exe_path);
  gchar* icon_path =
      g_build_filename(exe_dir, "data", "relaychat_icon.png", nullptr);
  if (g_file_test(icon_path, G_FILE_TEST_IS_REGULAR)) {
    return icon_path;
  }
  g_free(icon_path);
  return nullptr;
}

// Stores/retrieves/clears vault PIN via Linux Secret Service (`secret-tool`
// backed by GNOME Keyring / KWallet) with zero plaintext fallback on disk.
static gboolean keyring_store_pin(const gchar* account_id, const gchar* pin) {
  g_autofree gchar* tool = g_find_program_in_path("secret-tool");
  if (tool == nullptr) return FALSE;
  const gchar* argv[] = {
      tool,       "store",    "--label=RelayChat Vault PIN",
      "service",  "io.relaychat.app",
      "account",  account_id,
      nullptr,
  };
  g_autoptr(GSubprocess) proc = g_subprocess_newv(
      argv,
      static_cast<GSubprocessFlags>(G_SUBPROCESS_FLAGS_STDIN_PIPE |
                                    G_SUBPROCESS_FLAGS_STDOUT_SILENCE |
                                    G_SUBPROCESS_FLAGS_STDERR_SILENCE),
      nullptr);
  if (proc == nullptr) return FALSE;
  if (!g_subprocess_communicate_utf8(proc, pin, nullptr, nullptr, nullptr,
                                     nullptr)) {
    return FALSE;
  }
  return g_subprocess_get_successful(proc);
}

static gchar* keyring_lookup_pin(const gchar* account_id) {
  g_autofree gchar* tool = g_find_program_in_path("secret-tool");
  if (tool == nullptr) return nullptr;
  const gchar* argv[] = {
      tool,      "lookup",
      "service", "io.relaychat.app",
      "account", account_id,
      nullptr,
  };
  g_autoptr(GSubprocess) proc = g_subprocess_newv(
      argv,
      static_cast<GSubprocessFlags>(G_SUBPROCESS_FLAGS_STDOUT_PIPE |
                                    G_SUBPROCESS_FLAGS_STDERR_SILENCE),
      nullptr);
  if (proc == nullptr) return nullptr;
  gchar* stdout_buf = nullptr;
  if (!g_subprocess_communicate_utf8(proc, nullptr, nullptr, &stdout_buf,
                                     nullptr, nullptr)) {
    g_free(stdout_buf);
    return nullptr;
  }
  if (!g_subprocess_get_successful(proc) || stdout_buf == nullptr) {
    g_free(stdout_buf);
    return nullptr;
  }
  g_strchomp(stdout_buf);
  if (strlen(stdout_buf) == 0) {
    g_free(stdout_buf);
    return nullptr;
  }
  return stdout_buf;
}

static gboolean keyring_clear_pin(const gchar* account_id) {
  g_autofree gchar* tool = g_find_program_in_path("secret-tool");
  if (tool == nullptr) return TRUE;
  const gchar* argv[] = {
      tool,      "clear",
      "service", "io.relaychat.app",
      "account", account_id,
      nullptr,
  };
  g_autoptr(GSubprocess) proc = g_subprocess_newv(
      argv,
      static_cast<GSubprocessFlags>(G_SUBPROCESS_FLAGS_STDOUT_SILENCE |
                                    G_SUBPROCESS_FLAGS_STDERR_SILENCE),
      nullptr);
  if (proc == nullptr) return FALSE;
  return g_subprocess_wait_check(proc, nullptr, nullptr);
}

// Issue #40: Store/retrieve a 32-byte hardware/OS-keyring Vault KEK via Linux
// Secret Service (`secret-tool` backed by GNOME Keyring / KWallet) so desktop
// vaults wrap `vault.key` in `KEK1` ciphertext instead of raw bytes on disk.
static gchar* keyring_get_or_create_vault_kek() {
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

  // Generate 32 CSPRNG bytes from /dev/urandom and persist into Secret Service.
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

// Dispatches a native desktop notification via `org.freedesktop.Notifications`
// over GIO GDBus (works on GNOME, KDE, XFCE, Sway without extra link deps).
static void send_dbus_notification(const gchar* title, const gchar* body) {
  g_autoptr(GDBusConnection) bus =
      g_bus_get_sync(G_BUS_TYPE_SESSION, nullptr, nullptr);
  if (bus == nullptr) return;
  g_autofree gchar* icon = find_bundled_icon_path();
  const gchar* icon_arg = icon != nullptr ? icon : "mail-unread";
  GVariantBuilder actions_b;
  g_variant_builder_init(&actions_b, G_VARIANT_TYPE("as"));
  GVariantBuilder hints_b;
  g_variant_builder_init(&hints_b, G_VARIANT_TYPE("a{sv}"));
  g_variant_builder_add(&hints_b, "{sv}", "desktop-entry",
                        g_variant_new_string(APPLICATION_ID));
  GVariant* params = g_variant_new(
      "(susssasa{sv}i)", "微联 RelayChat", static_cast<guint32>(0), icon_arg,
      title, body, &actions_b, &hints_b, static_cast<gint32>(5000));
  g_dbus_connection_call(bus, "org.freedesktop.Notifications",
                         "/org/freedesktop/Notifications",
                         "org.freedesktop.Notifications", "Notify", params,
                         nullptr, G_DBUS_CALL_FLAGS_NONE, 1500, nullptr,
                         nullptr, nullptr);
}

static void security_biometrics_method_call_cb(FlMethodChannel* channel,
                                               FlMethodCall* method_call,
                                               gpointer user_data) {
  const gchar* method = fl_method_call_get_name(method_call);
  FlValue* args = fl_method_call_get_args(method_call);
  g_autoptr(FlMethodResponse) response = nullptr;
  if (g_strcmp0(method, "setScreenPrivacy") == 0) {
    g_autoptr(FlValue) val = fl_value_new_bool(TRUE);
    response = FL_METHOD_RESPONSE(fl_method_success_response_new(val));
  } else if (g_strcmp0(method, "savePin") == 0) {
    gboolean ok = FALSE;
    if (args != nullptr && fl_value_get_type(args) == FL_VALUE_TYPE_MAP) {
      FlValue* acct_v = fl_value_lookup_string(args, "account_id");
      FlValue* pin_v = fl_value_lookup_string(args, "pin");
      if (acct_v != nullptr && pin_v != nullptr &&
          fl_value_get_type(acct_v) == FL_VALUE_TYPE_STRING &&
          fl_value_get_type(pin_v) == FL_VALUE_TYPE_STRING) {
        const gchar* acct = fl_value_get_string(acct_v);
        const gchar* pin = fl_value_get_string(pin_v);
        if (is_valid_account_key(acct) && pin != nullptr && strlen(pin) > 0 &&
            strlen(pin) <= 256) {
          ok = keyring_store_pin(acct, pin);
        }
      }
    }
    g_autoptr(FlValue) val = fl_value_new_bool(ok);
    response = FL_METHOD_RESPONSE(fl_method_success_response_new(val));
  } else if (g_strcmp0(method, "unlockPin") == 0) {
    g_autofree gchar* pin = nullptr;
    if (args != nullptr && fl_value_get_type(args) == FL_VALUE_TYPE_MAP) {
      FlValue* acct_v = fl_value_lookup_string(args, "account_id");
      if (acct_v != nullptr &&
          fl_value_get_type(acct_v) == FL_VALUE_TYPE_STRING) {
        const gchar* acct = fl_value_get_string(acct_v);
        if (is_valid_account_key(acct)) {
          pin = keyring_lookup_pin(acct);
        }
      }
    }
    g_autoptr(FlValue) val =
        pin != nullptr ? fl_value_new_string(pin) : fl_value_new_null();
    if (pin != nullptr) {
      explicit_bzero(pin, strlen(pin));
    }
    response = FL_METHOD_RESPONSE(fl_method_success_response_new(val));
  } else if (g_strcmp0(method, "clearPin") == 0) {
    gboolean ok = TRUE;
    if (args != nullptr && fl_value_get_type(args) == FL_VALUE_TYPE_MAP) {
      FlValue* acct_v = fl_value_lookup_string(args, "account_id");
      if (acct_v != nullptr &&
          fl_value_get_type(acct_v) == FL_VALUE_TYPE_STRING) {
        const gchar* acct = fl_value_get_string(acct_v);
        if (is_valid_account_key(acct)) {
          ok = keyring_clear_pin(acct);
        }
      }
    }
    g_autoptr(FlValue) val = fl_value_new_bool(ok);
    response = FL_METHOD_RESPONSE(fl_method_success_response_new(val));
  } else {
    response = FL_METHOD_RESPONSE(fl_method_not_implemented_response_new());
  }
  fl_method_call_respond(method_call, response, nullptr);
}

static void on_drag_data_received(GtkWidget* widget, GdkDragContext* context,
                                  gint x, gint y, GtkSelectionData* data,
                                  guint info, guint time, gpointer user_data) {
  FlMethodChannel* media_channel = FL_METHOD_CHANNEL(user_data);
  gboolean success = FALSE;
  gchar** uris = gtk_selection_data_get_uris(data);
  if (uris != nullptr) {
    for (gchar** p = uris; *p != nullptr; ++p) {
      g_autofree gchar* filename = g_filename_from_uri(*p, nullptr, nullptr);
      GStatBuf st{};
      if (filename != nullptr && strlen(filename) <= kMaxFilePathLen &&
          has_no_control_chars(filename) && !has_dotdot_segment(filename) &&
          g_lstat(filename, &st) == 0 && !S_ISLNK(st.st_mode) &&
          S_ISREG(st.st_mode) && g_access(filename, R_OK) == 0 &&
          st.st_size > 0 && st.st_size <= kMaxPickedFileBytes) {
        g_autoptr(FlValue) args = fl_value_new_map();
        fl_value_set_string_take(args, "path", fl_value_new_string(filename));
        fl_method_channel_invoke_method(media_channel, "fileDropped", args,
                                        nullptr, nullptr, nullptr);
        success = TRUE;
        break;
      }
    }
    g_strfreev(uris);
  }
  gtk_drag_finish(context, success, FALSE, time);
}

static void media_host_method_call_cb(FlMethodChannel* channel,
                                      FlMethodCall* method_call,
                                      gpointer user_data) {
  GtkWindow* parent_window = GTK_WINDOW(user_data);
  const gchar* method = fl_method_call_get_name(method_call);
  g_autoptr(FlMethodResponse) response = nullptr;

  if (g_strcmp0(method, "setWindowTheme") == 0) {
    FlValue* args = fl_method_call_get_args(method_call);
    gboolean prefer_dark = FALSE;
    if (args != nullptr && fl_value_get_type(args) == FL_VALUE_TYPE_MAP) {
      FlValue* dark_val = fl_value_lookup_string(args, "dark");
      if (dark_val != nullptr &&
          fl_value_get_type(dark_val) == FL_VALUE_TYPE_BOOL) {
        prefer_dark = fl_value_get_bool(dark_val);
      }
    }
    GtkSettings* settings = gtk_settings_get_default();
    if (settings != nullptr) {
      g_object_set(settings, "gtk-application-prefer-dark-theme", prefer_dark,
                   nullptr);
    }
    g_autoptr(FlValue) val = fl_value_new_bool(TRUE);
    response = FL_METHOD_RESPONSE(fl_method_success_response_new(val));
  } else if (g_strcmp0(method, "getVaultDir") == 0) {
    const gchar* data_root = g_get_user_data_dir();
    if (data_root != nullptr && strlen(data_root) > 0) {
      g_autofree gchar* vault_dir =
          g_build_filename(data_root, "relaychat", nullptr);
      GStatBuf st{};
      if (g_mkdir_with_parents(vault_dir, 0700) == 0 &&
          g_lstat(vault_dir, &st) == 0 && !S_ISLNK(st.st_mode) &&
          S_ISDIR(st.st_mode) && st.st_uid == getuid() &&
          g_chmod(vault_dir, 0700) == 0) {
        g_autoptr(FlValue) val = fl_value_new_string(vault_dir);
        response = FL_METHOD_RESPONSE(fl_method_success_response_new(val));
      } else {
        response = FL_METHOD_RESPONSE(fl_method_error_response_new(
            "io_error", "Failed to initialize 0700 Linux vault directory",
            nullptr));
      }
    } else {
      response = FL_METHOD_RESPONSE(fl_method_error_response_new(
          "io_error", "XDG user data directory unavailable", nullptr));
    }
  } else if (g_strcmp0(method, "getOrCreateVaultKek") == 0) {
    g_autofree gchar* kek = keyring_get_or_create_vault_kek();
    g_autoptr(FlValue) val =
        kek != nullptr ? fl_value_new_string(kek) : fl_value_new_null();
    response = FL_METHOD_RESPONSE(fl_method_success_response_new(val));
  } else if (g_strcmp0(method, "pickFile") == 0) {
    if (g_pick_in_progress) {
      g_autoptr(FlValue) val = fl_value_new_null();
      response = FL_METHOD_RESPONSE(fl_method_success_response_new(val));
    } else {
      g_pick_in_progress = TRUE;
      GtkFileChooserNative* dialog = gtk_file_chooser_native_new(
          "选择要加密发送的附件 (≤ 20 MiB)", parent_window,
          GTK_FILE_CHOOSER_ACTION_OPEN, "选择", "取消");
      gint res = gtk_native_dialog_run(GTK_NATIVE_DIALOG(dialog));
      if (res == GTK_RESPONSE_ACCEPT) {
        g_autofree gchar* filename =
            gtk_file_chooser_get_filename(GTK_FILE_CHOOSER(dialog));
        GStatBuf st{};
        if (filename != nullptr && strlen(filename) <= kMaxFilePathLen &&
            has_no_control_chars(filename) && !has_dotdot_segment(filename) &&
            g_lstat(filename, &st) == 0 && !S_ISLNK(st.st_mode) &&
            S_ISREG(st.st_mode) && g_access(filename, R_OK) == 0 &&
            st.st_size > 0 && st.st_size <= kMaxPickedFileBytes) {
          g_autoptr(FlValue) val = fl_value_new_string(filename);
          response = FL_METHOD_RESPONSE(fl_method_success_response_new(val));
        } else {
          g_autoptr(FlValue) val = fl_value_new_null();
          response = FL_METHOD_RESPONSE(fl_method_success_response_new(val));
        }
      } else {
        g_autoptr(FlValue) val = fl_value_new_null();
        response = FL_METHOD_RESPONSE(fl_method_success_response_new(val));
      }
      g_object_unref(dialog);
      g_pick_in_progress = FALSE;
    }
  } else if (g_strcmp0(method, "showMessageNotification") == 0) {
    FlValue* args = fl_method_call_get_args(method_call);
    const gchar* title = "微联 RelayChat";
    const gchar* body = "收到新的端到端加密消息";
    if (args != nullptr && fl_value_get_type(args) == FL_VALUE_TYPE_MAP) {
      FlValue* t = fl_value_lookup_string(args, "title");
      FlValue* b = fl_value_lookup_string(args, "body");
      if (t != nullptr && fl_value_get_type(t) == FL_VALUE_TYPE_STRING) {
        const gchar* s = fl_value_get_string(t);
        if (has_no_control_chars(s) && strlen(s) > 0 && strlen(s) <= 128) {
          title = s;
        }
      }
      if (b != nullptr && fl_value_get_type(b) == FL_VALUE_TYPE_STRING) {
        const gchar* s = fl_value_get_string(b);
        if (has_no_control_chars(s) && strlen(s) > 0 && strlen(s) <= 256) {
          body = s;
        }
      }
    }
    send_dbus_notification(title, body);
    g_autoptr(FlValue) val = fl_value_new_bool(TRUE);
    response = FL_METHOD_RESPONSE(fl_method_success_response_new(val));
  } else if (g_strcmp0(method, "setUnreadBadge") == 0 ||
             g_strcmp0(method, "updateTrayStatus") == 0) {
    FlValue* args = fl_method_call_get_args(method_call);
    gint64 count = 0;
    if (args != nullptr && fl_value_get_type(args) == FL_VALUE_TYPE_MAP) {
      const bool status = g_strcmp0(method, "updateTrayStatus") == 0;
      FlValue* c = fl_value_lookup_string(args, status ? "unread" : "count");
      if (c != nullptr && fl_value_get_type(c) == FL_VALUE_TYPE_INT) {
        count = fl_value_get_int(c);
      }
      FlValue* locked = fl_value_lookup_string(args, "locked");
      if (locked && fl_value_get_type(locked) == FL_VALUE_TYPE_BOOL &&
          fl_value_get_bool(locked)) {
        count = 0;
      }
    }
    update_unread_status(parent_window, count);
    g_autoptr(FlValue) val = fl_value_new_bool(TRUE);
    response = FL_METHOD_RESPONSE(fl_method_success_response_new(val));
  } else if (g_strcmp0(method, "getInitialDeepLink") == 0) {
    g_autoptr(FlValue) val = g_initial_deep_link != nullptr
                                 ? fl_value_new_string(g_initial_deep_link)
                                 : fl_value_new_null();
    g_clear_pointer(&g_initial_deep_link, g_free);
    response = FL_METHOD_RESPONSE(fl_method_success_response_new(val));
  } else if (g_strcmp0(method, "getOrCreateVaultKek") == 0) {
    // Hardware/OS keyring vault KEK via Linux Secret Service (`secret-tool`),
    // generating & persisting a 32-byte CSPRNG KEK when a keyring is available,
    // or returning null cleanly on headless sessions without a desktop keyring.
    g_autofree gchar* existing = keyring_lookup_pin("__vault_kek_v1__");
    if (existing != nullptr && strlen(existing) >= 32) {
      g_autoptr(FlValue) val = fl_value_new_string(existing);
      explicit_bzero(existing, strlen(existing));
      response = FL_METHOD_RESPONSE(fl_method_success_response_new(val));
    } else {
      if (existing != nullptr) {
        explicit_bzero(existing, strlen(existing));
      }
      guchar raw_kek[32];
      gboolean generated = FALSE;
      FILE* urand = fopen("/dev/urandom", "rb");
      if (urand != nullptr) {
        generated = (fread(raw_kek, 1, sizeof(raw_kek), urand) == sizeof(raw_kek));
        fclose(urand);
      }
      g_autofree gchar* fresh_b64 =
          generated ? g_base64_encode(raw_kek, sizeof(raw_kek)) : nullptr;
      explicit_bzero(raw_kek, sizeof(raw_kek));
      if (fresh_b64 != nullptr &&
          keyring_store_pin("__vault_kek_v1__", fresh_b64)) {
        g_autoptr(FlValue) val = fl_value_new_string(fresh_b64);
        explicit_bzero(fresh_b64, strlen(fresh_b64));
        response = FL_METHOD_RESPONSE(fl_method_success_response_new(val));
      } else {
        if (fresh_b64 != nullptr) {
          explicit_bzero(fresh_b64, strlen(fresh_b64));
        }
        g_autoptr(FlValue) val = fl_value_new_null();
        response = FL_METHOD_RESPONSE(fl_method_success_response_new(val));
      }
    }
  } else if (g_strcmp0(method, "exportFileToDownloads") == 0) {
    FlValue* args = fl_method_call_get_args(method_call);
    g_autofree gchar* exported_path = nullptr;
    if (args != nullptr && fl_value_get_type(args) == FL_VALUE_TYPE_MAP) {
      FlValue* p_val = fl_value_lookup_string(args, "path");
      FlValue* n_val = fl_value_lookup_string(args, "file_name");
      if (p_val != nullptr && fl_value_get_type(p_val) == FL_VALUE_TYPE_STRING) {
        const gchar* src = fl_value_get_string(p_val);
        const gchar* raw_name =
            (n_val != nullptr && fl_value_get_type(n_val) == FL_VALUE_TYPE_STRING)
                ? fl_value_get_string(n_val)
                : "relaychat_export.bin";
        GStatBuf st{};
        const gchar* dl_dir = g_get_user_special_dir(G_USER_DIRECTORY_DOWNLOAD);
        const gchar* data_root = g_get_user_data_dir();
        const gchar* override_dir = g_getenv("RELAYCHAT_DATA_DIR");
        g_autofree gchar* allowed_vault =
            (override_dir != nullptr && strlen(override_dir) > 0)
                ? g_canonicalize_filename(override_dir, nullptr)
                : (data_root != nullptr
                       ? g_build_filename(data_root, "relaychat", nullptr)
                       : nullptr);
        g_autofree gchar* canon_src =
            (src != nullptr) ? g_canonicalize_filename(src, nullptr) : nullptr;
        g_autofree gchar* vault_prefix =
            allowed_vault != nullptr ? g_strconcat(allowed_vault, "/", nullptr)
                                     : nullptr;
        if (dl_dir != nullptr && canon_src != nullptr && vault_prefix != nullptr &&
            g_str_has_prefix(canon_src, vault_prefix) &&
            strlen(canon_src) <= kMaxFilePathLen &&
            has_no_control_chars(canon_src) && !has_dotdot_segment(canon_src) &&
            g_lstat(canon_src, &st) == 0 && !S_ISLNK(st.st_mode) &&
            S_ISREG(st.st_mode) && st.st_size > 0 &&
            st.st_size <= kMaxPickedFileBytes) {
          g_autofree gchar* base = g_path_get_basename(raw_name);
          if (base != nullptr && strlen(base) > 0 && strlen(base) <= 128 &&
              has_no_control_chars(base) && !has_dotdot_segment(base) &&
              base[0] != '.') {
            g_autofree gchar* out_dir =
                g_build_filename(dl_dir, "RelayChat", nullptr);
            if (g_mkdir_with_parents(out_dir, 0755) == 0) {
              g_autofree gchar* candidate =
                  g_build_filename(out_dir, base, nullptr);
              g_autofree gchar* dst =
                  g_file_test(candidate, G_FILE_TEST_EXISTS)
                      ? g_strdup_printf("%s/%" G_GINT64_FORMAT "_%s", out_dir,
                                        g_get_real_time(), base)
                      : g_strdup(candidate);
              g_autoptr(GFile) gf_src = g_file_new_for_path(canon_src);
              g_autoptr(GFile) gf_dst = g_file_new_for_path(dst);
              if (g_file_copy(gf_src, gf_dst, G_FILE_COPY_NONE, nullptr,
                              nullptr, nullptr, nullptr)) {
                exported_path = g_strdup(dst);
              }
            }
          }
        }
      }
    }
    g_autoptr(FlValue) val = exported_path != nullptr
                                 ? fl_value_new_string(exported_path)
                                 : fl_value_new_null();
    response = FL_METHOD_RESPONSE(fl_method_success_response_new(val));
  } else if (g_strcmp0(method, "compressImage") == 0) {
    FlValue* args = fl_method_call_get_args(method_call);
    g_autofree gchar* out_path = nullptr;
    if (args != nullptr && fl_value_get_type(args) == FL_VALUE_TYPE_MAP) {
      FlValue* p_val = fl_value_lookup_string(args, "path");
      FlValue* d_val = fl_value_lookup_string(args, "max_dim");
      FlValue* q_val = fl_value_lookup_string(args, "quality");
      if (p_val != nullptr && fl_value_get_type(p_val) == FL_VALUE_TYPE_STRING) {
        const gchar* src = fl_value_get_string(p_val);
        gint max_dim = (d_val != nullptr && fl_value_get_type(d_val) == FL_VALUE_TYPE_INT)
                           ? static_cast<gint>(CLAMP(fl_value_get_int(d_val), 320, 4096))
                           : 1600;
        gint quality = (q_val != nullptr && fl_value_get_type(q_val) == FL_VALUE_TYPE_INT)
                           ? static_cast<gint>(CLAMP(fl_value_get_int(q_val), 40, 98))
                           : 82;
        GStatBuf st{};
        if (src != nullptr && strlen(src) <= kMaxFilePathLen &&
            has_no_control_chars(src) && !has_dotdot_segment(src) &&
            g_lstat(src, &st) == 0 && !S_ISLNK(st.st_mode) &&
            S_ISREG(st.st_mode) && st.st_size > 0 &&
            st.st_size <= kMaxPickedFileBytes) {
          gint orig_w = 0;
          gint orig_h = 0;
          g_autoptr(GdkPixbuf) scaled = nullptr;
          if (gdk_pixbuf_get_file_info(src, &orig_w, &orig_h) != nullptr &&
              orig_w > 0 && orig_h > 0 && orig_w <= max_dim &&
              orig_h <= max_dim) {
            scaled = gdk_pixbuf_new_from_file(src, nullptr);
          } else {
            scaled = gdk_pixbuf_new_from_file_at_scale(src, max_dim, max_dim,
                                                       TRUE, nullptr);
          }
          if (scaled != nullptr) {
            g_autoptr(GdkPixbuf) oriented =
                gdk_pixbuf_apply_embedded_orientation(scaled);
            GdkPixbuf* target = oriented != nullptr ? oriented : scaled;
            g_autofree gchar* q_str = g_strdup_printf("%d", quality);
            gchar* jpeg_buf = nullptr;
            gsize jpeg_len = 0;
            if (gdk_pixbuf_save_to_buffer(target, &jpeg_buf, &jpeg_len, "jpeg",
                                          nullptr, "quality", q_str, nullptr) &&
                jpeg_buf != nullptr && jpeg_len > 0) {
              g_autofree gchar* cache_dir =
                  g_build_filename(g_get_user_cache_dir(), "relaychat", nullptr);
              if (g_mkdir_with_parents(cache_dir, 0700) == 0) {
                g_chmod(cache_dir, 0700);
                g_autofree gchar* tmpl =
                    g_build_filename(cache_dir, "opt_XXXXXX.jpg", nullptr);
                int fd = g_mkstemp_full(tmpl, O_RDWR | O_CLOEXEC, 0600);
                if (fd >= 0) {
                  gsize written = 0;
                  bool ok = true;
                  while (written < jpeg_len) {
                    ssize_t n = write(fd, jpeg_buf + written, jpeg_len - written);
                    if (n <= 0) {
                      ok = false;
                      break;
                    }
                    written += static_cast<gsize>(n);
                  }
                  close(fd);
                  if (ok) {
                    out_path = g_strdup(tmpl);
                  } else {
                    g_unlink(tmpl);
                  }
                }
              }
            }
            g_free(jpeg_buf);
          }
        }
      }
    }
    g_autoptr(FlValue) val = out_path != nullptr ? fl_value_new_string(out_path)
                                                 : fl_value_new_null();
    response = FL_METHOD_RESPONSE(fl_method_success_response_new(val));
  } else if (g_strcmp0(method, "makeImageThumbnail") == 0) {
    FlValue* args = fl_method_call_get_args(method_call);
    g_autofree gchar* b64_out = nullptr;
    if (args != nullptr && fl_value_get_type(args) == FL_VALUE_TYPE_MAP) {
      FlValue* p_val = fl_value_lookup_string(args, "path");
      if (p_val != nullptr && fl_value_get_type(p_val) == FL_VALUE_TYPE_STRING) {
        const gchar* src = fl_value_get_string(p_val);
        GStatBuf st{};
        if (src != nullptr && strlen(src) <= kMaxFilePathLen &&
            has_no_control_chars(src) && !has_dotdot_segment(src) &&
            g_lstat(src, &st) == 0 && !S_ISLNK(st.st_mode) &&
            S_ISREG(st.st_mode) && st.st_size > 0 &&
            st.st_size <= kMaxPickedFileBytes) {
          g_autoptr(GdkPixbuf) scaled = gdk_pixbuf_new_from_file_at_scale(
              src, 64, 64, TRUE, nullptr);
          if (scaled != nullptr) {
            g_autoptr(GdkPixbuf) oriented =
                gdk_pixbuf_apply_embedded_orientation(scaled);
            GdkPixbuf* target = oriented != nullptr ? oriented : scaled;
            gchar* buf = nullptr;
            gsize buf_len = 0;
            if (gdk_pixbuf_save_to_buffer(target, &buf, &buf_len, "jpeg",
                                          nullptr, "quality", "55", nullptr) &&
                buf != nullptr && buf_len > 0 && buf_len <= 4096) {
              b64_out = g_base64_encode(reinterpret_cast<const guchar*>(buf),
                                        buf_len);
            }
            g_free(buf);
          }
        }
      }
    }
    g_autoptr(FlValue) val = b64_out != nullptr ? fl_value_new_string(b64_out)
                                                : fl_value_new_null();
    response = FL_METHOD_RESPONSE(fl_method_success_response_new(val));
  } else if (g_strcmp0(method, "getUnifiedPushEndpoint") == 0 ||
             g_strcmp0(method, "getOfflineLocation") == 0) {
    g_autoptr(FlValue) val = fl_value_new_null();
    response = FL_METHOD_RESPONSE(fl_method_success_response_new(val));
  } else if (g_strcmp0(method, "setMinimizeToTray") == 0) {
    FlValue* args = fl_method_call_get_args(method_call);
    gboolean enabled = FALSE;
    if (args != nullptr && fl_value_get_type(args) == FL_VALUE_TYPE_MAP) {
      FlValue* en = fl_value_lookup_string(args, "enabled");
      if (en != nullptr && fl_value_get_type(en) == FL_VALUE_TYPE_BOOL) {
        enabled = fl_value_get_bool(en);
      }
    }
    set_tray_enabled(parent_window, enabled);
    g_autoptr(FlValue) val = fl_value_new_bool(TRUE);
    response = FL_METHOD_RESPONSE(fl_method_success_response_new(val));
  } else if (g_strcmp0(method, "requestPermissions") == 0 ||
             g_strcmp0(method, "setAudioRoute") == 0 ||
             g_strcmp0(method, "setPlaybackSpeed") == 0 ||
             g_strcmp0(method, "seekAudio") == 0 ||
             g_strcmp0(method, "stopAudio") == 0 ||
             g_strcmp0(method, "startCallAudioStream") == 0 ||
             g_strcmp0(method, "stopCallAudioStream") == 0 ||
             g_strcmp0(method, "playCallAudioFrame") == 0 ||
             g_strcmp0(method, "registerUnifiedPush") == 0 ||
             g_strcmp0(method, "isIgnoringBatteryOptimizations") == 0 ||
             g_strcmp0(method, "requestIgnoreBatteryOptimizations") == 0 ||
             g_strcmp0(method, "setWalkieTalkiePtt") == 0 ||
             g_strcmp0(method, "startNsdDiscovery") == 0 ||
             g_strcmp0(method, "stopNsdDiscovery") == 0) {
    g_autoptr(FlValue) val = fl_value_new_bool(TRUE);
    response = FL_METHOD_RESPONSE(fl_method_success_response_new(val));
  } else {
    response = FL_METHOD_RESPONSE(fl_method_not_implemented_response_new());
  }

  fl_method_call_respond(method_call, response, nullptr);
}
}  // namespace

struct _MyApplication {
  GtkApplication parent_instance;
  char** dart_entrypoint_arguments;
  FlMethodChannel* media_channel;
  FlMethodChannel* biometrics_channel;
};

G_DEFINE_TYPE(MyApplication, my_application, GTK_TYPE_APPLICATION)

// Called when first Flutter frame received.
static void first_frame_cb(MyApplication* self, FlView* view) {
  gtk_widget_show(gtk_widget_get_toplevel(GTK_WIDGET(view)));
}

// Implements GApplication::activate.
static void my_application_activate(GApplication* application) {
  MyApplication* self = MY_APPLICATION(application);
  GtkWindow* existing =
      gtk_application_get_active_window(GTK_APPLICATION(application));
  if (existing != nullptr || self->media_channel != nullptr) {
    if (existing != nullptr) {
      gtk_window_present(existing);
    }
    return;
  }
  GtkWindow* window =
      GTK_WINDOW(gtk_application_window_new(GTK_APPLICATION(application)));

  // Use a header bar when running in GNOME as this is the common style used
  // by applications and is the setup most users will be using (e.g. Ubuntu
  // desktop).
  // If running on X and not using GNOME then just use a traditional title bar
  // in case the window manager does more exotic layout, e.g. tiling.
  // If running on Wayland assume the header bar will work (may need changing
  // if future cases occur).
  gboolean use_header_bar = TRUE;
#ifdef GDK_WINDOWING_X11
  GdkScreen* screen = gtk_window_get_screen(window);
  if (GDK_IS_X11_SCREEN(screen)) {
    const gchar* wm_name = gdk_x11_screen_get_window_manager_name(screen);
    if (g_strcmp0(wm_name, "GNOME Shell") != 0) {
      use_header_bar = FALSE;
    }
  }
#endif
  if (use_header_bar) {
    GtkHeaderBar* header_bar = GTK_HEADER_BAR(gtk_header_bar_new());
    gtk_widget_show(GTK_WIDGET(header_bar));
    gtk_header_bar_set_title(header_bar, "微联 RelayChat");
    gtk_header_bar_set_subtitle(header_bar, "私密安全 · 多平面即时通讯");
    gtk_header_bar_set_show_close_button(header_bar, TRUE);
    gtk_window_set_titlebar(window, GTK_WIDGET(header_bar));
  } else {
    gtk_window_set_title(window, "微联 RelayChat");
  }

  // Load bundled native brand window icon next to executable (`data/relaychat_icon.png`).
  g_autofree gchar* exe_path = g_file_read_link("/proc/self/exe", nullptr);
  if (exe_path != nullptr) {
    g_autofree gchar* exe_dir = g_path_get_dirname(exe_path);
    g_autofree gchar* icon_path =
        g_build_filename(exe_dir, "data", "relaychat_icon.png", nullptr);
    if (g_file_test(icon_path, G_FILE_TEST_IS_REGULAR)) {
      gtk_window_set_icon_from_file(window, icon_path, nullptr);
    }
  }

  gtk_window_set_default_size(window, 1240, 780);
  g_signal_connect(window, "delete-event", G_CALLBACK(on_window_delete_event),
                   nullptr);
  GdkGeometry min_geom{};
  min_geom.min_width = 400;
  min_geom.min_height = 560;
  gtk_window_set_geometry_hints(window, nullptr, &min_geom, GDK_HINT_MIN_SIZE);

  g_autoptr(FlDartProject) project = fl_dart_project_new();
  fl_dart_project_set_dart_entrypoint_arguments(
      project, self->dart_entrypoint_arguments);

  FlView* view = fl_view_new(project);
  GdkRGBA background_color;
  // Match RelayChat pearl canvas so first frame opens without a black flash.
  gdk_rgba_parse(&background_color, "#F2F4F7");
  fl_view_set_background_color(view, &background_color);
  gtk_widget_show(GTK_WIDGET(view));
  gtk_container_add(GTK_CONTAINER(window), GTK_WIDGET(view));

  // Show the window when Flutter renders.
  // Requires the view to be realized so we can start rendering.
  g_signal_connect_swapped(view, "first-frame", G_CALLBACK(first_frame_cb),
                           self);
  gtk_widget_realize(GTK_WIDGET(view));

  fl_register_plugins(FL_PLUGIN_REGISTRY(view));

  g_autoptr(FlStandardMethodCodec) codec = fl_standard_method_codec_new();
  FlBinaryMessenger* messenger =
      fl_engine_get_binary_messenger(fl_view_get_engine(view));
  g_clear_object(&self->media_channel);
  self->media_channel = fl_method_channel_new(
      messenger, "io.relaychat.media/host", FL_METHOD_CODEC(codec));
  fl_method_channel_set_method_call_handler(
      self->media_channel, media_host_method_call_cb, window, nullptr);
  static GtkTargetEntry drop_targets[] = {
      {const_cast<gchar*>("text/uri-list"), 0, 0},
  };
  gtk_drag_dest_set(GTK_WIDGET(view), GTK_DEST_DEFAULT_ALL, drop_targets, 1,
                    GDK_ACTION_COPY);
  g_signal_connect(GTK_WIDGET(view), "drag-data-received",
                   G_CALLBACK(on_drag_data_received), self->media_channel);
  g_clear_object(&self->biometrics_channel);
  self->biometrics_channel = fl_method_channel_new(
      messenger, "io.relaychat.security/biometrics", FL_METHOD_CODEC(codec));
  fl_method_channel_set_method_call_handler(self->biometrics_channel,
                                            security_biometrics_method_call_cb,
                                            window, nullptr);

  gtk_widget_grab_focus(GTK_WIDGET(view));
}

// Implements GApplication::command_line so clicking relaychat:// URIs while an
// instance is running forwards them to the primary window instead of spawning a
// second process against the same SQLite vault.
static gint my_application_command_line(GApplication* application,
                                        GApplicationCommandLine* cmdline) {
  MyApplication* self = MY_APPLICATION(application);
  gint argc = 0;
  gchar** argv = g_application_command_line_get_arguments(cmdline, &argc);
  g_autofree gchar* deep_link = nullptr;
  for (gint i = 1; i < argc; ++i) {
    if (g_str_has_prefix(argv[i], "relaychat://") && strlen(argv[i]) <= 4096 &&
        has_no_control_chars(argv[i])) {
      deep_link = g_strdup(argv[i]);
      break;
    }
  }
  if (self->media_channel != nullptr) {
    GtkWindow* win =
        gtk_application_get_active_window(GTK_APPLICATION(application));
    if (win != nullptr) {
      gtk_window_present(win);
    }
    if (deep_link != nullptr) {
      g_autoptr(FlValue) map = fl_value_new_map();
      fl_value_set_string_take(map, "uri", fl_value_new_string(deep_link));
      fl_method_channel_invoke_method(self->media_channel, "deepLinkReceived",
                                      map, nullptr, nullptr, nullptr);
    }
  } else {
    g_clear_pointer(&self->dart_entrypoint_arguments, g_strfreev);
    self->dart_entrypoint_arguments = argc > 1 ? g_strdupv(argv + 1) : nullptr;
    if (deep_link != nullptr) {
      g_clear_pointer(&g_initial_deep_link, g_free);
      g_initial_deep_link = g_strdup(deep_link);
    }
    g_application_activate(application);
  }
  g_strfreev(argv);
  return 0;
}

// Implements GApplication::startup.
static void my_application_startup(GApplication* application) {
  // MyApplication* self = MY_APPLICATION(object);

  // Perform any actions required at application startup.

  G_APPLICATION_CLASS(my_application_parent_class)->startup(application);
}

// Implements GApplication::shutdown.
static void my_application_shutdown(GApplication* application) {
  g_clear_pointer(&g_initial_deep_link, g_free);
  G_APPLICATION_CLASS(my_application_parent_class)->shutdown(application);
}

// Implements GObject::dispose.
static void my_application_dispose(GObject* object) {
  MyApplication* self = MY_APPLICATION(object);
  g_clear_pointer(&self->dart_entrypoint_arguments, g_strfreev);
  g_clear_object(&self->media_channel);
  g_clear_object(&self->biometrics_channel);
  G_OBJECT_CLASS(my_application_parent_class)->dispose(object);
}

static void my_application_class_init(MyApplicationClass* klass) {
  G_APPLICATION_CLASS(klass)->activate = my_application_activate;
  G_APPLICATION_CLASS(klass)->command_line = my_application_command_line;
  G_APPLICATION_CLASS(klass)->startup = my_application_startup;
  G_APPLICATION_CLASS(klass)->shutdown = my_application_shutdown;
  G_OBJECT_CLASS(klass)->dispose = my_application_dispose;
}

static void my_application_init(MyApplication* self) {}

MyApplication* my_application_new() {
  // Set the program name to the application ID, which helps various systems
  // like GTK and desktop environments map this running application to its
  // corresponding .desktop file. This ensures better integration by allowing
  // the application to be recognized beyond its binary name.
  g_set_prgname(APPLICATION_ID);

  // Use single-instance command-line forwarding whenever a session D-Bus is
  // available; fall back to NON_UNIQUE only for isolated headless test sessions.
  const bool has_session_dbus = g_getenv("DBUS_SESSION_BUS_ADDRESS") != nullptr;
  const bool isolated_vault = g_getenv("RELAYCHAT_DATA_DIR") != nullptr;
  const int app_flags =
      G_APPLICATION_HANDLES_COMMAND_LINE |
      ((has_session_dbus && !isolated_vault) ? 0 : G_APPLICATION_NON_UNIQUE);

  return MY_APPLICATION(g_object_new(my_application_get_type(),
                                     "application-id", APPLICATION_ID, "flags",
                                     static_cast<GApplicationFlags>(app_flags),
                                     nullptr));
}
