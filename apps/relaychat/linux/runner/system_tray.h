#ifndef RELAYCHAT_SYSTEM_TRAY_H_
#define RELAYCHAT_SYSTEM_TRAY_H_

#include <gtk/gtk.h>

void set_tray_enabled(GtkWindow* window, bool enabled);
void update_unread_status(GtkWindow* window, gint64 unread);
gboolean on_window_delete_event(GtkWidget* widget, GdkEvent*, gpointer);

#endif  // RELAYCHAT_SYSTEM_TRAY_H_
