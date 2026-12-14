// Run on an isolated X11 display without a tray manager:
// clang++ -std=c++14 test/system_tray_test.cc $(pkg-config --cflags --libs gtk+-3.0) -o tray_test
// xvfb-run -a ./tray_test
#include <gtk/gtkx.h>
#include <unistd.h>

#include "../runner/system_tray.cc"

G_GNUC_BEGIN_IGNORE_DEPRECATIONS
static void wait_for_panel(GtkStatusIcon* icon, gboolean embedded) {
  gint64 deadline = g_get_monotonic_time() + 2 * G_TIME_SPAN_SECOND;
  while (gtk_status_icon_is_embedded(icon) != embedded &&
         g_get_monotonic_time() < deadline) {
    g_main_context_iteration(nullptr, FALSE);
    g_usleep(1000);
  }
  g_assert_cmpint(gtk_status_icon_is_embedded(icon), ==, embedded);
}

static gboolean close_panel(GIOChannel*, GIOCondition, gpointer panel) {
  gtk_widget_destroy(GTK_WIDGET(panel));
  gtk_main_quit();
  return G_SOURCE_REMOVE;
}

int main(int argc, char** argv) {
  gtk_init(&argc, &argv);
  if (argc == 2) {
    auto* panel = gtk_window_new(GTK_WINDOW_TOPLEVEL);
    auto* socket = gtk_socket_new();
    gtk_container_add(GTK_CONTAINER(panel), socket);
    gtk_widget_show_all(panel);
    gtk_socket_add_id(GTK_SOCKET(socket), g_ascii_strtoull(argv[1], nullptr, 10));
    g_autoptr(GIOChannel) input = g_io_channel_unix_new(STDIN_FILENO);
    g_io_add_watch(input, G_IO_HUP, close_panel, panel);
    gtk_main();
    return 0;
  }
  auto* widget = gtk_window_new(GTK_WINDOW_TOPLEVEL);
  auto* window = GTK_WINDOW(widget);
  gtk_widget_show(widget);
  g_assert_false(on_window_delete_event(widget, nullptr, nullptr));
  update_unread_status(window, 7);
  set_tray_enabled(window, true);
  auto* tray = get_tray(window);
  g_assert_nonnull(tray->icon);
  g_autofree gchar* tooltip = gtk_status_icon_get_tooltip_text(tray->icon);
  g_assert_nonnull(strstr(tooltip, "(7)"));
  update_unread_status(window, 0);
  g_autofree gchar* cleared = gtk_status_icon_get_tooltip_text(tray->icon);
  g_assert_null(strstr(cleared, "(7)"));
  g_assert_true(on_window_delete_event(widget, nullptr, nullptr));
  g_assert_true(gtk_widget_get_visible(widget));

  // A GtkSocket acts as an XEmbed panel without requiring a desktop shell.
  g_autofree gchar* id =
      g_strdup_printf("%u", gtk_status_icon_get_x11_window_id(tray->icon));
  g_autoptr(GSubprocess) panel =
      g_subprocess_new(G_SUBPROCESS_FLAGS_STDIN_PIPE, nullptr, argv[0], id, nullptr);
  wait_for_panel(tray->icon, TRUE);
  g_assert_true(on_window_delete_event(widget, nullptr, nullptr));
  g_assert_false(gtk_widget_get_visible(widget));
  g_signal_emit_by_name(tray->icon, "activate");
  g_assert_true(gtk_widget_get_visible(widget));
  on_window_delete_event(widget, nullptr, nullptr);
  g_output_stream_close(g_subprocess_get_stdin_pipe(panel), nullptr, nullptr);
  wait_for_panel(tray->icon, FALSE);
  g_assert_true(g_subprocess_wait_check(panel, nullptr, nullptr));
  g_assert_true(gtk_widget_get_visible(widget));
  set_tray_enabled(window, false);
  g_assert_false(on_window_delete_event(widget, nullptr, nullptr));
  set_tray_enabled(window, true);
  g_autoptr(GList) items =
      gtk_container_get_children(GTK_CONTAINER(get_tray(window)->menu));
  g_object_add_weak_pointer(G_OBJECT(widget), reinterpret_cast<void**>(&widget));
  gtk_menu_item_activate(GTK_MENU_ITEM(g_list_last(items)->data));
  g_assert_null(widget);
}
G_GNUC_END_IGNORE_DEPRECATIONS
