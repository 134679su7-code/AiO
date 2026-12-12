#include "desktop_lyrics_window.h"

#include <windowsx.h>

#include <algorithm>
#include <cmath>
#include <cstdio>

namespace Gdiplus {
using std::max;
using std::min;
}  // namespace Gdiplus
#include <gdiplus.h>

namespace {

constexpr const wchar_t kLyricsClassName[] = L"AIO_DESKTOP_LYRICS_WINDOW";
constexpr UINT_PTR kKaraokeTimerId = 0xA10F;
constexpr UINT kKaraokeTimerIntervalMs = 33;  // ~30fps silky character sweep

void AddRoundedRectPath(Gdiplus::GraphicsPath& path,
                        const Gdiplus::RectF& r,
                        float radius) {
  float d = radius * 2.0f;
  if (d > r.Width) d = r.Width;
  if (d > r.Height) d = r.Height;
  path.AddArc(r.X, r.Y, d, d, 180.0f, 90.0f);
  path.AddArc(r.X + r.Width - d, r.Y, d, d, 270.0f, 90.0f);
  path.AddArc(r.X + r.Width - d, r.Y + r.Height - d, d, d, 0.0f, 90.0f);
  path.AddArc(r.X, r.Y + r.Height - d, d, d, 90.0f, 90.0f);
  path.CloseFigure();
}

/// Renders crisp outlined text with optional pixel-exact left-to-right karaoke fill sweep.
/// When [sweep_progress] > 0, measures the exact glyph bounding box so the very first
/// character starts lighting up at 0.0 and the final character finishes at 1.0.
void DrawKaraokeOutlinedText(Gdiplus::Graphics& g,
                             const std::wstring& text,
                             const Gdiplus::FontFamily& family,
                             INT style,
                             float font_px,
                             const Gdiplus::RectF& rect,
                             Gdiplus::StringAlignment align,
                             const Gdiplus::Color& base_color,
                             const Gdiplus::Color& highlight_color,
                             float sweep_progress,
                             float outline_px) {
  if (text.empty()) return;

  Gdiplus::StringFormat fmt;
  fmt.SetAlignment(align);
  fmt.SetLineAlignment(Gdiplus::StringAlignmentCenter);
  fmt.SetTrimming(Gdiplus::StringTrimmingEllipsisCharacter);
  fmt.SetFormatFlags(Gdiplus::StringFormatFlagsNoWrap);

  // Soft dark drop shadow
  {
    Gdiplus::GraphicsPath shadow_path;
    Gdiplus::RectF shadow_rect(rect.X, rect.Y + 2.0f, rect.Width, rect.Height);
    shadow_path.AddString(text.c_str(), -1, &family, style, font_px,
                          shadow_rect, &fmt);
    Gdiplus::Pen shadow_pen(Gdiplus::Color(150, 8, 10, 14), outline_px + 2.2f);
    shadow_pen.SetLineJoin(Gdiplus::LineJoinRound);
    g.DrawPath(&shadow_pen, &shadow_path);
  }

  // Crisp dark outline + base fill
  Gdiplus::GraphicsPath path;
  path.AddString(text.c_str(), -1, &family, style, font_px, rect, &fmt);
  Gdiplus::Pen outline_pen(Gdiplus::Color(225, 10, 12, 16), outline_px);
  outline_pen.SetLineJoin(Gdiplus::LineJoinRound);
  g.DrawPath(&outline_pen, &path);

  Gdiplus::SolidBrush base_brush(base_color);
  g.FillPath(&base_brush, &path);

  // Left-to-right progressive karaoke color sweep clipped strictly to glyph bounds
  if (sweep_progress > 0.002f) {
    Gdiplus::RectF bounds;
    if (path.GetBounds(&bounds) == Gdiplus::Ok && bounds.Width > 0.5f) {
      float clamped = std::max(0.0f, std::min(1.0f, sweep_progress));
      Gdiplus::RectF clip_rect(bounds.X - 2.0f, bounds.Y - 4.0f,
                               bounds.Width * clamped + 2.0f,
                               bounds.Height + 8.0f);
      Gdiplus::GraphicsState state = g.Save();
      g.SetClip(clip_rect, Gdiplus::CombineModeIntersect);
      Gdiplus::SolidBrush hi_brush(highlight_color);
      g.FillPath(&hi_brush, &path);
      g.Restore(state);
    }
  }
}

void DrawVectorToolbarIcon(Gdiplus::Graphics& g,
                           int idx,
                           const RECT& r,
                           bool is_playing,
                           bool hovered) {
  const float cx = (r.left + r.right) * 0.5f;
  const float cy = (r.top + r.bottom) * 0.5f;
  const float s = (r.bottom - r.top) * 0.28f;

  if (hovered) {
    Gdiplus::SolidBrush hover_bg(Gdiplus::Color(48, 255, 255, 255));
    g.FillEllipse(&hover_bg, static_cast<float>(r.left),
                  static_cast<float>(r.top),
                  static_cast<float>(r.right - r.left),
                  static_cast<float>(r.bottom - r.top));
  }

  Gdiplus::Color fg = hovered ? Gdiplus::Color(255, 255, 255, 255)
                              : Gdiplus::Color(225, 236, 238, 244);
  Gdiplus::SolidBrush brush(fg);
  Gdiplus::Pen pen(fg, std::max(1.6f, s * 0.24f));
  pen.SetStartCap(Gdiplus::LineCapRound);
  pen.SetEndCap(Gdiplus::LineCapRound);
  pen.SetLineJoin(Gdiplus::LineJoinRound);

  switch (idx) {
    case 0: {  // Previous
      g.FillRectangle(&brush, cx - s * 0.85f, cy - s * 0.72f, s * 0.26f,
                      s * 1.44f);
      Gdiplus::PointF tri[3] = {
          {cx - s * 0.48f, cy},
          {cx + s * 0.78f, cy - s * 0.75f},
          {cx + s * 0.78f, cy + s * 0.75f},
      };
      g.FillPolygon(&brush, tri, 3);
      break;
    }
    case 1: {  // Play / Pause
      if (is_playing) {
        g.FillRectangle(&brush, cx - s * 0.62f, cy - s * 0.75f, s * 0.40f,
                        s * 1.50f);
        g.FillRectangle(&brush, cx + s * 0.22f, cy - s * 0.75f, s * 0.40f,
                        s * 1.50f);
      } else {
        Gdiplus::PointF tri[3] = {
            {cx - s * 0.55f, cy - s * 0.82f},
            {cx + s * 0.85f, cy},
            {cx - s * 0.55f, cy + s * 0.82f},
        };
        g.FillPolygon(&brush, tri, 3);
      }
      break;
    }
    case 2: {  // Next
      Gdiplus::PointF tri[3] = {
          {cx + s * 0.48f, cy},
          {cx - s * 0.78f, cy - s * 0.75f},
          {cx - s * 0.78f, cy + s * 0.75f},
      };
      g.FillPolygon(&brush, tri, 3);
      g.FillRectangle(&brush, cx + s * 0.58f, cy - s * 0.72f, s * 0.26f,
                      s * 1.44f);
      break;
    }
    case 3: {  // Lock click-through
      Gdiplus::RectF body(cx - s * 0.68f, cy - s * 0.12f, s * 1.36f, s * 0.96f);
      Gdiplus::GraphicsPath bp;
      AddRoundedRectPath(bp, body, s * 0.22f);
      g.DrawPath(&pen, &bp);
      g.DrawArc(&pen, cx - s * 0.44f, cy - s * 0.86f, s * 0.88f, s * 0.96f,
                180.0f, 180.0f);
      break;
    }
    case 4: {  // Close
      float d = s * 0.62f;
      g.DrawLine(&pen, cx - d, cy - d, cx + d, cy + d);
      g.DrawLine(&pen, cx + d, cy - d, cx - d, cy + d);
      break;
    }
  }
}

}  // namespace

DesktopLyricsWindow::DesktopLyricsWindow(ActionCallback on_action)
    : on_action_(std::move(on_action)) {
  Gdiplus::GdiplusStartupInput input;
  Gdiplus::GdiplusStartup(&gdiplus_token_, &input, nullptr);
}

DesktopLyricsWindow::~DesktopLyricsWindow() {
  Destroy();
  if (gdiplus_token_ != 0) {
    Gdiplus::GdiplusShutdown(gdiplus_token_);
    gdiplus_token_ = 0;
  }
}

float DesktopLyricsWindow::GetDpiScale() const {
  UINT dpi = 96;
  if (hwnd_) {
    dpi = ::GetDpiForWindow(hwnd_);
  } else {
    dpi = ::GetDpiForSystem();
  }
  return std::max(1.0f, static_cast<float>(dpi) / 96.0f);
}

void DesktopLyricsWindow::ComputeLayoutMetrics(int& out_w, int& out_h) const {
  float scale = GetDpiScale();
  float base_h = (size_level_ <= 0) ? 122.0f
                 : (size_level_ >= 2 ? 156.0f : 138.0f);
  out_w = static_cast<int>(std::round(880.0f * scale));
  out_h = static_cast<int>(std::round(base_h * scale));
}

double DesktopLyricsWindow::CurrentKaraokeProgress() const {
  if (duration_ms_ <= 0) return 0.0;
  if (!is_playing_) {
    return std::max(0.0, std::min(1.0, base_progress_));
  }
  ULONGLONG elapsed = ::GetTickCount64() - progress_anchor_tick_;
  double p = base_progress_ +
             static_cast<double>(elapsed) / static_cast<double>(duration_ms_);
  return std::max(0.0, std::min(1.0, p));
}

void DesktopLyricsWindow::SyncKaraokeTimer() {
  if (!hwnd_ || !::IsWindow(hwnd_)) {
    timer_active_ = false;
    return;
  }
  bool should_run =
      visible_ && is_playing_ && duration_ms_ > 0 && CurrentKaraokeProgress() < 0.999;
  if (should_run && !timer_active_) {
    ::SetTimer(hwnd_, kKaraokeTimerId, kKaraokeTimerIntervalMs, nullptr);
    timer_active_ = true;
  } else if (!should_run && timer_active_) {
    ::KillTimer(hwnd_, kKaraokeTimerId);
    timer_active_ = false;
  }
}

bool DesktopLyricsWindow::EnsureCreated() {
  if (hwnd_ && ::IsWindow(hwnd_)) return true;

  static bool registered = false;
  if (!registered) {
    WNDCLASSEXW wc{};
    wc.cbSize = sizeof(wc);
    wc.style = CS_HREDRAW | CS_VREDRAW;
    wc.lpfnWndProc = DesktopLyricsWindow::WndProc;
    wc.hInstance = ::GetModuleHandleW(nullptr);
    wc.hCursor = ::LoadCursorW(nullptr, IDC_ARROW);
    wc.lpszClassName = kLyricsClassName;
    if (::RegisterClassExW(&wc) ||
        ::GetLastError() == ERROR_CLASS_ALREADY_EXISTS) {
      registered = true;
    }
  }

  ComputeLayoutMetrics(win_w_, win_h_);
  if (!has_user_pos_) {
    int sx = 0, sy = 0;
    if (LoadSavedPos(sx, sy)) {
      win_x_ = sx;
      win_y_ = sy;
      has_user_pos_ = true;
    } else {
      RepositionDefault();
    }
  }

  DWORD ex_style = WS_EX_TOPMOST | WS_EX_TOOLWINDOW | WS_EX_LAYERED |
                   WS_EX_NOACTIVATE;
  if (locked_) {
    ex_style |= WS_EX_TRANSPARENT;
  }

  hwnd_ = ::CreateWindowExW(
      ex_style, kLyricsClassName, L"AiO Lyrics", WS_POPUP, win_x_, win_y_,
      win_w_, win_h_, nullptr, nullptr, ::GetModuleHandleW(nullptr), this);
  return hwnd_ != nullptr;
}

void DesktopLyricsWindow::RepositionDefault() {
  RECT work{};
  ::SystemParametersInfoW(SPI_GETWORKAREA, 0, &work, 0);
  int work_w = work.right - work.left;
  win_x_ = work.left + (work_w - win_w_) / 2;
  win_y_ = work.bottom - win_h_ - static_cast<int>(26 * GetDpiScale());
}

void DesktopLyricsWindow::ResetPosition() {
  has_user_pos_ = false;
  std::wstring path = GetPosFilePath();
  if (!path.empty()) {
    ::DeleteFileW(path.c_str());
  }
  ComputeLayoutMetrics(win_w_, win_h_);
  RepositionDefault();
  if (hwnd_ && ::IsWindow(hwnd_)) {
    ::SetWindowPos(hwnd_, HWND_TOPMOST, win_x_, win_y_, win_w_, win_h_,
                   SWP_NOACTIVATE);
    if (visible_) {
      RenderLayered();
    }
  }
}

void DesktopLyricsWindow::ApplyLockedStyle() {
  if (!hwnd_ || !::IsWindow(hwnd_)) return;
  LONG_PTR ex = ::GetWindowLongPtrW(hwnd_, GWL_EXSTYLE);
  if (locked_) {
    ex |= WS_EX_TRANSPARENT;
    hovered_ = false;
    hover_btn_ = -1;
    dragging_ = false;
  } else {
    ex &= ~WS_EX_TRANSPARENT;
  }
  ::SetWindowLongPtrW(hwnd_, GWL_EXSTYLE, ex);
  ::SetWindowPos(hwnd_, HWND_TOPMOST, 0, 0, 0, 0,
                 SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE | SWP_FRAMECHANGED);
}

void DesktopLyricsWindow::Update(bool visible,
                                 const std::wstring& primary_line,
                                 const std::wstring& secondary_line,
                                 bool is_playing,
                                 bool locked,
                                 int size_level,
                                 int active_slot,
                                 bool staggered_align,
                                 double progress,
                                 int duration_ms) {
  int clamped_size = std::max(0, std::min(2, size_level));
  bool size_changed = (clamped_size != size_level_);
  bool lock_changed = (locked != locked_);

  visible_ = visible;
  primary_ = primary_line;
  secondary_ = secondary_line;
  is_playing_ = is_playing;
  locked_ = locked;
  size_level_ = clamped_size;
  active_slot_ = std::max(0, std::min(2, active_slot));
  staggered_align_ = staggered_align;
  base_progress_ = std::max(0.0, std::min(1.0, progress));
  duration_ms_ = std::max(0, duration_ms);
  progress_anchor_tick_ = ::GetTickCount64();

  if (!visible_) {
    SyncKaraokeTimer();
    if (hwnd_ && ::IsWindow(hwnd_)) {
      hovered_ = false;
      hover_btn_ = -1;
      ::ShowWindow(hwnd_, SW_HIDE);
    }
    return;
  }

  if (!EnsureCreated()) return;

  if (size_changed) {
    int old_h = win_h_;
    ComputeLayoutMetrics(win_w_, win_h_);
    win_y_ -= (win_h_ - old_h);
    ::SetWindowPos(hwnd_, HWND_TOPMOST, win_x_, win_y_, win_w_, win_h_,
                   SWP_NOACTIVATE);
  }
  if (lock_changed) {
    ApplyLockedStyle();
  }

  RenderLayered();
  ::ShowWindow(hwnd_, SW_SHOWNOACTIVATE);
  ::SetWindowPos(hwnd_, HWND_TOPMOST, 0, 0, 0, 0,
                 SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE | SWP_SHOWWINDOW);
  SyncKaraokeTimer();
}

void DesktopLyricsWindow::Destroy() {
  if (hwnd_ && ::IsWindow(hwnd_)) {
    if (timer_active_) {
      ::KillTimer(hwnd_, kKaraokeTimerId);
      timer_active_ = false;
    }
    ::DestroyWindow(hwnd_);
  }
  hwnd_ = nullptr;
  visible_ = false;
}

int DesktopLyricsWindow::HitTestButton(int px, int py) const {
  if (!hovered_ || locked_) return -1;
  POINT pt{px, py};
  for (int i = 0; i < 5; ++i) {
    if (::PtInRect(&btn_rects_[i], pt)) {
      return i;
    }
  }
  return -1;
}

void DesktopLyricsWindow::RenderLayered() {
  if (!hwnd_ || !::IsWindow(hwnd_) || win_w_ <= 0 || win_h_ <= 0) return;

  HDC screen_dc = ::GetDC(nullptr);
  HDC mem_dc = ::CreateCompatibleDC(screen_dc);

  BITMAPINFO bmi{};
  bmi.bmiHeader.biSize = sizeof(BITMAPINFOHEADER);
  bmi.bmiHeader.biWidth = win_w_;
  bmi.bmiHeader.biHeight = -win_h_;
  bmi.bmiHeader.biPlanes = 1;
  bmi.bmiHeader.biBitCount = 32;
  bmi.bmiHeader.biCompression = BI_RGB;

  void* bits = nullptr;
  HBITMAP bmp =
      ::CreateDIBSection(screen_dc, &bmi, DIB_RGB_COLORS, &bits, nullptr, 0);
  if (!bmp) {
    ::DeleteDC(mem_dc);
    ::ReleaseDC(nullptr, screen_dc);
    return;
  }

  HGDIOBJ old_bmp = ::SelectObject(mem_dc, bmp);
  {
    Gdiplus::Graphics g(mem_dc);
    g.SetSmoothingMode(Gdiplus::SmoothingModeAntiAlias);
    g.SetTextRenderingHint(Gdiplus::TextRenderingHintAntiAliasGridFit);
    g.Clear(Gdiplus::Color(0, 0, 0, 0));

    const float scale = GetDpiScale();
    const float w = static_cast<float>(win_w_);
    const float h = static_cast<float>(win_h_);

    const float toolbar_h = 34.0f * scale;
    if (hovered_ && !locked_) {
      Gdiplus::RectF card(2.0f, 2.0f, w - 4.0f, h - 4.0f);
      Gdiplus::GraphicsPath card_path;
      AddRoundedRectPath(card_path, card, 16.0f * scale);
      Gdiplus::SolidBrush bg_brush(Gdiplus::Color(186, 16, 18, 24));
      g.FillPath(&bg_brush, &card_path);
      Gdiplus::Pen border_pen(Gdiplus::Color(55, 255, 255, 255), 1.0f);
      g.DrawPath(&border_pen, &card_path);

      const float btn_sz = 28.0f * scale;
      const float gap = 10.0f * scale;
      const float total_btns_w = btn_sz * 5.0f + gap * 4.0f;
      const float start_x = (w - total_btns_w) * 0.5f;
      const float top_y = 6.0f * scale;
      for (int i = 0; i < 5; ++i) {
        float bx = start_x + i * (btn_sz + gap);
        btn_rects_[i] = {
            static_cast<LONG>(std::round(bx)),
            static_cast<LONG>(std::round(top_y)),
            static_cast<LONG>(std::round(bx + btn_sz)),
            static_cast<LONG>(std::round(top_y + btn_sz)),
        };
        DrawVectorToolbarIcon(g, i, btn_rects_[i], is_playing_,
                              hover_btn_ == i);
      }
    }

    const float active_pt =
        (size_level_ <= 0 ? 22.0f : (size_level_ >= 2 ? 31.0f : 26.5f)) * scale;
    const float preview_pt = active_pt * 0.82f;
    const float trans_pt =
        (size_level_ <= 0 ? 14.5f : (size_level_ >= 2 ? 20.0f : 17.0f)) * scale;
    const float pad_x = (staggered_align_ ? 34.0f : 22.0f) * scale;

    Gdiplus::FontFamily family(L"Microsoft YaHei UI");
    const bool has_bottom = !secondary_.empty();
    const float text_top = toolbar_h + 2.0f * scale;
    const float text_avail_h = h - text_top - 8.0f * scale;
    const float sweep = static_cast<float>(CurrentKaraokeProgress());

    const Gdiplus::Color active_base(255, 250, 252, 255);
    const Gdiplus::Color active_hi(255, 74, 188, 255);
    const Gdiplus::Color preview_base(215, 218, 224, 236);
    const Gdiplus::Color trans_base(235, 216, 234, 250);
    const Gdiplus::Color trans_hi(255, 112, 208, 255);

    if (staggered_align_ && has_bottom) {
      // Classic monolingual alternating dual-line desktop lyrics (top-left / bottom-right)
      float half_h = text_avail_h * 0.5f;
      bool top_active = (active_slot_ == 0);
      DrawKaraokeOutlinedText(
          g, primary_, family,
          top_active ? Gdiplus::FontStyleBold : Gdiplus::FontStyleRegular,
          top_active ? active_pt : preview_pt,
          Gdiplus::RectF(pad_x, text_top, w - pad_x * 2.0f, half_h),
          Gdiplus::StringAlignmentNear,
          top_active ? active_base : preview_base, active_hi,
          top_active ? sweep : 0.0f, (top_active ? 3.0f : 2.4f) * scale);
      DrawKaraokeOutlinedText(
          g, secondary_, family,
          !top_active ? Gdiplus::FontStyleBold : Gdiplus::FontStyleRegular,
          !top_active ? active_pt : preview_pt,
          Gdiplus::RectF(pad_x, text_top + half_h, w - pad_x * 2.0f, half_h),
          Gdiplus::StringAlignmentFar,
          !top_active ? active_base : preview_base, active_hi,
          !top_active ? sweep : 0.0f, (!top_active ? 3.0f : 2.4f) * scale);
    } else if (has_bottom) {
      // Centered bilingual pair (top original + bottom translation) or title + artist
      float prim_h = text_avail_h * 0.58f;
      float sec_h = text_avail_h * 0.42f;
      bool bilingual_sweep = (active_slot_ == 2);
      DrawKaraokeOutlinedText(
          g, primary_, family, Gdiplus::FontStyleBold, active_pt,
          Gdiplus::RectF(pad_x, text_top, w - pad_x * 2.0f, prim_h),
          Gdiplus::StringAlignmentCenter, active_base, active_hi, sweep,
          3.0f * scale);
      DrawKaraokeOutlinedText(
          g, secondary_, family, Gdiplus::FontStyleRegular, trans_pt,
          Gdiplus::RectF(pad_x, text_top + prim_h - 2.0f * scale,
                         w - pad_x * 2.0f, sec_h),
          Gdiplus::StringAlignmentCenter, trans_base, trans_hi,
          bilingual_sweep ? sweep : 0.0f, 2.4f * scale);
    } else {
      // Single-line centered mode
      DrawKaraokeOutlinedText(
          g, primary_, family, Gdiplus::FontStyleBold, active_pt,
          Gdiplus::RectF(pad_x, text_top, w - pad_x * 2.0f, text_avail_h),
          Gdiplus::StringAlignmentCenter, active_base, active_hi, sweep,
          3.0f * scale);
    }
  }

  POINT pt_src{0, 0};
  SIZE sz{win_w_, win_h_};
  POINT pt_dst{win_x_, win_y_};
  BLENDFUNCTION bf{};
  bf.BlendOp = AC_SRC_OVER;
  bf.BlendFlags = 0;
  bf.SourceConstantAlpha = 255;
  bf.AlphaFormat = AC_SRC_ALPHA;

  ::UpdateLayeredWindow(hwnd_, screen_dc, &pt_dst, &sz, mem_dc, &pt_src, 0, &bf,
                        ULW_ALPHA);

  ::SelectObject(mem_dc, old_bmp);
  ::DeleteObject(bmp);
  ::DeleteDC(mem_dc);
  ::ReleaseDC(nullptr, screen_dc);
}

std::wstring DesktopLyricsWindow::GetPosFilePath() const {
  wchar_t exe_path[MAX_PATH]{};
  DWORD len = ::GetModuleFileNameW(nullptr, exe_path, MAX_PATH);
  if (len == 0 || len >= MAX_PATH) return {};
  std::wstring dir(exe_path, len);
  size_t sep = dir.find_last_of(L"\\/");
  if (sep == std::wstring::npos) return {};
  dir.resize(sep);
  std::wstring cfg = dir + L"\\config";
  ::CreateDirectoryW(cfg.c_str(), nullptr);
  return cfg + L"\\lyrics_pos.ini";
}

bool DesktopLyricsWindow::LoadSavedPos(int& x, int& y) const {
  std::wstring path = GetPosFilePath();
  if (path.empty()) return false;
  FILE* fp = nullptr;
  if (_wfopen_s(&fp, path.c_str(), L"r") != 0 || !fp) return false;
  int matched = fscanf_s(fp, "%d %d", &x, &y);
  fclose(fp);
  if (matched < 2) return false;
  RECT rc{x, y, x + win_w_, y + win_h_};
  if (!::MonitorFromRect(&rc, MONITOR_DEFAULTTONULL)) return false;
  return true;
}

void DesktopLyricsWindow::SavePos() const {
  std::wstring path = GetPosFilePath();
  if (path.empty()) return;
  FILE* fp = nullptr;
  if (_wfopen_s(&fp, path.c_str(), L"w") != 0 || !fp) return;
  fprintf(fp, "%d %d\n", win_x_, win_y_);
  fclose(fp);
}

LRESULT CALLBACK DesktopLyricsWindow::WndProc(HWND hwnd,
                                              UINT message,
                                              WPARAM wparam,
                                              LPARAM lparam) noexcept {
  DesktopLyricsWindow* self = nullptr;
  if (message == WM_NCCREATE) {
    auto* cs = reinterpret_cast<CREATESTRUCTW*>(lparam);
    self = static_cast<DesktopLyricsWindow*>(cs->lpCreateParams);
    ::SetWindowLongPtrW(hwnd, GWLP_USERDATA, reinterpret_cast<LONG_PTR>(self));
    self->hwnd_ = hwnd;
  } else {
    self = reinterpret_cast<DesktopLyricsWindow*>(
        ::GetWindowLongPtrW(hwnd, GWLP_USERDATA));
  }
  if (!self) {
    return ::DefWindowProcW(hwnd, message, wparam, lparam);
  }

  switch (message) {
    case WM_MOUSEACTIVATE:
      return MA_NOACTIVATE;

    case WM_TIMER: {
      if (wparam == kKaraokeTimerId) {
        if (!self->visible_ || !self->is_playing_ || self->duration_ms_ <= 0) {
          self->SyncKaraokeTimer();
          return 0;
        }
        self->RenderLayered();
        if (self->CurrentKaraokeProgress() >= 0.999) {
          self->SyncKaraokeTimer();
        }
        return 0;
      }
      break;
    }

    case WM_MOUSEMOVE: {
      if (self->locked_) return 0;
      if (!self->tracking_leave_) {
        TRACKMOUSEEVENT tme{};
        tme.cbSize = sizeof(tme);
        tme.dwFlags = TME_LEAVE;
        tme.hwndTrack = hwnd;
        ::TrackMouseEvent(&tme);
        self->tracking_leave_ = true;
      }
      if (self->dragging_) {
        POINT cur{};
        ::GetCursorPos(&cur);
        self->win_x_ =
            self->drag_win_start_.x + (cur.x - self->drag_cursor_start_.x);
        self->win_y_ =
            self->drag_win_start_.y + (cur.y - self->drag_cursor_start_.y);
        self->has_user_pos_ = true;
        ::SetWindowPos(hwnd, HWND_TOPMOST, self->win_x_, self->win_y_, 0, 0,
                       SWP_NOSIZE | SWP_NOACTIVATE);
        return 0;
      }
      bool need_redraw = false;
      if (!self->hovered_) {
        self->hovered_ = true;
        need_redraw = true;
      }
      int px = GET_X_LPARAM(lparam);
      int py = GET_Y_LPARAM(lparam);
      int hit = self->HitTestButton(px, py);
      if (hit != self->hover_btn_) {
        self->hover_btn_ = hit;
        need_redraw = true;
      }
      ::SetCursor(::LoadCursorW(nullptr, hit >= 0 ? IDC_HAND : IDC_SIZEALL));
      if (need_redraw) {
        self->RenderLayered();
      }
      return 0;
    }

    case WM_MOUSELEAVE: {
      self->tracking_leave_ = false;
      if (!self->dragging_ && (self->hovered_ || self->hover_btn_ != -1)) {
        self->hovered_ = false;
        self->hover_btn_ = -1;
        self->RenderLayered();
      }
      return 0;
    }

    case WM_LBUTTONDOWN: {
      if (self->locked_) return 0;
      int px = GET_X_LPARAM(lparam);
      int py = GET_Y_LPARAM(lparam);
      int hit = self->HitTestButton(px, py);
      if (hit >= 0) {
        static const char* kActions[5] = {"prev", "toggle", "next", "lock",
                                          "close"};
        if (self->on_action_) {
          self->on_action_(kActions[hit]);
        }
        return 0;
      }
      self->dragging_ = true;
      ::GetCursorPos(&self->drag_cursor_start_);
      self->drag_win_start_ = {self->win_x_, self->win_y_};
      ::SetCapture(hwnd);
      return 0;
    }

    case WM_LBUTTONUP: {
      if (self->dragging_) {
        self->dragging_ = false;
        ::ReleaseCapture();
        self->SavePos();
      }
      return 0;
    }
  }
  return ::DefWindowProcW(hwnd, message, wparam, lparam);
}
