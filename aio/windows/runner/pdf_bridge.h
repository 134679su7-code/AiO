#ifndef RUNNER_PDF_BRIDGE_H_
#define RUNNER_PDF_BRIDGE_H_

#include <flutter/encodable_value.h>
#include <flutter/method_channel.h>
#include <windows.h>

#include <functional>
#include <memory>

class WindowsPdfBridge {
 public:
  WindowsPdfBridge(HWND notify_hwnd, UINT notify_msg);
  ~WindowsPdfBridge();

  void HandleMethodCall(
      const flutter::MethodCall<flutter::EncodableValue>& call,
      std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result);

  // Must be called on the UI thread when `notify_msg` is received.
  void DrainUiCallbacks();

  void Shutdown();

 private:
  struct Impl;
  std::unique_ptr<Impl> impl_;
};

#endif  // RUNNER_PDF_BRIDGE_H_
