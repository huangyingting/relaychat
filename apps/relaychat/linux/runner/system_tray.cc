#include "system_tray.h"

#ifdef GDK_WINDOWING_X11
#include <gdk/gdkx.h>
#endif

// GTK 3's XEmbed API is deprecated but needs no external indicator service.
// Only hide when a panel has actually embedded our icon.
G_GNUC_BEGIN_IGNORE_DEPRECATIONS
namespace {
constexpr char kTrayKey[] = "relaychat-tray";

struct Tray {
  GtkStatusIcon* icon = nullptr;
  GtkWidget* menu = nullptr;
};

Tray* get_tray(GtkWindow* window) {
  return static_cast<Tray*>(g_object_get_data(G_OBJECT(window), kTrayKey));
}

void restore(GtkWindow* window) {
  gtk_window_deiconify(window);
  gtk_window_present(window);
}

#ifdef GDK_WINDOWING_X11
void on_embedded_changed(GtkStatusIcon* icon, GParamSpec*, GtkWindow* window) {
  if (!gtk_status_icon_is_embedded(icon) &&
      !gtk_widget_get_visible(GTK_WIDGET(window))) {
    restore(window);
  }
}

void popup_menu(GtkStatusIcon* icon, guint button, guint time, GtkMenu* menu) {
  gtk_menu_popup(menu, nullptr, nullptr, gtk_status_icon_position_menu, icon,
                 button, time);
}
#endif

void refresh_icon(GtkWindow* window, GtkStatusIcon* icon) {
  const bool unread = gtk_window_get_urgency_hint(window);
  GdkPixbuf* image = gtk_window_get_icon(window);
  if (unread || !image) {
    gtk_status_icon_set_from_icon_name(icon, unread ? "mail-unread" : "mail-read");
  } else {
    gtk_status_icon_set_from_pixbuf(icon, image);
  }
  const gchar* title = gtk_window_get_title(window);
  gtk_status_icon_set_tooltip_text(icon, title ? title : "RelayChat");
}

void destroy_tray(gpointer data) {
  auto* tray = static_cast<Tray*>(data);
  if (tray->icon != nullptr) {
    gtk_status_icon_set_visible(tray->icon, FALSE);
    g_object_unref(tray->icon);
    gtk_widget_destroy(tray->menu);
    g_object_unref(tray->menu);
  }
  delete tray;
}
}  // namespace

void set_tray_enabled(GtkWindow* window, bool enabled) {
  if (enabled == (get_tray(window) != nullptr)) return;
  if (!enabled) {
    if (!gtk_widget_get_visible(GTK_WIDGET(window))) restore(window);
    g_object_set_data(G_OBJECT(window), kTrayKey, nullptr);
    return;
  }

  auto* tray = new Tray;
  g_object_set_data_full(G_OBJECT(window), kTrayKey, tray, destroy_tray);
#ifdef GDK_WINDOWING_X11
  if (!GDK_IS_X11_DISPLAY(gtk_widget_get_display(GTK_WIDGET(window)))) return;
  tray->icon = gtk_status_icon_new();
  gtk_status_icon_set_title(tray->icon, "RelayChat");
  refresh_icon(window, tray->icon);
  tray->menu = gtk_menu_new();
  g_object_ref_sink(tray->menu);
  GtkWidget* show = gtk_menu_item_new_with_label("Show RelayChat");
  GtkWidget* quit = gtk_menu_item_new_with_label("Quit RelayChat");
  gtk_menu_shell_append(GTK_MENU_SHELL(tray->menu), show);
  gtk_menu_shell_append(GTK_MENU_SHELL(tray->menu), quit);
  gtk_widget_show_all(tray->menu);
  g_signal_connect_object(show, "activate", G_CALLBACK(restore), window,
                          G_CONNECT_SWAPPED);
  // Destroy directly: gtk_window_close would re-enter the close-to-tray path.
  g_signal_connect_object(quit, "activate", G_CALLBACK(gtk_widget_destroy),
                          window, G_CONNECT_SWAPPED);
  g_signal_connect_object(tray->icon, "activate", G_CALLBACK(restore), window,
                          G_CONNECT_SWAPPED);
  g_signal_connect_object(tray->icon, "popup-menu", G_CALLBACK(popup_menu),
                          tray->menu, GConnectFlags(0));
  g_signal_connect_object(tray->icon, "notify::embedded",
                          G_CALLBACK(on_embedded_changed), window,
                          GConnectFlags(0));
  gtk_status_icon_set_visible(tray->icon, TRUE);
#endif
}

void update_unread_status(GtkWindow* window, gint64 unread) {
  g_autofree gchar* title =
      unread > 0 ? g_strdup_printf("微联 RelayChat (%" G_GINT64_FORMAT ")", unread)
                 : g_strdup("微联 RelayChat");
  gtk_window_set_title(window, title);
  GtkWidget* titlebar = gtk_window_get_titlebar(window);
  if (GTK_IS_HEADER_BAR(titlebar)) {
    gtk_header_bar_set_title(GTK_HEADER_BAR(titlebar), title);
  }
  gtk_window_set_urgency_hint(window, unread > 0);
  Tray* tray = get_tray(window);
  if (tray && tray->icon) refresh_icon(window, tray->icon);
}

gboolean on_window_delete_event(GtkWidget* widget, GdkEvent*, gpointer) {
  auto* window = GTK_WINDOW(widget);
  Tray* tray = get_tray(window);
  if (!tray) return FALSE;
  if (tray->icon && gtk_status_icon_is_embedded(tray->icon)) {
    gtk_widget_hide(widget);
  } else {
    gtk_window_iconify(window);
  }
  return TRUE;
}
G_GNUC_END_IGNORE_DEPRECATIONS
