#include <flutter/dart_project.h>
#include <flutter/flutter_view_controller.h>
#include <ole2.h>
#include <windows.h>

#include <cwctype>
#include <iomanip>
#include <sstream>
#include <string>

#include "flutter_window.h"
#include "utils.h"

namespace {

std::wstring ComputeExePathHash() {
  wchar_t path_buf[MAX_PATH]{};
  DWORD len = ::GetModuleFileNameW(nullptr, path_buf, MAX_PATH);
  uint64_t hash = 14695981039346656037ULL;
  for (DWORD i = 0; i < len; ++i) {
    wchar_t c = std::towlower(path_buf[i]);
    hash ^= static_cast<uint64_t>(c);
    hash *= 1099511628211ULL;
  }
  std::wostringstream oss;
  oss << std::hex << std::setw(16) << std::setfill(L'0') << hash;
  return oss.str();
}

}  // namespace

int APIENTRY wWinMain(_In_ HINSTANCE instance, _In_opt_ HINSTANCE prev,
                      _In_ wchar_t *command_line, _In_ int show_command) {
  // Per-install-folder single-instance guard: double-clicking AiO.exe when it is
  // already running in the system tray restores the existing window immediately.
  const std::wstring exe_hash = ComputeExePathHash();
  const std::wstring mutex_name = L"Local\\AiO_Instance_" + exe_hash;
  const std::wstring wake_name = L"AiO_Wake_" + exe_hash;
  const UINT wake_msg = ::RegisterWindowMessageW(wake_name.c_str());

  HANDLE single_mutex = ::CreateMutexW(nullptr, TRUE, mutex_name.c_str());
  if (single_mutex != nullptr && ::GetLastError() == ERROR_ALREADY_EXISTS) {
    if (wake_msg != 0) {
      ::PostMessageW(HWND_BROADCAST, wake_msg, 0, 0);
    }
    ::CloseHandle(single_mutex);
    return EXIT_SUCCESS;
  }

  // Attach to console when present (e.g., 'flutter run') or create a
  // new console when running with a debugger.
  if (!::AttachConsole(ATTACH_PARENT_PROCESS) && ::IsDebuggerPresent()) {
    CreateAndAttachConsole();
  }

  // Initialize OLE (includes STA COM + native Drag & Drop support).
  ::OleInitialize(nullptr);

  flutter::DartProject project(L"data");

  // Flutter 3.47-3.50 Windows Impeller suffers from high GPU usage on simple animations
  // (#194723) and elevated RAM/VRAM on hybrid-GPU laptops (#191050). Use mature Skia
  // + integrated-GPU preference to keep animations silky at 60 FPS with minimal GPU/RAM
  // and without waking/loading ~200 MB discrete NVIDIA driver modules.
  project.set_impeller_switch(flutter::ImpellerSwitch::Disabled);
  project.set_gpu_preference(flutter::GpuPreference::LowPowerPreference);

  std::vector<std::string> command_line_arguments =
      GetCommandLineArguments();
  bool start_minimized = false;
  for (const auto& arg : command_line_arguments) {
    if (arg == "--minimized") {
      start_minimized = true;
    }
  }

  project.set_dart_entrypoint_arguments(std::move(command_line_arguments));

  FlutterWindow window(project);
  window.SetSingleInstanceWakeMessage(wake_msg);
  window.SetStartMinimized(start_minimized);
  Win32Window::Point origin(0, 0);
  Win32Window::Size size(1240, 780);
  if (!window.Create(L"AiO", origin, size)) {
    if (single_mutex) ::CloseHandle(single_mutex);
    return EXIT_FAILURE;
  }
  window.SetQuitOnClose(true);

  ::MSG msg;
  while (::GetMessage(&msg, nullptr, 0, 0)) {
    ::TranslateMessage(&msg);
    ::DispatchMessage(&msg);
  }

  ::OleUninitialize();
  if (single_mutex) {
    ::ReleaseMutex(single_mutex);
    ::CloseHandle(single_mutex);
  }
  return EXIT_SUCCESS;
}
