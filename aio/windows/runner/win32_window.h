#ifndef RUNNER_WIN32_WINDOW_H_
#define RUNNER_WIN32_WINDOW_H_

#include <windows.h>
#include <shellapi.h>

#include <functional>
#include <memory>
#include <string>

// A class abstraction for a high DPI-aware Win32 Window. Intended to be
// inherited from by classes that wish to specialize with custom
// rendering and input handling
class Win32Window {
 public:
  struct Point {
    unsigned int x;
    unsigned int y;
    Point(unsigned int x, unsigned int y) : x(x), y(y) {}
  };

  struct Size {
    unsigned int width;
    unsigned int height;
    Size(unsigned int width, unsigned int height)
        : width(width), height(height) {}
  };

  Win32Window();
  virtual ~Win32Window();

  // Creates a win32 window with |title| that is positioned and sized using
  // |origin| and |size|. New windows are created on the default monitor. Window
  // sizes are specified to the OS in physical pixels, hence to ensure a
  // consistent size this function will scale the inputted width and height as
  // as appropriate for the default monitor. The window is invisible until
  // |Show| is called. Returns true if the window was created successfully.
  bool Create(const std::wstring& title, const Point& origin, const Size& size);

  // Show the current window. Returns true if the window was successfully shown.
  bool Show();

  // Release OS resources associated with window.
  void Destroy();

  // Inserts |content| into the window tree.
  void SetChildContent(HWND content);

  // Returns the backing Window handle to enable clients to set icon and other
  // window properties. Returns nullptr if the window has been destroyed.
  HWND GetHandle();

  // If true, closing this window will quit the application.
  void SetQuitOnClose(bool quit_on_close);

  // If true, clicking the window close button hides AiO into the system tray.
  void SetMinimizeToTrayOnClose(bool enabled);

  // Restores the window from the system tray and brings it to front.
  void RestoreFromTray();

  // Removes the tray icon cleanly (e.g. before self-updating or quitting).
  void RemoveTrayIcon();

  // Exits the application cleanly, bypassing minimize-to-tray.
  void ExitApplication();

  // Registers the custom broadcast message used by a second launch to restore this window.
  void SetSingleInstanceWakeMessage(UINT msg);

  // If true, starts hidden in the system tray (e.g. Windows login auto-start with --minimized).
  void SetStartMinimized(bool minimized);

  // Starts a native fallback timer so tray exit always completes even if Dart is busy.
  void ArmTrayExitFallbackTimer();

  // Applies custom Windows 11 DWM title bar colors.
  void ApplyTitleBarColors(bool is_dark, COLORREF caption_bg,
                           COLORREF caption_text, COLORREF border_color);

  // Return a RECT representing the bounds of the current client area.
  RECT GetClientArea();

 protected:
  // Processes and route salient window messages for mouse handling,
  // size change and DPI. Delegates handling of these to member overloads that
  // inheriting classes can handle.
  virtual LRESULT MessageHandler(HWND window,
                                 UINT const message,
                                 WPARAM const wparam,
                                 LPARAM const lparam) noexcept;

  // Called when CreateAndShow is called, allowing subclass window-related
  // setup. Subclasses should return false if setup fails.
  virtual bool OnCreate();

  // Called when Destroy is called.
  virtual void OnDestroy();

  // Called when the user selects exit from the system tray menu.
  virtual void OnTrayExitRequested();

  // Optional desktop lyrics hooks for the Windows system tray context menu.
  virtual bool IsTrayLyricsEnabled() const { return false; }
  virtual bool IsTrayLyricsLocked() const { return false; }
  virtual void OnTrayToggleLyrics() {}
  virtual void OnTrayUnlockLyrics() {}

 private:
  friend class WindowClassRegistrar;

  // OS callback called by message pump. Handles the WM_NCCREATE message which
  // is passed when the non-client area is being created and enables automatic
  // non-client DPI scaling so that the non-client area automatically
  // responds to changes in DPI. All other messages are handled by
  // MessageHandler.
  static LRESULT CALLBACK WndProc(HWND const window,
                                  UINT const message,
                                  WPARAM const wparam,
                                  LPARAM const lparam) noexcept;

  // Retrieves a class instance pointer for |window|
  static Win32Window* GetThisFromHandle(HWND const window) noexcept;

  // Update the window frame's theme to match the system theme.
  static void UpdateTheme(HWND const window);

  void EnsureTrayIcon();
  void ShowTrayContextMenu();
  std::wstring GetBoundsFilePath() const;
  bool LoadSavedWindowBounds(int& x, int& y, int& w, int& h, bool& maximized) const;
  void SaveWindowBounds() const;

  bool quit_on_close_ = false;
  bool minimize_to_tray_on_close_ = true;
  bool force_quit_ = false;
  bool tray_icon_added_ = false;
  bool start_maximized_ = false;
  bool start_minimized_ = false;
  HICON tray_hicon_ = nullptr;
  UINT taskbar_created_msg_ = 0;
  UINT single_instance_wake_msg_ = 0;

  // window handle for top level window.
  HWND window_handle_ = nullptr;

  // window handle for hosted content.
  HWND child_content_ = nullptr;
};

#endif  // RUNNER_WIN32_WINDOW_H_
