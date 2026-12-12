#ifndef RUNNER_DESKTOP_LYRICS_WINDOW_H_
#define RUNNER_DESKTOP_LYRICS_WINDOW_H_

#include <windows.h>

#include <functional>
#include <string>

/// Pure Win32 + GDI+ layered transparent always-on-top desktop lyrics overlay.
/// Renders crisp outlined bilingual & staggered dual-line lyrics with pixel-exact
/// left-to-right karaoke sweep progress, unified vector hover transport controls,
/// drag-to-move position persistence, and click-through lock mode.
class DesktopLyricsWindow {
 public:
  using ActionCallback = std::function<void(const std::string&)>;

  explicit DesktopLyricsWindow(ActionCallback on_action);
  ~DesktopLyricsWindow();

  DesktopLyricsWindow(const DesktopLyricsWindow&) = delete;
  DesktopLyricsWindow& operator=(const DesktopLyricsWindow&) = delete;

  void Update(bool visible,
              const std::wstring& primary_line,
              const std::wstring& secondary_line,
              bool is_playing,
              bool locked,
              int size_level,
              int active_slot,
              bool staggered_align,
              double progress,
              int duration_ms);

  void ResetPosition();
  void Destroy();

  bool IsVisible() const { return visible_; }
  bool IsLocked() const { return locked_; }

 private:
  static LRESULT CALLBACK WndProc(HWND hwnd,
                                  UINT message,
                                  WPARAM wparam,
                                  LPARAM lparam) noexcept;

  bool EnsureCreated();
  void RenderLayered();
  void ApplyLockedStyle();
  void SyncKaraokeTimer();
  double CurrentKaraokeProgress() const;
  void ComputeLayoutMetrics(int& out_w, int& out_h) const;
  int HitTestButton(int px, int py) const;
  void RepositionDefault();
  std::wstring GetPosFilePath() const;
  bool LoadSavedPos(int& x, int& y) const;
  void SavePos() const;
  float GetDpiScale() const;

  ActionCallback on_action_;
  ULONG_PTR gdiplus_token_ = 0;
  HWND hwnd_ = nullptr;
  bool visible_ = false;
  bool is_playing_ = false;
  bool locked_ = false;
  int size_level_ = 1;       // 0 = small, 1 = medium, 2 = large
  int active_slot_ = 0;      // 0 = top, 1 = bottom, 2 = bilingual both
  bool staggered_align_ = false;
  std::wstring primary_;
  std::wstring secondary_;

  // Native smooth karaoke sweep state (zero high-frequency IPC)
  double base_progress_ = 0.0;
  int duration_ms_ = 0;
  ULONGLONG progress_anchor_tick_ = 0;
  bool timer_active_ = false;

  // Interactive hover & drag state
  bool hovered_ = false;
  bool tracking_leave_ = false;
  int hover_btn_ = -1;  // 0:prev 1:toggle 2:next 3:lock 4:close
  bool dragging_ = false;
  POINT drag_cursor_start_{0, 0};
  POINT drag_win_start_{0, 0};
  bool has_user_pos_ = false;
  int win_x_ = 0;
  int win_y_ = 0;
  int win_w_ = 880;
  int win_h_ = 136;

  // Hitboxes of the 5 top mini toolbar buttons (client coordinates)
  RECT btn_rects_[5]{};
};

#endif  // RUNNER_DESKTOP_LYRICS_WINDOW_H_
