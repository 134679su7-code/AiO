#include "win32_window.h"

#include <dwmapi.h>
#include <flutter_windows.h>
#include <windowsx.h>

#include <cstdio>

#include "resource.h"

namespace {

/// Window attribute that enables dark mode window decorations.
///
/// Redefined in case the developer's machine has a Windows SDK older than
/// version 10.0.22000.0.
/// See: https://docs.microsoft.com/windows/win32/api/dwmapi/ne-dwmapi-dwmwindowattribute
#ifndef DWMWA_USE_IMMERSIVE_DARK_MODE
#define DWMWA_USE_IMMERSIVE_DARK_MODE 20
#endif
#ifndef DWMWA_WINDOW_CORNER_PREFERENCE
#define DWMWA_WINDOW_CORNER_PREFERENCE 33
#endif
#ifndef DWMWCP_ROUND
#define DWMWCP_ROUND 2
#endif
#ifndef DWMWA_BORDER_COLOR
#define DWMWA_BORDER_COLOR 34
#endif
#ifndef DWMWA_CAPTION_COLOR
#define DWMWA_CAPTION_COLOR 35
#endif
#ifndef DWMWA_TEXT_COLOR
#define DWMWA_TEXT_COLOR 36
#endif

constexpr const wchar_t kWindowClassName[] = L"FLUTTER_RUNNER_WIN32_WINDOW";
constexpr UINT kWmTrayIcon = WM_APP + 101;
constexpr UINT kTrayIconId = 1;
constexpr UINT kTrayCmdShow = 1001;
constexpr UINT kTrayCmdExit = 1002;
constexpr UINT kTrayCmdToggleLyrics = 1003;
constexpr UINT kTrayCmdUnlockLyrics = 1004;
constexpr UINT_PTR kTrayExitFallbackTimerId = 0xA10E;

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

// Scale helper to convert logical scaler values to physical using passed in
// scale factor
int Scale(int source, double scale_factor) {
  return static_cast<int>(source * scale_factor);
}

// Check Windows system dark mode preference
bool IsSystemDarkMode() {
  DWORD light_mode = 1;
  DWORD light_mode_size = sizeof(light_mode);
  LSTATUS result = RegGetValue(HKEY_CURRENT_USER, kGetPreferredBrightnessRegKey,
                               kGetPreferredBrightnessRegValue,
                               RRF_RT_REG_DWORD, nullptr, &light_mode,
                               &light_mode_size);
  return result == ERROR_SUCCESS && light_mode == 0;
}

COLORREF GetSystemBackgroundColor() {
  return IsSystemDarkMode() ? RGB(0x0F, 0x10, 0x13) : RGB(0xF7, 0xF5, 0xF0);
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
    WNDCLASS window_class{};
    window_class.hCursor = LoadCursor(nullptr, IDC_ARROW);
    window_class.lpszClassName = kWindowClassName;
    window_class.style = CS_HREDRAW | CS_VREDRAW;
    window_class.cbClsExtra = 0;
    window_class.cbWndExtra = 0;
    window_class.hInstance = GetModuleHandle(nullptr);
    window_class.hIcon =
        LoadIcon(window_class.hInstance, MAKEINTRESOURCE(IDI_APP_ICON));
    window_class.hbrBackground = CreateSolidBrush(GetSystemBackgroundColor());
    window_class.lpszMenuName = nullptr;
    window_class.lpfnWndProc = Win32Window::WndProc;
    RegisterClass(&window_class);
    class_registered_ = true;
  }
  return kWindowClassName;
}

void WindowClassRegistrar::UnregisterWindowClass() {
  UnregisterClass(kWindowClassName, nullptr);
  class_registered_ = false;
}

Win32Window::Win32Window() {
  ++g_active_window_count;
}

Win32Window::~Win32Window() {
  --g_active_window_count;
  Destroy();
}

bool Win32Window::Create(const std::wstring& title,
                         const Point& origin,
                         const Size& size) {
  Destroy();

  const wchar_t* window_class =
      WindowClassRegistrar::GetInstance()->GetWindowClass();

  const POINT target_point = {static_cast<LONG>(origin.x),
                              static_cast<LONG>(origin.y)};
  HMONITOR monitor = MonitorFromPoint(target_point, MONITOR_DEFAULTTOPRIMARY);
  UINT dpi = FlutterDesktopGetDpiForMonitor(monitor);
  double scale_factor = dpi / 96.0;

  int win_w = Scale(size.width, scale_factor);
  int win_h = Scale(size.height, scale_factor);
  int win_x = Scale(origin.x, scale_factor);
  int win_y = Scale(origin.y, scale_factor);
  start_maximized_ = false;

  int saved_x = 0, saved_y = 0, saved_w = 0, saved_h = 0;
  bool saved_max = false;
  if (LoadSavedWindowBounds(saved_x, saved_y, saved_w, saved_h, saved_max)) {
    win_x = saved_x;
    win_y = saved_y;
    win_w = saved_w;
    win_h = saved_h;
    start_maximized_ = saved_max;
  } else if (origin.x == 0 && origin.y == 0) {
    MONITORINFO mi{};
    mi.cbSize = sizeof(mi);
    if (GetMonitorInfo(monitor, &mi)) {
      int work_w = mi.rcWork.right - mi.rcWork.left;
      int work_h = mi.rcWork.bottom - mi.rcWork.top;
      if (win_w > work_w - 40) win_w = work_w - 40;
      if (win_h > work_h - 40) win_h = work_h - 40;
      win_x = mi.rcWork.left + (work_w - win_w) / 2;
      win_y = mi.rcWork.top + (work_h - win_h) / 2;
    } else {
      win_x = CW_USEDEFAULT;
      win_y = CW_USEDEFAULT;
    }
  }

  HWND window = CreateWindow(
      window_class, title.c_str(), WS_OVERLAPPEDWINDOW,
      win_x, win_y, win_w, win_h,
      nullptr, nullptr, GetModuleHandle(nullptr), this);

  if (!window) {
    return false;
  }

  UpdateTheme(window);
  // Extend DWM glass 1px at top + enable Win11 rounded corners while letting
  // Flutter paint seamlessly all the way to y = 0 (zero caption-bar color seam).
  MARGINS margins{0, 0, 1, 0};
  ::DwmExtendFrameIntoClientArea(window, &margins);
  DWORD corner_pref = DWMWCP_ROUND;
  ::DwmSetWindowAttribute(window, DWMWA_WINDOW_CORNER_PREFERENCE, &corner_pref,
                          sizeof(corner_pref));
  ::SetWindowPos(window, nullptr, 0, 0, 0, 0,
                 SWP_FRAMECHANGED | SWP_NOMOVE | SWP_NOSIZE | SWP_NOZORDER |
                     SWP_NOACTIVATE);

  taskbar_created_msg_ = ::RegisterWindowMessageW(L"TaskbarCreated");
  if (minimize_to_tray_on_close_) {
    EnsureTrayIcon();
  }

  return OnCreate();
}

bool Win32Window::Show() {
  if (start_minimized_) {
    start_minimized_ = false;
    EnsureTrayIcon();
    return true;
  }
  return ShowWindow(window_handle_,
                    start_maximized_ ? SW_SHOWMAXIMIZED : SW_SHOWNORMAL);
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
    return that->MessageHandler(window, message, wparam, lparam);
  }

  return DefWindowProc(window, message, wparam, lparam);
}

LRESULT
Win32Window::MessageHandler(HWND hwnd,
                            UINT const message,
                            WPARAM const wparam,
                            LPARAM const lparam) noexcept {
  if (taskbar_created_msg_ != 0 && message == taskbar_created_msg_) {
    if (minimize_to_tray_on_close_ || !::IsWindowVisible(hwnd)) {
      tray_icon_added_ = false;
      EnsureTrayIcon();
    }
    return 0;
  }

  if (single_instance_wake_msg_ != 0 && message == single_instance_wake_msg_) {
    RestoreFromTray();
    return 0;
  }

  switch (message) {
    case WM_NCCALCSIZE: {
      if (wparam == TRUE) {
        auto* params = reinterpret_cast<NCCALCSIZE_PARAMS*>(lparam);
        const LONG orig_top = params->rgrc[0].top;
        LRESULT res = ::DefWindowProcW(hwnd, message, wparam, lparam);
        if (res != 0) return res;
        if (::IsZoomed(hwnd)) {
          UINT dpi = ::GetDpiForWindow(hwnd);
          int pad = ::GetSystemMetricsForDpi(SM_CXPADDEDBORDER, dpi);
          int frame_y = ::GetSystemMetricsForDpi(SM_CYSIZEFRAME, dpi) + pad;
          params->rgrc[0].top = orig_top + frame_y;
        } else {
          // Remove only the native top title bar; keep invisible left/right/bottom resize borders.
          params->rgrc[0].top = orig_top;
        }
        return 0;
      }
      break;
    }

    case WM_NCHITTEST: {
      LRESULT hit = ::DefWindowProcW(hwnd, message, wparam, lparam);
      if (hit == HTCLIENT && !::IsZoomed(hwnd)) {
        POINT pt{GET_X_LPARAM(lparam), GET_Y_LPARAM(lparam)};
        ::ScreenToClient(hwnd, &pt);
        RECT rc{};
        ::GetClientRect(hwnd, &rc);
        UINT dpi = ::GetDpiForWindow(hwnd);
        int border = static_cast<int>(6 * dpi / 96);
        if (border < 5) border = 5;
        if (pt.y < border) {
          if (pt.x < border * 2) return HTTOPLEFT;
          if (pt.x >= rc.right - border * 2) return HTTOPRIGHT;
          return HTTOP;
        }
      }
      return hit;
    }

    case WM_CLOSE:
      SaveWindowBounds();
      if (minimize_to_tray_on_close_ && !force_quit_) {
        EnsureTrayIcon();
        ::ShowWindow(hwnd, SW_HIDE);
        ::SetProcessWorkingSetSizeEx(::GetCurrentProcess(),
                                     static_cast<SIZE_T>(-1),
                                     static_cast<SIZE_T>(-1), 0);
        return 0;
      }
      break;

    case WM_TIMER:
      if (wparam == kTrayExitFallbackTimerId) {
        ::KillTimer(hwnd, kTrayExitFallbackTimerId);
        ExitApplication();
        return 0;
      }
      break;

    case WM_ENDSESSION:
      if (wparam) {
        SaveWindowBounds();
        RemoveTrayIcon();
      }
      return 0;

    case kWmTrayIcon: {
      const UINT ev = static_cast<UINT>(lparam);
      if (ev == WM_LBUTTONUP || ev == WM_LBUTTONDBLCLK) {
        RestoreFromTray();
      } else if (ev == WM_RBUTTONUP || ev == WM_CONTEXTMENU) {
        ShowTrayContextMenu();
      }
      return 0;
    }

    case WM_DESTROY:
      SaveWindowBounds();
      RemoveTrayIcon();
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
      if (LOWORD(wparam) != WA_INACTIVE && child_content_ != nullptr) {
        SetFocus(child_content_);
      }
      return 0;

    case WM_ERASEBKGND: {
      HDC hdc = reinterpret_cast<HDC>(wparam);
      RECT rect;
      GetClientRect(hwnd, &rect);
      HBRUSH brush = CreateSolidBrush(GetSystemBackgroundColor());
      FillRect(hdc, &rect, brush);
      DeleteObject(brush);
      return 1;
    }

    case WM_GETMINMAXINFO: {
      auto* mmi = reinterpret_cast<MINMAXINFO*>(lparam);
      UINT dpi = FlutterDesktopGetDpiForHWND(hwnd);
      double scale_factor = dpi / 96.0;
      mmi->ptMinTrackSize.x = Scale(520, scale_factor);
      mmi->ptMinTrackSize.y = Scale(460, scale_factor);
      return 0;
    }

    case WM_DWMCOLORIZATIONCOLORCHANGED:
      UpdateTheme(hwnd);
      return 0;
  }

  return DefWindowProc(window_handle_, message, wparam, lparam);
}

void Win32Window::Destroy() {
  RemoveTrayIcon();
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
  RECT frame = GetClientArea();

  MoveWindow(content, frame.left, frame.top, frame.right - frame.left,
             frame.bottom - frame.top, true);

  SetFocus(child_content_);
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

void Win32Window::SetMinimizeToTrayOnClose(bool enabled) {
  minimize_to_tray_on_close_ = enabled;
  if (!window_handle_) return;
  if (enabled) {
    EnsureTrayIcon();
  } else if (::IsWindowVisible(window_handle_)) {
    RemoveTrayIcon();
  }
}

void Win32Window::EnsureTrayIcon() {
  if (tray_icon_added_ || !window_handle_) return;
  if (!tray_hicon_) {
    int cx = ::GetSystemMetrics(SM_CXSMICON);
    int cy = ::GetSystemMetrics(SM_CYSMICON);
    tray_hicon_ = reinterpret_cast<HICON>(::LoadImageW(
        ::GetModuleHandle(nullptr), MAKEINTRESOURCEW(IDI_APP_ICON), IMAGE_ICON,
        cx, cy, LR_DEFAULTCOLOR));
  }
  NOTIFYICONDATAW nid{};
  nid.cbSize = sizeof(nid);
  nid.hWnd = window_handle_;
  nid.uID = kTrayIconId;
  nid.uFlags = NIF_MESSAGE | NIF_ICON | NIF_TIP;
  nid.uCallbackMessage = kWmTrayIcon;
  nid.hIcon = tray_hicon_
                  ? tray_hicon_
                  : ::LoadIconW(::GetModuleHandle(nullptr),
                                MAKEINTRESOURCEW(IDI_APP_ICON));
  wcsncpy_s(nid.szTip, L"AiO", _TRUNCATE);
  if (::Shell_NotifyIconW(NIM_ADD, &nid)) {
    tray_icon_added_ = true;
  }
}

void Win32Window::RemoveTrayIcon() {
  if (tray_icon_added_ && window_handle_) {
    NOTIFYICONDATAW nid{};
    nid.cbSize = sizeof(nid);
    nid.hWnd = window_handle_;
    nid.uID = kTrayIconId;
    ::Shell_NotifyIconW(NIM_DELETE, &nid);
  }
  tray_icon_added_ = false;
  if (tray_hicon_) {
    ::DestroyIcon(tray_hicon_);
    tray_hicon_ = nullptr;
  }
}

void Win32Window::RestoreFromTray() {
  if (!window_handle_) return;
  ::ShowWindow(window_handle_, SW_SHOW);
  if (::IsIconic(window_handle_)) {
    ::ShowWindow(window_handle_, SW_RESTORE);
  }
  ::SetForegroundWindow(window_handle_);
  if (child_content_ != nullptr) {
    ::SetFocus(child_content_);
  }
}

void Win32Window::SetSingleInstanceWakeMessage(UINT msg) {
  single_instance_wake_msg_ = msg;
}

void Win32Window::SetStartMinimized(bool minimized) {
  start_minimized_ = minimized;
}

void Win32Window::ArmTrayExitFallbackTimer() {
  if (window_handle_) {
    ::SetTimer(window_handle_, kTrayExitFallbackTimerId, 450, nullptr);
  }
}

std::wstring Win32Window::GetBoundsFilePath() const {
  wchar_t exe_path[MAX_PATH]{};
  DWORD len = ::GetModuleFileNameW(nullptr, exe_path, MAX_PATH);
  if (len == 0 || len >= MAX_PATH) return {};
  std::wstring dir(exe_path, len);
  size_t sep = dir.find_last_of(L"\\/");
  if (sep == std::wstring::npos) return {};
  dir.resize(sep);
  std::wstring cfg_dir = dir + L"\\config";
  ::CreateDirectoryW(cfg_dir.c_str(), nullptr);
  return cfg_dir + L"\\window_bounds.ini";
}

bool Win32Window::LoadSavedWindowBounds(int& x, int& y, int& w, int& h,
                                        bool& maximized) const {
  std::wstring path = GetBoundsFilePath();
  if (path.empty()) return false;
  FILE* fp = nullptr;
  if (_wfopen_s(&fp, path.c_str(), L"r") != 0 || !fp) return false;
  int max_flag = 0;
  int matched = fscanf_s(fp, "%d %d %d %d %d", &x, &y, &w, &h, &max_flag);
  fclose(fp);
  if (matched < 5 || w < 520 || h < 460) return false;

  RECT rc{x, y, x + w, y + h};
  HMONITOR mon = ::MonitorFromRect(&rc, MONITOR_DEFAULTTONULL);
  if (!mon) return false;
  MONITORINFO mi{};
  mi.cbSize = sizeof(mi);
  if (::GetMonitorInfoW(mon, &mi)) {
    int work_w = mi.rcWork.right - mi.rcWork.left;
    int work_h = mi.rcWork.bottom - mi.rcWork.top;
    if (w > work_w) w = work_w;
    if (h > work_h) h = work_h;
    if (x < mi.rcWork.left - 80) x = mi.rcWork.left;
    if (y < mi.rcWork.top) y = mi.rcWork.top;
  }
  maximized = (max_flag != 0);
  return true;
}

void Win32Window::SaveWindowBounds() const {
  if (!window_handle_) return;
  WINDOWPLACEMENT wp{};
  wp.length = sizeof(wp);
  if (!::GetWindowPlacement(window_handle_, &wp)) return;
  const RECT& r = wp.rcNormalPosition;
  int w = r.right - r.left;
  int h = r.bottom - r.top;
  if (w < 520 || h < 460) return;
  int max_flag = (wp.showCmd == SW_SHOWMAXIMIZED) ? 1 : 0;
  std::wstring path = GetBoundsFilePath();
  if (path.empty()) return;
  FILE* fp = nullptr;
  if (_wfopen_s(&fp, path.c_str(), L"w") != 0 || !fp) return;
  fprintf(fp, "%ld %ld %d %d %d\n", r.left, r.top, w, h, max_flag);
  fclose(fp);
}

void Win32Window::ExitApplication() {
  SaveWindowBounds();
  force_quit_ = true;
  RemoveTrayIcon();
  if (window_handle_) {
    ::KillTimer(window_handle_, kTrayExitFallbackTimerId);
    ::DestroyWindow(window_handle_);
  } else {
    ::PostQuitMessage(0);
  }
}

void Win32Window::OnTrayExitRequested() {
  ExitApplication();
}

void Win32Window::ShowTrayContextMenu() {
  if (!window_handle_) return;
  HMENU menu = ::CreatePopupMenu();
  if (!menu) return;
  ::AppendMenuW(menu, MF_STRING, kTrayCmdShow, L"\u6253\u5F00 AiO");
  ::AppendMenuW(menu, MF_SEPARATOR, 0, nullptr);
  ::AppendMenuW(
      menu, MF_STRING, kTrayCmdToggleLyrics,
      IsTrayLyricsEnabled() ? L"\u9690\u85CF\u684C\u9762\u6B4C\u8BCD"
                            : L"\u663E\u793A\u684C\u9762\u6B4C\u8BCD");
  if (IsTrayLyricsLocked()) {
    ::AppendMenuW(menu, MF_STRING, kTrayCmdUnlockLyrics,
                  L"\u89E3\u9501\u684C\u9762\u6B4C\u8BCD");
  }
  ::AppendMenuW(menu, MF_SEPARATOR, 0, nullptr);
  ::AppendMenuW(menu, MF_STRING, kTrayCmdExit, L"\u9000\u51FA AiO");

  ::SetForegroundWindow(window_handle_);
  POINT pt{};
  ::GetCursorPos(&pt);
  UINT cmd = ::TrackPopupMenu(
      menu, TPM_RETURNCMD | TPM_NONOTIFY | TPM_RIGHTBUTTON, pt.x, pt.y, 0,
      window_handle_, nullptr);
  ::DestroyMenu(menu);
  ::PostMessageW(window_handle_, WM_NULL, 0, 0);

  if (cmd == kTrayCmdShow) {
    RestoreFromTray();
  } else if (cmd == kTrayCmdToggleLyrics) {
    OnTrayToggleLyrics();
  } else if (cmd == kTrayCmdUnlockLyrics) {
    OnTrayUnlockLyrics();
  } else if (cmd == kTrayCmdExit) {
    OnTrayExitRequested();
  }
}

bool Win32Window::OnCreate() {
  // No-op; provided for subclasses.
  return true;
}

void Win32Window::OnDestroy() {
  // No-op; provided for subclasses.
}

void Win32Window::ApplyTitleBarColors(bool is_dark, COLORREF caption_bg,
                                      COLORREF caption_text,
                                      COLORREF border_color) {
  if (!window_handle_) return;
  BOOL dark = is_dark ? TRUE : FALSE;
  DwmSetWindowAttribute(window_handle_, DWMWA_USE_IMMERSIVE_DARK_MODE, &dark,
                        sizeof(dark));
  DwmSetWindowAttribute(window_handle_, DWMWA_CAPTION_COLOR, &caption_bg,
                        sizeof(caption_bg));
  DwmSetWindowAttribute(window_handle_, DWMWA_TEXT_COLOR, &caption_text,
                        sizeof(caption_text));
  DwmSetWindowAttribute(window_handle_, DWMWA_BORDER_COLOR, &border_color,
                        sizeof(border_color));
}

void Win32Window::UpdateTheme(HWND const window) {
  bool dark = IsSystemDarkMode();
  COLORREF bg = dark ? RGB(0x0F, 0x10, 0x13) : RGB(0xF7, 0xF5, 0xF0);
  COLORREF text = dark ? RGB(0xED, 0xEB, 0xE4) : RGB(0x1B, 0x1B, 0x1E);
  COLORREF border = dark ? RGB(0x27, 0x2B, 0x34) : RGB(0xE5, 0xE0, 0xD6);
  BOOL enable_dark = dark ? TRUE : FALSE;
  DwmSetWindowAttribute(window, DWMWA_USE_IMMERSIVE_DARK_MODE, &enable_dark,
                        sizeof(enable_dark));
  DwmSetWindowAttribute(window, DWMWA_CAPTION_COLOR, &bg, sizeof(bg));
  DwmSetWindowAttribute(window, DWMWA_TEXT_COLOR, &text, sizeof(text));
  DwmSetWindowAttribute(window, DWMWA_BORDER_COLOR, &border, sizeof(border));
}
