#include <flutter/dart_project.h>
#include <flutter/flutter_view_controller.h>
#include <flutter_windows.h>
#include <ole2.h>
#include <windows.h>

#include <algorithm>
#include <memory>

#include "flutter_window.h"
#include "utils.h"

namespace {
constexpr wchar_t kMainWindowTitle[] = L"邻窗 Twinsill";
constexpr wchar_t kSingleInstance[] = L"Local\\dev.nexdesk.twinsill.single-instance";

struct OleApartment {
  const HRESULT initialized = ::OleInitialize(nullptr);
  ~OleApartment() { if (SUCCEEDED(initialized)) ::OleUninitialize(); }
};

void ActivatePreviousInstance() {
  const UINT message = TwinsillActivateMessage();
  if (!message) return;
  if (const HWND window = FindWindowW(nullptr, kMainWindowTitle)) {
    DWORD process = 0;
    GetWindowThreadProcessId(window, &process);
    if (process) AllowSetForegroundWindow(process);
  }
  PostMessageW(HWND_BROADCAST, message, 0, 0);
}

bool CreateMainWindow(FlutterWindow& window) {
  constexpr int kWidth = 1160;
  constexpr int kHeight = 720;
  RECT work{};
  if (!::SystemParametersInfoW(SPI_GETWORKAREA, 0, &work, 0) ||
      work.right <= work.left || work.bottom <= work.top) {
    return window.Create(kMainWindowTitle, {10, 10}, {kWidth, kHeight});
  }

  const HMONITOR monitor = ::MonitorFromPoint({0, 0}, MONITOR_DEFAULTTOPRIMARY);
  const int dpi = static_cast<int>(FlutterDesktopGetDpiForMonitor(monitor));
  const LONG work_width = work.right - work.left;
  const LONG work_height = work.bottom - work.top;
  const LONG width = (std::min<LONG>)(MulDiv(kWidth, dpi, 96), work_width * 9 / 10);
  const LONG height = (std::min<LONG>)(MulDiv(kHeight, dpi, 96), work_height * 9 / 10);
  const LONG left = work.left + (work_width - width) / 2;
  const LONG top = work.top + (work_height - height) / 2;
  return window.CreateAtPixelBounds(kMainWindowTitle, {left, top, left + width, top + height});
}

}  // namespace

int APIENTRY wWinMain(_In_ HINSTANCE instance, _In_opt_ HINSTANCE prev,
                      _In_ wchar_t *command_line, _In_ int show_command) {
  const HANDLE mutex = CreateMutexW(nullptr, FALSE, kSingleInstance);
  const DWORD mutex_status = GetLastError();
  if (!mutex) return EXIT_FAILURE;
  const std::unique_ptr<void, decltype(&CloseHandle)> instance_lock(mutex, CloseHandle);
  if (mutex_status == ERROR_ALREADY_EXISTS) {
    ActivatePreviousInstance();
    return EXIT_SUCCESS;
  }

  // Attach to console when present (e.g., 'flutter run') or create a
  // new console when running with a debugger.
  if (!::AttachConsole(ATTACH_PARENT_PROCESS) && ::IsDebuggerPresent()) {
    CreateAndAttachConsole();
  }

  // Keep the STA and OLE drag/drop alive until all windows are gone.
  const OleApartment ole;

  flutter::DartProject project(L"data");

  std::vector<std::string> command_line_arguments =
      GetCommandLineArguments();

  project.set_dart_entrypoint_arguments(std::move(command_line_arguments));

  FlutterWindow window(project);
  if (!CreateMainWindow(window)) {
    return EXIT_FAILURE;
  }
  window.SetQuitOnClose(true);

  ::MSG msg;
  while (::GetMessage(&msg, nullptr, 0, 0)) {
    ::TranslateMessage(&msg);
    ::DispatchMessage(&msg);
  }

  return EXIT_SUCCESS;
}
