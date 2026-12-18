#include "../privacy.h"
#define NOMINMAX
#include <windows.h>
#include <dwmapi.h>
#include <mmdeviceapi.h>
#include <endpointvolume.h>
#include <wrl/client.h>
#include <atomic>
#include <memory>
#include <mutex>
#include <new>

using Microsoft::WRL::ComPtr;

namespace {
struct Endpoint {
  ComPtr<IMMDeviceEnumerator> enumerator;
  ComPtr<IAudioEndpointVolume> volume;
  LPWSTR id = nullptr;
  ~Endpoint() {
    CoTaskMemFree(id);
    volume.Reset();
    enumerator.Reset();
    CoUninitialize();
  }
};
constexpr wchar_t kClass[] = L"TwinsillLocalPrivacyNotice";
constexpr DWORD kExclude = 0x00000011; // WDA_EXCLUDEFROMCAPTURE
std::mutex owner;
HANDLE ready = nullptr, stop = nullptr, thread = nullptr;
std::atomic<bool> visible{false};

bool resize(HWND window) {
  int width = GetSystemMetrics(SM_CXVIRTUALSCREEN);
  int height = GetSystemMetrics(SM_CYVIRTUALSCREEN);
  return width > 0 && height > 0 && SetWindowPos(window, HWND_TOPMOST,
    GetSystemMetrics(SM_XVIRTUALSCREEN), GetSystemMetrics(SM_YVIRTUALSCREEN),
    width, height, SWP_NOACTIVATE);
}
LRESULT CALLBACK notice(HWND window, UINT msg, WPARAM w, LPARAM l) {
  switch (msg) {
    case WM_HOTKEY:
    case WM_CLOSE:
      SetEvent(stop);
      return 0;
    case WM_DISPLAYCHANGE:
      if (!resize(window)) SetEvent(stop);
      InvalidateRect(window, nullptr, TRUE);
      return 0;
    case WM_PAINT: {
      PAINTSTRUCT ps{};
      HDC dc = BeginPaint(window, &ps);
      RECT r{};
      GetClientRect(window, &r);
      FillRect(dc, &r, static_cast<HBRUSH>(GetStockObject(BLACK_BRUSH)));
      SetBkMode(dc, TRANSPARENT);
      SetTextColor(dc, RGB(245,245,245));
      // Keep the notice on the primary display even with disjoint monitors.
      r.left = -GetSystemMetrics(SM_XVIRTUALSCREEN);
      r.top = -GetSystemMetrics(SM_YVIRTUALSCREEN);
      r.right = r.left + GetSystemMetrics(SM_CXSCREEN);
      r.bottom = r.top + GetSystemMetrics(SM_CYSCREEN);
      DrawTextW(dc, L"Twinsill  \u6b63\u5728\u8fdc\u7a0b\u63a7\u5236  |  Ctrl + Alt + Shift + P  \u9000\u51fa\u9690\u79c1\u5c4f",
        -1, &r, DT_SINGLELINE | DT_CENTER | DT_VCENTER | DT_NOPREFIX);
      EndPaint(window, &ps);
      return 0;
    }
    default: return DefWindowProcW(window,msg,w,l);
  }
}

bool onDesktop() {
  HDESK desktop = OpenInputDesktop(0, FALSE, DESKTOP_READOBJECTS);
  if (!desktop) return false;
  wchar_t name[256]{};
  DWORD used = 0;
  bool ok = GetUserObjectInformationW(desktop, UOI_NAME, name, sizeof(name), &used)
         && _wcsicmp(name, L"Default")==0;
  CloseDesktop(desktop);
  return ok;
}

DWORD WINAPI runNotice(void*) {
  SetThreadDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
  WNDCLASSW wc{};
  wc.hInstance = GetModuleHandleW(nullptr);
  wc.lpfnWndProc = notice;
  wc.lpszClassName = kClass;
  wc.hbrBackground = static_cast<HBRUSH>(GetStockObject(BLACK_BRUSH));
  if (!RegisterClassW(&wc)) { SetEvent(ready); return 0; }
  // GetWindowDisplayAffinity requires a layered window composed by DWM.
  HWND window = CreateWindowExW(WS_EX_TOPMOST | WS_EX_TOOLWINDOW | WS_EX_LAYERED |
      WS_EX_TRANSPARENT | WS_EX_NOACTIVATE,
      kClass, L"Twinsill", WS_POPUP, 0,0,0,0, nullptr,nullptr,wc.hInstance,nullptr);
  DWORD affinity = 0;
  if (window && onDesktop() && resize(window) &&
      SetLayeredWindowAttributes(window, 0, 255, LWA_ALPHA) &&
      RegisterHotKey(window, 1, MOD_CONTROL|MOD_ALT|MOD_SHIFT|MOD_NOREPEAT, 'P') &&
      SetWindowDisplayAffinity(window,kExclude) &&
      GetWindowDisplayAffinity(window,&affinity) && affinity==kExclude &&
      WaitForSingleObject(stop,0)==WAIT_TIMEOUT) {
    ShowWindow(window,SW_SHOWNOACTIVATE);
    UpdateWindow(window);
    visible = IsWindowVisible(window) && SUCCEEDED(DwmFlush());
  }
  SetEvent(ready);
  while (visible) {
    DWORD wake = MsgWaitForMultipleObjects(1,&stop,FALSE,250,QS_ALLINPUT);
    if (wake==WAIT_OBJECT_0 || wake==WAIT_FAILED) break;
    if (!onDesktop() ||
        !GetWindowDisplayAffinity(window,&affinity) || affinity!=kExclude || !IsWindowVisible(window)) break;
    MSG msg{};
    while (PeekMessageW(&msg,nullptr,0,0,PM_REMOVE)) {
      TranslateMessage(&msg);
      DispatchMessageW(&msg);
      if (WaitForSingleObject(stop,0)==WAIT_OBJECT_0) break;
    }
  }
  if (window) {
    UnregisterHotKey(window,1);
    DestroyWindow(window);
  }
  visible = false;
  UnregisterClassW(kClass,wc.hInstance);
  return 0;
}
void closeNotice() {
  if (stop) SetEvent(stop);
  // Keep the events alive for the UI thread if a compositor call is stalled.
  if (thread && WaitForSingleObject(thread, 2000) != WAIT_OBJECT_0) return;
  if (thread) CloseHandle(thread);
  if (ready) CloseHandle(ready);
  if (stop) CloseHandle(stop);
  ready=stop=thread=nullptr;
}
} // namespace

extern "C" int nexdesk_privacy_supported() {
  auto version=reinterpret_cast<LONG(WINAPI*)(OSVERSIONINFOW*)>(
    GetProcAddress(GetModuleHandleW(L"ntdll.dll"),"RtlGetVersion"));
  OSVERSIONINFOW os{}; os.dwOSVersionInfoSize=sizeof(os);
  BOOL composed=FALSE;
  return version && version(&os)==0 && os.dwBuildNumber>=19041 &&
         SUCCEEDED(DwmIsCompositionEnabled(&composed)) && composed;
}
extern "C" int nexdesk_privacy_show() {
  std::lock_guard<std::mutex> lock(owner);
  if (thread && WaitForSingleObject(thread, 0) == WAIT_OBJECT_0) closeNotice();
  if (thread) return 2;
  if (!nexdesk_privacy_supported()) return 0;
  ready=CreateEventW(nullptr,TRUE,FALSE,nullptr);
  stop=CreateEventW(nullptr,TRUE,FALSE,nullptr);
  if (ready && stop) thread=CreateThread(nullptr,0,runNotice,nullptr,0,nullptr);
  if (thread && WaitForSingleObject(ready,2000)==WAIT_OBJECT_0 && visible) return 1;
  closeNotice();
  return 0;
}
extern "C" void nexdesk_privacy_hide() {
  std::lock_guard<std::mutex> lock(owner);
  closeNotice();
}
extern "C" int nexdesk_privacy_visible() { return visible.load(); }

// Some drivers mute WASAPI loopback along with the physical endpoint.
extern "C" void* nexdesk_audio_endpoint() {
  if (FAILED(CoInitializeEx(nullptr,COINIT_MULTITHREADED))) return nullptr;
  std::unique_ptr<Endpoint> e(new(std::nothrow) Endpoint());
  if (!e) { CoUninitialize(); return nullptr; }
  ComPtr<IMMDevice> device;
  if (FAILED(CoCreateInstance(__uuidof(MMDeviceEnumerator),nullptr,CLSCTX_ALL,IID_PPV_ARGS(&e->enumerator))) ||
      FAILED(e->enumerator->GetDefaultAudioEndpoint(eRender,eConsole,&device)) ||
      FAILED(device->GetId(&e->id)) ||
      FAILED(device->Activate(__uuidof(IAudioEndpointVolume),CLSCTX_ALL,nullptr,
        reinterpret_cast<void**>(e->volume.GetAddressOf())))) return nullptr;
  return e.release();
}
extern "C" int nexdesk_audio_current(void* ptr) {
  auto e=static_cast<Endpoint*>(ptr);
  ComPtr<IMMDevice> device;
  LPWSTR id=nullptr;
  if (FAILED(e->enumerator->GetDefaultAudioEndpoint(eRender,eConsole,&device)) ||
      FAILED(device->GetId(&id))) return 0;
  bool same=wcscmp(e->id,id)==0;
  CoTaskMemFree(id);
  return same;
}
extern "C" int nexdesk_audio_read(void* ptr) {
  BOOL value=FALSE;
  return SUCCEEDED(static_cast<Endpoint*>(ptr)->volume->GetMute(&value)) ? int(value!=FALSE) : -1;
}
extern "C" int nexdesk_audio_set(void* ptr,int value) {
  return SUCCEEDED(static_cast<Endpoint*>(ptr)->volume->SetMute(value!=0,nullptr));
}
extern "C" void nexdesk_audio_close(void* ptr) { delete static_cast<Endpoint*>(ptr); }
