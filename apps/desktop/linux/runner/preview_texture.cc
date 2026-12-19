#include "preview_texture.h"

#include <dlfcn.h>
#include <algorithm>
#include <unordered_map>

#include "nexdesk_ffi.h"

struct RemoteTexture {
  FlPixelBufferTexture parent;
  void* library;
  decltype(&nexdesk_m1_acquire_frame) acquire;
  decltype(&nexdesk_m1_release_frame) release;
  decltype(&nexdesk_m1_frame_sequence) sequence;
  decltype(&nexdesk_m1_set_frame_callback) set_callback;
  decltype(&nexdesk_m1_subscribe_frames) subscribe_frames;
  decltype(&nexdesk_m1_unsubscribe_frames) unsubscribe_frames;
  decltype(&nexdesk_m2_subscription_visible) subscription_visible;
  uint64_t subscription_id;
  FlTextureRegistrar* registrar;  // Main thread only; cleared before unregister.
  gint posted;
  const void* lease;
  uint64_t viewer;
};

struct RemoteTextureClass { FlPixelBufferTextureClass parent_class; };

G_DEFINE_TYPE(RemoteTexture, remote_texture, fl_pixel_buffer_texture_get_type())

static gboolean copy_pixels(FlPixelBufferTexture* object, const uint8_t** pixels,
                            uint32_t* width, uint32_t* height, GError**) {
  auto* texture = reinterpret_cast<RemoteTexture*>(object);
  NexDeskPreviewFrame frame{};
  const auto lease = texture->acquire(texture->viewer, &frame);
  if (texture->lease) texture->release(texture->lease);
  texture->lease = lease;
  if (!lease) {
    static constexpr uint8_t black[] = {0, 0, 0, 255};
    *pixels = black;
    *width = 1;
    *height = 1;
    return TRUE;
  }
  *pixels = frame.pixels;
  *width = frame.width;
  *height = frame.height;
  return TRUE;
}

static void free_texture(GObject* object) {
  auto* texture = reinterpret_cast<RemoteTexture*>(object);
  if (texture->lease) texture->release(texture->lease);
  if (texture->library) dlclose(texture->library);
  G_OBJECT_CLASS(remote_texture_parent_class)->finalize(object);
}

static void remote_texture_init(RemoteTexture*) {}

static void wake_frame(uint64_t, void* context) {
  auto* texture = static_cast<RemoteTexture*>(context);
  if (!g_atomic_int_compare_and_exchange(&texture->posted, 0, 1)) return;
  // This source owns its texture even if detach beats the UI dispatch.
  g_idle_add_full(G_PRIORITY_DEFAULT, [](gpointer data) -> gboolean {
    auto* frame = static_cast<RemoteTexture*>(data);
    g_atomic_int_set(&frame->posted, 0);
    if (frame->registrar) {
      fl_texture_registrar_mark_texture_frame_available(frame->registrar, FL_TEXTURE(frame));
    }
    return G_SOURCE_REMOVE;
  }, g_object_ref(texture), g_object_unref);
}

static void remote_texture_class_init(RemoteTextureClass* type) {
  FL_PIXEL_BUFFER_TEXTURE_CLASS(type)->copy_pixels = copy_pixels;
  G_OBJECT_CLASS(type)->finalize = free_texture;
}

namespace {
class Bridge {
 public:
  Bridge(FlTextureRegistrar* registrar, FlView* view)
      : registrar_(FL_TEXTURE_REGISTRAR(g_object_ref(registrar))), view_(view) {}
  ~Bridge() { Reset(); g_object_unref(registrar_); }

  void Handle(FlMethodCall* call) {
    const auto* method = fl_method_call_get_name(call);
    auto* args = fl_method_call_get_args(call);
    if (g_strcmp0(method, "acceptFileDrops") == 0) {
      if (!args || fl_value_get_type(args) != FL_VALUE_TYPE_BOOL) {
        fl_method_call_respond_error(call, "invalid_arguments", nullptr, nullptr, nullptr);
        return;
      }
      if (fl_value_get_bool(args)) {
        GtkTargetEntry targets[] = {{const_cast<char*>("text/uri-list"), 0, 0}};
        gtk_drag_dest_set(GTK_WIDGET(view_), GTK_DEST_DEFAULT_ALL, targets, 1, GDK_ACTION_COPY);
      } else {
        gtk_drag_dest_unset(GTK_WIDGET(view_));
      }
      fl_method_call_respond_success(call, nullptr, nullptr);
      return;
    }
    if (g_strcmp0(method, "defaultDownloadDirectory") == 0) {
      const auto* path = g_get_user_special_dir(G_USER_DIRECTORY_DOWNLOAD);
      g_autofree gchar* utf8 = path ? g_filename_to_utf8(path, -1, nullptr, nullptr, nullptr) : nullptr;
      g_autoptr(FlValue) value = utf8 ? fl_value_new_string(utf8) : nullptr;
      fl_method_call_respond_success(call, value, nullptr);
      return;
    }
    if (g_strcmp0(method, "fileLocations") == 0) {
      g_autoptr(FlValue) locations = fl_value_new_map();
      auto add_folder = [&](const char* key, GUserDirectory directory) {
        const char* path = g_get_user_special_dir(directory);
        g_autofree gchar* utf8 = path ? g_filename_to_utf8(path, -1, nullptr, nullptr, nullptr) : nullptr;
        if (utf8) fl_value_set_string_take(locations, key, fl_value_new_string(utf8));
      };
      add_folder("desktop", G_USER_DIRECTORY_DESKTOP);
      add_folder("downloads", G_USER_DIRECTORY_DOWNLOAD);
      add_folder("documents", G_USER_DIRECTORY_DOCUMENTS);
      add_folder("pictures", G_USER_DIRECTORY_PICTURES);
      add_folder("videos", G_USER_DIRECTORY_VIDEOS);
      add_folder("music", G_USER_DIRECTORY_MUSIC);
      FlValue* volumes = fl_value_new_list();
      fl_value_append_take(volumes, fl_value_new_string("/"));
      g_autoptr(GVolumeMonitor) monitor = g_volume_monitor_get();
      GList* mounts = g_volume_monitor_get_mounts(monitor);
      for (GList* entry = mounts; entry; entry = entry->next) {
        auto* mount = G_MOUNT(entry->data);
        if (g_mount_is_shadowed(mount)) continue;
        g_autoptr(GFile) root = g_mount_get_root(mount);
        g_autofree gchar* path = g_file_get_path(root);
        if (!path || g_strcmp0(path, "/") == 0) continue;
        g_autofree gchar* utf8 = g_filename_to_utf8(path, -1, nullptr, nullptr, nullptr);
        if (utf8) fl_value_append_take(volumes, fl_value_new_string(utf8));
      }
      g_list_free_full(mounts, g_object_unref);
      fl_value_set_string_take(locations, "volumes", volumes);
      fl_method_call_respond_success(call, locations, nullptr);
      return;
    }
    const bool folders = g_strcmp0(method, "selectDirectory") == 0;
    if (g_strcmp0(method, "fullscreen") == 0 || folders || g_strcmp0(method, "selectFiles") == 0) {
      auto* owner = gtk_widget_get_toplevel(GTK_WIDGET(view_));
      if (!GTK_IS_WINDOW(owner)) {
        fl_method_call_respond_error(call, "window_unavailable", nullptr, nullptr, nullptr);
        return;
      }
      if (g_strcmp0(method, "fullscreen") == 0) {
        if (!args || fl_value_get_type(args) != FL_VALUE_TYPE_BOOL) {
          fl_method_call_respond_error(call, "invalid_arguments", nullptr, nullptr, nullptr);
          return;
        }
        if (fl_value_get_bool(args)) gtk_window_fullscreen(GTK_WINDOW(owner));
        else gtk_window_unfullscreen(GTK_WINDOW(owner));
        fl_method_call_respond_success(call, nullptr, nullptr);
      } else {
        auto* picker = gtk_file_chooser_native_new(folders ? "选择目录" : "选择文件", GTK_WINDOW(owner),
            folders ? GTK_FILE_CHOOSER_ACTION_SELECT_FOLDER : GTK_FILE_CHOOSER_ACTION_OPEN, "打开", "取消");
        gtk_file_chooser_set_select_multiple(GTK_FILE_CHOOSER(picker), !folders);
        g_autoptr(FlValue) selected = nullptr;
        if (gtk_native_dialog_run(GTK_NATIVE_DIALOG(picker)) == GTK_RESPONSE_ACCEPT) {
          if (folders) {
            g_autofree gchar* path = gtk_file_chooser_get_filename(GTK_FILE_CHOOSER(picker));
            g_autofree gchar* utf8 = path ? g_filename_to_utf8(path, -1, nullptr, nullptr, nullptr) : nullptr;
            if (utf8) selected = fl_value_new_string(utf8);
          } else {
            selected = fl_value_new_list();
            auto* paths = gtk_file_chooser_get_filenames(GTK_FILE_CHOOSER(picker));
            for (auto* file = paths; file && fl_value_get_length(selected) < 33; file = file->next) {
              g_autofree gchar* utf8 = g_filename_to_utf8(static_cast<const gchar*>(file->data),
                  -1, nullptr, nullptr, nullptr);
              if (utf8) fl_value_append_take(selected, fl_value_new_string(utf8));
            }
            g_slist_free_full(paths, g_free);
          }
        }
        g_object_unref(picker);
        fl_method_call_respond_success(call, selected, nullptr);
      }
      return;
    }
    if (g_strcmp0(method, "setSubscriptionVisible") == 0) {
      bool updated = false;
      if (args && fl_value_get_type(args) == FL_VALUE_TYPE_MAP) {
        const auto id = fl_value_lookup_string(args, "textureId");
        const auto visible = fl_value_lookup_string(args, "visible");
        if (id && fl_value_get_type(id) == FL_VALUE_TYPE_INT &&
            visible && fl_value_get_type(visible) == FL_VALUE_TYPE_BOOL) {
          for (const auto& entry : textures_) {
            auto* texture = entry.second.texture;
            if (fl_texture_get_id(FL_TEXTURE(texture)) != fl_value_get_int(id)) continue;
            updated = texture->subscription_id && texture->subscription_visible &&
                texture->subscription_visible(texture->viewer, texture->subscription_id,
                                              fl_value_get_bool(visible));
            break;
          }
        }
      }
      g_autoptr(FlValue) result = fl_value_new_bool(updated);
      fl_method_call_respond_success(call, result, nullptr);
      return;
    }
    if (g_strcmp0(method, "detach") == 0) {
      if (args && fl_value_get_type(args) == FL_VALUE_TYPE_INT &&
          fl_value_get_int(args) > 0) Detach(fl_value_get_int(args));
      fl_method_call_respond_success(call, nullptr, nullptr);
      return;
    }
    if (g_strcmp0(method, "attach") != 0) {
      fl_method_call_respond_not_implemented(call, nullptr);
      return;
    }
    if (!args || fl_value_get_type(args) != FL_VALUE_TYPE_MAP) {
      fl_method_call_respond_error(call, "invalid_arguments", nullptr, nullptr, nullptr);
      return;
    }
    const auto viewer = fl_value_lookup_string(args, "viewer");
    const auto library = fl_value_lookup_string(args, "library");
    if (!viewer || fl_value_get_type(viewer) != FL_VALUE_TYPE_INT || fl_value_get_int(viewer) < 1 ||
        !library || fl_value_get_type(library) != FL_VALUE_TYPE_STRING) {
      fl_method_call_respond_error(call, "invalid_arguments", nullptr, nullptr, nullptr);
      return;
    }
    const auto path = fl_value_get_string(library);
    g_autofree gchar* name = g_path_get_basename(path);
    if (!g_path_is_absolute(path) || g_strcmp0(name, "libnexdesk_ffi.so") != 0) {
      fl_method_call_respond_error(call, "native_library_unavailable", nullptr, nullptr, nullptr);
      return;
    }
    const auto id = static_cast<uint64_t>(fl_value_get_int(viewer));
    if (const auto item = textures_.find(id); item != textures_.end()) {
      g_autoptr(FlValue) value = fl_value_new_int(fl_texture_get_id(FL_TEXTURE(item->second.texture)));
      fl_method_call_respond_success(call, value, nullptr);
      return;
    }
    if (textures_.size() >= 16) {
      fl_method_call_respond_error(call, "texture_limit", nullptr, nullptr, nullptr);
      return;
    }
    auto* candidate = reinterpret_cast<RemoteTexture*>(g_object_new(remote_texture_get_type(), nullptr));
    candidate->library = dlopen(path, RTLD_NOW | RTLD_LOCAL);
    candidate->viewer = id;
    if (candidate->library) {
      candidate->set_callback = reinterpret_cast<decltype(candidate->set_callback)>(
          dlsym(candidate->library, "nexdesk_m1_set_frame_callback"));
      candidate->subscribe_frames = reinterpret_cast<decltype(candidate->subscribe_frames)>(
          dlsym(candidate->library, "nexdesk_m1_subscribe_frames"));
      candidate->unsubscribe_frames = reinterpret_cast<decltype(candidate->unsubscribe_frames)>(
          dlsym(candidate->library, "nexdesk_m1_unsubscribe_frames"));
      candidate->subscription_visible = reinterpret_cast<decltype(candidate->subscription_visible)>(
          dlsym(candidate->library, "nexdesk_m2_subscription_visible"));
      candidate->acquire = reinterpret_cast<decltype(candidate->acquire)>(dlsym(candidate->library, "nexdesk_m1_acquire_frame"));
      candidate->release = reinterpret_cast<decltype(candidate->release)>(dlsym(candidate->library, "nexdesk_m1_release_frame"));
      candidate->sequence = reinterpret_cast<decltype(candidate->sequence)>(dlsym(candidate->library, "nexdesk_m1_frame_sequence"));
    }
    if (!candidate->acquire || !candidate->release || !candidate->sequence ||
        !fl_texture_registrar_register_texture(registrar_, FL_TEXTURE(candidate))) {
      g_object_unref(candidate);
      fl_method_call_respond_error(call, "texture_registration_failed", nullptr, nullptr, nullptr);
      return;
    }
    const bool can_subscribe = candidate->subscribe_frames && candidate->unsubscribe_frames;
    if (can_subscribe || candidate->set_callback) {
      candidate->registrar = registrar_;
      if (can_subscribe) {
        candidate->subscription_id = candidate->subscribe_frames(id, wake_frame, candidate);
        if (!candidate->subscription_id) {
          fl_texture_registrar_unregister_texture(registrar_, FL_TEXTURE(candidate));
          g_object_unref(candidate);
          fl_method_call_respond_error(call, "texture_registration_failed", nullptr, nullptr, nullptr);
          return;
        }
      } else {
        candidate->set_callback(id, wake_frame, candidate);
      }
      if (candidate->sequence(id) != 0) wake_frame(id, candidate);
    } else if (!timer_) {
      timer_ = g_timeout_add(16, [](gpointer context) -> gboolean {
        static_cast<Bridge*>(context)->Advance();
        return G_SOURCE_CONTINUE;
      }, this);
    }
    textures_.emplace(id, Entry{candidate, 0});
    g_autoptr(FlValue) result = fl_value_new_int(fl_texture_get_id(FL_TEXTURE(candidate)));
    fl_method_call_respond_success(call, result, nullptr);
  }

 private:
  struct Entry {
    RemoteTexture* texture;
    uint64_t sequence;
  };

  void Detach(uint64_t id) {
    const auto item = textures_.find(id);
    if (item == textures_.end()) return;
    auto* texture = item->second.texture;
    if (texture->subscription_id) {
      texture->unsubscribe_frames(id, texture->subscription_id);
      texture->subscription_id = 0;
    } else if (texture->set_callback) {
      texture->set_callback(id, nullptr, nullptr);
    }
    texture->registrar = nullptr;
    textures_.erase(item);
    if (timer_ && std::none_of(textures_.begin(), textures_.end(),
        [](const auto& entry) { return !entry.second.texture->registrar; })) {
      g_source_remove(timer_);
      timer_ = 0;
    }
    fl_texture_registrar_unregister_texture(registrar_, FL_TEXTURE(texture));
    g_object_unref(texture);
  }

  void Reset() {
    while (!textures_.empty()) Detach(textures_.begin()->first);
  }

  void Advance() {
    for (auto& item : textures_) {
      auto& entry = item.second;
      if (entry.texture->registrar) continue;
      const auto current = entry.texture->sequence(item.first);
      if (current != 0 && current != entry.sequence) {
        entry.sequence = current;
        fl_texture_registrar_mark_texture_frame_available(registrar_, FL_TEXTURE(entry.texture));
      }
    }
  }

  FlTextureRegistrar* registrar_;
  FlView* view_;
  std::unordered_map<uint64_t, Entry> textures_;
  guint timer_ = 0;
};

FlValue* file_drag_position(gint x, gint y) {
  FlValue* point = fl_value_new_list();
  fl_value_append_take(point, fl_value_new_int(x));
  fl_value_append_take(point, fl_value_new_int(y));
  return point;
}

gboolean on_file_drag(GtkWidget* widget, GdkDragContext* context, gint x, gint y,
                     guint, FlMethodChannel* channel) {
  if (gtk_drag_dest_find_target(widget, context, nullptr) != GDK_NONE &&
      (gdk_drag_context_get_actions(context) & GDK_ACTION_COPY)) {
    g_autoptr(FlValue) point = file_drag_position(x, y);
    fl_method_channel_invoke_method(channel, "fileDrag", point, nullptr, nullptr, nullptr);
  }
  return FALSE;
}

void on_file_drag_leave(GtkWidget*, GdkDragContext*, guint, FlMethodChannel* channel) {
  fl_method_channel_invoke_method(channel, "fileDrag", nullptr, nullptr, nullptr, nullptr);
}

void on_files_dropped(GtkWidget*, GdkDragContext*, gint x, gint y,
                      GtkSelectionData* selection, guint, guint, FlMethodChannel* channel) {
  g_auto(GStrv) uris = gtk_selection_data_get_uris(selection);
  if (!uris) return;
  g_autoptr(FlValue) files = fl_value_new_list();
  for (gsize index = 0; uris[index] && fl_value_get_length(files) < 33; ++index) {
    g_autofree gchar* host = nullptr;
    g_autofree gchar* path = g_filename_from_uri(uris[index], &host, nullptr);
    if (!path || (host && g_strcmp0(host, "localhost") != 0)) continue;
    g_autofree gchar* utf8 = g_filename_to_utf8(path, -1, nullptr, nullptr, nullptr);
    if (utf8) fl_value_append_take(files, fl_value_new_string(utf8));
  }
  if (fl_value_get_length(files) != 0) {
    g_autoptr(FlValue) event = fl_value_new_map();
    fl_value_set_string(event, "paths", files);
    fl_value_set_string_take(event, "position", file_drag_position(x, y));
    fl_method_channel_invoke_method(channel, "filesDropped", event, nullptr, nullptr, nullptr);
  }
}
}  // namespace

void nexdesk_register_texture_bridge(FlView* view) {
  g_autoptr(FlPluginRegistrar) registrar = fl_plugin_registry_get_registrar_for_plugin(FL_PLUGIN_REGISTRY(view), "NexDeskTexture");
  g_autoptr(FlStandardMethodCodec) codec = fl_standard_method_codec_new();
  auto* channel = fl_method_channel_new(fl_plugin_registrar_get_messenger(registrar), "dev.nexdesk/m1_texture", FL_METHOD_CODEC(codec));
  auto* bridge = new Bridge(fl_plugin_registrar_get_texture_registrar(registrar), view);
  fl_method_channel_set_method_call_handler(channel, [](FlMethodChannel*, FlMethodCall* call, gpointer data) {
    static_cast<Bridge*>(data)->Handle(call);
  }, bridge, [](gpointer data) { delete static_cast<Bridge*>(data); });
  g_signal_connect_object(view, "drag-data-received", G_CALLBACK(on_files_dropped), channel,
      static_cast<GConnectFlags>(0));
  g_signal_connect_object(view, "drag-motion", G_CALLBACK(on_file_drag), channel,
      static_cast<GConnectFlags>(0));
  g_signal_connect_object(view, "drag-leave", G_CALLBACK(on_file_drag_leave), channel,
      static_cast<GConnectFlags>(0));
  g_object_set_data_full(G_OBJECT(view), "nexdesk-texture-channel", channel, g_object_unref);
}

void nexdesk_unregister_texture_bridge(FlView* view) {
  auto* channel = static_cast<FlMethodChannel*>(
      g_object_get_data(G_OBJECT(view), "nexdesk-texture-channel"));
  if (channel) {
    fl_method_channel_set_method_call_handler(channel, nullptr, nullptr, nullptr);
  }
}
