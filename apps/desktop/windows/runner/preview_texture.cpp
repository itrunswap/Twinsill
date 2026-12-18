#include "preview_texture.h"

#include <flutter/standard_method_codec.h>
#include <ole2.h>
#include <shellapi.h>
#include <shlobj.h>
#include <shobjidl.h>
#include <wrl/client.h>

#include <algorithm>
#include <atomic>
#include <exception>
#include <filesystem>
#include <mutex>
#include <optional>
#include <string>
#include <utility>

#include "gpu_preview.h"

namespace {

constexpr UINT_PTR kPreviewTimerId = 0x4E44;
constexpr UINT_PTR kGraphicsRecoveryTimerId = 0x4E45;
constexpr size_t kMaxTextures = 16;
constexpr UINT kMaxDroppedItems = 33;

// Each texture and every in-flight frame lease keep this module loaded.
struct Backend {
  explicit Backend(HMODULE handle) : module(handle) {}
  ~Backend() { ::FreeLibrary(module); }

  HMODULE module;
  decltype(&nexdesk_m1_set_frame_callback) set_callback = nullptr;
  decltype(&nexdesk_m1_subscribe_frames) subscribe_frames = nullptr;
  decltype(&nexdesk_m1_unsubscribe_frames) unsubscribe_frames = nullptr;
  decltype(&nexdesk_m2_subscription_visible) subscription_visible = nullptr;
  bool HasSubscriptions() const { return subscribe_frames && unsubscribe_frames; }
  bool NeedsPolling() const { return !HasSubscriptions() && !set_callback; }
  decltype(&nexdesk_m1_frame_sequence) sequence = nullptr;
  decltype(&nexdesk_m1_acquire_frame) acquire = nullptr;
  decltype(&nexdesk_m1_release_frame) release = nullptr;
  decltype(&nexdesk_m1_acquire_render_frame) render_frame = nullptr;
  decltype(&nexdesk_m1_acquire_render_frame_v2) render_frame_color = nullptr;
  decltype(&nexdesk_m1_report_gpu_render) report_render = nullptr;
  decltype(&nexdesk_m1_acquire_d3d11_render_frame) d3d11_frame = nullptr;
  decltype(&nexdesk_m1_acquire_d3d11_render_frame_v2) d3d11_frame_color = nullptr;
  decltype(&nexdesk_m1_acquire_d3d11_planar_frame) d3d11_planar = nullptr;
  decltype(&nexdesk_m1_report_d3d11_render) report_d3d11 = nullptr;
};

std::shared_ptr<Backend> LoadBackend(const std::string& path) {
  const auto absolute = std::filesystem::u8path(path);
  if (!absolute.is_absolute() || absolute.filename() != L"nexdesk_ffi.dll") {
    return nullptr;
  }
  const auto module = ::LoadLibraryExW(
      absolute.c_str(), nullptr,
      LOAD_LIBRARY_SEARCH_DLL_LOAD_DIR | LOAD_LIBRARY_SEARCH_DEFAULT_DIRS);
  if (!module) {
    return nullptr;
  }
  auto backend = std::make_shared<Backend>(module);
  backend->set_callback = reinterpret_cast<decltype(backend->set_callback)>(
      ::GetProcAddress(module, "nexdesk_m1_set_frame_callback"));
  backend->subscribe_frames = reinterpret_cast<decltype(backend->subscribe_frames)>(
      ::GetProcAddress(module, "nexdesk_m1_subscribe_frames"));
  backend->unsubscribe_frames = reinterpret_cast<decltype(backend->unsubscribe_frames)>(
      ::GetProcAddress(module, "nexdesk_m1_unsubscribe_frames"));
  backend->subscription_visible = reinterpret_cast<decltype(backend->subscription_visible)>(
      ::GetProcAddress(module, "nexdesk_m2_subscription_visible"));
  backend->sequence = reinterpret_cast<decltype(backend->sequence)>(
      ::GetProcAddress(module, "nexdesk_m1_frame_sequence"));
  backend->acquire = reinterpret_cast<decltype(backend->acquire)>(
      ::GetProcAddress(module, "nexdesk_m1_acquire_frame"));
  backend->release = reinterpret_cast<decltype(backend->release)>(
      ::GetProcAddress(module, "nexdesk_m1_release_frame"));
  backend->render_frame = reinterpret_cast<decltype(backend->render_frame)>(
      ::GetProcAddress(module, "nexdesk_m1_acquire_render_frame"));
  backend->render_frame_color = reinterpret_cast<decltype(backend->render_frame_color)>(
      ::GetProcAddress(module, "nexdesk_m1_acquire_render_frame_v2"));
  backend->report_render = reinterpret_cast<decltype(backend->report_render)>(
      ::GetProcAddress(module, "nexdesk_m1_report_gpu_render"));
  backend->d3d11_frame = reinterpret_cast<decltype(backend->d3d11_frame)>(
      ::GetProcAddress(module, "nexdesk_m1_acquire_d3d11_render_frame"));
  backend->d3d11_frame_color = reinterpret_cast<decltype(backend->d3d11_frame_color)>(
      ::GetProcAddress(module, "nexdesk_m1_acquire_d3d11_render_frame_v2"));
  backend->d3d11_planar = reinterpret_cast<decltype(backend->d3d11_planar)>(
      ::GetProcAddress(module, "nexdesk_m1_acquire_d3d11_planar_frame"));
  backend->report_d3d11 = reinterpret_cast<decltype(backend->report_d3d11)>(
      ::GetProcAddress(module, "nexdesk_m1_report_d3d11_render"));
  if (!backend->sequence || !backend->acquire || !backend->release) {
    return nullptr;
  }
  return backend;
}

struct FrameLease {
  explicit FrameLease(std::shared_ptr<Backend> library)
      : backend(std::move(library)) {}

  ~FrameLease() {
    if (handle) {
      backend->release(handle);
    }
  }

  std::shared_ptr<Backend> backend;
  const void* handle = nullptr;
  bool d3d11 = false;
  FlutterDesktopPixelBuffer pixels{};
};

const FlutterDesktopPixelBuffer* CopyFrame(
    const std::shared_ptr<Backend>& backend, uint64_t viewer) {
  auto lease = std::make_unique<FrameLease>(backend);
  NexDeskPreviewFrame native{};
  lease->handle = backend->acquire(viewer, &native);
  if (!lease->handle) {
    return nullptr;
  }
  lease->pixels.buffer = native.pixels;
  lease->pixels.width = native.width;
  lease->pixels.height = native.height;
  lease->pixels.release_callback = [](void* context) {
    delete static_cast<FrameLease*>(context);
  };
  lease->pixels.release_context = lease.get();
  return &lease.release()->pixels;
}

std::optional<int64_t> Integer(const flutter::EncodableValue& value) {
  if (const auto* integer = std::get_if<int64_t>(&value)) return *integer;
  if (const auto* integer = std::get_if<int32_t>(&value)) return *integer;
  return std::nullopt;
}

std::optional<uint64_t> ViewerId(const flutter::EncodableValue& value) {
  const auto id = Integer(value);
  if (id && *id > 0) return static_cast<uint64_t>(*id);
  return std::nullopt;
}

std::optional<int64_t> Integer(const flutter::EncodableMap& args, const char* key) {
  const auto item = args.find(flutter::EncodableValue(key));
  return item == args.end() ? std::nullopt : Integer(item->second);
}

flutter::EncodableList SelectPaths(HWND window, bool folders) {
  flutter::EncodableList paths;
  Microsoft::WRL::ComPtr<IFileOpenDialog> dialog;
  if (FAILED(::CoCreateInstance(__uuidof(FileOpenDialog), nullptr,
                                CLSCTX_INPROC_SERVER, IID_PPV_ARGS(&dialog)))) {
    return paths;
  }
  FILEOPENDIALOGOPTIONS options = 0;
  if (FAILED(dialog->GetOptions(&options)) ||
      FAILED(dialog->SetOptions(options | FOS_FORCEFILESYSTEM |
                                (folders ? FOS_PICKFOLDERS : FOS_ALLOWMULTISELECT))) ||
      FAILED(dialog->Show(window))) {
    return paths;
  }
  Microsoft::WRL::ComPtr<IShellItemArray> items;
  DWORD count = 0;
  if (FAILED(dialog->GetResults(&items)) || FAILED(items->GetCount(&count))) {
    return paths;
  }
  for (DWORD index = 0; index < count && index < kMaxDroppedItems; ++index) {
    Microsoft::WRL::ComPtr<IShellItem> item;
    PWSTR path = nullptr;
    if (SUCCEEDED(items->GetItemAt(index, &item)) &&
        SUCCEEDED(item->GetDisplayName(SIGDN_FILESYSPATH, &path))) {
      const std::unique_ptr<wchar_t, decltype(&::CoTaskMemFree)> value(path, ::CoTaskMemFree);
      paths.emplace_back(std::filesystem::path(value.get()).u8string());
    }
  }
  return paths;
}

}  // namespace

struct PreviewTexture::Texture {
  Texture(std::shared_ptr<Backend> library, uint64_t viewer_id, HWND owner)
      : backend(std::move(library)),
        viewer(viewer_id),
        window(owner),
        variant(flutter::PixelBufferTexture(
            [library = backend, viewer_id](size_t, size_t) {
              return CopyFrame(library, viewer_id);
            })) {}

  std::shared_ptr<Backend> backend;
  uint64_t viewer;
  HWND window;
  std::atomic<bool> posted{false};
  flutter::TextureVariant variant;
  int64_t id = -1;
  uint64_t sequence = 0;
  uint64_t subscription_id_ = 0;
  std::optional<bool> visibility;
  std::unique_ptr<nexdesk::GpuPreview> gpu;
  PTP_WORK work = nullptr;
  std::mutex work_lock;
  bool queued = false, again = false;
  std::atomic<bool> closed{false}, failed{false};
  nexdesk::PreviewFrameBudget display_budget;
  std::atomic<uint64_t> wanted_size{0};
  // The work item owns submitted frames. A short lock publishes only completed
  // surfaces to Flutter's raster thread.
  std::shared_ptr<FrameLease> upload;
  uint64_t submitted = 0, uploaded_size = 0;
  std::mutex display_lock;
  std::shared_ptr<const nexdesk::PreviewSurface> prepared_surface, raster_surface;
  std::shared_ptr<FrameLease> prepared_frame;
  uint64_t prepared_sequence = 0, prepared_size = 0;
  uint32_t prepared_render_us = 0;
  uint32_t generation = 0;
  ULONGLONG retry_gpu_at = 0;
  bool recover_graphics = false;

  ~Texture() {
    CloseScheduling();
    if (work) {
      WaitForThreadpoolWorkCallbacks(work, TRUE);
      // With submissions stopped, drain the fence callback before closing
      // its scheduler or destroying the callback context.
      gpu.reset();
      CloseThreadpoolWork(work);
    }
  }

  void EnableGraphics(const std::shared_ptr<nexdesk::PreviewDevice>& graphics, uint32_t version) {
    if ((!backend->render_frame_color && !backend->render_frame) || !backend->report_render) return;
    generation = version;
    gpu = nexdesk::GpuPreview::Create(graphics, GraphicsReady, this);
    if (gpu) {
      work = CreateThreadpoolWork(PrepareGraphics, this, nullptr);
      if (work) {
        variant.emplace<flutter::GpuSurfaceTexture>(kFlutterDesktopGpuSurfaceTypeDxgiSharedHandle,
            [this](size_t, size_t) { return Draw(); });
      } else {
        gpu.reset();
      }
    }
  }

  void SetPresentationSize(UINT width, UINT height) {
    // Dart has the exact view DPR and layout before Flutter truncates the
    // external texture callback's logical bounds to integers.
    const auto requested = (uint64_t{width} << 32) | height;
    if (wanted_size.exchange(requested) != requested) RequestGraphics();
  }

  const FlutterDesktopGpuSurfaceDescriptor* Draw() {
    std::shared_ptr<FrameLease> report;
    uint64_t revision = 0, size = 0;
    uint32_t render_us = 0;
    {
      const std::scoped_lock lock(display_lock);
      raster_surface = prepared_surface;
      report = std::move(prepared_frame);
      revision = prepared_sequence;
      size = prepared_size;
      render_us = prepared_render_us;
      if (report) display_budget.consumed();
    }
    if (report) {
      const auto report_frame = report->d3d11 ? backend->report_d3d11 : backend->report_render;
      report_frame(viewer, report->handle, revision, render_us);
      if (backend->sequence(viewer) != revision || wanted_size.load() != size) {
        RequestGraphics();
      }
    }
    return raster_surface ? raster_surface->export_descriptor() : nullptr;
  }

  bool Subscribe() {
    if (backend->HasSubscriptions()) {
      subscription_id_ = backend->subscribe_frames(viewer, Wake, this);
      return subscription_id_ != 0;
    }
    if (backend->set_callback) backend->set_callback(viewer, Wake, this);
    return true;
  }

  bool SetSubscriptionVisible(bool visible) {
    if (!subscription_id_ || !backend->subscription_visible ||
        !backend->subscription_visible(viewer, subscription_id_, visible)) return false;
    visibility = visible;
    return true;
  }

  void Unsubscribe(bool replaced) {
    if (subscription_id_) {
      backend->unsubscribe_frames(viewer, std::exchange(subscription_id_, 0));
    } else if (!replaced && backend->set_callback) {
      // Replacing a legacy hook already drained it and installed its successor.
      backend->set_callback(viewer, nullptr, nullptr);
    }
  }

  void CloseScheduling() {
    const std::scoped_lock lock(work_lock);
    closed.store(true);
  }

  void RequestGraphics() {
    if (closed.load() || failed.load() || !display_budget.can_submit()) return;
    const std::scoped_lock lock(work_lock);
    if (closed.load() || failed.load() || !display_budget.can_submit()) return;
    if (queued) {
      again = true;
    } else {
      queued = true;
      SubmitThreadpoolWork(work);
    }
  }

  static void GraphicsReady(void* context, bool completed) {
    auto& texture = *static_cast<Texture*>(context);
    if (completed) texture.RequestGraphics();
    else texture.FailGraphics();
  }

  static void CALLBACK PrepareGraphics(PTP_CALLBACK_INSTANCE, void* context, PTP_WORK) {
    auto& texture = *static_cast<Texture*>(context);
    {
      const std::scoped_lock lock(texture.work_lock);
      texture.again = false;
    }
    if (!texture.closed.load() && !texture.failed.load()) texture.Prepare();
    const std::scoped_lock lock(texture.work_lock);
    if (texture.again && !texture.closed.load() && !texture.failed.load() &&
        texture.display_budget.can_submit()) {
      SubmitThreadpoolWork(texture.work);
    } else {
      texture.queued = false;
    }
  }

  void Prepare() {
    try {
      if (gpu->failed()) { FailGraphics(); return; }
      uint32_t render_us = 0;
      if (gpu->collect(render_us)) {
        std::shared_ptr<const nexdesk::PreviewSurface> displaced_surface;
        std::shared_ptr<FrameLease> displaced_frame;
        {
          const std::scoped_lock lock(display_lock);
          displaced_surface = std::move(prepared_surface);
          displaced_frame = std::move(prepared_frame);
          prepared_surface = gpu->ready_surface();
          prepared_frame = std::move(upload);
          prepared_sequence = submitted;
          prepared_size = uploaded_size;
          prepared_render_us = render_us;
          display_budget.published();
        }
        if (!posted.exchange(true) && !PostGraphics(3)) posted.store(false);
      }
      // Keep preparing the newest frame while Flutter waits for VSync, with
      // a bounded number of replacements if the raster thread stops drawing.
      if (gpu->pending() || !display_budget.can_submit() || closed.load()) return;
      const auto size = wanted_size.load();
      if (backend->sequence(viewer) == submitted && size == uploaded_size) return;
      const UINT width = UINT(size >> 32), height = UINT(size);
      auto lease = std::make_shared<FrameLease>(backend);
      uint32_t color_space = NEXDESK_VIDEO_BT601_STUDIO;
      if (backend->d3d11_planar && backend->report_d3d11) {
        NexDeskD3D11PlanarFrame native{};
        lease->handle = backend->d3d11_planar(viewer, &native);
        if (lease->handle && gpu->submit(native, width, height, lease)) {
          lease->d3d11 = true;
          upload = std::move(lease);
          submitted = native.sequence;
          uploaded_size = size;
          return;
        }
        if (gpu->failed()) { FailGraphics(); return; }
        if (lease->handle) backend->release(std::exchange(lease->handle, nullptr));
      }
      if ((backend->d3d11_frame_color || backend->d3d11_frame) && backend->report_d3d11) {
        NexDeskD3D11RenderFrame native{};
        lease->handle = backend->d3d11_frame_color
            ? backend->d3d11_frame_color(viewer, &native, &color_space)
            : backend->d3d11_frame(viewer, &native);
        if (lease->handle && gpu->submit(native, width, height, lease, color_space)) {
          lease->d3d11 = true;
          upload = std::move(lease);
          submitted = native.sequence;
          uploaded_size = size;
          return;
        }
        if (gpu->failed()) { FailGraphics(); return; }
        if (lease->handle) backend->release(std::exchange(lease->handle, nullptr));
      }
      NexDeskRenderFrame frame{};
      color_space = NEXDESK_VIDEO_BT601_STUDIO;
      lease->handle = backend->render_frame_color
          ? backend->render_frame_color(viewer, &frame, &color_space)
          : backend->render_frame(viewer, &frame);
      if (!lease->handle) return;
      if (!gpu->submit(frame, width, height, color_space)) { FailGraphics(); return; }
      upload = std::move(lease);
      submitted = frame.sequence;
      uploaded_size = size;
    } catch (const std::exception&) {
      FailGraphics();
    }
  }

  void FailGraphics() {
    if (!closed.load() && !failed.exchange(true)) PostGraphics(2);
  }

  bool PostGraphics(LPARAM reason) {
    return PostMessageW(window, WM_APP_FRAME_READY, static_cast<WPARAM>(viewer),
                        (static_cast<LPARAM>(generation) << 2) | reason) != FALSE;
  }

  static void Wake(uint64_t viewer, void* context) {
    auto* texture = static_cast<Texture*>(context);
    if (texture->closed.load()) return;
    if (texture->gpu) {
      texture->RequestGraphics();
      return;
    }
    if (!texture->posted.exchange(true) &&
        !::PostMessageW(texture->window, WM_APP_FRAME_READY, static_cast<WPARAM>(viewer), 0)) {
      texture->posted.store(false);
    }
  }
};

struct PreviewTexture::DropTarget final : IDropTarget {
  explicit DropTarget(PreviewTexture* owner) : owner_(owner) {}

  HRESULT STDMETHODCALLTYPE QueryInterface(REFIID id, void** result) override {
    if (!result) return E_POINTER;
    *result = nullptr;
    if (id != __uuidof(IUnknown) && id != __uuidof(IDropTarget)) return E_NOINTERFACE;
    *result = static_cast<IDropTarget*>(this);
    AddRef();
    return S_OK;
  }

  ULONG STDMETHODCALLTYPE AddRef() override { return ++references_; }
  ULONG STDMETHODCALLTYPE Release() override {
    const ULONG left = --references_;
    if (!left) delete this;
    return left;
  }

  HRESULT STDMETHODCALLTYPE DragEnter(IDataObject* data, DWORD, POINTL position, DWORD* effect) override {
    auto format = Files();
    files_ = data && SUCCEEDED(data->QueryGetData(&format));
    return DragOver(0, position, effect);
  }

  HRESULT STDMETHODCALLTYPE DragOver(DWORD, POINTL position, DWORD* effect) override {
    if (!effect) return E_POINTER;
    const bool copy = files_ && owner_ && owner_->drops_ && (*effect & DROPEFFECT_COPY);
    *effect = copy ? DROPEFFECT_COPY : DROPEFFECT_NONE;
    if (copy) {
      if (!point_ || point_->x != position.x || point_->y != position.y) {
        point_ = POINT{position.x, position.y};
        owner_->ReportFileDrag(point_);
      }
    } else {
      ClearHover();
    }
    return S_OK;
  }

  HRESULT STDMETHODCALLTYPE DragLeave() override {
    files_ = false;
    ClearHover();
    return S_OK;
  }

  HRESULT STDMETHODCALLTYPE Drop(IDataObject* data, DWORD, POINTL position, DWORD* effect) override {
    if (!effect) {
      DragLeave();
      return E_POINTER;
    }
    const bool copy = files_ && point_ && (*effect & DROPEFFECT_COPY) && data && owner_ && owner_->drops_;
    *effect = DROPEFFECT_NONE;
    if (copy) {
      auto format = Files();
      STGMEDIUM medium{};
      if (SUCCEEDED(data->GetData(&format, &medium))) {
        // GetData can pump messages. The target may have been disabled.
        if (files_ && point_ && owner_ && owner_->drops_ && medium.tymed == TYMED_HGLOBAL && medium.hGlobal) {
          owner_->PublishFileDrop(reinterpret_cast<HDROP>(medium.hGlobal), POINT{position.x, position.y});
          *effect = DROPEFFECT_COPY;
        }
        ::ReleaseStgMedium(&medium);
      }
    }
    // The Dart drop handler needs the original hover's session identity.
    // Clearing it before filesDropped would let a switched tab accept the drop.
    DragLeave();
    return S_OK;
  }

  void Detach() { owner_ = nullptr; }

 private:
  static FORMATETC Files() { return {CF_HDROP, nullptr, DVASPECT_CONTENT, -1, TYMED_HGLOBAL}; }
  void ClearHover() {
    if (point_ && owner_) owner_->ReportFileDrag(std::nullopt);
    point_.reset();
  }
  std::atomic<ULONG> references_{1};
  PreviewTexture* owner_;
  std::optional<POINT> point_;
  bool files_ = false;
};

PreviewTexture::PreviewTexture(flutter::PluginRegistrarWindows* registrar,
                               HWND window, HWND view)
    : window_(window),
      view_(view),
      plugin_(registrar),
      registrar_(registrar->texture_registrar()),
      channel_(registrar->messenger(), "dev.nexdesk/m1_texture",
               &flutter::StandardMethodCodec::GetInstance()) {
  if (view_) {
    auto* candidate = new DropTarget(this);
    if (SUCCEEDED(::RegisterDragDrop(view_, candidate))) drop_target_ = candidate;
    else candidate->Release();
  }
  channel_.SetMethodCallHandler([this](const auto& call, auto result) {
    if (call.method_name() == "fullscreen") {
      const auto* enabled = std::get_if<bool>(call.arguments());
      if (enabled && SetFullscreen(*enabled)) result->Success();
      else result->Error("window_mode_unavailable");
      return;
    }
    if (call.method_name() == "acceptFileDrops") {
      const auto* enabled = std::get_if<bool>(call.arguments());
      drops_ = enabled && *enabled;
      if (!drop_target_) DragAcceptFiles(window_, drops_);
      if (!drops_ && drop_target_) drop_target_->DragLeave();
      result->Success();
      return;
    }
    if (call.method_name() == "fileLocations") {
      flutter::EncodableMap locations;
      auto add_folder = [&](const char* name, int id) {
        wchar_t value[MAX_PATH]{};
        if (SUCCEEDED(::SHGetFolderPathW(nullptr, id, nullptr, SHGFP_TYPE_CURRENT, value))) {
          locations[flutter::EncodableValue(name)] = flutter::EncodableValue(std::filesystem::path(value).u8string());
        }
      };
      add_folder("desktop", CSIDL_DESKTOPDIRECTORY);
      add_folder("documents", CSIDL_PERSONAL);
      add_folder("pictures", CSIDL_MYPICTURES);
      add_folder("videos", CSIDL_MYVIDEO);
      add_folder("music", CSIDL_MYMUSIC);
      flutter::EncodableList volumes;
      const DWORD length = ::GetLogicalDriveStringsW(0, nullptr);
      if (length) {
        std::wstring drives(length, L'\0');
        const DWORD copied = ::GetLogicalDriveStringsW(length, drives.data());
        if (copied < length) {
          for (auto path = drives.c_str(); *path; path += wcslen(path) + 1) {
            volumes.emplace_back(std::filesystem::path(path).u8string());
          }
        }
      }
      locations[flutter::EncodableValue("volumes")] = flutter::EncodableValue(std::move(volumes));
      result->Success(flutter::EncodableValue(std::move(locations)));
      return;
    }
    if (call.method_name() == "defaultDownloadDirectory") {
      // FOLDERID_Downloads
      constexpr GUID downloads{0x374de290, 0x123f, 0x4565,
                               {0x91, 0x64, 0x39, 0xc4, 0x92, 0x5e, 0x46, 0x7b}};
      PWSTR path = nullptr;
      const auto status = ::SHGetKnownFolderPath(downloads, KF_FLAG_DONT_VERIFY, nullptr, &path);
      const std::unique_ptr<wchar_t, decltype(&::CoTaskMemFree)> value(path, ::CoTaskMemFree);
      if (SUCCEEDED(status) && value) {
        result->Success(flutter::EncodableValue(std::filesystem::path(value.get()).u8string()));
      } else {
        result->Success();
      }
      return;
    }
    if (call.method_name() == "selectDirectory" || call.method_name() == "selectFiles") {
      try {
        const bool folder = call.method_name() == "selectDirectory";
        auto selected = SelectPaths(window_, folder);
        if (!folder) result->Success(flutter::EncodableValue(std::move(selected)));
        else if (!selected.empty()) result->Success(selected.front());
        else result->Success();
      } catch (const std::exception&) {
        result->Error("folder_picker_unavailable");
      }
      return;
    }
    if (call.method_name() == "detach") {
      if (call.arguments()) {
        if (const auto id = ViewerId(*call.arguments())) Detach(*id);
      }
      result->Success();
      return;
    }
    if (call.method_name() == "setSubscriptionVisible") {
      const auto* args = call.arguments() ? std::get_if<flutter::EncodableMap>(call.arguments()) : nullptr;
      if (args) {
        const auto id = Integer(*args, "textureId");
        const auto flag = args->find(flutter::EncodableValue("visible"));
        const auto* visible = flag == args->end() ? nullptr : std::get_if<bool>(&flag->second);
        if (id && visible) {
          for (const auto& item : textures_) {
            if (item.second->id == *id) {
              result->Success(flutter::EncodableValue(item.second->SetSubscriptionVisible(*visible)));
              return;
            }
          }
        }
      }
      result->Success(flutter::EncodableValue(false));
      return;
    }
    if (call.method_name() == "presentation") {
      const auto* args = std::get_if<flutter::EncodableMap>(call.arguments());
      if (!args) { result->Success(flutter::EncodableValue(false)); return; }
      const auto id = Integer(*args, "texture");
      const auto width = Integer(*args, "targetWidth");
      const auto height = Integer(*args, "targetHeight");
      const bool valid = id && width && height && *width >= 0 && *height >= 0 &&
          *width <= 4096 && *height <= 4096 && (*width == 0) == (*height == 0) &&
          *width * *height <= 4096 * 2304;
      if (valid) {
        for (const auto& item : textures_) {
          auto& texture = *item.second;
          if (texture.id == *id && texture.gpu) {
            texture.SetPresentationSize(static_cast<UINT>(*width), static_cast<UINT>(*height));
            result->Success(flutter::EncodableValue(true));
            return;
          }
        }
      }
      result->Success(flutter::EncodableValue(false));
      return;
    }
    const bool rendering = call.method_name() == "renderAcceleration";
    if (call.method_name() != "attach" && !rendering) {
      result->NotImplemented();
      return;
    }
    const auto* args = std::get_if<flutter::EncodableMap>(call.arguments());
    if (!args) {
      result->Error("invalid_arguments");
      return;
    }
    const auto id_entry = args->find(flutter::EncodableValue("viewer"));
    const auto path_entry = args->find(flutter::EncodableValue("library"));
    const auto preference = args->find(flutter::EncodableValue("accelerated"));
    const auto* enabled = preference == args->end() ? nullptr : std::get_if<bool>(&preference->second);
    if (id_entry == args->end() || (!rendering && path_entry == args->end())) {
      result->Error("invalid_arguments");
      return;
    }
    const auto id = ViewerId(id_entry->second);
    const auto* path = path_entry == args->end() ? nullptr : std::get_if<std::string>(&path_entry->second);
    if (!id || (rendering ? !enabled : !path)) {
      result->Error("invalid_arguments");
      return;
    }
    if (rendering) {
      const auto item = textures_.find(*id);
      if (item == textures_.end()) { result->Success(); return; }
      try {
        if (!SetAcceleration(*item->second, *enabled)) { result->Success(); return; }
        result->Success(flutter::EncodableValue(textures_.at(*id)->id));
      } catch (const std::exception&) {
        result->Error("texture_initialization_failed");
      }
      return;
    }
    if (const auto item = textures_.find(*id); item != textures_.end()) {
      result->Success(flutter::EncodableValue(item->second->id));
      return;
    }
    if (textures_.size() >= kMaxTextures) {
      result->Error("texture_limit");
      return;
    }
    try {
      auto backend = LoadBackend(*path);
      if (!backend) {
        result->Error("native_library_unavailable");
        return;
      }
      auto candidate = std::make_shared<Texture>(std::move(backend), *id, window_);
      if (enabled && *enabled) candidate->EnableGraphics(Graphics(), ++graphics_generation_);
      if (!Register(candidate)) {
        result->Error("texture_registration_failed");
        return;
      }
      result->Success(flutter::EncodableValue(candidate->id));
    } catch (const std::exception&) {
      Detach(*id);
      result->Error("texture_initialization_failed");
    }
  });
}

std::shared_ptr<nexdesk::PreviewDevice> PreviewTexture::Graphics() {
  if (graphics_ && graphics_->failed()) {
    graphics_.reset();
    graphics_checked_ = false;
  }
  if (!graphics_checked_) {
    Microsoft::WRL::ComPtr<IDXGIAdapter> adapter;
    if (plugin_->GetGraphicsAdapter(&adapter)) {
      graphics_ = nexdesk::PreviewDevice::Create(adapter.Get());
    }
    graphics_checked_ = bool(graphics_);
  }
  return graphics_;
}

bool PreviewTexture::Register(std::shared_ptr<Texture> candidate) {
  if (candidate->backend->NeedsPolling() && !timer_) {
    timer_ = ::SetTimer(window_, kPreviewTimerId, 16, nullptr);
    if (!timer_) return false;
  }
  // Reserve the map entry before handing out the texture pointer.
  const auto [item, inserted] = textures_.try_emplace(candidate->viewer, nullptr);
  candidate->id = registrar_->RegisterTexture(&candidate->variant);
  if (candidate->id == -1) {
    if (inserted) textures_.erase(item);
    return false;
  }
  if (!candidate->Subscribe()) {
    if (inserted) textures_.erase(item);
    const auto id = candidate->id;
    registrar_->UnregisterTexture(id, [keep_alive = std::move(candidate)]() {});
    return false;
  }
  auto old = std::exchange(item->second, candidate);
  if (old) {
    // GPU recovery changes the texture ID, not the view's demand for video.
    if (old->visibility) candidate->SetSubscriptionVisible(*old->visibility);
    old->CloseScheduling();
    old->Unsubscribe(true);
    const auto id = old->id;
    registrar_->UnregisterTexture(id, [keep_alive = std::move(old)]() {});
  }
  OnFrameReady(candidate->viewer);
  return true;
}

bool PreviewTexture::SetAcceleration(Texture& texture, bool enabled, bool recreate) {
  texture.recover_graphics = false;
  if (!recreate && enabled == bool(texture.gpu)) return true;
  auto replacement = std::make_shared<Texture>(texture.backend, texture.viewer, window_);
  replacement->wanted_size = texture.wanted_size.load();
  if (recreate) replacement->retry_gpu_at = GetTickCount64() + 2000;
  if (enabled) {
    replacement->EnableGraphics(Graphics(), ++graphics_generation_);
    if (!replacement->gpu) return false;
  }
  return Register(std::move(replacement));
}

void PreviewTexture::ReportTextureChange(uint64_t viewer) {
  const flutter::EncodableList change{
      flutter::EncodableValue(static_cast<int64_t>(viewer)),
      flutter::EncodableValue(textures_.at(viewer)->id)};
  channel_.InvokeMethod("textureFallback",
      std::make_unique<flutter::EncodableValue>(change));
}

bool PreviewTexture::SetFullscreen(bool enabled) {
  if (fullscreen_ == enabled) return true;
  if (enabled) {
    placement_.length = sizeof(placement_);
    MONITORINFO monitor{};
    monitor.cbSize = sizeof(monitor);
    if (!::GetWindowPlacement(window_, &placement_) ||
        !::GetMonitorInfoW(::MonitorFromWindow(window_, MONITOR_DEFAULTTONEAREST), &monitor)) {
      return false;
    }
    window_style_ = ::GetWindowLongPtrW(window_, GWL_STYLE);
    ::SetWindowLongPtrW(window_, GWL_STYLE, window_style_ & ~WS_OVERLAPPEDWINDOW);
    const RECT bounds = monitor.rcMonitor;
    if (!::SetWindowPos(window_, nullptr, bounds.left, bounds.top, bounds.right - bounds.left,
                        bounds.bottom - bounds.top, SWP_NOZORDER | SWP_FRAMECHANGED)) {
      ::SetWindowLongPtrW(window_, GWL_STYLE, window_style_);
      return false;
    }
  } else {
    ::SetWindowLongPtrW(window_, GWL_STYLE, window_style_);
    if (!::SetWindowPlacement(window_, &placement_) ||
        !::SetWindowPos(window_, nullptr, 0, 0, 0, 0,
                        SWP_NOMOVE | SWP_NOSIZE | SWP_NOZORDER | SWP_FRAMECHANGED)) {
      return false;
    }
  }
  fullscreen_ = enabled;
  return true;
}

PreviewTexture::~PreviewTexture() {
  if (drop_target_) {
    drop_target_->Detach();
    ::RevokeDragDrop(view_);
    drop_target_->Release();
  } else if (drops_) {
    DragAcceptFiles(window_, FALSE);
  }
  if (recovery_timer_) ::KillTimer(window_, recovery_timer_);
  channel_.SetMethodCallHandler(nullptr);
  while (!textures_.empty()) Detach(textures_.begin()->first);
}

void PreviewTexture::OnFileDrop(WPARAM handle) {
  const auto drop = reinterpret_cast<HDROP>(handle);
  POINT screen{};
  const bool located = (::DragQueryPoint(drop, &screen) && ::ClientToScreen(window_, &screen)) ||
                       ::GetCursorPos(&screen);
  PublishFileDrop(drop, located ? std::optional<POINT>(screen) : std::nullopt);
  DragFinish(drop);
}

namespace {
flutter::EncodableValue LogicalDropPosition(HWND window, std::optional<POINT> screen) {
  if (!screen || !::ScreenToClient(window, &*screen)) return {};
  const UINT dpi = ::GetDpiForWindow(window);
  const double scale = dpi ? dpi / 96.0 : 1.0;
  return flutter::EncodableValue(flutter::EncodableList{
      flutter::EncodableValue(screen->x / scale), flutter::EncodableValue(screen->y / scale)});
}
}  // namespace

void PreviewTexture::ReportFileDrag(std::optional<POINT> screen) {
  channel_.InvokeMethod("fileDrag", std::make_unique<flutter::EncodableValue>(
      LogicalDropPosition(view_, screen)));
}

void PreviewTexture::PublishFileDrop(HDROP drop, std::optional<POINT> screen) {
  try {
    flutter::EncodableList paths;
    const UINT count = DragQueryFileW(drop, 0xffffffff, nullptr, 0);
    for (UINT index = 0; drops_ && index < count && index < kMaxDroppedItems; ++index) {
      const UINT length = DragQueryFileW(drop, index, nullptr, 0);
      if (length == 0 || length > 32767) continue;
      std::wstring path(length + 1, L'\0');
      if (DragQueryFileW(drop, index, path.data(), length + 1) == length) {
        path.resize(length);
        paths.emplace_back(std::filesystem::path(path).u8string());
      }
    }
    if (!paths.empty()) {
      channel_.InvokeMethod("filesDropped", std::make_unique<flutter::EncodableValue>(
          flutter::EncodableMap{{flutter::EncodableValue("paths"), flutter::EncodableValue(std::move(paths))},
            {flutter::EncodableValue("position"), LogicalDropPosition(view_, screen)}}));
    }
  } catch (const std::exception&) {
    // A native path may not be representable as UTF-8.
  }
}

bool PreviewTexture::OnTimer(WPARAM timer) {
  if (recovery_timer_ && timer == recovery_timer_) {
    ::KillTimer(window_, recovery_timer_);
    recovery_timer_ = 0;
    for (auto& item : textures_) {
      auto texture = item.second;
      if (!texture->recover_graphics) continue;
      try {
        if (SetAcceleration(*texture, true, true)) ReportTextureChange(item.first);
      } catch (const std::exception&) {}
    }
    return true;
  }
  if (timer_ == 0 || timer != timer_) {
    return false;
  }
  for (const auto& item : textures_) {
    if (item.second->backend->NeedsPolling()) OnFrameReady(item.first);
  }
  return true;
}

void PreviewTexture::OnFrameReady(uint64_t viewer, LPARAM message) {
  const auto item = textures_.find(viewer);
  if (item == textures_.end()) return;
  auto& texture = *item->second;
  if (message && (!texture.gpu || uint32_t(message >> 2) != texture.generation)) return;
  const LPARAM gpu_event = message & 3;
  if (gpu_event == 2) {
    // Show the CPU texture while the driver recovers. A rebuilt renderer
    // that immediately fails stays on CPU instead of restarting in a loop.
    graphics_.reset();
    graphics_checked_ = false;
    try {
      const bool retry = GetTickCount64() >= texture.retry_gpu_at;
      if (SetAcceleration(texture, false)) {
        if (retry) {
          if (!recovery_timer_) recovery_timer_ = ::SetTimer(window_, kGraphicsRecoveryTimerId, 500, nullptr);
          textures_.at(viewer)->recover_graphics = recovery_timer_ != 0;
        }
        ReportTextureChange(viewer);
      }
    } catch (const std::exception&) {}
    return;
  }
  if (texture.gpu) {
    if (gpu_event == 3) {
      texture.posted.store(false);
      registrar_->MarkTextureFrameAvailable(texture.id);
    } else {
      texture.RequestGraphics();
    }
    return;
  }
  texture.posted.store(false);
  const auto current = texture.backend->sequence(viewer);
  if (current != 0 && current != texture.sequence) {
    texture.sequence = current;
    registrar_->MarkTextureFrameAvailable(texture.id);
  }
}

void PreviewTexture::Detach(uint64_t viewer) {
  const auto item = textures_.find(viewer);
  if (item == textures_.end()) return;
  auto texture = std::move(item->second);
  texture->CloseScheduling();
  texture->Unsubscribe(false);
  textures_.erase(item);
  if (timer_ && std::none_of(textures_.begin(), textures_.end(),
      [](const auto& entry) { return entry.second->backend->NeedsPolling(); })) {
    ::KillTimer(window_, timer_);
    timer_ = 0;
  }
  if (texture->id != -1) {
    const auto id = texture->id;
    registrar_->UnregisterTexture(id, [keep_alive = std::move(texture)]() {});
  }
}
