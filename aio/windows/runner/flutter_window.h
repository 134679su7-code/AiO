#ifndef RUNNER_FLUTTER_WINDOW_H_
#define RUNNER_FLUTTER_WINDOW_H_

#include <flutter/dart_project.h>
#include <flutter/encodable_value.h>
#include <flutter/flutter_view_controller.h>
#include <flutter/method_channel.h>
#include <ole2.h>

#include <atomic>
#include <condition_variable>
#include <memory>
#include <mutex>
#include <thread>

#include "win32_window.h"

class AioDropTarget;
struct AioKeyPatchState;
class DesktopLyricsWindow;
class WindowsPdfBridge;

// A window that hosts the Flutter view and native Windows OLE Drag & Drop.
class FlutterWindow : public Win32Window {
 public:
  explicit FlutterWindow(const flutter::DartProject& project);
  virtual ~FlutterWindow();

 protected:
  bool OnCreate() override;
  void OnDestroy() override;
  void OnTrayExitRequested() override;
  bool IsTrayLyricsEnabled() const override;
  bool IsTrayLyricsLocked() const override;
  void OnTrayToggleLyrics() override;
  void OnTrayUnlockLyrics() override;
  LRESULT MessageHandler(HWND window, UINT const message, WPARAM const wparam,
                         LPARAM const lparam) noexcept override;

 private:
  void StartFramePacerThreadLocked();
  void StopFramePacerThread();
  bool SetFramePacerActive(bool active);
  void FramePacerLoop();

  flutter::DartProject project_;
  std::unique_ptr<flutter::FlutterViewController> flutter_controller_;
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> drop_channel_;
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> chrome_channel_;
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> pdf_channel_;
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>>
      lyrics_channel_;
  std::unique_ptr<WindowsPdfBridge> pdf_bridge_;
  std::unique_ptr<DesktopLyricsWindow> lyrics_window_;
  bool lyrics_user_enabled_ = false;
  HWND drop_target_hwnd_ = nullptr;
  AioDropTarget* drop_target_ = nullptr;
  std::atomic<bool> outgoing_drag_active_{false};
  std::wstring pending_drag_file_path_;
  std::unique_ptr<AioKeyPatchState> key_patch_state_;
  bool key_subclass_installed_ = false;
  HANDLE net_notify_handle_ = nullptr;
  ULONGLONG last_net_notify_tick_ = 0;

  std::thread pacer_thread_;
  std::mutex pacer_mutex_;
  std::condition_variable pacer_cv_;
  bool pacer_active_ = false;
  bool pacer_stop_ = false;
  std::atomic<bool> pacer_tick_pending_{false};
  std::atomic<int64_t> pacer_tick_us_{0};
};

#endif  // RUNNER_FLUTTER_WINDOW_H_
