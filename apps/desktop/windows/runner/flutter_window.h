#ifndef RUNNER_FLUTTER_WINDOW_H_
#define RUNNER_FLUTTER_WINDOW_H_

#include <flutter/dart_project.h>
#include <flutter/encodable_value.h>
#include <flutter/flutter_view_controller.h>
#include <flutter/method_channel.h>

#include <cstdint>
#include <map>
#include <memory>
#include <set>
#include <string>
#include <vector>

#include "win32_window.h"
#include "preview_texture.h"

UINT TwinsillActivateMessage();
class HostNoticeWindow;
class WindowsFileOffer;

// A window that does nothing but host a Flutter view.
class FlutterWindow : public Win32Window {
 public:
  // Creates a new FlutterWindow hosting a Flutter view running |project|.
  explicit FlutterWindow(const flutter::DartProject& project,
                         WindowRole role, FlutterWindow* home = nullptr,
                         int64_t initial_tab = 0);
  virtual ~FlutterWindow();

 protected:
  // Win32Window:
  bool OnCreate() override;
  void OnDestroy() override;
  LRESULT MessageHandler(HWND window, UINT const message, WPARAM const wparam,
                         LPARAM const lparam) noexcept override;

 private:
  bool ConfigureTray(bool enabled);
  void ShowTrayMenu(HWND window);
  void RegisterBackgroundChannel();
  void RegisterSessionChannel();
  void RegisterWallChannel();
  bool OpenWall(const std::string& launch, const flutter::EncodableList& sessions);
  void RegisterWindowChannel();
  void SetRemoteImeSuppressed(bool suppressed);
  void RegisterHostNoticeChannel();
  bool OpenSession(const flutter::EncodableValue* arguments, bool files = false);
  bool FocusSession(int64_t id, bool request_close, bool files = false);
  FlutterWindow* SessionFor(int64_t id, bool files = false) const;
  bool HasSessionWindows() const;
  void BroadcastSessionSetting(const std::string& method,
                               const flutter::EncodableValue& value);
  using Reply = std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>;
  bool SendDeckCall(std::string method,
                    std::unique_ptr<flutter::EncodableValue> arguments = nullptr,
                    Reply reply = nullptr);
  void FlushDeckCalls();
  bool EndTab(int64_t id);
  void DockTab(const flutter::EncodableValue* arguments, Reply reply, bool query);
  void NotifyTabEnded(int64_t id);
  // The project to run.
  flutter::DartProject project_;

  // The Flutter instance hosted by this window.
  std::unique_ptr<flutter::FlutterViewController> flutter_controller_;
  std::unique_ptr<PreviewTexture> preview_texture_;
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>>
      background_channel_;
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>>
      session_channel_;
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> file_channel_;
  std::unique_ptr<WindowsFileOffer> file_offer_;
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> wall_channel_;
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>>
      window_channel_;
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>>
      host_notice_channel_;
  std::unique_ptr<HostNoticeWindow> host_notice_window_;
  FlutterWindow* const home_;
  const bool file_deck_;
  std::unique_ptr<FlutterWindow> session_deck_;
  std::unique_ptr<FlutterWindow> file_deck_window_;
  std::unique_ptr<FlutterWindow> wall_window_;
  std::map<int64_t, std::unique_ptr<FlutterWindow>> standalone_windows_;
  std::string theme_mode_;
  bool tab_show_device_code_ = false;
  std::set<int64_t> deck_tabs_;
  std::map<int64_t, uint64_t> docking_;
  uint64_t next_dock_ = 0;
  std::shared_ptr<bool> engine_lifetime_ = std::make_shared<bool>(true);
  struct DeckCall {
    std::string method;
    std::unique_ptr<flutter::EncodableValue> arguments;
    Reply reply;
  };
  std::vector<DeckCall> pending_deck_calls_;
  bool deck_ready_ = false;
  bool closing_wall_ = false;
  HWND tray_window_ = nullptr;
  bool maximized_ = false;
  bool remote_ime_requested_ = false;
  bool remote_ime_suppressed_ = false;
  UINT taskbar_created_ = 0;
};

#endif  // RUNNER_FLUTTER_WINDOW_H_
