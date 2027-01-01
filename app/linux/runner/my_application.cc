#include "my_application.h"

#include <climits>
#include <cstring>
#include <dlfcn.h>
#include <string>
#include <unistd.h>

#include <flutter_linux/flutter_linux.h>

#include "flutter/generated_plugin_registrant.h"

struct _MyApplication {
  GtkApplication parent_instance;
  char** dart_entrypoint_arguments;
  GtkWindow* window;
  gboolean start_minimized;
  gboolean start_maximized;
  gchar* pending_desktop_action;
};

static GtkCssProvider* titlebar_css = nullptr;
static FlMethodChannel* window_channel = nullptr;
static GtkWindow* main_window = nullptr;
static FlView* flutter_view = nullptr;
static gboolean close_to_background = TRUE;
static gboolean force_quit = FALSE;

// --- Ayatana / AppIndicator Declarations ---
typedef void* (*FnAppIndicatorNew)(const char* id, const char* icon_name, int category);
typedef void* (*FnAppIndicatorNewWithPath)(const char* id, const char* icon_name, int category, const char* icon_theme_path);
typedef void (*FnAppIndicatorSetStatus)(void* self, int status);
typedef void (*FnAppIndicatorSetIconFull)(void* self, const char* icon_name, const char* icon_desc);
typedef void (*FnAppIndicatorSetIconThemePath)(void* self, const char* icon_theme_path);
typedef void (*FnAppIndicatorSetMenu)(void* self, GtkMenu* menu);
typedef void (*FnAppIndicatorSetTitle)(void* self, const char* title);
typedef void (*FnAppIndicatorSetSecondaryActivateTarget)(void* self, GtkWidget* menuitem);

static void* lib_appindicator = nullptr;
static FnAppIndicatorNew fn_indicator_new = nullptr;
static FnAppIndicatorNewWithPath fn_indicator_new_with_path = nullptr;
static FnAppIndicatorSetStatus fn_indicator_set_status = nullptr;
static FnAppIndicatorSetIconFull fn_indicator_set_icon_full = nullptr;
static FnAppIndicatorSetIconThemePath fn_indicator_set_icon_theme_path = nullptr;
static FnAppIndicatorSetMenu fn_indicator_set_menu = nullptr;
static FnAppIndicatorSetTitle fn_indicator_set_title = nullptr;
static FnAppIndicatorSetSecondaryActivateTarget fn_indicator_set_sec = nullptr;

static void* tray_indicator = nullptr;
static GtkStatusIcon* fallback_tray_icon = nullptr;
static GtkWidget* tray_menu = nullptr;
static gchar* tray_theme_path = nullptr;
static std::string current_tray_status = "ok";
static std::string current_tray_icon_name = "cucu-tray-ok";
static std::string current_tray_tooltip = "CucuDrive · Al día";
static guint tray_settle_timer_id = 0;

static gchar* window_state_path() {
  return g_build_filename(g_get_user_data_dir(), APPLICATION_ID, "ventana.ini",
                          nullptr);
}

static void save_window_state(GtkWindow* window) {
  if (!gtk_widget_get_visible(GTK_WIDGET(window))) return;
  GdkWindow* gdk = gtk_widget_get_window(GTK_WIDGET(window));
  if (gdk == nullptr) return;
  GdkWindowState st = gdk_window_get_state(gdk);
  if (st & GDK_WINDOW_STATE_ICONIFIED) return;
  gboolean maximized = (st & GDK_WINDOW_STATE_MAXIMIZED) != 0;
  g_autoptr(GKeyFile) kf = g_key_file_new();
  g_autofree gchar* path = window_state_path();
  g_key_file_load_from_file(kf, path, G_KEY_FILE_NONE, nullptr);
  g_key_file_set_boolean(kf, "ventana", "maximizada", maximized);
  if (!maximized) {
    gint w, h;
    gtk_window_get_size(window, &w, &h);
    g_key_file_set_integer(kf, "ventana", "ancho", w);
    g_key_file_set_integer(kf, "ventana", "alto", h);
  }
  g_autofree gchar* dir = g_path_get_dirname(path);
  g_mkdir_with_parents(dir, 0700);
  g_key_file_save_to_file(kf, path, nullptr);
}

static void queue_resize_recursive(GtkWidget* widget) {
  if (widget == nullptr) return;
  gtk_widget_queue_resize(widget);
  gtk_widget_queue_draw(widget);
  if (GTK_IS_CONTAINER(widget)) {
    GList* children = gtk_container_get_children(GTK_CONTAINER(widget));
    for (GList* it = children; it != nullptr; it = it->next) {
      queue_resize_recursive(GTK_WIDGET(it->data));
    }
    g_list_free(children);
  }
}

static gboolean refresh_flutter_surface_cb(gpointer) {
  if (main_window != nullptr &&
      gtk_widget_get_visible(GTK_WIDGET(main_window)) &&
      flutter_view != nullptr) {
    queue_resize_recursive(GTK_WIDGET(flutter_view));
    gtk_widget_queue_draw(GTK_WIDGET(main_window));
    if (window_channel != nullptr) {
      fl_method_channel_invoke_method(window_channel, "onWindowRestored", nullptr,
                                      nullptr, nullptr, nullptr);
    }
  }
  return G_SOURCE_REMOVE;
}

static gboolean window_map_event_cb(GtkWidget*, GdkEvent*, gpointer) {
  g_idle_add(refresh_flutter_surface_cb, nullptr);
  g_timeout_add(120, refresh_flutter_surface_cb, nullptr);
  return FALSE;
}

static void show_and_present_window() {
  if (main_window != nullptr) {
    gtk_widget_show(GTK_WIDGET(main_window));
    gtk_window_deiconify(main_window);
    gtk_window_present(main_window);
    if (flutter_view != nullptr) {
      gtk_widget_show(GTK_WIDGET(flutter_view));
      queue_resize_recursive(GTK_WIDGET(flutter_view));
    }
    gtk_widget_queue_draw(GTK_WIDGET(main_window));
    if (window_channel != nullptr) {
      fl_method_channel_invoke_method(window_channel, "onWindowRestored", nullptr,
                                      nullptr, nullptr, nullptr);
    }
  }
}

static gboolean delete_event_cb(GtkWidget* widget, GdkEvent*, gpointer) {
  save_window_state(GTK_WINDOW(widget));
  if (close_to_background && !force_quit) {
    // Ocultar completamente la ventana (desaparece del dock de GNOME y queda solo en la bandeja del sistema).
    // Al volver a mostrarla, window_map_event_cb recrea la subsuperficie Wayland de Flutter.
    gtk_widget_hide(widget);
    return TRUE;
  }
  // Si el usuario desactivó segundo plano o se pulsó Salir, terminar el proceso completamente.
  g_application_quit(G_APPLICATION(g_application_get_default()));
  return FALSE;
}

static void on_tray_open_clicked(GtkMenuItem*, gpointer) {
  show_and_present_window();
}

static void on_tray_sync_clicked(GtkMenuItem*, gpointer) {
  if (window_channel != nullptr) {
    fl_method_channel_invoke_method(window_channel, "onTraySyncRequested", nullptr,
                                    nullptr, nullptr, nullptr);
  }
}

static gboolean finish_tray_quit_cb(gpointer) {
  if (main_window != nullptr) {
    save_window_state(main_window);
    gtk_widget_destroy(GTK_WIDGET(main_window));
  }
  g_application_quit(G_APPLICATION(g_application_get_default()));
  return G_SOURCE_REMOVE;
}

static void on_tray_quit_clicked(GtkMenuItem*, gpointer) {
  force_quit = TRUE;
  if (window_channel != nullptr) {
    fl_method_channel_invoke_method(window_channel, "onAppWillQuit", nullptr,
                                    nullptr, nullptr, nullptr);
    g_timeout_add(150, finish_tray_quit_cb, nullptr);
    return;
  }
  finish_tray_quit_cb(nullptr);
}

#pragma GCC diagnostic push
#pragma GCC diagnostic ignored "-Wdeprecated-declarations"

static void on_status_icon_activate(GtkStatusIcon*, gpointer) {
  if (main_window != nullptr) {
    if (!gtk_widget_get_visible(GTK_WIDGET(main_window))) {
      show_and_present_window();
    } else {
      save_window_state(main_window);
      gtk_widget_hide(GTK_WIDGET(main_window));
    }
  }
}

static void on_status_icon_popup_menu(GtkStatusIcon*, guint button,
                                      guint activate_time, gpointer user_data) {
  GtkWidget* menu = GTK_WIDGET(user_data);
  gtk_menu_popup_at_pointer(GTK_MENU(menu), nullptr);
}

#pragma GCC diagnostic pop

static GtkWidget* create_tray_menu() {
  GtkWidget* menu = gtk_menu_new();

  GtkWidget* item_title = gtk_menu_item_new_with_label("CucuDrive");
  gtk_widget_set_sensitive(item_title, FALSE);
  gtk_menu_shell_append(GTK_MENU_SHELL(menu), item_title);

  GtkWidget* sep1 = gtk_separator_menu_item_new();
  gtk_menu_shell_append(GTK_MENU_SHELL(menu), sep1);

  GtkWidget* item_open = gtk_menu_item_new_with_label("Abrir CucuDrive");
  g_signal_connect(item_open, "activate", G_CALLBACK(on_tray_open_clicked), nullptr);
  gtk_menu_shell_append(GTK_MENU_SHELL(menu), item_open);

  GtkWidget* item_sync = gtk_menu_item_new_with_label("Sincronizar ahora");
  g_signal_connect(item_sync, "activate", G_CALLBACK(on_tray_sync_clicked), nullptr);
  gtk_menu_shell_append(GTK_MENU_SHELL(menu), item_sync);

  GtkWidget* sep2 = gtk_separator_menu_item_new();
  gtk_menu_shell_append(GTK_MENU_SHELL(menu), sep2);

  GtkWidget* item_quit = gtk_menu_item_new_with_label("Salir");
  g_signal_connect(item_quit, "activate", G_CALLBACK(on_tray_quit_clicked), nullptr);
  gtk_menu_shell_append(GTK_MENU_SHELL(menu), item_quit);

  gtk_widget_show_all(menu);
  return menu;
}

static gchar* find_tray_icon_file(const gchar* icon_name) {
  g_autofree gchar* png_name = g_strdup_printf("%s.png", icon_name);
  g_autofree gchar* png24_name = g_strdup_printf("%s-24.png", icon_name);
  if (tray_theme_path != nullptr) {
    gchar* p1 = g_build_filename(tray_theme_path, png_name, nullptr);
    if (g_file_test(p1, G_FILE_TEST_EXISTS)) return p1;
    g_free(p1);
    gchar* p2 = g_build_filename(tray_theme_path, png24_name, nullptr);
    if (g_file_test(p2, G_FILE_TEST_EXISTS)) return p2;
    g_free(p2);
  }
  g_autofree gchar* user_tray = g_build_filename(g_get_user_data_dir(), APPLICATION_ID, "tray", nullptr);
  gchar* p3 = g_build_filename(user_tray, png_name, nullptr);
  if (g_file_test(p3, G_FILE_TEST_EXISTS)) return p3;
  g_free(p3);

  gchar* opt_tray = g_strdup_printf("/opt/cucu-drive/data/flutter_assets/assets/tray/%s.png", icon_name);
  if (g_file_test(opt_tray, G_FILE_TEST_EXISTS)) return opt_tray;
  g_free(opt_tray);

  return nullptr;
}

static const gchar* tray_icon_for_status(const std::string& status) {
  if (status == "syncing") return "cucu-tray-syncing";
  if (status == "error") return "cucu-tray-error";
  if (status == "paused") return "cucu-tray-paused";
  return "cucu-tray-ok";
}

static gboolean tray_settle_confirm_cb(gpointer) {
  tray_settle_timer_id = 0;
  if (tray_indicator != nullptr && fn_indicator_set_icon_full != nullptr &&
      current_tray_status != "syncing") {
    // Reafirmamos el icono reposado una sola vez tras 450 ms para evitar que
    // una carga asíncrona tardía de 'cucu-tray-syncing' en ubuntu-appindicators
    // deje pegado el icono de sincronizando en la barra superior de GNOME.
    fn_indicator_set_icon_full(tray_indicator, current_tray_icon_name.c_str(),
                               current_tray_tooltip.c_str());
    if (fn_indicator_set_title != nullptr) {
      fn_indicator_set_title(tray_indicator, current_tray_tooltip.c_str());
    }
  }
  return G_SOURCE_REMOVE;
}

static void update_tray(const gchar* status, const gchar* tooltip) {
  const std::string prev_icon = current_tray_icon_name;
  if (status != nullptr && strlen(status) > 0) current_tray_status = status;
  if (tooltip != nullptr && strlen(tooltip) > 0) current_tray_tooltip = tooltip;

  const gchar* icon_name = tray_icon_for_status(current_tray_status);
  const bool icon_changed = (prev_icon != icon_name);
  current_tray_icon_name = icon_name;

  if (tray_indicator != nullptr) {
    // Solo enviamos NewIcon por D-Bus cuando cambia realmente el icono (no en cada
    // actualización de porcentaje del tooltip), evitando inundar GNOME AppIndicator.
    if (icon_changed && fn_indicator_set_icon_full != nullptr) {
      fn_indicator_set_icon_full(tray_indicator, icon_name, current_tray_tooltip.c_str());
      if (fn_indicator_set_status != nullptr) {
        fn_indicator_set_status(tray_indicator, 1 /* ACTIVE */);
      }
      if (tray_settle_timer_id != 0) {
        g_source_remove(tray_settle_timer_id);
        tray_settle_timer_id = 0;
      }
      if (prev_icon == "cucu-tray-syncing" && current_tray_status != "syncing") {
        tray_settle_timer_id = g_timeout_add(450, tray_settle_confirm_cb, nullptr);
      }
    }
    if (fn_indicator_set_title != nullptr) {
      fn_indicator_set_title(tray_indicator, current_tray_tooltip.c_str());
    }
  }

#pragma GCC diagnostic push
#pragma GCC diagnostic ignored "-Wdeprecated-declarations"
  if (fallback_tray_icon != nullptr) {
    if (icon_changed) {
      g_autofree gchar* file_path = find_tray_icon_file(icon_name);
      if (file_path != nullptr) {
        gtk_status_icon_set_from_file(fallback_tray_icon, file_path);
      } else {
        gtk_status_icon_set_from_icon_name(fallback_tray_icon, icon_name);
      }
    }
    gtk_status_icon_set_tooltip_text(fallback_tray_icon, current_tray_tooltip.c_str());
  }
#pragma GCC diagnostic pop
}

static void setup_system_tray() {
  if (tray_indicator != nullptr || fallback_tray_icon != nullptr) return;

  char exe_path[PATH_MAX];
  ssize_t len = readlink("/proc/self/exe", exe_path, sizeof(exe_path) - 1);
  if (len != -1) {
    exe_path[len] = '\0';
    g_autofree gchar* exe_dir = g_path_get_dirname(exe_path);
    gchar* cand1 = g_build_filename(exe_dir, "data", "flutter_assets", "assets", "tray", nullptr);
    if (g_file_test(cand1, G_FILE_TEST_IS_DIR)) {
      tray_theme_path = cand1;
    } else {
      g_free(cand1);
    }
  }
  if (tray_theme_path == nullptr) {
    const gchar* cand2 = "/opt/cucu-drive/data/flutter_assets/assets/tray";
    if (g_file_test(cand2, G_FILE_TEST_IS_DIR)) {
      tray_theme_path = g_strdup(cand2);
    }
  }
  if (tray_theme_path == nullptr) {
    gchar* cand3 = g_build_filename(g_get_user_data_dir(), APPLICATION_ID, "tray", nullptr);
    if (g_file_test(cand3, G_FILE_TEST_IS_DIR)) {
      tray_theme_path = cand3;
    } else {
      g_free(cand3);
    }
  }

  if (tray_theme_path != nullptr) {
    gtk_icon_theme_append_search_path(gtk_icon_theme_get_default(), tray_theme_path);
  }
  gchar* user_tray_dir = g_build_filename(g_get_user_data_dir(), APPLICATION_ID, "tray", nullptr);
  if (g_file_test(user_tray_dir, G_FILE_TEST_IS_DIR)) {
    gtk_icon_theme_append_search_path(gtk_icon_theme_get_default(), user_tray_dir);
  }
  g_free(user_tray_dir);

  lib_appindicator = dlopen("libayatana-appindicator3.so.1", RTLD_LAZY);
  if (lib_appindicator == nullptr) {
    lib_appindicator = dlopen("libappindicator3.so.1", RTLD_LAZY);
  }

  if (lib_appindicator != nullptr) {
    fn_indicator_new = (FnAppIndicatorNew)dlsym(lib_appindicator, "app_indicator_new");
    fn_indicator_new_with_path =
        (FnAppIndicatorNewWithPath)dlsym(lib_appindicator, "app_indicator_new_with_path");
    fn_indicator_set_status =
        (FnAppIndicatorSetStatus)dlsym(lib_appindicator, "app_indicator_set_status");
    fn_indicator_set_icon_full =
        (FnAppIndicatorSetIconFull)dlsym(lib_appindicator, "app_indicator_set_icon_full");
    fn_indicator_set_icon_theme_path =
        (FnAppIndicatorSetIconThemePath)dlsym(lib_appindicator, "app_indicator_set_icon_theme_path");
    fn_indicator_set_menu =
        (FnAppIndicatorSetMenu)dlsym(lib_appindicator, "app_indicator_set_menu");
    fn_indicator_set_title =
        (FnAppIndicatorSetTitle)dlsym(lib_appindicator, "app_indicator_set_title");
    fn_indicator_set_sec = (FnAppIndicatorSetSecondaryActivateTarget)dlsym(
        lib_appindicator, "app_indicator_set_secondary_activate_target");
  }

  tray_menu = create_tray_menu();

  if (fn_indicator_new != nullptr && fn_indicator_set_menu != nullptr) {
    const gchar* initial_icon = tray_icon_for_status(current_tray_status);
    current_tray_icon_name = initial_icon;
    if (fn_indicator_new_with_path != nullptr && tray_theme_path != nullptr) {
      tray_indicator =
          fn_indicator_new_with_path("cucu-drive", initial_icon, 0, tray_theme_path);
    } else {
      tray_indicator = fn_indicator_new("cucu-drive", initial_icon, 0);
    }

    if (tray_indicator != nullptr) {
      if (fn_indicator_set_icon_theme_path != nullptr && tray_theme_path != nullptr) {
        fn_indicator_set_icon_theme_path(tray_indicator, tray_theme_path);
      }
      fn_indicator_set_menu(tray_indicator, GTK_MENU(tray_menu));
      fn_indicator_set_status(tray_indicator, 1 /* ACTIVE */);
      if (fn_indicator_set_title != nullptr) {
        fn_indicator_set_title(tray_indicator, current_tray_tooltip.c_str());
      }
    }
  }

#pragma GCC diagnostic push
#pragma GCC diagnostic ignored "-Wdeprecated-declarations"
  if (tray_indicator == nullptr) {
    g_autofree gchar* icon_file = find_tray_icon_file("cucu-tray-ok");
    if (icon_file != nullptr) {
      fallback_tray_icon = gtk_status_icon_new_from_file(icon_file);
    } else {
      fallback_tray_icon = gtk_status_icon_new_from_icon_name("cucu-tray-ok");
    }
    gtk_status_icon_set_tooltip_text(fallback_tray_icon, "CucuDrive · Al día");
    gtk_status_icon_set_visible(fallback_tray_icon, TRUE);
    g_signal_connect(fallback_tray_icon, "activate", G_CALLBACK(on_status_icon_activate), nullptr);
    g_signal_connect(fallback_tray_icon, "popup-menu", G_CALLBACK(on_status_icon_popup_menu), tray_menu);
  }
#pragma GCC diagnostic pop
}

G_DEFINE_TYPE(MyApplication, my_application, GTK_TYPE_APPLICATION)

static gboolean clear_urgency(gpointer) {
  if (main_window != nullptr) gtk_window_set_urgency_hint(main_window, FALSE);
  return G_SOURCE_REMOVE;
}

static void apply_titlebar(const gchar* bg, const gchar* fg, gboolean dark) {
  g_object_set(gtk_settings_get_default(), "gtk-application-prefer-dark-theme",
               dark, nullptr);
  g_autofree gchar* css = g_strdup_printf(
      "headerbar, headerbar:backdrop, .titlebar, .titlebar:backdrop {"
      " background: %s; background-image: none; color: %s;"
      " border: none; box-shadow: none; min-height: 34px; }"
      "headerbar .title, headerbar:backdrop .title { color: %s; }"
      "headerbar button, headerbar button:backdrop { color: %s; }",
      bg, fg, fg, fg);
  gtk_css_provider_load_from_data(titlebar_css, css, -1, nullptr);
}

static void window_method_cb(FlMethodChannel* channel, FlMethodCall* call,
                             gpointer user_data) {
  const gchar* name = fl_method_call_get_name(call);
  if (strcmp(name, "setTitleBar") == 0) {
    FlValue* args = fl_method_call_get_args(call);
    FlValue* bg = fl_value_lookup_string(args, "bg");
    FlValue* fg = fl_value_lookup_string(args, "fg");
    FlValue* dark = fl_value_lookup_string(args, "dark");
    if (bg != nullptr && fg != nullptr && dark != nullptr) {
      apply_titlebar(fl_value_get_string(bg), fl_value_get_string(fg),
                     fl_value_get_bool(dark));
    }
    fl_method_call_respond_success(call, nullptr, nullptr);
  } else if (strcmp(name, "setCloseToBackground") == 0) {
    FlValue* args = fl_method_call_get_args(call);
    if (fl_value_get_type(args) == FL_VALUE_TYPE_BOOL) {
      close_to_background = fl_value_get_bool(args);
    }
    fl_method_call_respond_success(call, nullptr, nullptr);
  } else if (strcmp(name, "setTrayStatus") == 0) {
    FlValue* args = fl_method_call_get_args(call);
    const gchar* status = "ok";
    const gchar* tooltip = "CucuDrive · Al día";
    if (fl_value_get_type(args) == FL_VALUE_TYPE_MAP) {
      FlValue* st_val = fl_value_lookup_string(args, "status");
      FlValue* tt_val = fl_value_lookup_string(args, "tooltip");
      if (st_val != nullptr && fl_value_get_type(st_val) == FL_VALUE_TYPE_STRING) {
        status = fl_value_get_string(st_val);
      }
      if (tt_val != nullptr && fl_value_get_type(tt_val) == FL_VALUE_TYPE_STRING) {
        tooltip = fl_value_get_string(tt_val);
      }
    }
    update_tray(status, tooltip);
    fl_method_call_respond_success(call, nullptr, nullptr);
  } else if (strcmp(name, "quitApp") == 0) {
    force_quit = TRUE;
    if (main_window != nullptr) {
      save_window_state(main_window);
      gtk_widget_destroy(GTK_WIDGET(main_window));
    }
    g_application_quit(G_APPLICATION(g_application_get_default()));
    fl_method_call_respond_success(call, nullptr, nullptr);
  } else if (strcmp(name, "attention") == 0) {
    if (main_window != nullptr) {
      show_and_present_window();
      gtk_window_set_urgency_hint(main_window, TRUE);
      g_timeout_add_seconds(8, clear_urgency, nullptr);
    }
    fl_method_call_respond_success(call, nullptr, nullptr);
  } else if (strcmp(name, "consumePendingDesktopAction") == 0) {
    MyApplication* app = MY_APPLICATION(g_application_get_default());
    g_autoptr(FlValue) result = nullptr;
    if (app != nullptr && app->pending_desktop_action != nullptr) {
      result = fl_value_new_string(app->pending_desktop_action);
      g_clear_pointer(&app->pending_desktop_action, g_free);
    }
    fl_method_call_respond_success(call, result, nullptr);
  } else {
    fl_method_call_respond_not_implemented(call, nullptr);
  }
}

static void first_frame_cb(MyApplication* self, FlView* view) {
  GtkWidget* top = gtk_widget_get_toplevel(GTK_WIDGET(view));
  if (self->start_minimized) {
    gtk_widget_hide(top);
  } else {
    gtk_widget_show(top);
  }
}

static void my_application_activate(GApplication* application) {
  MyApplication* self = MY_APPLICATION(application);

  // Si ya estaba en segundo plano, mostrar la ventana y traerla al frente.
  if (self->window != nullptr) {
    show_and_present_window();
    return;
  }

  GtkWindow* window =
      GTK_WINDOW(gtk_application_window_new(GTK_APPLICATION(application)));
  self->window = window;
  main_window = window;
  {
    g_autoptr(GKeyFile) kf = g_key_file_new();
    g_autofree gchar* path = window_state_path();
    gint w = 1140, h = 760;
    gboolean maximized = FALSE;
    if (g_key_file_load_from_file(kf, path, G_KEY_FILE_NONE, nullptr)) {
      gint kw = g_key_file_get_integer(kf, "ventana", "ancho", nullptr);
      gint kh = g_key_file_get_integer(kf, "ventana", "alto", nullptr);
      if (kw >= 480 && kh >= 400) {
        w = kw;
        h = kh;
      }
      maximized = g_key_file_get_boolean(kf, "ventana", "maximizada", nullptr);
    }
    gtk_window_set_default_size(window, w, h);
    if ((maximized && !self->start_minimized) || self->start_maximized) {
      gtk_window_maximize(window);
    }
  }
  g_signal_connect(window, "delete-event", G_CALLBACK(delete_event_cb), nullptr);
  g_signal_connect(window, "map-event", G_CALLBACK(window_map_event_cb), nullptr);

  titlebar_css = gtk_css_provider_new();
  gtk_style_context_add_provider_for_screen(
      gdk_screen_get_default(), GTK_STYLE_PROVIDER(titlebar_css),
      GTK_STYLE_PROVIDER_PRIORITY_APPLICATION);
  apply_titlebar("#0f172a", "#e2e8f0", TRUE);
  GtkHeaderBar* header_bar = GTK_HEADER_BAR(gtk_header_bar_new());
  gtk_widget_show(GTK_WIDGET(header_bar));
  gtk_header_bar_set_title(header_bar, "CucuDrive");
  gtk_header_bar_set_show_close_button(header_bar, TRUE);
  gtk_window_set_titlebar(window, GTK_WIDGET(header_bar));

  gtk_window_set_title(window, "CucuDrive");

  g_autoptr(FlDartProject) project = fl_dart_project_new();
  fl_dart_project_set_enable_impeller(project, FALSE);
  fl_dart_project_set_dart_entrypoint_arguments(
      project, self->dart_entrypoint_arguments);

  FlView* view = fl_view_new(project);
  flutter_view = view;
  GdkRGBA background_color;
  gdk_rgba_parse(&background_color, "#0f172a");
  fl_view_set_background_color(view, &background_color);
  gtk_widget_show(GTK_WIDGET(view));
  gtk_container_add(GTK_CONTAINER(window), GTK_WIDGET(view));

  g_signal_connect_swapped(view, "first-frame", G_CALLBACK(first_frame_cb),
                           self);
  gtk_widget_realize(GTK_WIDGET(view));

  fl_register_plugins(FL_PLUGIN_REGISTRY(view));

  g_autoptr(FlStandardMethodCodec) codec = fl_standard_method_codec_new();
  window_channel = fl_method_channel_new(
      fl_engine_get_binary_messenger(fl_view_get_engine(view)), "cucu/window",
      FL_METHOD_CODEC(codec));
  fl_method_channel_set_method_call_handler(window_channel, window_method_cb,
                                            nullptr, nullptr);

  setup_system_tray();

  gtk_widget_grab_focus(GTK_WIDGET(view));
}

static void on_desktop_action(GSimpleAction*,
                              GVariant* parameter,
                              gpointer user_data) {
  if (parameter == nullptr) return;
  const gchar* spec = g_variant_get_string(parameter, nullptr);
  if (spec == nullptr || spec[0] == '\0') return;
  MyApplication* self = MY_APPLICATION(user_data);
  const gboolean needs_window = g_str_has_prefix(spec, "versions:") ||
                                g_str_has_prefix(spec, "exclude-folder:");
  if (needs_window) {
    self->start_minimized = FALSE;
  }
  if (self->window != nullptr && window_channel != nullptr) {
    if (needs_window) {
      show_and_present_window();
    }
    g_autoptr(FlValue) arg = fl_value_new_string(spec);
    fl_method_channel_invoke_method(window_channel, "onDesktopActionRequested",
                                    arg, nullptr, nullptr, nullptr);
  } else {
    g_clear_pointer(&self->pending_desktop_action, g_free);
    self->pending_desktop_action = g_strdup(spec);
    if (self->window == nullptr) {
      my_application_activate(G_APPLICATION(self));
    } else if (needs_window) {
      show_and_present_window();
    }
  }
}

static gboolean my_application_local_command_line(GApplication* application,
                                                  gchar*** arguments,
                                                  int* exit_status) {
  MyApplication* self = MY_APPLICATION(application);
  self->dart_entrypoint_arguments = g_strdupv(*arguments + 1);
  g_autofree gchar* desktop_action = nullptr;

  auto parse_flag_value = [](gchar**& a, const gchar* flag, const gchar* prefix) -> gchar* {
    if (g_strcmp0(*a, flag) == 0 && *(a + 1) != nullptr) {
      a++;
      return g_strdup(*a);
    }
    if (g_str_has_prefix(*a, prefix)) {
      return g_strdup(*a + strlen(prefix));
    }
    return nullptr;
  };

  for (gchar** a = *arguments + 1; *a != nullptr; a++) {
    if (g_strcmp0(*a, "--minimized") == 0) {
      self->start_minimized = TRUE;
    } else if (g_strcmp0(*a, "--maximized") == 0) {
      self->start_maximized = TRUE;
    } else if (g_strcmp0(*a, "--sync-now") == 0) {
      g_free(desktop_action);
      desktop_action = g_strdup("sync-now:");
    } else {
      g_autofree gchar* val = nullptr;
      if ((val = parse_flag_value(a, "--versions", "--versions=")) != nullptr) {
        g_free(desktop_action);
        desktop_action = g_strdup_printf("versions:%s", val);
      } else if ((val = parse_flag_value(a, "--open-web", "--open-web=")) != nullptr) {
        g_free(desktop_action);
        desktop_action = g_strdup_printf("open-web:%s", val);
      } else if ((val = parse_flag_value(a, "--copy-link", "--copy-link=")) != nullptr) {
        g_free(desktop_action);
        desktop_action = g_strdup_printf("copy-link:%s", val);
      } else if ((val = parse_flag_value(a, "--exclude-folder", "--exclude-folder=")) != nullptr) {
        g_free(desktop_action);
        desktop_action = g_strdup_printf("exclude-folder:%s", val);
      }
    }
  }

  g_autoptr(GError) error = nullptr;
  if (!g_application_register(application, nullptr, &error)) {
    g_warning("Failed to register: %s", error->message);
    *exit_status = 1;
    return TRUE;
  }

  if (desktop_action != nullptr && desktop_action[0] != '\0') {
    g_action_group_activate_action(G_ACTION_GROUP(application),
                                   "desktop-action",
                                   g_variant_new_string(desktop_action));
  } else {
    g_application_activate(application);
  }
  *exit_status = 0;

  return TRUE;
}

static void my_application_startup(GApplication* application) {
  G_APPLICATION_CLASS(my_application_parent_class)->startup(application);
  GSimpleAction* desktop_action =
      g_simple_action_new("desktop-action", G_VARIANT_TYPE_STRING);
  g_signal_connect(desktop_action, "activate",
                   G_CALLBACK(on_desktop_action), application);
  g_action_map_add_action(G_ACTION_MAP(application),
                          G_ACTION(desktop_action));
  g_object_unref(desktop_action);
  // Mantener vivo el proceso de la aplicación en segundo plano aunque se oculte la ventana principal
  g_application_hold(application);
}

static void my_application_shutdown(GApplication* application) {
  G_APPLICATION_CLASS(my_application_parent_class)->shutdown(application);
}

static void my_application_dispose(GObject* object) {
  MyApplication* self = MY_APPLICATION(object);
  g_clear_pointer(&self->dart_entrypoint_arguments, g_strfreev);
  g_clear_pointer(&self->pending_desktop_action, g_free);
  flutter_view = nullptr;
  main_window = nullptr;
  G_OBJECT_CLASS(my_application_parent_class)->dispose(object);
}

static void my_application_class_init(MyApplicationClass* klass) {
  G_APPLICATION_CLASS(klass)->activate = my_application_activate;
  G_APPLICATION_CLASS(klass)->local_command_line =
      my_application_local_command_line;
  G_APPLICATION_CLASS(klass)->startup = my_application_startup;
  G_APPLICATION_CLASS(klass)->shutdown = my_application_shutdown;
  G_OBJECT_CLASS(klass)->dispose = my_application_dispose;
}

static void my_application_init(MyApplication* self) {}

MyApplication* my_application_new() {
  g_set_prgname(APPLICATION_ID);

  return MY_APPLICATION(g_object_new(my_application_get_type(),
                                     "application-id", APPLICATION_ID, "flags",
                                     G_APPLICATION_DEFAULT_FLAGS, nullptr));
}
