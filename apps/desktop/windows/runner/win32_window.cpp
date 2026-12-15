#include "win32_window.h"

#include <commctrl.h>
#include <dwmapi.h>
#include <flutter_windows.h>
#include <windowsx.h>
#include <algorithm>

#include "resource.h"

#pragma comment(lib, "comctl32.lib")

namespace {

/// Window attribute that enables dark mode window decorations.
///
/// Redefined in case the developer's machine has a Windows SDK older than
/// version 10.0.22000.0.
/// See: https://docs.microsoft.com/windows/win32/api/dwmapi/ne-dwmapi-dwmwindowattribute
#ifndef DWMWA_USE_IMMERSIVE_DARK_MODE
#define DWMWA_USE_IMMERSIVE_DARK_MODE 20
#endif

constexpr const wchar_t kWindowClassName[] = L"FLUTTER_RUNNER_WIN32_WINDOW";

/// Registry key for app theme preference.
///
/// A value of 0 indicates apps should use dark mode. A non-zero or missing
/// value indicates apps should use light mode.
constexpr const wchar_t kGetPreferredBrightnessRegKey[] =
  L"Software\\Microsoft\\Windows\\CurrentVersion\\Themes\\Personalize";
constexpr const wchar_t kGetPreferredBrightnessRegValue[] = L"AppsUseLightTheme";

// The number of Win32Window objects that currently exist.
static int g_active_window_count = 0;

using EnableNonClientDpiScaling = BOOL __stdcall(HWND hwnd);

constexpr char kWindowKey[] = "Software\\NexDesk";

// Store one versioned value per role. Only the display locator uses physical pixels.
struct Placement {
  DWORD version;
  RECT monitor;
  int x, y, width, height;
  DWORD maximized;
};

int MonitorDpi(HMONITOR monitor) {
  const int dpi = monitor ? static_cast<int>(FlutterDesktopGetDpiForMonitor(monitor)) : 0;
  return dpi > 0 ? dpi : 96;
}

void ExtendFrame(HWND window) {
  const MARGINS margins{0, 0, 1, 0};
  DwmExtendFrameIntoClientArea(window, &margins);
}

bool HasResizeFrame(HWND window) {
  return (GetWindowLongPtrW(window, GWL_STYLE) & WS_THICKFRAME) != 0;
}

void FitMaximizedClient(HWND window, RECT& client) {
  if (!HasResizeFrame(window) || !IsZoomed(window)) return;
  MONITORINFO monitor{};
  monitor.cbSize = sizeof(monitor);
  if (GetMonitorInfoW(MonitorFromRect(&client, MONITOR_DEFAULTTONEAREST),
                      &monitor)) {
    RECT visible{};
    if (IntersectRect(&visible, &client, &monitor.rcWork)) client = visible;
  }
}

LRESULT FrameHitTest(HWND window, LPARAM point) {
  RECT bounds{};
  // Fullscreen removes WS_THICKFRAME. Flutter must receive the screen edges,
  // including the narrow hover target that reveals the session tabs.
  if (!HasResizeFrame(window) || IsZoomed(window) ||
      !GetWindowRect(window, &bounds)) return HTCLIENT;

  const UINT dpi = GetDpiForWindow(window);
  const int padding = GetSystemMetricsForDpi(SM_CXPADDEDBORDER, dpi);
  const int horizontal = GetSystemMetricsForDpi(SM_CXSIZEFRAME, dpi) + padding;
  const int vertical = GetSystemMetricsForDpi(SM_CYSIZEFRAME, dpi) + padding;
  const int x = GET_X_LPARAM(point);
  const int y = GET_Y_LPARAM(point);
  const bool left = x < bounds.left + horizontal;
  const bool right = x >= bounds.right - horizontal;
  if (y < bounds.top + vertical) {
    return left ? HTTOPLEFT : right ? HTTOPRIGHT : HTTOP;
  }
  if (y >= bounds.bottom - vertical) {
    return left ? HTBOTTOMLEFT : right ? HTBOTTOMRIGHT : HTBOTTOM;
  }
  return left ? HTLEFT : right ? HTRIGHT : HTCLIENT;
}

LRESULT CALLBACK FrameChildProc(HWND window, UINT message, WPARAM wparam,
                                LPARAM lparam, UINT_PTR id, DWORD_PTR parent) {
  if (message == WM_NCHITTEST &&
      FrameHitTest(reinterpret_cast<HWND>(parent), lparam) != HTCLIENT) {
    // The Flutter child fills the client area. Give resize hits to its parent.
    return HTTRANSPARENT;
  }
  if (message == WM_NCDESTROY) RemoveWindowSubclass(window, FrameChildProc, id);
  return DefSubclassProc(window, message, wparam, lparam);
}

// Dynamically loads the |EnableNonClientDpiScaling| from the User32 module.
// This API is only needed for PerMonitor V1 awareness mode.
void EnableFullDpiSupportIfAvailable(HWND hwnd) {
  HMODULE user32_module = LoadLibraryA("User32.dll");
  if (!user32_module) {
    return;
  }
  auto enable_non_client_dpi_scaling =
      reinterpret_cast<EnableNonClientDpiScaling*>(
          GetProcAddress(user32_module, "EnableNonClientDpiScaling"));
  if (enable_non_client_dpi_scaling != nullptr) {
    enable_non_client_dpi_scaling(hwnd);
  }
  FreeLibrary(user32_module);
}

}  // namespace

// Manages the Win32Window's window class registration.
class WindowClassRegistrar {
 public:
  ~WindowClassRegistrar() = default;

  // Returns the singleton registrar instance.
  static WindowClassRegistrar* GetInstance() {
    if (!instance_) {
      instance_ = new WindowClassRegistrar();
    }
    return instance_;
  }

  // Returns the name of the window class, registering the class if it hasn't
  // previously been registered.
  const wchar_t* GetWindowClass();

  // Unregisters the window class. Should only be called if there are no
  // instances of the window.
  void UnregisterWindowClass();

 private:
  WindowClassRegistrar() = default;

  static WindowClassRegistrar* instance_;

  bool class_registered_ = false;
};

WindowClassRegistrar* WindowClassRegistrar::instance_ = nullptr;

const wchar_t* WindowClassRegistrar::GetWindowClass() {
  if (!class_registered_) {
    WNDCLASSEXW window_class{};
    window_class.cbSize = sizeof(window_class);
    window_class.hCursor = LoadCursor(nullptr, IDC_ARROW);
    window_class.lpszClassName = kWindowClassName;
    window_class.style = CS_HREDRAW | CS_VREDRAW;
    window_class.cbClsExtra = 0;
    window_class.cbWndExtra = 0;
    window_class.hInstance = GetModuleHandle(nullptr);
    window_class.hIcon =
        LoadIcon(window_class.hInstance, MAKEINTRESOURCE(IDI_APP_ICON));
    window_class.hIconSm = static_cast<HICON>(LoadImageW(
        window_class.hInstance, MAKEINTRESOURCEW(IDI_APP_ICON), IMAGE_ICON,
        GetSystemMetrics(SM_CXSMICON), GetSystemMetrics(SM_CYSMICON), LR_SHARED));
    window_class.hbrBackground = 0;
    window_class.lpszMenuName = nullptr;
    window_class.lpfnWndProc = Win32Window::WndProc;
    RegisterClassExW(&window_class);
    class_registered_ = true;
  }
  return kWindowClassName;
}

void WindowClassRegistrar::UnregisterWindowClass() {
  UnregisterClass(kWindowClassName, nullptr);
  class_registered_ = false;
}

Win32Window::Win32Window(WindowRole role)
    : role_(role), spec_(nexdesk::SpecFor(role)),
      custom_frame_(role != WindowRole::HostNotice),
      no_activate_(role == WindowRole::HostNotice) {
  ++g_active_window_count;
}

Win32Window::~Win32Window() {
  --g_active_window_count;
  Destroy();
}

bool Win32Window::Create(const std::wstring& title, HWND home) {
  Placement saved{};
  DWORD length = sizeof(saved);
  HMONITOR monitor = nullptr;
  const bool stored = RegGetValueA(HKEY_CURRENT_USER, kWindowKey, spec_.name,
      RRF_RT_REG_BINARY, nullptr, &saved, &length) == ERROR_SUCCESS &&
      length == sizeof(saved) && saved.version == 1 && saved.width > 0 &&
      saved.height > 0 && !IsRectEmpty(&saved.monitor);
  if (stored) monitor = MonitorFromRect(&saved.monitor, MONITOR_DEFAULTTONULL);
  const bool restore = monitor != nullptr;
  if (!monitor) {
    monitor = !stored && home ? MonitorFromWindow(home, MONITOR_DEFAULTTONEAREST)
                              : MonitorFromPoint({0, 0}, MONITOR_DEFAULTTOPRIMARY);
  }
  MONITORINFO info{sizeof(info)};
  if (!GetMonitorInfoW(monitor, &info)) return false;
  const auto& work = info.rcWork;
  const int scale = MonitorDpi(monitor);
  const nexdesk::WindowBounds previous{
      saved.x, saved.y, saved.width, saved.height, saved.maximized != 0};
  const auto placed = nexdesk::InitialBounds(
      role_, MulDiv(work.right - work.left, 96, scale),
      MulDiv(work.bottom - work.top, 96, scale), restore ? &previous : nullptr);
  restore_maximized_ = placed.maximized;
  const LONG width = MulDiv(placed.width, scale, 96);
  const LONG height = MulDiv(placed.height, scale, 96);
  const LONG left = std::min(work.right - width, work.left + MulDiv(placed.x, scale, 96));
  const LONG top = std::min(work.bottom - height, work.top + MulDiv(placed.y, scale, 96));
  return CreateAtPixelBounds(title, {left, top, left + width, top + height});
}

void Win32Window::SavePlacement(HWND window) const {
  // Fullscreen presentation removes WS_THICKFRAME and temporarily covers the monitor.
  if (!shown_ || no_activate_ || !HasResizeFrame(window)) return;
  WINDOWPLACEMENT placement{sizeof(placement)};
  if (!GetWindowPlacement(window, &placement) || IsRectEmpty(&placement.rcNormalPosition)) return;
  // Use the restore rectangle even while iconic. A minimized HWND may no
  // longer have the position or DPI of its normal window.
  const auto monitor = MonitorFromRect(&placement.rcNormalPosition, MONITOR_DEFAULTTONEAREST);
  MONITORINFO info{sizeof(info)};
  if (!GetMonitorInfoW(monitor, &info)) return;
  const auto& rect = placement.rcNormalPosition;
  const int dpi = MonitorDpi(monitor);
  // rcNormalPosition uses workspace coordinates in both states. Subtract
  // rcMonitor here and add rcWork on restore to account for a taskbar once.
  const bool maximized = spec_.allow_maximize &&
      (placement.showCmd == SW_SHOWMAXIMIZED ||
       (IsIconic(window) && (placement.flags & WPF_RESTORETOMAXIMIZED)));
  const Placement saved{1, info.rcMonitor,
      MulDiv(rect.left - info.rcMonitor.left, 96, dpi),
      MulDiv(rect.top - info.rcMonitor.top, 96, dpi),
      MulDiv(rect.right - rect.left, 96, dpi),
      MulDiv(rect.bottom - rect.top, 96, dpi), maximized ? 1u : 0u};
  RegSetKeyValueA(HKEY_CURRENT_USER, kWindowKey, spec_.name,
                  REG_BINARY, &saved, sizeof(saved));
}

bool Win32Window::CreateAtPixelBounds(const std::wstring& title,
                                     const RECT& bounds) {
  Destroy();
  shown_ = false;
  const wchar_t* window_class =
      WindowClassRegistrar::GetInstance()->GetWindowClass();

  const DWORD ex_style = no_activate_
      ? WS_EX_TOPMOST | WS_EX_NOACTIVATE | WS_EX_TOOLWINDOW : 0;
  DWORD style = no_activate_ ? WS_POPUP : WS_OVERLAPPEDWINDOW;
  if (!spec_.allow_maximize) style &= ~WS_MAXIMIZEBOX;
  if (restore_maximized_) style |= WS_MAXIMIZE;
  HWND window = CreateWindowExW(
      ex_style, window_class, title.c_str(), style,
      bounds.left, bounds.top, bounds.right - bounds.left,
      bounds.bottom - bounds.top,
      nullptr, nullptr, GetModuleHandle(nullptr), this);

  if (!window) {
    return false;
  }

  UpdateTheme(window);
  if (custom_frame_) {
    ExtendFrame(window);
    const DWORD round = 2;  // DWMWCP_ROUND on Windows 11.
    DwmSetWindowAttribute(window, 33, &round, sizeof(round));
    SetWindowPos(window, nullptr, 0, 0, 0, 0,
                 SWP_FRAMECHANGED | SWP_NOMOVE | SWP_NOSIZE | SWP_NOZORDER |
                     SWP_NOACTIVATE);
  }

  return OnCreate();
}

bool Win32Window::Show() {
  shown_ = true;
  return ShowWindow(window_handle_, no_activate_ ? SW_SHOWNOACTIVATE :
                    restore_maximized_ ? SW_SHOWMAXIMIZED : SW_SHOWNORMAL);
}

// static
LRESULT CALLBACK Win32Window::WndProc(HWND const window,
                                      UINT const message,
                                      WPARAM const wparam,
                                      LPARAM const lparam) noexcept {
  if (message == WM_NCCREATE) {
    auto window_struct = reinterpret_cast<CREATESTRUCT*>(lparam);
    SetWindowLongPtr(window, GWLP_USERDATA,
                     reinterpret_cast<LONG_PTR>(window_struct->lpCreateParams));

    auto that = static_cast<Win32Window*>(window_struct->lpCreateParams);
    EnableFullDpiSupportIfAvailable(window);
    that->window_handle_ = window;
  } else if (Win32Window* that = GetThisFromHandle(window)) {
    if (that->custom_frame_) {
      if (message == WM_SHOWWINDOW && wparam) that->shown_ = true;
      if (message == WM_ENTERSIZEMOVE) that->sizing_ = true;
      if (message == WM_EXITSIZEMOVE) that->sizing_ = false;
      // Capture close even when Flutter or the tray consumes it. During a
      // live resize write only once, when the user releases the frame.
      if (message == WM_EXITSIZEMOVE || message == WM_CLOSE || message == WM_DESTROY ||
          (message == WM_SIZE && !that->sizing_ &&
           (wparam == SIZE_RESTORED || wparam == SIZE_MAXIMIZED))) {
        that->SavePlacement(window);
      }
      if (message == WM_NCCALCSIZE && wparam && lparam) {
        auto* dimensions = reinterpret_cast<NCCALCSIZE_PARAMS*>(lparam);
        FitMaximizedClient(window, dimensions->rgrc[0]);
        return 0;
      }
      if (message == WM_NCHITTEST) return FrameHitTest(window, lparam);
      if (message == WM_DWMCOMPOSITIONCHANGED) ExtendFrame(window);
    }
    return that->MessageHandler(window, message, wparam, lparam);
  }

  return DefWindowProc(window, message, wparam, lparam);
}

LRESULT
Win32Window::MessageHandler(HWND hwnd,
                            UINT const message,
                            WPARAM const wparam,
                            LPARAM const lparam) noexcept {
  switch (message) {
    case WM_SYSCOMMAND:
      if (!spec_.allow_maximize && (wparam & 0xfff0) == SC_MAXIMIZE) return 0;
      break;
    case WM_GETMINMAXINFO: {
      const auto result = DefWindowProc(hwnd, message, wparam, lparam);
      if (no_activate_ || !HasResizeFrame(hwnd)) return result;
      auto* limits = reinterpret_cast<MINMAXINFO*>(lparam);
      // WM_DPICHANGED may still be in flight during a cross-monitor drag.
      const auto monitor = MonitorFromWindow(hwnd, MONITOR_DEFAULTTONEAREST);
      const int dpi = MonitorDpi(monitor);
      auto pixels = [dpi](int logical) -> LONG { return MulDiv(logical, dpi, 96); };
      auto effective = spec_;
      MONITORINFO info{sizeof(info)};
      if (GetMonitorInfoW(monitor, &info)) {
        const auto& work = info.rcWork;
        effective = nexdesk::LimitsFor(role_, MulDiv(work.right - work.left, 96, dpi),
                                       MulDiv(work.bottom - work.top, 96, dpi));
      }
      limits->ptMinTrackSize = {pixels(effective.min_width), pixels(effective.min_height)};
      if (spec_.max_width) limits->ptMaxTrackSize.x = pixels(spec_.max_width);
      if (spec_.max_height) limits->ptMaxTrackSize.y = pixels(spec_.max_height);
      return result;
    }
    case WM_DESTROY:
      window_handle_ = nullptr;
      Destroy();
      if (quit_on_close_) {
        PostQuitMessage(0);
      }
      return 0;

    case WM_DPICHANGED: {
      auto newRectSize = reinterpret_cast<RECT*>(lparam);
      LONG newWidth = newRectSize->right - newRectSize->left;
      LONG newHeight = newRectSize->bottom - newRectSize->top;

      SetWindowPos(hwnd, nullptr, newRectSize->left, newRectSize->top, newWidth,
                   newHeight, SWP_NOZORDER | SWP_NOACTIVATE);

      return 0;
    }
    case WM_SIZE: {
      RECT rect = GetClientArea();
      if (child_content_ != nullptr) {
        // Size and position the child window.
        MoveWindow(child_content_, rect.left, rect.top, rect.right - rect.left,
                   rect.bottom - rect.top, TRUE);
      }
      return 0;
    }

    case WM_ACTIVATE:
      if (LOWORD(wparam) != WA_INACTIVE && !no_activate_ && child_content_ != nullptr) {
        SetFocus(child_content_);
      }
      return 0;

    case WM_MOUSEACTIVATE:
      if (no_activate_) return MA_NOACTIVATE;
      break;

    case WM_DWMCOLORIZATIONCOLORCHANGED:
      UpdateTheme(hwnd);
      return 0;
  }

  return DefWindowProc(hwnd, message, wparam, lparam);
}

void Win32Window::Destroy() {
  child_content_ = nullptr;
  OnDestroy();

  if (window_handle_) {
    DestroyWindow(window_handle_);
    window_handle_ = nullptr;
  }
  if (g_active_window_count == 0) {
    WindowClassRegistrar::GetInstance()->UnregisterWindowClass();
  }
}

Win32Window* Win32Window::GetThisFromHandle(HWND const window) noexcept {
  return reinterpret_cast<Win32Window*>(
      GetWindowLongPtr(window, GWLP_USERDATA));
}

void Win32Window::SetChildContent(HWND content) {
  child_content_ = content;
  SetParent(content, window_handle_);
  if (custom_frame_) {
    SetWindowSubclass(content, FrameChildProc, 1,
                      reinterpret_cast<DWORD_PTR>(window_handle_));
  }
  RECT frame = GetClientArea();

  MoveWindow(content, frame.left, frame.top, frame.right - frame.left,
             frame.bottom - frame.top, true);

  if (!no_activate_) SetFocus(child_content_);
}

RECT Win32Window::GetClientArea() {
  RECT frame;
  GetClientRect(window_handle_, &frame);
  return frame;
}

HWND Win32Window::GetHandle() {
  return window_handle_;
}

void Win32Window::SetQuitOnClose(bool quit_on_close) {
  quit_on_close_ = quit_on_close;
}

bool Win32Window::OnCreate() {
  // No-op; provided for subclasses.
  return true;
}

void Win32Window::OnDestroy() {
  // No-op; provided for subclasses.
}

void Win32Window::UpdateTheme(HWND const window) {
  DWORD light_mode;
  DWORD light_mode_size = sizeof(light_mode);
  LSTATUS result = RegGetValue(HKEY_CURRENT_USER, kGetPreferredBrightnessRegKey,
                               kGetPreferredBrightnessRegValue,
                               RRF_RT_REG_DWORD, nullptr, &light_mode,
                               &light_mode_size);

  if (result == ERROR_SUCCESS) {
    BOOL enable_dark_mode = light_mode == 0;
    DwmSetWindowAttribute(window, DWMWA_USE_IMMERSIVE_DARK_MODE,
                          &enable_dark_mode, sizeof(enable_dark_mode));
  }
}
