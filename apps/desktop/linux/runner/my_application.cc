#include "my_application.h"

#include <flutter_linux/flutter_linux.h>
#ifdef GDK_WINDOWING_X11
#include <gdk/gdkx.h>
#endif

#include <cstring>
#include <map>
#include <memory>

#include "../../native/window_geometry.h"
#include "flutter/generated_plugin_registrant.h"
#include "background.h"
#include "preview_texture.h"

struct _MyApplication {
  GtkApplication parent_instance;
  char** dart_entrypoint_arguments;
};

G_DEFINE_TYPE(MyApplication, my_application, GTK_TYPE_APPLICATION)

namespace {
using nexdesk::WindowBounds;
using nexdesk::WindowRole;

struct WindowState {
  nexdesk::WindowSpec spec;
  WindowBounds normal;
  int native_title_height;
  GtkWindow* window;  // Owns this state.
  guint pending_configure = 0;
};

gchar* bounds_path() {
  return g_build_filename(g_get_user_config_dir(), "nexdesk", "window-bounds.ini", nullptr);
}

// X11 can deliver configure before the corresponding window-state event.
// Coalesce the geometry changes and check the final state at idle.
gboolean remember_normal(gpointer data) {
  auto* state = static_cast<WindowState*>(data);
  state->pending_configure = 0;
  auto* window = state->window;
  auto* native = gtk_widget_get_window(GTK_WIDGET(window));
  if (!native || state->normal.maximized || (gdk_window_get_state(native) &
      (GDK_WINDOW_STATE_MAXIMIZED | GDK_WINDOW_STATE_FULLSCREEN | GDK_WINDOW_STATE_ICONIFIED))) {
    return G_SOURCE_REMOVE;
  }
  auto& normal = state->normal;
  gtk_window_get_position(window, &normal.x, &normal.y);
  gtk_window_get_size(window, &normal.width, &normal.height);
  normal.height += state->native_title_height;
  return G_SOURCE_REMOVE;
}

gboolean queue_configure(GtkWindow*, GdkEventConfigure*, gpointer data) {
  auto* state = static_cast<WindowState*>(data);
  if (!state->pending_configure) {
    state->pending_configure = g_idle_add(remember_normal, state);
  }
  return FALSE;
}

gboolean remember_state(GtkWindow* window, GdkEventWindowState* event, gpointer data) {
  auto* state = static_cast<WindowState*>(data);
  if (!(event->changed_mask & GDK_WINDOW_STATE_MAXIMIZED) ||
      (event->new_window_state & GDK_WINDOW_STATE_FULLSCREEN)) return FALSE;
  const bool maximized = event->new_window_state & GDK_WINDOW_STATE_MAXIMIZED;
  if (maximized && !state->spec.allow_maximize) gtk_window_unmaximize(window);
  state->normal.maximized = state->spec.allow_maximize && maximized;
  return FALSE;
}

void save_bounds(GtkWidget*, gpointer data) {
  auto& state = *static_cast<WindowState*>(data);
  if (state.pending_configure) {
    g_source_remove(state.pending_configure);
    state.pending_configure = 0;
  }
  const auto& rect = state.normal;
  if (rect.width <= 0 || rect.height <= 0) return;
  g_autofree gchar* path = bounds_path();
  g_autofree gchar* directory = g_path_get_dirname(path);
  if (g_mkdir_with_parents(directory, 0700) != 0) return;
  g_autoptr(GKeyFile) file = g_key_file_new();
  g_key_file_load_from_file(file, path, G_KEY_FILE_KEEP_COMMENTS, nullptr);
  gint values[] = {rect.x, rect.y, rect.width, rect.height};
  g_key_file_set_integer_list(file, state.spec.name, "normal", values, G_N_ELEMENTS(values));
  if (state.spec.allow_maximize) {
    g_key_file_set_boolean(file, state.spec.name, "maximized", rect.maximized);
  }
  g_key_file_save_to_file(file, path, nullptr);
}

void configure_bounds(GtkWindow* window, WindowRole role, GtkWindow* home) {
  const auto spec = nexdesk::SpecFor(role);
  auto* display = gtk_widget_get_display(GTK_WIDGET(window));
  const int monitor_count = display ? gdk_display_get_n_monitors(display) : 0;
  auto* monitor = monitor_count ? gdk_display_get_primary_monitor(display) : nullptr;
  if (!monitor && monitor_count) monitor = gdk_display_get_monitor(display, 0);
  g_autofree gchar* path = bounds_path();
  g_autoptr(GKeyFile) file = g_key_file_new();
  g_key_file_load_from_file(file, path, G_KEY_FILE_NONE, nullptr);
  gsize count = 0;
  g_autofree gint* saved = g_key_file_get_integer_list(file, spec.name, "normal", &count, nullptr);
  WindowBounds previous{};
  if (saved && count == 4 && saved[2] > 0 && saved[3] > 0) {
    // get_monitor_at_point returns the nearest monitor even after unplugging.
    // Check for actual overlap before reusing a saved position.
    gint64 largest = 0;
    for (int i = 0; i < monitor_count; ++i) {
      auto* candidate = gdk_display_get_monitor(display, i);
      if (!candidate) continue;
      GdkRectangle area{};
      gdk_monitor_get_workarea(candidate, &area);
      const auto w = std::min<gint64>(gint64(saved[0]) + saved[2], area.x + area.width) -
                     std::max(area.x, saved[0]);
      const auto h = std::min<gint64>(gint64(saved[1]) + saved[3], area.y + area.height) -
                     std::max(area.y, saved[1]);
      if (w <= 0 || h <= 0 || w * h <= largest) continue;
      largest = w * h;
      monitor = candidate;
      previous = {saved[0] - area.x, saved[1] - area.y, saved[2], saved[3],
                  g_key_file_get_boolean(file, spec.name, "maximized", nullptr) != FALSE};
    }
  } else if (home && monitor_count) {
    auto* parent = gtk_widget_get_window(GTK_WIDGET(home));
    if (parent) {
      auto* current = gdk_display_get_monitor_at_window(display, parent);
      if (current) monitor = current;
    }
  }
  WindowBounds rect{0, 0, spec.width, spec.height, false};
  auto effective = spec;
  if (monitor) {
    GdkRectangle work{};
    gdk_monitor_get_workarea(monitor, &work);
    rect = nexdesk::InitialBounds(role, work.width, work.height, &previous);
    rect.x += work.x;
    rect.y += work.y;
    effective = nexdesk::LimitsFor(role, work.width, work.height);
  }
  // Standalone uses a native title bar instead of Flutter's deck strip.
  // GTK size APIs exclude decorations. Keep the same logical budget on disk.
  const int title = role == WindowRole::SessionDeck ? nexdesk::kSessionTitleHeight : 0;
  GdkGeometry limits{};
  limits.min_width = effective.min_width;
  limits.min_height = std::max(1, effective.min_height - title);
  limits.max_width = spec.max_width;
  limits.max_height = spec.max_height;
  auto hints = GDK_HINT_MIN_SIZE;
  if (spec.max_width) hints = static_cast<GdkWindowHints>(hints | GDK_HINT_MAX_SIZE);
  gtk_window_set_geometry_hints(window, nullptr, &limits, hints);
  gtk_window_set_default_size(window, rect.width, std::max(1, rect.height - title));
  if (monitor) gtk_window_move(window, rect.x, rect.y);
  else gtk_window_set_position(window, GTK_WIN_POS_CENTER);
  if (rect.maximized) gtk_window_maximize(window);
  auto* state = new WindowState{spec, rect, title, window};
  g_object_set_data_full(G_OBJECT(window), "nexdesk-bounds", state,
                         [](gpointer data) { delete static_cast<WindowState*>(data); });
  g_signal_connect(window, "configure-event", G_CALLBACK(queue_configure), state);
  g_signal_connect(window, "window-state-event", G_CALLBACK(remember_state), state);
  g_signal_connect(window, "destroy", G_CALLBACK(save_bounds), state);
  if (!spec.allow_maximize) {
    g_signal_connect(window, "realize", G_CALLBACK(+[](GtkWidget* widget, gpointer) {
      gdk_window_set_functions(gtk_widget_get_window(widget), static_cast<GdkWMFunction>(
          GDK_FUNC_RESIZE | GDK_FUNC_MOVE | GDK_FUNC_MINIMIZE | GDK_FUNC_CLOSE));
    }), nullptr);
  }
}
}  // namespace

// Called when first Flutter frame received.
static void first_frame_cb(FlView* view, gpointer) {
  auto* window = GTK_WINDOW(gtk_widget_get_toplevel(GTK_WIDGET(view)));
  gtk_window_present(window);
}

static GtkWindow* create_window(GtkApplication* application, const gchar* title,
                                WindowRole role, GtkWindow* home = nullptr) {
  auto* window = GTK_WINDOW(gtk_application_window_new(application));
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
    gtk_header_bar_set_title(header_bar, title);
    gtk_header_bar_set_show_close_button(header_bar, TRUE);
    if (!nexdesk::SpecFor(role).allow_maximize) {
      gtk_header_bar_set_decoration_layout(header_bar, "menu:minimize,close");
    }
    gtk_window_set_titlebar(window, GTK_WIDGET(header_bar));
  }
  gtk_window_set_title(window, title);
  configure_bounds(window, role, home);
  return window;
}

static FlView* install_view(GtkWindow* window, char** arguments) {
  g_autoptr(FlDartProject) project = fl_dart_project_new();
  fl_dart_project_set_dart_entrypoint_arguments(project, arguments);

  FlView* view = fl_view_new(project);
  GdkRGBA background_color;
  // Background defaults to black, override it here if necessary, e.g. #00000000
  // for transparent.
  gdk_rgba_parse(&background_color, "#000000");
  fl_view_set_background_color(view, &background_color);
  gtk_widget_show(GTK_WIDGET(view));
  gtk_container_add(GTK_CONTAINER(window), GTK_WIDGET(view));

  // Show the window when Flutter renders.
  // Requires the view to be realized so we can start rendering.
  g_signal_connect(view, "first-frame", G_CALLBACK(first_frame_cb), nullptr);
  gtk_widget_realize(GTK_WIDGET(view));

  fl_register_plugins(FL_PLUGIN_REGISTRY(view));
  nexdesk_register_texture_bridge(view);
  gtk_widget_grab_focus(GTK_WIDGET(view));
  return view;
}

namespace {

FlMethodChannel* session_channel(FlView* view) {
  g_autoptr(FlStandardMethodCodec) codec = fl_standard_method_codec_new();
  return fl_method_channel_new(
      fl_engine_get_binary_messenger(fl_view_get_engine(view)),
      "dev.nexdesk/session_window", FL_METHOD_CODEC(codec));
}

gint64 session_id(FlValue* value) {
  return value && fl_value_get_type(value) == FL_VALUE_TYPE_INT
             ? fl_value_get_int(value)
             : 0;
}

const gchar* bounded_string(FlValue* value, size_t limit) {
  if (!value || fl_value_get_type(value) != FL_VALUE_TYPE_STRING) return nullptr;
  const gchar* text = fl_value_get_string(value);
  return text[0] && std::strlen(text) <= limit ? text : nullptr;
}

void respond(FlMethodCall* call, bool success) {
  g_autoptr(FlValue) value = fl_value_new_bool(success);
  fl_method_call_respond_success(call, value, nullptr);
}

class SessionWindows {
 public:
  SessionWindows(FlView* view, GtkWindow* home)
      : home_(home), channel_(session_channel(view)) {
    fl_method_channel_set_method_call_handler(channel_, Handle, this, nullptr);
    g_signal_connect(home, "delete-event", G_CALLBACK(CloseHome), this);
  }

  ~SessionWindows() {
    closing_ = true;
    while (!windows_.empty()) {
      gtk_widget_destroy(GTK_WIDGET(windows_.begin()->second));
    }
    fl_method_channel_set_method_call_handler(channel_, nullptr, nullptr, nullptr);
    g_object_unref(channel_);
  }

 private:
  struct Child {
    SessionWindows* owner;
    gint64 id;
    FlMethodChannel* channel;
    bool docking = false;
    bool docked = false;
    guint64 dock_request = 0;
    bool ready = false;
  };

  static void SendSetting(Child* child, const char* name, FlValue* value) {
    if (!child->ready || !value) return;
    fl_method_channel_invoke_method(child->channel, name, value, nullptr, nullptr, nullptr);
  }

  bool UpdateSetting(const char* name, FlValue* settings) {
    const bool ime = g_strcmp0(name, "imeSettings") == 0;
    const auto type = ime ? FL_VALUE_TYPE_MAP : FL_VALUE_TYPE_BOOL;
    if (!settings || fl_value_get_type(settings) != type) return false;
    // Method call arguments are borrowed. Keep only the latest settings for
    // windows still loading their Dart handler and windows opened later.
    auto& cached = ime ? ime_settings_ : save_passwords_;
    cached.reset(fl_value_ref(settings));
    for (const auto& entry : windows_) {
      auto* child = static_cast<Child*>(
          g_object_get_data(G_OBJECT(entry.second), "nexdesk-session-child"));
      SendSetting(child, name, settings);
    }
    return true;
  }

  bool Open(FlValue* args) {
    if (!args || fl_value_get_type(args) != FL_VALUE_TYPE_MAP) return false;
    const auto id = session_id(fl_value_lookup_string(args, "id"));
    const auto* title = bounded_string(fl_value_lookup_string(args, "title"), 1024);
    const auto* launch = bounded_string(fl_value_lookup_string(args, "launch"), 16384);
    if (id <= 0 || !title || !launch || windows_.count(id)) return false;

    auto* window = create_window(gtk_window_get_application(home_), title,
                                 WindowRole::SessionDeck, home_);
    gchar kind[] = "--nexdesk-session-window";
    g_autofree gchar* descriptor = g_strdup(launch);
    gchar* arguments[] = {kind, descriptor, nullptr};
    auto* view = install_view(window, arguments);
    auto* child = new Child{this, id, session_channel(view)};
    g_object_set_data_full(G_OBJECT(window), "nexdesk-session-child", child, [](gpointer data) {
      auto* child = static_cast<Child*>(data);
      g_object_unref(child->channel);
      delete child;
    });
    g_signal_connect(window, "delete-event", G_CALLBACK(RequestClose), child);
    g_signal_connect(window, "destroy", G_CALLBACK(ChildClosed), child);
    fl_method_channel_set_method_call_handler(child->channel, HandleChild, window, nullptr);
    windows_.emplace(id, window);
    return true;
  }

  bool Focus(gint64 id, bool request_close) {
    const auto window = windows_.find(id);
    if (window == windows_.end()) return false;
    gtk_window_present(window->second);
    if (request_close) gtk_window_close(window->second);
    return true;
  }

  static void Forward(FlMethodChannel* channel, FlMethodCall* call, FlValue* arguments) {
    fl_method_channel_invoke_method(channel, fl_method_call_get_name(call), arguments,
        nullptr, [](GObject* source, GAsyncResult* result, gpointer original) {
          g_autoptr(FlMethodResponse) response = fl_method_channel_invoke_method_finish(
              FL_METHOD_CHANNEL(source), result, nullptr);
          if (response) fl_method_call_respond(FL_METHOD_CALL(original), response, nullptr);
          else fl_method_call_respond_error(FL_METHOD_CALL(original), "unavailable", nullptr, nullptr, nullptr);
          g_object_unref(original);
        }, g_object_ref(call));
  }

  static void Handle(FlMethodChannel*, FlMethodCall* call, gpointer data) {
    auto* self = static_cast<SessionWindows*>(data);
    const auto* name = fl_method_call_get_name(call);
    auto* args = fl_method_call_get_args(call);
    if (g_strcmp0(name, "open") == 0) {
      respond(call, self->Open(args));
    } else if (g_strcmp0(name, "connectionPrompt") == 0) {
      if (!args || fl_value_get_type(args) != FL_VALUE_TYPE_LIST ||
          fl_value_get_length(args) != 3 || self->closing_) {
        respond(call, false);
        return;
      }
      const auto tab = session_id(fl_value_get_list_value(args, 0));
      auto* files = fl_value_get_list_value(args, 1);
      // Linux only has standalone remote sessions. Never route file or
      // wall prompts to a remote window with a matching numeric handle.
      if (tab <= 0 || fl_value_get_type(files) != FL_VALUE_TYPE_BOOL || fl_value_get_bool(files)) {
        respond(call, false);
        return;
      }
      const auto window = self->windows_.find(tab);
      if (window == self->windows_.end()) {
        respond(call, false);
        return;
      }
      auto* child = static_cast<Child*>(
          g_object_get_data(G_OBJECT(window->second), "nexdesk-session-child"));
      Forward(child->channel, call, fl_value_get_list_value(args, 2));
    } else if (g_strcmp0(name, "imeSettings") == 0 || g_strcmp0(name, "savePasswords") == 0) {
      respond(call, self->UpdateSetting(name, args));
    } else if (g_strcmp0(name, "focus") == 0 ||
               g_strcmp0(name, "requestClose") == 0) {
      respond(call, self->Focus(session_id(args), g_strcmp0(name, "requestClose") == 0));
    } else {
      fl_method_call_respond_not_implemented(call, nullptr);
    }
  }

  static void HandleChild(FlMethodChannel*, FlMethodCall* call, gpointer data) {
    const auto* name = fl_method_call_get_name(call);
    auto* child = static_cast<Child*>(
        g_object_get_data(G_OBJECT(data), "nexdesk-session-child"));
    if (g_strcmp0(name, "deckReady") == 0) {
      if (!child->ready) {
        child->ready = true;
        SendSetting(child, "imeSettings", child->owner->ime_settings_.get());
        SendSetting(child, "savePasswords", child->owner->save_passwords_.get());
      }
      respond(call, true);
      return;
    }
    if (g_strcmp0(name, "fitFrame") == 0) {
      GtkWindow* window = GTK_WINDOW(data);
      FlValue* dims = fl_method_call_get_args(call);
      if (!dims || fl_value_get_type(dims) != FL_VALUE_TYPE_LIST || fl_value_get_length(dims) != 2) {
        respond(call, false);
        return;
      }
      const auto w = session_id(fl_value_get_list_value(dims, 0));
      const auto h = session_id(fl_value_get_list_value(dims, 1));
      GdkWindow* native = gtk_widget_get_window(GTK_WIDGET(window));
      auto* screen = native ? gdk_display_get_monitor_at_window(gdk_window_get_display(native), native) : nullptr;
      if (!screen || w < 1 || w > 8192 || h < 1 || h > 8192 || (gdk_window_get_state(native) & GDK_WINDOW_STATE_FULLSCREEN)) {
        respond(call, false);
        return;
      }
      GdkRectangle work{}, frame{};
      gdk_monitor_get_workarea(screen, &work);
      gdk_window_get_frame_extents(native, &frame);
      gint current_w, current_h;
      gtk_window_get_size(window, &current_w, &current_h);
      const double scale = gtk_widget_get_scale_factor(GTK_WIDGET(window));
      const double width = w / scale, height = h / scale;
      const double factor = MIN(1.0, MIN((work.width - MAX(0, frame.width-current_w)) / width,
                                         (work.height - MAX(0, frame.height-current_h)) / height));
      if (factor > 0) {
        gtk_window_unmaximize(window);
        gtk_window_resize(window, MAX(1, static_cast<int>(width*factor)), MAX(1, static_cast<int>(height*factor)));
      }
      respond(call, factor > 0);
      return;
    }
    if (g_strcmp0(name, "minimize") == 0) {
      gtk_window_iconify(GTK_WINDOW(data));
      respond(call, true);
      return;
    }
    if (g_strcmp0(name, "quickConnect") == 0) {
      auto* args = fl_method_call_get_args(call);
      const bool legacy = session_id(args) == child->id;
      if (child->owner->closing_ ||
          (!legacy && (!args || fl_value_get_type(args) != FL_VALUE_TYPE_LIST ||
                       fl_value_get_length(args) != 2 ||
                       session_id(fl_value_get_list_value(args, 0)) != child->id))) {
        respond(call, false);
        return;
      }
      if (legacy) gtk_window_present(child->owner->home_);
      Forward(child->owner->channel_, call, args);
      return;
    }
    if (g_strcmp0(name, "displayPreferences") == 0) {
      Forward(child->owner->channel_, call, fl_method_call_get_args(call));
      return;
    }
    const bool query = g_strcmp0(name, "dockStatus") == 0;
    if (query || g_strcmp0(name, "dock") == 0) {
      if (query && (!child->docking || child->docked)) {
        respond(call, child->docked);
        return;
      }
      auto* args = fl_method_call_get_args(call);
      if (!args || fl_value_get_type(args) != FL_VALUE_TYPE_LIST ||
          fl_value_get_length(args) < 2 || fl_value_get_length(args) > 4 ||
          (!query && child->docking) || child->owner->closing_) {
        respond(call, false);
        return;
      }
      g_autoptr(FlValue) offer = fl_value_new_list();
      fl_value_append_take(offer, fl_value_new_int(child->id));
      for (size_t i = 0; i < fl_value_get_length(args); ++i) {
        fl_value_append(offer, fl_value_get_list_value(args, i));
      }
      child->docking = true;
      struct Pending { GtkWidget* window; FlMethodCall* call; guint64 serial; };
      auto* pending = new Pending{GTK_WIDGET(g_object_ref(data)), FL_METHOD_CALL(g_object_ref(call)),
                                  ++child->dock_request};
      fl_method_channel_invoke_method(child->owner->channel_, query ? "dockStatus" : "acceptDock", offer, nullptr,
          [](GObject* source, GAsyncResult* result, gpointer context) {
            auto* request = static_cast<Pending*>(context);
            auto* entry = static_cast<Child*>(
                g_object_get_data(G_OBJECT(request->window), "nexdesk-session-child"));
            g_autoptr(FlMethodResponse) response = fl_method_channel_invoke_method_finish(
                FL_METHOD_CHANNEL(source), result, nullptr);
            auto* value = response ? fl_method_response_get_result(response, nullptr) : nullptr;
            if (entry && entry->owner && entry->dock_request != request->serial) {
              respond(request->call, false);
            } else if (entry && entry->owner) {
              entry->docked = value && fl_value_get_type(value) == FL_VALUE_TYPE_BOOL &&
                              fl_value_get_bool(value);
              entry->docking = entry->docked;
              respond(request->call, entry->docked);
              if (entry->docked) CloseLater(request->window);
            }
            g_object_unref(request->call);
            g_object_unref(request->window);
            delete request;
          }, pending);
      return;
    } else if (g_strcmp0(name, "close") != 0) {
      fl_method_call_respond_not_implemented(call, nullptr);
      return;
    }
    respond(call, !child->docking);
    if (!child->docking) CloseLater(GTK_WIDGET(data));
  }

  static void CloseLater(GtkWidget* data) {
    g_idle_add_full(G_PRIORITY_DEFAULT_IDLE, [](gpointer window) -> gboolean {
      auto* view = gtk_bin_get_child(GTK_BIN(window));
      if (FL_IS_VIEW(view)) nexdesk_unregister_texture_bridge(FL_VIEW(view));
      gtk_widget_destroy(GTK_WIDGET(window));
      return G_SOURCE_REMOVE;
    }, g_object_ref(data), g_object_unref);
  }

  static gboolean RequestClose(GtkWidget*, GdkEvent*, gpointer data) {
    auto* child = static_cast<Child*>(data);
    fl_method_channel_invoke_method(child->channel, "requestClose", nullptr,
                                    nullptr, nullptr, nullptr);
    return TRUE;
  }

  static void ChildClosed(GtkWidget*, gpointer data) {
    auto* child = static_cast<Child*>(data);
    auto* owner = child->owner;
    child->owner = nullptr;
    fl_method_channel_set_method_call_handler(child->channel, nullptr, nullptr, nullptr);
    owner->windows_.erase(child->id);
    if (!owner->closing_) {
      if (child->docked) {
        gtk_widget_show(GTK_WIDGET(owner->home_));
        gtk_window_deiconify(owner->home_);
        gtk_window_present(owner->home_);
      } else {
        g_autoptr(FlValue) id = fl_value_new_int(child->id);
        fl_method_channel_invoke_method(owner->channel_, "closed", id,
                                        nullptr, nullptr, nullptr);
      }
    }
  }

  static gboolean CloseHome(GtkWidget* window, GdkEvent*, gpointer data) {
    if (static_cast<SessionWindows*>(data)->windows_.empty()) return FALSE;
    gtk_window_iconify(GTK_WINDOW(window));
    return TRUE;
  }

  GtkWindow* home_;
  FlMethodChannel* channel_;
  std::unique_ptr<FlValue, decltype(&fl_value_unref)> ime_settings_{nullptr, fl_value_unref};
  std::unique_ptr<FlValue, decltype(&fl_value_unref)> save_passwords_{nullptr, fl_value_unref};
  std::map<gint64, GtkWindow*> windows_;
  bool closing_ = false;
};

}  // namespace

// Implements GApplication::activate.
static void my_application_activate(GApplication* application) {
  MyApplication* self = MY_APPLICATION(application);
  auto* window = create_window(GTK_APPLICATION(application), "邻窗 Twinsill", WindowRole::Main);
  auto* view = install_view(window, self->dart_entrypoint_arguments);
  nexdesk_register_background(view, window);
  g_object_set_data_full(G_OBJECT(window), "nexdesk-session-windows",
                         new SessionWindows(view, window), [](gpointer data) {
    delete static_cast<SessionWindows*>(data);
  });
}

// Implements GApplication::local_command_line.
static gboolean my_application_local_command_line(GApplication* application,
                                                  gchar*** arguments,
                                                  int* exit_status) {
  MyApplication* self = MY_APPLICATION(application);
  // Strip out the first argument as it is the binary name.
  self->dart_entrypoint_arguments = g_strdupv(*arguments + 1);

  g_autoptr(GError) error = nullptr;
  if (!g_application_register(application, nullptr, &error)) {
    g_warning("Failed to register: %s", error->message);
    *exit_status = 1;
    return TRUE;
  }

  g_application_activate(application);
  *exit_status = 0;

  return TRUE;
}

// Implements GApplication::startup.
static void my_application_startup(GApplication* application) {
  // MyApplication* self = MY_APPLICATION(object);

  // Perform any actions required at application startup.

  G_APPLICATION_CLASS(my_application_parent_class)->startup(application);
}

// Implements GApplication::shutdown.
static void my_application_shutdown(GApplication* application) {
  // Tray Quit calls g_application_quit without first destroying the windows.
  for (auto* item = gtk_application_get_windows(GTK_APPLICATION(application));
       item; item = item->next) {
    auto* state = g_object_get_data(G_OBJECT(item->data), "nexdesk-bounds");
    if (state) save_bounds(GTK_WIDGET(item->data), state);
  }

  G_APPLICATION_CLASS(my_application_parent_class)->shutdown(application);
}

// Implements GObject::dispose.
static void my_application_dispose(GObject* object) {
  MyApplication* self = MY_APPLICATION(object);
  g_clear_pointer(&self->dart_entrypoint_arguments, g_strfreev);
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

static void my_application_init(MyApplication*) {}

MyApplication* my_application_new() {
  // Set the program name to the application ID, which helps various systems
  // like GTK and desktop environments map this running application to its
  // corresponding .desktop file. This ensures better integration by allowing
  // the application to be recognized beyond its binary name.
  g_set_prgname(APPLICATION_ID);

  return MY_APPLICATION(g_object_new(my_application_get_type(),
                                     "application-id", APPLICATION_ID, "flags",
                                     G_APPLICATION_NON_UNIQUE, nullptr));
}
