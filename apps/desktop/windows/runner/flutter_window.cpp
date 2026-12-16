#include "flutter_window.h"

#include <imm.h>
#include <shellapi.h>
#include <winver.h>

#include <algorithm>
#include <array>
#include <optional>
#include <string>
#include <vector>

#include <flutter/method_result_functions.h>
#include <flutter/standard_method_codec.h>
#include <flutter_windows.h>

#include "flutter/generated_plugin_registrant.h"
#include "resource.h"

// The preview build invokes MSVC directly, without the CMake link list.
#pragma comment(lib, "imm32.lib")
#pragma comment(lib, "version.lib")

namespace {
constexpr wchar_t kPreferences[] = L"Software\\NexDesk";
constexpr wchar_t kLoginItems[] = L"Software\\Microsoft\\Windows\\CurrentVersion\\Run";
constexpr UINT kTrayId = 1;
constexpr UINT kTrayEvent = WM_APP + 61;
constexpr UINT kCloseEmptyDeck = WM_APP + 62;
constexpr UINT kDeckClosed = WM_APP + 63;
constexpr UINT kExitAfterWall = WM_APP + 64;
constexpr size_t kMaxTabs = 16;
constexpr char kSessionChannel[] = "dev.nexdesk/session_window";
constexpr char kFileChannel[] = "dev.nexdesk/file_transfer_window";
constexpr char kWallChannel[] = "dev.nexdesk/wall_window";
constexpr char kHostNoticeChannel[] = "dev.nexdesk/host_notice_window";
constexpr UINT kOpen = 1;
constexpr UINT kExit = 2;

bool TrayPreference() {
  DWORD value = 0;
  DWORD size = sizeof(value);
  const auto result = RegGetValueW(HKEY_CURRENT_USER, kPreferences, L"Tray",
                                   RRF_RT_REG_DWORD, nullptr, &value, &size);
  return result == ERROR_FILE_NOT_FOUND || (result == ERROR_SUCCESS && value != 0);
}

void ActivateWindow(HWND window) {
  ShowWindow(window, IsIconic(window) ? SW_RESTORE : SW_SHOW);
  SetForegroundWindow(window);
}

bool StoreTrayPreference(bool enabled) {
  HKEY key = nullptr;
  if (RegCreateKeyExW(HKEY_CURRENT_USER, kPreferences, 0, nullptr, 0,
      KEY_SET_VALUE, nullptr, &key, nullptr) != ERROR_SUCCESS) return false;
  const DWORD value = enabled ? 1 : 0;
  const auto result = RegSetValueExW(key, L"Tray", 0, REG_DWORD,
      reinterpret_cast<const BYTE*>(&value), sizeof(value));
  RegCloseKey(key);
  return result == ERROR_SUCCESS;
}

std::wstring ExecutablePath() {
  std::array<wchar_t, 32768> path{};
  const DWORD length = GetModuleFileNameW(nullptr, path.data(),
                                         static_cast<DWORD>(path.size()));
  if (length == 0 || length >= path.size()) return {};
  return std::wstring(path.data(), length);
}

std::wstring StartupCommand() {
  const auto path = ExecutablePath();
  return path.empty() ? std::wstring{} : L"\"" + path + L"\"";
}

std::string ApplicationVersion() {
  const auto path = ExecutablePath();
  if (path.empty()) return {};
  const DWORD length = GetFileVersionInfoSizeW(path.c_str(), nullptr);
  if (length == 0) return {};
  std::vector<BYTE> data(length);
  if (!GetFileVersionInfoW(path.c_str(), 0, length, data.data())) return {};

  void* value = nullptr;
  UINT size = 0;
  if (!VerQueryValueW(data.data(), L"\\", &value, &size) || !value ||
      size < sizeof(VS_FIXEDFILEINFO)) return {};
  const auto* info = static_cast<const VS_FIXEDFILEINFO*>(value);
  if (info->dwSignature != VS_FFI_SIGNATURE) return {};
  return std::to_string(HIWORD(info->dwProductVersionMS)) + "." +
         std::to_string(LOWORD(info->dwProductVersionMS)) + "." +
         std::to_string(HIWORD(info->dwProductVersionLS));
}

bool StartsAtLogin() {
  std::array<wchar_t, 32768> value{};
  DWORD size = static_cast<DWORD>(value.size() * sizeof(wchar_t));
  return RegGetValueW(HKEY_CURRENT_USER, kLoginItems, L"NexDesk", RRF_RT_REG_SZ,
      nullptr, value.data(), &size) == ERROR_SUCCESS && StartupCommand() == value.data();
}

bool ConfigureStartup(bool enabled) {
  HKEY key = nullptr;
  if (RegCreateKeyExW(HKEY_CURRENT_USER, kLoginItems, 0, nullptr, 0,
      KEY_SET_VALUE, nullptr, &key, nullptr) != ERROR_SUCCESS) return false;
  LSTATUS status = ERROR_INVALID_PARAMETER;
  if (!enabled) {
    status = RegDeleteValueW(key, L"NexDesk");
    if (status == ERROR_FILE_NOT_FOUND) status = ERROR_SUCCESS;
  } else if (const auto command = StartupCommand(); !command.empty()) {
    status = RegSetValueExW(key, L"NexDesk", 0, REG_SZ,
        reinterpret_cast<const BYTE*>(command.c_str()),
        static_cast<DWORD>((command.size() + 1) * sizeof(wchar_t)));
  }
  RegCloseKey(key);
  return status == ERROR_SUCCESS;
}

void MigrateStartupExecutable() {
  const auto command = StartupCommand();
  constexpr wchar_t current_name[] = L"twinsill_desktop.exe\"";
  const auto offset = command.size() >= std::size(current_name) - 1
                          ? command.size() - (std::size(current_name) - 1)
                          : std::wstring::npos;
  if (offset == std::wstring::npos || command.compare(offset, std::wstring::npos, current_name) != 0) return;
  std::array<wchar_t, 32768> value{};
  DWORD size = static_cast<DWORD>(value.size() * sizeof(wchar_t));
  if (RegGetValueW(HKEY_CURRENT_USER, kLoginItems, L"NexDesk", RRF_RT_REG_SZ,
                   nullptr, value.data(), &size) != ERROR_SUCCESS) return;
  // Keep the same Run entry so Windows remembers the user's startup setting.
  if (command.substr(0, offset) + L"nexdesk_desktop.exe\"" == value.data()) {
    ConfigureStartup(true);
  }
}

int64_t SessionId(const flutter::EncodableValue* value) {
  if (!value) return 0;
  if (const auto* id = std::get_if<int64_t>(value)) return *id;
  if (const auto* id = std::get_if<int32_t>(value)) return *id;
  return 0;
}

std::wstring SessionTitle(const std::string& text) {
  if (text.empty() || text.size() > 1024) return {};
  const int length = static_cast<int>(text.size());
  const int count = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS,
                                        text.data(), length, nullptr, 0);
  if (count <= 0) return {};
  std::wstring output(count, L'\0');
  MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, text.data(), length,
                      output.data(), count);
  return output;
}

bool FitSessionFrame(HWND window, const flutter::EncodableValue* arguments) {
  const auto* dims = arguments ? std::get_if<flutter::EncodableList>(arguments) : nullptr;
  if (!dims || dims->size() != 2) return false;
  const auto w = SessionId(&(*dims)[0]), h = SessionId(&(*dims)[1]);
  if (w < 1 || w > 8192 || h < 1 || h > 8192) return false;
  MONITORINFO monitor = {sizeof(MONITORINFO)};
  if (!GetMonitorInfoW(MonitorFromWindow(window, MONITOR_DEFAULTTONEAREST), &monitor)) return false;
  if (IsZoomed(window)) ShowWindow(window, SW_RESTORE);
  RECT outer{}, client{};
  if (!GetWindowRect(window, &outer) || !GetClientRect(window, &client)) return false;
  const auto& work = monitor.rcWork;
  const LONG border_x = outer.right - outer.left - client.right;
  const LONG border_y = outer.bottom - outer.top - client.bottom;
  const double scale = (std::min)({1.0, (work.right-work.left-border_x) / static_cast<double>(w),
                                   (work.bottom-work.top-border_y) / static_cast<double>(h)});
  if (scale <= 0) return false;
  const LONG width = border_x + static_cast<LONG>(w * scale);
  const LONG height = border_y + static_cast<LONG>(h * scale);
  const LONG x = std::clamp(outer.left, work.left, work.right-width);
  const LONG y = std::clamp(outer.top, work.top, work.bottom-height);
  return SetWindowPos(window, nullptr, x, y, width, height, SWP_NOZORDER | SWP_NOACTIVATE) != 0;
}
}  // namespace

class HostNoticeWindow final : public Win32Window {
 public:
  using Value = flutter::EncodableValue;
  using Channel = flutter::MethodChannel<Value>;

  HostNoticeWindow(const flutter::DartProject& project, Channel& home)
      : Win32Window(WindowRole::HostNotice), project_(project), home_(home) {
    project_.set_dart_entrypoint_arguments({"--nexdesk-host-transfer-notice"});
  }

  ~HostNoticeWindow() override { Destroy(); }

  bool Present(const Value* snapshot) {
    const auto revision = SessionId(Field(snapshot, "revision"));
    const auto* notices = Field(snapshot, "notices");
    if (revision <= 0 || !notices) return false;
    if (revision < revision_) return true;
    const bool visible = std::holds_alternative<flutter::EncodableMap>(*notices);
    if (visible && !GetHandle() &&
        !CreateAtPixelBounds(L"Twinsill", Bounds(1))) {
      Destroy();
      return false;
    }
    revision_ = revision;
    snapshot_ = *snapshot;
    visible_ = visible;
    if (!visible) {
      last_sized_revision_ = 0;
      if (GetHandle()) ShowWindow(GetHandle(), SW_HIDE);
    }
    SendSnapshot();
    return true;
  }

 protected:
  bool OnCreate() override {
    const auto bounds = GetClientArea();
    controller_ = std::make_unique<flutter::FlutterViewController>(
        bounds.right - bounds.left, bounds.bottom - bounds.top, project_);
    if (!controller_->engine() || !controller_->view()) return false;
    SetChildContent(controller_->view()->GetNativeWindow());
    channel_ = std::make_unique<Channel>(
        controller_->engine()->messenger(), kHostNoticeChannel,
        &flutter::StandardMethodCodec::GetInstance());
    channel_->SetMethodCallHandler([this](const auto& call, auto result) {
      if (call.method_name() == "ready") {
        ready_ = true;
        SendSnapshot();
      } else if (call.method_name() == "size") {
        const auto revision = SessionId(Field(call.arguments(), "revision"));
        const auto height = SessionId(Field(call.arguments(), "height"));
        if (visible_ && revision > 0 && revision <= revision_ &&
            revision >= last_sized_revision_ && height > 0 && height <= 4096) {
          last_sized_revision_ = revision;
          height_ = static_cast<int>(height);
          Layout();
        }
      } else if (call.method_name() == "action") {
        if (visible_ && call.arguments()) {
          home_.InvokeMethod("action", std::make_unique<Value>(*call.arguments()));
        }
      } else {
        result->NotImplemented();
        return;
      }
      result->Success();
    });
    controller_->ForceRedraw();
    return true;
  }

  void OnDestroy() override {
    ready_ = false;
    last_sized_revision_ = 0;
    if (channel_) channel_->SetMethodCallHandler(nullptr);
    channel_.reset();
    controller_.reset();
  }

  LRESULT MessageHandler(HWND window, UINT message, WPARAM wparam,
                         LPARAM lparam) noexcept override {
    if (message == WM_MOUSEACTIVATE) return MA_NOACTIVATE;
    const bool reanchored = visible_ && IsWindowVisible(window) &&
        (message == WM_DISPLAYCHANGE || message == WM_DPICHANGED ||
         (message == WM_SETTINGCHANGE && wparam == SPI_SETWORKAREA));
    if (reanchored) {
      Layout();
      if (message != WM_DPICHANGED) return 0;
    }
    if (controller_) {
      const auto handled = controller_->HandleTopLevelWindowProc(
          window, message, wparam, lparam);
      if (handled) return *handled;
    }
    // Keep the anchored layout after Flutter receives the DPI change.
    if (reanchored) return 0;
    return Win32Window::MessageHandler(window, message, wparam, lparam);
  }

 private:
  static const Value* Field(const Value* value, const char* name) {
    const auto* map = value ? std::get_if<flutter::EncodableMap>(value) : nullptr;
    if (!map) return nullptr;
    const auto it = map->find(Value(name));
    return it == map->end() ? nullptr : &it->second;
  }

  static int PrimaryDpi() {
    const HMONITOR primary = MonitorFromPoint({0, 0}, MONITOR_DEFAULTTOPRIMARY);
    const auto dpi = static_cast<int>(FlutterDesktopGetDpiForMonitor(primary));
    return dpi ? dpi : 96;
  }

  RECT Bounds(int height) const {
    RECT work{};
    if (!SystemParametersInfoW(SPI_GETWORKAREA, 0, &work, 0)) {
      work.right = GetSystemMetrics(SM_CXSCREEN);
      work.bottom = GetSystemMetrics(SM_CYSCREEN);
    }
    const int dpi = PrimaryDpi();
    const LONG margin = MulDiv(16, dpi, 96);
    const LONG right = work.right - margin;
    const LONG bottom = work.bottom - margin;
    return {(std::max)(work.left, right - MulDiv(spec_.width, dpi, 96)),
            (std::max)(work.top, bottom - MulDiv(height, dpi, 96)),
            right, bottom};
  }

  void Layout() {
    const HWND window = GetHandle();
    const RECT bounds = Bounds(height_);
    RECT current{};
    if (!GetWindowRect(window, &current) || !EqualRect(&bounds, &current)) {
      const LONG width = bounds.right - bounds.left;
      const LONG height = bounds.bottom - bounds.top;
      SetWindowPos(window, HWND_TOPMOST, bounds.left, bounds.top, width, height,
                   SWP_NOACTIVATE | SWP_NOOWNERZORDER);
      const int corner_diameter = MulDiv(24, PrimaryDpi(), 96);
      const HRGN region = CreateRoundRectRgn(
          0, 0, width + 1, height + 1, corner_diameter, corner_diameter);
      if (region && !SetWindowRgn(window, region, TRUE)) DeleteObject(region);
    }
    if (!IsWindowVisible(window)) ShowWindow(window, SW_SHOWNOACTIVATE);
  }

  void SendSnapshot() {
    if (ready_) channel_->InvokeMethod("snapshot", std::make_unique<Value>(snapshot_));
  }

  flutter::DartProject project_;
  Channel& home_;
  std::unique_ptr<flutter::FlutterViewController> controller_;
  std::unique_ptr<Channel> channel_;
  Value snapshot_;
  int64_t revision_ = 0;
  int64_t last_sized_revision_ = 0;
  int height_ = 1;
  bool ready_ = false;
  bool visible_ = false;
};

FlutterWindow::FlutterWindow(const flutter::DartProject& project,
                             WindowRole role, FlutterWindow* home, int64_t initial_tab)
    : Win32Window(role), project_(project), home_(home),
      file_deck_(role == WindowRole::FileDeck) {
  if (initial_tab > 0) deck_tabs_.insert(initial_tab);
}

FlutterWindow::~FlutterWindow() { Destroy(); }

bool FlutterWindow::OnCreate() {
  if (!Win32Window::OnCreate()) {
    return false;
  }

  RECT frame = GetClientArea();

  // The size here must match the window dimensions to avoid unnecessary surface
  // creation / destruction in the startup path.
  flutter_controller_ = std::make_unique<flutter::FlutterViewController>(
      frame.right - frame.left, frame.bottom - frame.top, project_);
  // Ensure that basic setup of the controller was successful.
  if (!flutter_controller_->engine() || !flutter_controller_->view()) {
    return false;
  }
  RegisterPlugins(flutter_controller_->engine());
  auto* registrar = flutter::PluginRegistrarManager::GetInstance()
                        ->GetRegistrar<flutter::PluginRegistrarWindows>(
                            flutter_controller_->engine()->GetRegistrarForPlugin("NexDeskM1"));
  preview_texture_ = std::make_unique<PreviewTexture>(
      registrar, GetHandle(), flutter_controller_->view()->GetNativeWindow());
  if (!home_) {
    MigrateStartupExecutable();
    taskbar_created_ = RegisterWindowMessageW(L"TaskbarCreated");
    ConfigureTray(TrayPreference());
    RegisterBackgroundChannel();
    RegisterHostNoticeChannel();
  }
  RegisterWindowChannel();
  RegisterSessionChannel();
  if (!home_ || role_ == WindowRole::Wall) RegisterWallChannel();
  SetChildContent(flutter_controller_->view()->GetNativeWindow());

  flutter_controller_->engine()->SetNextFrameCallback([this]() {
    if (GetHandle() && !IsWindowVisible(GetHandle())) Show();
  });

  // Flutter can complete the first frame before the "show window" callback is
  // registered. The following call ensures a frame is pending to ensure the
  // window is shown. It is a no-op if the first frame hasn't completed yet.
  flutter_controller_->ForceRedraw();

  return true;
}

void FlutterWindow::OnDestroy() {
  engine_lifetime_.reset();
  remote_ime_requested_ = false;
  SetRemoteImeSuppressed(false);
  if (!home_) ConfigureTray(false);
  host_notice_window_.reset();
  if (host_notice_channel_) host_notice_channel_->SetMethodCallHandler(nullptr);
  host_notice_channel_.reset();
  const HWND home_window = home_ && session_channel_ ? home_->GetHandle() : nullptr;
  if (wall_channel_) wall_channel_->SetMethodCallHandler(nullptr);
  wall_channel_.reset();
  if (session_channel_) session_channel_->SetMethodCallHandler(nullptr);
  session_channel_.reset();
  if (file_channel_) file_channel_->SetMethodCallHandler(nullptr);
  file_channel_.reset();
  if (window_channel_) window_channel_->SetMethodCallHandler(nullptr);
  window_channel_.reset();
  session_deck_.reset();
  file_deck_window_.reset();
  wall_window_.reset();
  standalone_windows_.clear();
  for (auto& pending : pending_deck_calls_) {
    if (pending.reply) pending.reply->Success(flutter::EncodableValue(false));
  }
  pending_deck_calls_.clear();
  background_channel_.reset();
  preview_texture_.reset();
  if (flutter_controller_) {
    flutter_controller_ = nullptr;
  }
  if (home_window) {
    if (role_ == WindowRole::Wall && home_->wall_channel_) {
      home_->wall_channel_->InvokeMethod("wallClosed", nullptr);
    }
    for (const auto id : deck_tabs_) NotifyTabEnded(id);
    deck_tabs_.clear();
    PostMessageW(home_window, kDeckClosed, 0, 0);
  }

  Win32Window::OnDestroy();
}

void FlutterWindow::RegisterHostNoticeChannel() {
  using Value = flutter::EncodableValue;
  host_notice_channel_ = std::make_unique<flutter::MethodChannel<Value>>(
      flutter_controller_->engine()->messenger(), kHostNoticeChannel,
      &flutter::StandardMethodCodec::GetInstance());
  host_notice_window_ = std::make_unique<HostNoticeWindow>(project_, *host_notice_channel_);
  host_notice_channel_->SetMethodCallHandler([this](const auto& call, auto result) {
    if (call.method_name() == "present") {
      result->Success(Value(host_notice_window_->Present(call.arguments())));
    } else {
      result->NotImplemented();
    }
  });
}

void FlutterWindow::SetRemoteImeSuppressed(bool suppressed) {
  if (remote_ime_suppressed_ == suppressed) return;

  const auto update = [suppressed](HWND hwnd) {
    if (!hwnd) return;
    if (suppressed) {
      if (HIMC context = ImmGetContext(hwnd)) {
        ImmNotifyIME(context, NI_COMPOSITIONSTR, CPS_CANCEL, 0);
        ImmReleaseContext(hwnd, context);
      }
      ImmAssociateContextEx(hwnd, nullptr, 0);
    } else {
      ImmAssociateContextEx(hwnd, nullptr, IACE_DEFAULT);
    }
  };

  // FLUTTERVIEW receives keyboard input. Only touch this engine's two HWNDs.
  auto* view = flutter_controller_ ? flutter_controller_->view() : nullptr;
  const HWND view_hwnd = view ? view->GetNativeWindow() : nullptr;
  const HWND window = GetHandle();
  update(view_hwnd);
  if (window != view_hwnd) update(window);
  remote_ime_suppressed_ = suppressed;
}

void FlutterWindow::RegisterWindowChannel() {
  maximized_ = IsZoomed(GetHandle()) != 0;
  window_channel_ = std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
      flutter_controller_->engine()->messenger(), "dev.nexdesk/window",
      &flutter::StandardMethodCodec::GetInstance());
  window_channel_->SetMethodCallHandler([this](const auto& call, auto result) {
    const HWND window = GetHandle();
    if (!window) {
      result->Success(flutter::EncodableValue(false));
      return;
    }
    const auto& method = call.method_name();
    bool success = true;
    if (method == "clipboardStamp") {
      const int64_t stamp = GetForegroundWindow() == window
                                ? static_cast<int64_t>(GetClipboardSequenceNumber())
                                : -1;
      result->Success(flutter::EncodableValue(stamp));
      return;
    } else if (method == "setRemoteImeSuppressed") {
      const auto* suppressed = call.arguments() ? std::get_if<bool>(call.arguments()) : nullptr;
      if (!suppressed) {
        result->Success(flutter::EncodableValue(false));
        return;
      }
      remote_ime_requested_ = *suppressed;
      SetRemoteImeSuppressed(remote_ime_requested_ && GetActiveWindow() == window);
    } else if (method == "startDrag") {
      POINT cursor{};
      success = (GetKeyState(VK_LBUTTON) & 0x8000) && GetCursorPos(&cursor);
      if (success) {
        ReleaseCapture();
        success = PostMessageW(window, WM_NCLBUTTONDOWN, HTCAPTION,
                               MAKELPARAM(cursor.x, cursor.y)) != 0;
      }
    } else if (method == "minimize") {
      ShowWindow(window, SW_MINIMIZE);
    } else if (method == "toggleMaximize") {
      if (!spec_.allow_maximize) {
        result->Success(flutter::EncodableValue(false));
        return;
      }
      ShowWindow(window, IsZoomed(window) ? SW_RESTORE : SW_MAXIMIZE);
    } else if (method == "isMaximized") {
      success = IsZoomed(window) != 0;
    } else if (method == "close") {
      success = PostMessageW(window, WM_CLOSE, 0, 0) != 0;
    } else {
      result->NotImplemented();
      return;
    }
    result->Success(flutter::EncodableValue(success));
  });
}

bool FlutterWindow::OpenWall(const std::string& launch,
                             const flutter::EncodableList& sessions) {
  using Value = flutter::EncodableValue;
  if (launch.empty() || launch.size() > 16384 * (kMaxTabs + 1) ||
      sessions.size() > kMaxTabs) return false;
  for (const auto& item : sessions) {
    const auto* json = std::get_if<std::string>(&item);
    if (!json || json->empty() || json->size() > 16384) return false;
  }
  if (wall_window_ && wall_window_->GetHandle()) {
    if (wall_window_->closing_wall_) return false;
    for (const auto& item : sessions) {
      wall_window_->SendDeckCall("addSession", std::make_unique<Value>(item));
    }
    ActivateWindow(wall_window_->GetHandle());
    return true;
  }
  flutter::DartProject project(project_);
  project.set_dart_entrypoint_arguments({"--nexdesk-wall-window", launch});
  auto window = std::make_unique<FlutterWindow>(project, WindowRole::Wall, this);
  if (!window->Create(L"邻窗 Twinsill · 屏幕墙", GetHandle())) return false;
  if (!theme_mode_.empty()) {
    window->SendDeckCall("themeMode", std::make_unique<Value>(theme_mode_));
  }
  window->SendDeckCall("tabShowDeviceCode", std::make_unique<Value>(tab_show_device_code_));
  wall_window_ = std::move(window);
  return true;
}

void FlutterWindow::RegisterWallChannel() {
  using Value = flutter::EncodableValue;
  wall_channel_ = std::make_unique<flutter::MethodChannel<Value>>(
      flutter_controller_->engine()->messenger(), kWallChannel,
      &flutter::StandardMethodCodec::GetInstance());
  wall_channel_->SetMethodCallHandler([this](const auto& call, auto result) {
    const auto& method = call.method_name();
    const auto* args = call.arguments();
    auto copy = [&]() { return args ? std::make_unique<Value>(*args) : nullptr; };
    bool success = false;
    if (!home_) {
      if (method == "open") {
        const auto* map = args ? std::get_if<flutter::EncodableMap>(args) : nullptr;
        if (map && map->count(Value("launch")) && map->count(Value("sessions"))) {
          const auto* launch = std::get_if<std::string>(&map->at(Value("launch")));
          const auto* sessions = std::get_if<flutter::EncodableList>(&map->at(Value("sessions")));
          success = launch && sessions && OpenWall(*launch, *sessions);
        }
      } else if (method == "addSession") {
        const auto* launch = args ? std::get_if<std::string>(args) : nullptr;
        if (launch && launch->size() <= 16384 && OpenWall(*launch, {})) {
          // Ownership transfers only when the wall isolate accepts the viewer.
          wall_window_->SendDeckCall(method, copy(), std::move(result));
          return;
        }
      } else if (method == "selectSession" || method == "disconnect" || method == "close") {
        if (!wall_window_ || !wall_window_->GetHandle() || wall_window_->closing_wall_) {
          result->Success(Value(false));
          return;
        }
        if (method != "close") {
          if (method == "selectSession") ActivateWindow(wall_window_->GetHandle());
          wall_window_->SendDeckCall(method, copy(), std::move(result));
          return;
        }
        success = wall_window_->SendDeckCall("requestCloseWindow");
      } else {
        result->NotImplemented();
        return;
      }
    } else if (method == "wallReady") {
      FlushDeckCalls();
      success = true;
    } else if (method == "close") {
      const HWND handle = GetHandle();
      success = closing_wall_ || (handle && PostMessageW(handle, kCloseEmptyDeck, 0, 0) != 0);
      closing_wall_ = success;
    } else if (method == "wallCountChanged" || method == "requestConnect" ||
               method == "connectTargets" ||
               method == "popOutSession" || method == "requestFiles" || method == "openSender" ||
               method == "sessionEnded") {
      if (home_->wall_channel_ && home_->GetHandle()) {
        if (method == "requestConnect" || method == "openSender") ActivateWindow(home_->GetHandle());
        home_->wall_channel_->InvokeMethod(method, copy(), std::move(result));
        return;
      }
      if (method == "requestFiles") {
        result->Success();
        return;
      }
    } else {
      result->NotImplemented();
      return;
    }
    result->Success(Value(success));
  });
}

void FlutterWindow::RegisterSessionChannel() {
  auto* messenger = flutter_controller_->engine()->messenger();
  if (!home_) {
    file_channel_ = std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
        messenger, kFileChannel, &flutter::StandardMethodCodec::GetInstance());
    file_channel_->SetMethodCallHandler([this](const auto& call, auto result) {
      const auto& method = call.method_name();
      if (method == "open") {
        result->Success(flutter::EncodableValue(OpenSession(call.arguments(), true)));
      } else if (method == "focus" || method == "requestClose") {
        result->Success(flutter::EncodableValue(
            FocusSession(SessionId(call.arguments()), method == "requestClose", true)));
      } else {
        result->NotImplemented();
      }
    });
  }
  session_channel_ = std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
      messenger, file_deck_ ? kFileChannel : kSessionChannel,
      &flutter::StandardMethodCodec::GetInstance());
  session_channel_->SetMethodCallHandler([this](const auto& call, auto result) {
    const auto& method = call.method_name();
    bool success = false;
    if (!home_ && method == "open") {
      success = OpenSession(call.arguments());
    } else if (!home_ && method == "connectionPrompt") {
      const auto* args = call.arguments()
          ? std::get_if<flutter::EncodableList>(call.arguments()) : nullptr;
      if (args && args->size() == 3 && std::get_if<bool>(&(*args)[1]) &&
          (std::get_if<int32_t>(&args->front()) || std::get_if<int64_t>(&args->front()))) {
        const auto tab = SessionId(&args->front());
        const bool files = std::get<bool>((*args)[1]);
        auto* source = tab == 0 ? wall_window_.get() : SessionFor(tab, files);
        if (source && source->GetHandle() && (tab != 0 || (!files && !source->closing_wall_))) {
          source->SendDeckCall(method, std::make_unique<flutter::EncodableValue>(args->back()),
                               std::move(result));
          return;
        }
      }
    } else if (!home_ && (method == "focus" || method == "requestClose")) {
      success = FocusSession(SessionId(call.arguments()), method == "requestClose");
    } else if (!home_ && method == "imeSettings") {
      if (call.arguments() && std::get_if<flutter::EncodableMap>(call.arguments())) {
        BroadcastSessionSetting(method, *call.arguments());
        success = true;
      }
    } else if (!home_ && (method == "tabShowDeviceCode" || method == "savePasswords")) {
      const auto* enabled = call.arguments() ? std::get_if<bool>(call.arguments()) : nullptr;
      if (enabled) {
        if (method == "tabShowDeviceCode") tab_show_device_code_ = *enabled;
        BroadcastSessionSetting(method, *call.arguments());
        success = true;
      }
    } else if (!home_ && method == "themeMode") {
      const auto* mode = call.arguments()
          ? std::get_if<std::string>(call.arguments()) : nullptr;
      if (mode && (*mode == "system" || *mode == "light" || *mode == "dark")) {
        theme_mode_ = *mode;
        BroadcastSessionSetting(method, flutter::EncodableValue(theme_mode_));
        success = true;
      }
    } else if (home_ && method == "fitFrame") {
      success = FitSessionFrame(GetHandle(), call.arguments());
    } else if (home_ && method == "minimize") {
      ShowWindow(GetHandle(), SW_MINIMIZE);
      success = true;
    } else if (home_ && !file_deck_ && method == "fileTransfer") {
      using Value = flutter::EncodableValue;
      const auto* args = call.arguments()
          ? std::get_if<flutter::EncodableList>(call.arguments()) : nullptr;
      if (!args || args->size() != 3 || !deck_tabs_.count(SessionId(&args->front())) ||
          !home_->file_channel_) {
        result->Success();
        return;
      }
      if (const auto* action = std::get_if<std::string>(&args->back());
          action && *action == "send" && home_->GetHandle()) {
        ActivateWindow(home_->GetHandle());
      }
      std::shared_ptr<flutter::MethodResult<Value>> reply(std::move(result));
      home_->file_channel_->InvokeMethod("fromRemote", std::make_unique<Value>(*call.arguments()),
          std::make_unique<flutter::MethodResultFunctions<Value>>(
              [reply](const Value* value) { value ? reply->Success(*value) : reply->Success(); },
              [reply](const std::string& code, const std::string& message, const Value* details) {
                if (details) reply->Error(code, message, *details);
                else reply->Error(code, message);
              },
              [reply]() { reply->NotImplemented(); }));
      return;
    } else if (home_ && method == "displayPreferences" && call.arguments()) {
      if (!home_->session_channel_) {
        result->Success();
        return;
      }
      using Value = flutter::EncodableValue;
      std::shared_ptr<flutter::MethodResult<Value>> reply(std::move(result));
      home_->session_channel_->InvokeMethod(method, std::make_unique<Value>(*call.arguments()),
          std::make_unique<flutter::MethodResultFunctions<Value>>(
              [reply](const Value* value) { value ? reply->Success(*value) : reply->Success(); },
              [reply](const std::string&, const std::string&, const Value*) { reply->Success(); },
              [reply]() { reply->NotImplemented(); }));
      return;
    } else if (home_ && method == "deckReady") {
      FlushDeckCalls();
      success = true;
    } else if (home_ && !file_deck_ && (method == "dockTab" || method == "dockStatus")) {
      DockTab(call.arguments(), std::move(result), method == "dockStatus");
      return;
    } else if (home_ && method == "tabClosed") {
      success = EndTab(SessionId(call.arguments()));
    } else if (home_ && method == "quickConnect") {
      const auto* target = call.arguments()
          ? std::get_if<flutter::EncodableList>(call.arguments()) : nullptr;
      const auto tab = target
          ? (target->size() == (file_deck_ ? 4u : 2u) ? SessionId(&target->front()) : 0)
          : (file_deck_ ? 0 : SessionId(call.arguments()));
      auto* channel = file_deck_ ? home_->file_channel_.get() : home_->session_channel_.get();
      if (deck_tabs_.count(tab) && channel && home_->GetHandle()) {
        if (target) {
          channel->InvokeMethod(method, std::make_unique<flutter::EncodableValue>(*call.arguments()),
                                std::move(result));
          return;
        }
        ActivateWindow(home_->GetHandle());
        channel->InvokeMethod(
            method, std::make_unique<flutter::EncodableValue>(*call.arguments()));
        success = true;
      }
    } else {
      result->NotImplemented();
      return;
    }
    result->Success(flutter::EncodableValue(success));
  });
}

bool FlutterWindow::OpenSession(const flutter::EncodableValue* arguments, bool files) {
  if (!arguments) return false;
  const auto* map = std::get_if<flutter::EncodableMap>(arguments);
  if (!map) return false;
  const auto id_entry = map->find(flutter::EncodableValue("id"));
  const auto title_entry = map->find(flutter::EncodableValue("title"));
  const auto launch_entry = map->find(flutter::EncodableValue("launch"));
  const auto mode_entry = map->find(flutter::EncodableValue("multiTab"));
  if (id_entry == map->end() || title_entry == map->end() ||
      launch_entry == map->end()) return false;
  const auto id = SessionId(&id_entry->second);
  const auto* title = std::get_if<std::string>(&title_entry->second);
  const auto* launch = std::get_if<std::string>(&launch_entry->second);
  const bool default_mode = true;
  const auto* multi_tab = mode_entry == map->end()
      ? &default_mode : std::get_if<bool>(&mode_entry->second);
  if (id <= 0 || !title || !launch || !multi_tab || launch->empty() ||
      launch->size() > 16384 || SessionFor(id) || SessionFor(id, true) ||
      (files && !*multi_tab)) return false;
  const auto name = SessionTitle(*title);
  if (name.empty()) return false;
  auto& slot = files ? file_deck_window_ : session_deck_;
  const auto deck_entry = map->find(flutter::EncodableValue("inDeck"));
  const auto* requested = deck_entry == map->end() ? nullptr : &deck_entry->second;
  auto* destination = requested ? SessionFor(SessionId(requested), files) : slot.get();
  if (requested && !destination) return false;
  if ((requested || *multi_tab) && destination && destination->GetHandle()) {
    auto& deck = *destination;
    if (deck.deck_tabs_.size() >= kMaxTabs) return false;
    if (!deck.SendDeckCall("addTab", std::make_unique<flutter::EncodableValue>(*launch))) {
      return false;
    }
    deck.deck_tabs_.insert(id);
    ActivateWindow(deck.GetHandle());
    return true;
  }
  flutter::DartProject project(project_);
  project.set_dart_entrypoint_arguments(
      {files ? "--nexdesk-file-transfer-deck" : "--nexdesk-session-deck", *launch});
  const auto role = files ? WindowRole::FileDeck : WindowRole::SessionDeck;
  auto window = std::make_unique<FlutterWindow>(project, role, this, id);
  if (!window->Create(name, GetHandle())) return false;
  if (!theme_mode_.empty()) {
    window->SendDeckCall("themeMode",
        std::make_unique<flutter::EncodableValue>(theme_mode_));
  }
  window->SendDeckCall("tabShowDeviceCode",
      std::make_unique<flutter::EncodableValue>(tab_show_device_code_));
  if (*multi_tab) {
    slot = std::move(window);
  } else {
    standalone_windows_.insert_or_assign(id, std::move(window));
  }
  return true;
}

bool FlutterWindow::FocusSession(int64_t id, bool request_close, bool files) {
  auto* window = SessionFor(id, files);
  if (!window) return false;
  ActivateWindow(window->GetHandle());
  return window->SendDeckCall(
      request_close ? "requestCloseTab" : "selectTab",
      std::make_unique<flutter::EncodableValue>(id));
}

FlutterWindow* FlutterWindow::SessionFor(int64_t id, bool files) const {
  if (files) {
    return file_deck_window_ && file_deck_window_->GetHandle() &&
        file_deck_window_->deck_tabs_.count(id) ? file_deck_window_.get() : nullptr;
  }
  for (const auto& entry : standalone_windows_) {
    if (entry.second->GetHandle() && entry.second->deck_tabs_.count(id)) return entry.second.get();
  }
  if (session_deck_ && session_deck_->GetHandle() && session_deck_->deck_tabs_.count(id)) {
    return session_deck_.get();
  }
  return nullptr;
}

bool FlutterWindow::HasSessionWindows() const {
  if (wall_window_ && wall_window_->GetHandle()) return true;
  if (session_deck_ && session_deck_->GetHandle()) return true;
  if (file_deck_window_ && file_deck_window_->GetHandle()) return true;
  return std::any_of(standalone_windows_.begin(), standalone_windows_.end(),
      [](const auto& entry) { return entry.second->GetHandle() != nullptr; });
}

void FlutterWindow::BroadcastSessionSetting(
    const std::string& method, const flutter::EncodableValue& value) {
  auto update = [&](FlutterWindow* window) {
    if (window && window->GetHandle()) {
      window->SendDeckCall(method, std::make_unique<flutter::EncodableValue>(value));
    }
  };
  update(session_deck_.get());
  update(file_deck_window_.get());
  update(wall_window_.get());
  for (const auto& entry : standalone_windows_) update(entry.second.get());
}

void FlutterWindow::FlushDeckCalls() {
  deck_ready_ = true;
  auto pending = std::move(pending_deck_calls_);
  for (auto& call : pending) {
    SendDeckCall(std::move(call.method), std::move(call.arguments), std::move(call.reply));
  }
}

bool FlutterWindow::SendDeckCall(
    std::string method, std::unique_ptr<flutter::EncodableValue> arguments, Reply reply) {
  auto* channel = role_ == WindowRole::Wall ? wall_channel_.get() : session_channel_.get();
  if (!channel || closing_wall_) {
    if (reply) reply->Success(flutter::EncodableValue(false));
    return false;
  }
  if (deck_ready_) {
    channel->InvokeMethod(method, std::move(arguments), std::move(reply));
    return true;
  }
  // The child isolate loads fonts before it installs its handler. Keep the
  // initial tab commands in order and coalesce repeated settings and actions.
  auto duplicate = [&](const DeckCall& call) {
    return !call.reply && call.method == method &&
           (method == "selectTab" || method == "requestCloseWindow" ||
            method == "tabShowDeviceCode" || method == "themeMode" || method == "imeSettings" ||
            method == "savePasswords" ||
            (method == "requestCloseTab" &&
             SessionId(call.arguments.get()) == SessionId(arguments.get())));
  };
  pending_deck_calls_.erase(
      std::remove_if(pending_deck_calls_.begin(), pending_deck_calls_.end(), duplicate),
      pending_deck_calls_.end());
  pending_deck_calls_.push_back({std::move(method), std::move(arguments), std::move(reply)});
  return true;
}

void FlutterWindow::DockTab(const flutter::EncodableValue* arguments, Reply reply, bool query) {
  using Value = flutter::EncodableValue;
  const auto* args = arguments ? std::get_if<flutter::EncodableList>(arguments) : nullptr;
  const auto id = args && !args->empty() ? SessionId(&args->front()) : 0;
  if (!args || args->size() < 3 || args->size() > 5 || id <= 0 || !home_->session_channel_) {
    reply->Success(Value(false));
    return;
  }
  if (query && !docking_.count(id)) {
    reply->Success(Value(!deck_tabs_.count(id)));
    return;
  }
  if (!query && (!deck_tabs_.count(id) || docking_.count(id))) {
    reply->Success(Value(false));
    return;
  }
  const auto serial = ++next_dock_;
  docking_[id] = serial;
  // The window can be destroyed while another engine is starting. Keep the
  // source tab registered until ownership is acknowledged by the wall.
  std::weak_ptr<bool> lifetime = engine_lifetime_;
  std::shared_ptr<flutter::MethodResult<Value>> result(std::move(reply));
  auto finish = [this, lifetime, id, serial, result](bool accepted) {
    if (lifetime.expired()) return;
    const auto pending = docking_.find(id);
    if (pending == docking_.end() || pending->second != serial) {
      result->Success(Value(false));
      return;
    }
    docking_.erase(pending);
    if (accepted) {
      deck_tabs_.erase(id);
      if (deck_tabs_.empty()) PostMessageW(GetHandle(), kCloseEmptyDeck, 0, 0);
    }
    result->Success(Value(accepted));
  };
  home_->session_channel_->InvokeMethod(query ? "dockStatus" : "acceptDock", std::make_unique<Value>(*arguments),
      std::make_unique<flutter::MethodResultFunctions<Value>>(
          [finish](const Value* response) {
            const auto* accepted = response ? std::get_if<bool>(response) : nullptr;
            finish(accepted && *accepted);
          },
          [finish](const std::string&, const std::string&, const Value*) { finish(false); },
          [finish]() { finish(false); }));
}

bool FlutterWindow::EndTab(int64_t id) {
  if (!deck_tabs_.count(id) || docking_.count(id)) return false;
  // Reply while the engine is alive. A new tab can arrive before destruction.
  const HWND handle = GetHandle();
  if (deck_tabs_.size() == 1 && (!handle || !PostMessageW(handle, kCloseEmptyDeck, 0, 0))) {
    return false;
  }
  deck_tabs_.erase(id);
  NotifyTabEnded(id);
  return true;
}

void FlutterWindow::NotifyTabEnded(int64_t id) {
  if (!home_) return;
  auto* channel = file_deck_ ? home_->file_channel_.get() : home_->session_channel_.get();
  if (!channel) return;
  using Value = flutter::EncodableValue;
  channel->InvokeMethod("closed", std::make_unique<Value>(id));
}

bool FlutterWindow::ConfigureTray(bool enabled) {
  if (enabled == (tray_window_ != nullptr)) return true;
  NOTIFYICONDATAW data{};
  data.cbSize = sizeof(data);
  // The base window clears its handle before calling OnDestroy.
  data.hWnd = enabled ? GetHandle() : tray_window_;
  if (!data.hWnd) return false;
  data.uID = kTrayId;
  if (enabled) {
    data.uFlags = NIF_MESSAGE | NIF_ICON | NIF_TIP;
    data.uCallbackMessage = kTrayEvent;
    data.hIcon = LoadIconW(GetModuleHandleW(nullptr), MAKEINTRESOURCEW(IDI_APP_ICON));
    wcscpy_s(data.szTip, L"邻窗 Twinsill");
  }
  if (!Shell_NotifyIconW(enabled ? NIM_ADD : NIM_DELETE, &data) && enabled) {
    return false;
  }
  tray_window_ = enabled ? data.hWnd : nullptr;
  return true;
}

void FlutterWindow::ShowTrayMenu(HWND window) {
  const HMENU menu = CreatePopupMenu();
  if (!menu) return;
  AppendMenuW(menu, MF_STRING, kOpen, L"打开邻窗 Twinsill");
  AppendMenuW(menu, MF_STRING, kExit, L"退出邻窗 Twinsill");
  POINT point{};
  GetCursorPos(&point);
  SetForegroundWindow(window);
  const UINT chosen = TrackPopupMenu(
      menu, TPM_RETURNCMD | TPM_NONOTIFY | TPM_RIGHTBUTTON,
      point.x, point.y, 0, window, nullptr);
  DestroyMenu(menu);
  if (chosen == kOpen) {
    ActivateWindow(window);
  } else if (chosen == kExit) {
    if (wall_window_ && wall_window_->GetHandle() && !wall_window_->closing_wall_) {
      using Value = flutter::EncodableValue;
      ActivateWindow(wall_window_->GetHandle());
      wall_window_->SendDeckCall("requestCloseWindow", std::make_unique<Value>(true),
          std::make_unique<flutter::MethodResultFunctions<Value>>(
              [window](const Value* reply) {
                const auto* approved = reply ? std::get_if<bool>(reply) : nullptr;
                if (approved && *approved) PostMessageW(window, kExitAfterWall, 0, 0);
              }, nullptr, nullptr));
      return;
    }
    DestroyWindow(window);
  }
}

void FlutterWindow::RegisterBackgroundChannel() {
  background_channel_ = std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
      flutter_controller_->engine()->messenger(), "dev.nexdesk/background",
      &flutter::StandardMethodCodec::GetInstance());
  background_channel_->SetMethodCallHandler([this](const auto& call, auto result) {
    const auto& name = call.method_name();
    if (name == "appVersion") {
      const auto version = ApplicationVersion();
      if (version.empty()) result->Success();
      else result->Success(flutter::EncodableValue(version));
      return;
    }
    if (name == "status") {
      result->Success(flutter::EncodableValue(flutter::EncodableMap{
        {flutter::EncodableValue("traySupported"), flutter::EncodableValue(true)},
        {flutter::EncodableValue("trayEnabled"), flutter::EncodableValue(tray_window_ != nullptr)},
        {flutter::EncodableValue("startupSupported"), flutter::EncodableValue(true)},
        {flutter::EncodableValue("startupEnabled"), flutter::EncodableValue(StartsAtLogin())},
      }));
      return;
    }
    const bool* enabled = call.arguments() ? std::get_if<bool>(call.arguments()) : nullptr;
    if (!enabled) {
      result->Error("argument");
    } else if (name == "setStartup") {
      if (ConfigureStartup(*enabled)) result->Success();
      else result->Error("startup");
    } else if (name == "setTray") {
      const bool previous = tray_window_ != nullptr;
      if (ConfigureTray(*enabled) && StoreTrayPreference(*enabled)) result->Success();
      else {
        ConfigureTray(previous);
        result->Error("tray");
      }
    } else {
      result->NotImplemented();
    }
  });
}

UINT TwinsillActivateMessage() {
  static const UINT message = RegisterWindowMessageW(L"dev.nexdesk.twinsill.activate");
  return message;
}

LRESULT
FlutterWindow::MessageHandler(HWND hwnd, UINT const message,
                              WPARAM const wparam,
                              LPARAM const lparam) noexcept {
  if (message == WM_ACTIVATE) {
    // Window activation can precede Dart's lifecycle notification.
    SetRemoteImeSuppressed(remote_ime_requested_ && LOWORD(wparam) != WA_INACTIVE &&
                           !HIWORD(wparam));
  } else if (message == WM_DESTROY) {
    // Win32Window clears its HWND before OnDestroy.
    remote_ime_requested_ = false;
    SetRemoteImeSuppressed(false);
  }
  if (message == WM_GETMINMAXINFO ||
      (message == WM_SYSCOMMAND && (wparam & 0xfff0) == SC_MAXIMIZE)) {
    return Win32Window::MessageHandler(hwnd, message, wparam, lparam);
  }
  if (!home_ && message != 0 && message == TwinsillActivateMessage()) {
    ActivateWindow(hwnd);
    return 0;
  }
  if (message == kExitAfterWall && !home_) {
    DestroyWindow(hwnd);
    return 0;
  }
  if (message == kCloseEmptyDeck && home_) {
    if (deck_tabs_.empty()) DestroyWindow(hwnd);
    return 0;
  }
  if (message == kDeckClosed && !home_) {
    if (wall_window_ && !wall_window_->GetHandle()) wall_window_.reset();
    if (session_deck_ && !session_deck_->GetHandle()) session_deck_.reset();
    if (file_deck_window_ && !file_deck_window_->GetHandle()) file_deck_window_.reset();
    for (auto it = standalone_windows_.begin(); it != standalone_windows_.end();) {
      if (!it->second->GetHandle()) it = standalone_windows_.erase(it);
      else ++it;
    }
    return 0;
  }
  if (message == WM_CLOSE) {
    if (home_ && session_channel_ && (!deck_tabs_.empty() || role_ == WindowRole::Wall)) {
      SendDeckCall("requestCloseWindow");
      return 0;
    }
    if (!home_ && (tray_window_ || HasSessionWindows())) {
      ShowWindow(hwnd, tray_window_ ? SW_HIDE : SW_MINIMIZE);
      return 0;
    }
  }
  if (tray_window_ && message == kTrayEvent && wparam == kTrayId) {
    if (lparam == WM_RBUTTONUP) ShowTrayMenu(hwnd);
    else if (lparam == WM_LBUTTONUP || lparam == WM_LBUTTONDBLCLK) {
      ActivateWindow(hwnd);
    }
    return 0;
  }
  if (taskbar_created_ != 0 && message == taskbar_created_) {
    const bool was_in_tray = tray_window_ != nullptr;
    tray_window_ = nullptr;
    const bool restored = TrayPreference() && ConfigureTray(true);
    if (was_in_tray && !restored) ActivateWindow(hwnd);
    return 0;
  }
  if (message == PreviewTexture::WM_APP_FRAME_READY && preview_texture_) {
    preview_texture_->OnFrameReady(static_cast<uint64_t>(wparam), lparam);
    return 0;
  }
  if (message == WM_TIMER && preview_texture_ &&
      preview_texture_->OnTimer(wparam)) {
    return 0;
  }
  if (message == WM_DROPFILES) {
    if (preview_texture_) preview_texture_->OnFileDrop(wparam);
    else DragFinish(reinterpret_cast<HDROP>(wparam));
    return 0;
  }
  if (spec_.allow_maximize && message == WM_SIZE && window_channel_ &&
      wparam != SIZE_MINIMIZED) {
    const bool maximized = IsZoomed(hwnd) != 0;
    if (maximized_ != maximized) {
      maximized_ = maximized;
      window_channel_->InvokeMethod(
          "maximizedChanged", std::make_unique<flutter::EncodableValue>(maximized));
    }
  }
  // Give Flutter, including plugins, an opportunity to handle window messages.
  if (flutter_controller_) {
    std::optional<LRESULT> result =
        flutter_controller_->HandleTopLevelWindowProc(hwnd, message, wparam,
                                                      lparam);
    if (result) {
      return *result;
    }
  }

  switch (message) {
    case WM_FONTCHANGE:
      if (flutter_controller_) flutter_controller_->engine()->ReloadSystemFonts();
      break;
  }

  return Win32Window::MessageHandler(hwnd, message, wparam, lparam);
}
