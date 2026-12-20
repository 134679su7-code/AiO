#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#include <winsock2.h>
#include <ws2tcpip.h>
#include <iphlpapi.h>

#include "flutter_window.h"
#include "desktop_lyrics_window.h"
#include "pdf_bridge.h"

#include <commctrl.h>
#include <dpapi.h>
#include <dwmapi.h>
#include <flutter/standard_method_codec.h>
#include <shellapi.h>
#include <shlobj.h>
#include <shobjidl.h>
#include <windowsx.h>

#include <atomic>
#include <cstring>
#include <optional>
#include <string>
#include <vector>

#include "flutter/generated_plugin_registrant.h"

namespace {

COLORREF ArgbToColorRef(int64_t argb) {
  BYTE r = static_cast<BYTE>((argb >> 16) & 0xFF);
  BYTE g = static_cast<BYTE>((argb >> 8) & 0xFF);
  BYTE b = static_cast<BYTE>(argb & 0xFF);
  return RGB(r, g, b);
}

std::string WideToUtf8(const std::wstring& wide) {
  if (wide.empty()) return {};
  int len = WideCharToMultiByte(CP_UTF8, 0, wide.c_str(),
                                static_cast<int>(wide.size()), nullptr, 0,
                                nullptr, nullptr);
  if (len <= 0) return {};
  std::string out(static_cast<size_t>(len), '\0');
  WideCharToMultiByte(CP_UTF8, 0, wide.c_str(), static_cast<int>(wide.size()),
                      out.data(), len, nullptr, nullptr);
  return out;
}

std::wstring Utf8ToWide(const std::string& utf8) {
  if (utf8.empty()) return {};
  int len = MultiByteToWideChar(CP_UTF8, 0, utf8.c_str(),
                                static_cast<int>(utf8.size()), nullptr, 0);
  if (len <= 0) return {};
  std::wstring out(static_cast<size_t>(len), L'\0');
  MultiByteToWideChar(CP_UTF8, 0, utf8.c_str(), static_cast<int>(utf8.size()),
                      out.data(), len);
  return out;
}

constexpr const wchar_t kAutoStartRegKey[] =
    L"Software\\Microsoft\\Windows\\CurrentVersion\\Run";
constexpr const wchar_t kAutoStartValueName[] = L"AiO";
constexpr const char kVaultDpapiEntropy[] = "AiO-Vault-Session-DPAPI-v1";

std::optional<std::vector<uint8_t>> SealWithDpapi(
    const std::vector<uint8_t>& plain) {
  if (plain.empty()) return std::nullopt;
  DATA_BLOB in_blob{};
  in_blob.cbData = static_cast<DWORD>(plain.size());
  in_blob.pbData = const_cast<BYTE*>(plain.data());

  DATA_BLOB entropy{};
  entropy.cbData = static_cast<DWORD>(sizeof(kVaultDpapiEntropy) - 1);
  entropy.pbData = reinterpret_cast<BYTE*>(const_cast<char*>(kVaultDpapiEntropy));

  DATA_BLOB out_blob{};
  if (!::CryptProtectData(&in_blob, L"AiO Vault Session", &entropy, nullptr,
                          nullptr, CRYPTPROTECT_UI_FORBIDDEN, &out_blob)) {
    return std::nullopt;
  }
  std::vector<uint8_t> sealed(out_blob.pbData,
                              out_blob.pbData + out_blob.cbData);
  ::LocalFree(out_blob.pbData);
  return sealed;
}

std::optional<std::vector<uint8_t>> UnsealWithDpapi(
    const std::vector<uint8_t>& sealed) {
  if (sealed.empty()) return std::nullopt;
  DATA_BLOB in_blob{};
  in_blob.cbData = static_cast<DWORD>(sealed.size());
  in_blob.pbData = const_cast<BYTE*>(sealed.data());

  DATA_BLOB entropy{};
  entropy.cbData = static_cast<DWORD>(sizeof(kVaultDpapiEntropy) - 1);
  entropy.pbData = reinterpret_cast<BYTE*>(const_cast<char*>(kVaultDpapiEntropy));

  DATA_BLOB out_blob{};
  if (!::CryptUnprotectData(&in_blob, nullptr, &entropy, nullptr, nullptr,
                            CRYPTPROTECT_UI_FORBIDDEN, &out_blob)) {
    return std::nullopt;
  }
  std::vector<uint8_t> plain(out_blob.pbData, out_blob.pbData + out_blob.cbData);
  ::SecureZeroMemory(out_blob.pbData, out_blob.cbData);
  ::LocalFree(out_blob.pbData);
  return plain;
}

// Native Win32 Save File dialog returning ONLY the chosen destination path (zero RAM copy).
std::optional<std::string> PickSaveFilePathWin32(
    HWND owner,
    const std::wstring& dialog_title,
    const std::wstring& suggested_name,
    const std::wstring& filter_label,
    const std::wstring& extension) {
  IFileSaveDialog* dialog = nullptr;
  HRESULT hr = ::CoCreateInstance(CLSID_FileSaveDialog, nullptr,
                                  CLSCTX_INPROC_SERVER, IID_PPV_ARGS(&dialog));
  if (FAILED(hr) || !dialog) {
    return std::nullopt;
  }

  DWORD options = 0;
  if (SUCCEEDED(dialog->GetOptions(&options))) {
    dialog->SetOptions(options | FOS_FORCEFILESYSTEM | FOS_OVERWRITEPROMPT |
                       FOS_PATHMUSTEXIST);
  }
  if (!dialog_title.empty()) {
    dialog->SetTitle(dialog_title.c_str());
  }
  if (!suggested_name.empty()) {
    dialog->SetFileName(suggested_name.c_str());
  }

  std::wstring clean_ext = extension;
  while (!clean_ext.empty() && clean_ext.front() == L'.') {
    clean_ext.erase(clean_ext.begin());
  }
  std::wstring spec_pattern = clean_ext.empty() ? L"*.*" : (L"*." + clean_ext);
  std::wstring spec_label = filter_label.empty() ? L"文件" : filter_label;
  COMDLG_FILTERSPEC filters[2] = {
      {spec_label.c_str(), spec_pattern.c_str()},
      {L"所有文件 (*.*)", L"*.*"},
  };
  dialog->SetFileTypes(clean_ext.empty() ? 1 : 2, filters);
  dialog->SetFileTypeIndex(1);
  if (!clean_ext.empty()) {
    dialog->SetDefaultExtension(clean_ext.c_str());
  }

  std::optional<std::string> chosen;
  hr = dialog->Show(owner);
  if (SUCCEEDED(hr)) {
    IShellItem* item = nullptr;
    if (SUCCEEDED(dialog->GetResult(&item)) && item) {
      PWSTR file_path = nullptr;
      if (SUCCEEDED(item->GetDisplayName(SIGDN_FILESYSPATH, &file_path)) &&
          file_path) {
        chosen = WideToUtf8(std::wstring(file_path));
        ::CoTaskMemFree(file_path);
      }
      item->Release();
    }
  }
  dialog->Release();
  return chosen;
}

bool IsAutoStartEnabled() {
  HKEY key = nullptr;
  if (::RegOpenKeyExW(HKEY_CURRENT_USER, kAutoStartRegKey, 0, KEY_READ,
                      &key) != ERROR_SUCCESS) {
    return false;
  }
  DWORD type = 0;
  DWORD size = 0;
  LONG rc = ::RegQueryValueExW(key, kAutoStartValueName, nullptr, &type,
                               nullptr, &size);
  ::RegCloseKey(key);
  return rc == ERROR_SUCCESS && type == REG_SZ && size > sizeof(wchar_t);
}

bool SetAutoStartEnabled(bool enabled) {
  HKEY key = nullptr;
  if (::RegCreateKeyExW(HKEY_CURRENT_USER, kAutoStartRegKey, 0, nullptr,
                        REG_OPTION_NON_VOLATILE, KEY_WRITE, nullptr, &key,
                        nullptr) != ERROR_SUCCESS) {
    return false;
  }
  LONG rc = ERROR_SUCCESS;
  if (enabled) {
    wchar_t exe_path[MAX_PATH]{};
    DWORD len = ::GetModuleFileNameW(nullptr, exe_path, MAX_PATH);
    if (len == 0 || len >= MAX_PATH) {
      ::RegCloseKey(key);
      return false;
    }
    std::wstring cmd = L"\"" + std::wstring(exe_path, len) + L"\" --minimized";
    rc = ::RegSetValueExW(
        key, kAutoStartValueName, 0, REG_SZ,
        reinterpret_cast<const BYTE*>(cmd.c_str()),
        static_cast<DWORD>((cmd.size() + 1) * sizeof(wchar_t)));
  } else {
    rc = ::RegDeleteValueW(key, kAutoStartValueName);
    if (rc == ERROR_FILE_NOT_FOUND) rc = ERROR_SUCCESS;
  }
  ::RegCloseKey(key);
  return rc == ERROR_SUCCESS;
}

}  // namespace

struct AioKeyPatchState {
  flutter::MethodChannel<flutter::EncodableValue>* chrome_channel = nullptr;
  bool synthetic_ctrl_down = false;
  ULONGLONG synthetic_ctrl_tick = 0;
  bool suppress_synthetic_v_up = false;
  ULONGLONG suppress_v_tick = 0;
};

namespace {

constexpr UINT_PTR kAioKeySubclassId = 0xA105;
constexpr UINT kWmNetworkChanged = WM_APP + 109;
constexpr UINT kWmPdfResult = WM_APP + 110;
constexpr UINT kWmFramePacerTick = WM_APP + 111;
constexpr UINT kWmStartFileDrag = WM_APP + 112;

bool CopyRgbaImageToClipboard(HWND owner, int width, int height,
                              const std::vector<uint8_t>& rgba) {
  if (width <= 0 || height <= 0) return false;
  const size_t pixel_count =
      static_cast<size_t>(width) * static_cast<size_t>(height);
  if (pixel_count == 0 || rgba.size() != pixel_count * 4) return false;
  const size_t dib_size = sizeof(BITMAPINFOHEADER) + pixel_count * 4;
  HGLOBAL hmem = ::GlobalAlloc(GMEM_MOVEABLE, dib_size);
  if (!hmem) return false;

  auto* dst = static_cast<uint8_t*>(::GlobalLock(hmem));
  if (!dst) {
    ::GlobalFree(hmem);
    return false;
  }

  BITMAPINFOHEADER bih{};
  bih.biSize = sizeof(BITMAPINFOHEADER);
  bih.biWidth = width;
  bih.biHeight = height;  // positive => standard bottom-up DIB
  bih.biPlanes = 1;
  bih.biBitCount = 32;
  bih.biCompression = BI_RGB;
  bih.biSizeImage = static_cast<DWORD>(pixel_count * 4);
  std::memcpy(dst, &bih, sizeof(BITMAPINFOHEADER));

  uint8_t* pixels = dst + sizeof(BITMAPINFOHEADER);
  const size_t row_bytes = static_cast<size_t>(width) * 4;
  for (int y = 0; y < height; ++y) {
    const uint8_t* src_row = rgba.data() + static_cast<size_t>(height - 1 - y) * row_bytes;
    uint8_t* dst_row = pixels + static_cast<size_t>(y) * row_bytes;
    for (int x = 0; x < width; ++x) {
      const uint8_t r = src_row[x * 4 + 0];
      const uint8_t g = src_row[x * 4 + 1];
      const uint8_t b = src_row[x * 4 + 2];
      const uint8_t a = src_row[x * 4 + 3];
      if (a == 255) {
        dst_row[x * 4 + 0] = b;
        dst_row[x * 4 + 1] = g;
        dst_row[x * 4 + 2] = r;
        dst_row[x * 4 + 3] = 255;
      } else {
        const uint32_t inv = 255u - a;
        dst_row[x * 4 + 0] = static_cast<uint8_t>((b * a + 255u * inv) / 255u);
        dst_row[x * 4 + 1] = static_cast<uint8_t>((g * a + 255u * inv) / 255u);
        dst_row[x * 4 + 2] = static_cast<uint8_t>((r * a + 255u * inv) / 255u);
        dst_row[x * 4 + 3] = 255;
      }
    }
  }
  ::GlobalUnlock(hmem);

  if (!::OpenClipboard(owner)) {
    ::GlobalFree(hmem);
    return false;
  }
  ::EmptyClipboard();
  HANDLE set_ok = ::SetClipboardData(CF_DIB, hmem);
  ::CloseClipboard();
  if (!set_ok) {
    ::GlobalFree(hmem);
    return false;
  }
  return true;
}

class AioDropSource : public IDropSource {
 public:
  HRESULT STDMETHODCALLTYPE QueryInterface(REFIID riid,
                                           void** ppvObject) override {
    if (!ppvObject) return E_POINTER;
    if (riid == IID_IUnknown || riid == IID_IDropSource) {
      *ppvObject = static_cast<IDropSource*>(this);
      AddRef();
      return S_OK;
    }
    *ppvObject = nullptr;
    return E_NOINTERFACE;
  }

  ULONG STDMETHODCALLTYPE AddRef() override { return ++ref_count_; }

  ULONG STDMETHODCALLTYPE Release() override {
    ULONG count = --ref_count_;
    if (count == 0) {
      delete this;
    }
    return count;
  }

  HRESULT STDMETHODCALLTYPE QueryContinueDrag(BOOL fEscapePressed,
                                              DWORD grfKeyState) override {
    if (fEscapePressed) return DRAGDROP_S_CANCEL;
    if ((grfKeyState & MK_LBUTTON) == 0) return DRAGDROP_S_DROP;
    return S_OK;
  }

  HRESULT STDMETHODCALLTYPE GiveFeedback(DWORD dwEffect) override {
    (void)dwEffect;
    return DRAGDROP_S_USEDEFAULTCURSORS;
  }

 private:
  std::atomic<ULONG> ref_count_{1};
};

void WINAPI OnIpInterfaceChanged(PVOID caller_context,
                                 PMIB_IPINTERFACE_ROW row,
                                 MIB_NOTIFICATION_TYPE notification_type) {
  (void)row;
  (void)notification_type;
  HWND hwnd = reinterpret_cast<HWND>(caller_context);
  if (hwnd && ::IsWindow(hwnd)) {
    ::PostMessageW(hwnd, kWmNetworkChanged, 0, 0);
  }
}

LRESULT CALLBACK FlutterViewKeySubclassProc(HWND hwnd, UINT msg,
                                            WPARAM wparam, LPARAM lparam,
                                            UINT_PTR uIdSubclass,
                                            DWORD_PTR dwRefData) {
  (void)uIdSubclass;
  if (msg == WM_NCHITTEST) {
    HWND top = ::GetAncestor(hwnd, GA_ROOT);
    if (top && !::IsZoomed(top)) {
      POINT pt{GET_X_LPARAM(lparam), GET_Y_LPARAM(lparam)};
      ::ScreenToClient(top, &pt);
      UINT dpi = ::GetDpiForWindow(top);
      int border = static_cast<int>(6 * dpi / 96);
      if (border < 5) border = 5;
      if (pt.y < border) {
        return HTTRANSPARENT;
      }
    }
  }
  auto* state = reinterpret_cast<AioKeyPatchState*>(dwRefData);
  if (state) {
    const UINT scan_code = (static_cast<UINT>(lparam) >> 16) & 0xFF;
    const ULONGLONG now = ::GetTickCount64();

    if (msg == WM_KEYDOWN || msg == WM_SYSKEYDOWN) {
      if ((wparam == VK_CONTROL || wparam == VK_LCONTROL ||
           wparam == VK_RCONTROL) &&
          scan_code == 0) {
        state->synthetic_ctrl_down = true;
        state->synthetic_ctrl_tick = now;
        UINT mapped = ::MapVirtualKeyW(VK_LCONTROL, MAPVK_VK_TO_VSC);
        lparam = (lparam & ~static_cast<LPARAM>(0x00FF0000)) |
                 (static_cast<LPARAM>(mapped & 0xFF) << 16);
      } else if (wparam == 'V' && scan_code == 0 &&
                 ((state->synthetic_ctrl_down &&
                   now - state->synthetic_ctrl_tick <= 300) ||
                  (::GetKeyState(VK_CONTROL) & 0x8000) != 0)) {
        // Windows 10/11 Clipboard History (Win+V) injects synthetic Ctrl+V
        // with scan_code == 0 (Flutter #143997). Invoke PasteTextIntent directly.
        state->suppress_synthetic_v_up = true;
        state->suppress_v_tick = now;
        if (state->chrome_channel) {
          state->chrome_channel->InvokeMethod("syntheticPaste", nullptr);
        }
        return 0;
      } else if (scan_code == 0) {
        UINT mapped =
            ::MapVirtualKeyW(static_cast<UINT>(wparam), MAPVK_VK_TO_VSC);
        if (mapped != 0) {
          lparam = (lparam & ~static_cast<LPARAM>(0x00FF0000)) |
                   (static_cast<LPARAM>(mapped & 0xFF) << 16);
        }
      }
    } else if (msg == WM_CHAR) {
      if (state->suppress_synthetic_v_up &&
          now - state->suppress_v_tick <= 300 &&
          (wparam == 0x16 || wparam == 'v' || wparam == 'V')) {
        return 0;
      }
    } else if (msg == WM_KEYUP || msg == WM_SYSKEYUP) {
      if (wparam == 'V' && state->suppress_synthetic_v_up &&
          now - state->suppress_v_tick <= 300) {
        state->suppress_synthetic_v_up = false;
        return 0;
      }
      if (wparam == VK_CONTROL || wparam == VK_LCONTROL ||
          wparam == VK_RCONTROL) {
        state->synthetic_ctrl_down = false;
        if (scan_code == 0) {
          UINT mapped = ::MapVirtualKeyW(VK_LCONTROL, MAPVK_VK_TO_VSC);
          lparam = (lparam & ~static_cast<LPARAM>(0x00FF0000)) |
                   (static_cast<LPARAM>(mapped & 0xFF) << 16);
        }
      }
    } else if (msg == WM_PASTE) {
      if (state->chrome_channel) {
        state->chrome_channel->InvokeMethod("syntheticPaste", nullptr);
        return 0;
      }
    }
  }
  return ::DefSubclassProc(hwnd, msg, wparam, lparam);
}

}  // namespace

class AioDropTarget : public IDropTarget {
 public:
  AioDropTarget(flutter::MethodChannel<flutter::EncodableValue>* channel,
                std::atomic<bool>* outgoing_drag_active)
      : channel_(channel), outgoing_drag_active_(outgoing_drag_active) {}

  void DetachChannel() {
    channel_ = nullptr;
    outgoing_drag_active_ = nullptr;
  }

  // IUnknown
  HRESULT STDMETHODCALLTYPE QueryInterface(REFIID riid,
                                           void** ppvObject) override {
    if (!ppvObject) return E_POINTER;
    if (riid == IID_IUnknown || riid == IID_IDropTarget) {
      *ppvObject = static_cast<IDropTarget*>(this);
      AddRef();
      return S_OK;
    }
    *ppvObject = nullptr;
    return E_NOINTERFACE;
  }

  ULONG STDMETHODCALLTYPE AddRef() override { return ++ref_count_; }

  ULONG STDMETHODCALLTYPE Release() override {
    ULONG count = --ref_count_;
    if (count == 0) {
      delete this;
    }
    return count;
  }

  // IDropTarget
  HRESULT STDMETHODCALLTYPE DragEnter(IDataObject* pDataObj, DWORD grfKeyState,
                                      POINTL pt, DWORD* pdwEffect) override {
    (void)grfKeyState;
    (void)pt;
    if (outgoing_drag_active_ &&
        outgoing_drag_active_->load(std::memory_order_acquire)) {
      has_files_ = false;
      if (pdwEffect) *pdwEffect = DROPEFFECT_NONE;
      return S_OK;
    }
    has_files_ = HasHDrop(pDataObj);
    if (pdwEffect) {
      *pdwEffect = has_files_ ? DROPEFFECT_COPY : DROPEFFECT_NONE;
    }
    if (has_files_ && channel_) {
      channel_->InvokeMethod("dragEnter", nullptr);
    }
    return S_OK;
  }

  HRESULT STDMETHODCALLTYPE DragOver(DWORD grfKeyState, POINTL pt,
                                     DWORD* pdwEffect) override {
    (void)grfKeyState;
    (void)pt;
    if (outgoing_drag_active_ &&
        outgoing_drag_active_->load(std::memory_order_acquire)) {
      if (pdwEffect) *pdwEffect = DROPEFFECT_NONE;
      return S_OK;
    }
    if (pdwEffect) {
      *pdwEffect = has_files_ ? DROPEFFECT_COPY : DROPEFFECT_NONE;
    }
    return S_OK;
  }

  HRESULT STDMETHODCALLTYPE DragLeave() override {
    if (has_files_ && channel_) {
      channel_->InvokeMethod("dragLeave", nullptr);
    }
    has_files_ = false;
    return S_OK;
  }

  HRESULT STDMETHODCALLTYPE Drop(IDataObject* pDataObj, DWORD grfKeyState,
                                 POINTL pt, DWORD* pdwEffect) override {
    (void)grfKeyState;
    (void)pt;
    has_files_ = false;
    if (pdwEffect) {
      *pdwEffect = DROPEFFECT_NONE;
    }
    if (outgoing_drag_active_ &&
        outgoing_drag_active_->load(std::memory_order_acquire)) {
      return S_OK;
    }
    if (!pDataObj || !channel_) return S_OK;

    FORMATETC fmt = {CF_HDROP, nullptr, DVASPECT_CONTENT, -1, TYMED_HGLOBAL};
    STGMEDIUM stg{};
    if (SUCCEEDED(pDataObj->GetData(&fmt, &stg))) {
      HDROP hdrop = static_cast<HDROP>(GlobalLock(stg.hGlobal));
      if (hdrop) {
        UINT count = DragQueryFileW(hdrop, 0xFFFFFFFF, nullptr, 0);
        flutter::EncodableList paths;
        paths.reserve(count);
        for (UINT i = 0; i < count; ++i) {
          UINT chars = DragQueryFileW(hdrop, i, nullptr, 0);
          if (chars > 0) {
            std::wstring buf(chars + 1, L'\0');
            DragQueryFileW(hdrop, i, buf.data(), chars + 1);
            buf.resize(chars);
            paths.emplace_back(WideToUtf8(buf));
          }
        }
        GlobalUnlock(stg.hGlobal);
        if (!paths.empty()) {
          if (pdwEffect) *pdwEffect = DROPEFFECT_COPY;
          channel_->InvokeMethod(
              "drop",
              std::make_unique<flutter::EncodableValue>(std::move(paths)));
        }
      }
      ReleaseStgMedium(&stg);
    }
    return S_OK;
  }

 private:
  static bool HasHDrop(IDataObject* pDataObj) {
    if (!pDataObj) return false;
    FORMATETC fmt = {CF_HDROP, nullptr, DVASPECT_CONTENT, -1, TYMED_HGLOBAL};
    return pDataObj->QueryGetData(&fmt) == S_OK;
  }

  std::atomic<ULONG> ref_count_{1};
  flutter::MethodChannel<flutter::EncodableValue>* channel_;
  std::atomic<bool>* outgoing_drag_active_ = nullptr;
  bool has_files_ = false;
};

FlutterWindow::FlutterWindow(const flutter::DartProject& project)
    : project_(project) {}

FlutterWindow::~FlutterWindow() {
  StopFramePacerThread();
}

void FlutterWindow::StartFramePacerThreadLocked() {
  if (pacer_thread_.joinable() || pacer_stop_) return;
  pacer_thread_ = std::thread([this]() { FramePacerLoop(); });
}

void FlutterWindow::StopFramePacerThread() {
  {
    std::lock_guard<std::mutex> lock(pacer_mutex_);
    pacer_stop_ = true;
    pacer_active_ = false;
  }
  pacer_cv_.notify_all();
  if (pacer_thread_.joinable()) {
    pacer_thread_.join();
  }
  pacer_tick_pending_.store(false, std::memory_order_relaxed);
}

bool FlutterWindow::SetFramePacerActive(bool active) {
  {
    std::lock_guard<std::mutex> lock(pacer_mutex_);
    if (pacer_stop_) return false;
    pacer_active_ = active;
    if (active) {
      StartFramePacerThreadLocked();
    }
  }
  pacer_cv_.notify_one();
  return true;
}

void FlutterWindow::FramePacerLoop() {
  LARGE_INTEGER freq_li{};
  ::QueryPerformanceFrequency(&freq_li);
  const double us_per_tick =
      freq_li.QuadPart > 0 ? (1000000.0 / static_cast<double>(freq_li.QuadPart))
                           : 0.0;

  // 14.5ms threshold locks cleanly to exact 60.000 FPS across 60/120/240Hz displays:
  // - 240Hz (4.17ms): skips 3 VBlanks (12.50ms), fires on #4 (16.67ms)
  // - 120Hz (8.33ms): skips 1 VBlank  ( 8.33ms), fires on #2 (16.67ms)
  // -  60Hz (16.67ms): fires on every VBlank (16.67ms)
  constexpr int64_t kTargetIntervalUs = 14500;

  LARGE_INTEGER last_fire{};
  bool has_fired = false;
  int consecutive_fast_flushes = 0;

  for (;;) {
    {
      std::unique_lock<std::mutex> lock(pacer_mutex_);
      pacer_cv_.wait(lock, [this]() { return pacer_stop_ || pacer_active_; });
      if (pacer_stop_) {
        break;
      }
    }

    LARGE_INTEGER before_flush{};
    ::QueryPerformanceCounter(&before_flush);
    HRESULT hr = ::DwmFlush();
    LARGE_INTEGER now{};
    ::QueryPerformanceCounter(&now);

    const int64_t flush_dur_us =
        us_per_tick > 0.0
            ? static_cast<int64_t>(
                  static_cast<double>(now.QuadPart - before_flush.QuadPart) *
                  us_per_tick)
            : 16000;

    if (FAILED(hr)) {
      consecutive_fast_flushes = 0;
      ::Sleep(16);
      ::QueryPerformanceCounter(&now);
    } else if (flush_dur_us < 500) {
      // Guard against DwmFlush returning immediately when display sleeps / session locks.
      if (++consecutive_fast_flushes >= 3) {
        consecutive_fast_flushes = 0;
        ::Sleep(16);
        ::QueryPerformanceCounter(&now);
      }
    } else {
      consecutive_fast_flushes = 0;
    }

    {
      std::lock_guard<std::mutex> lock(pacer_mutex_);
      if (pacer_stop_) break;
      if (!pacer_active_) {
        has_fired = false;
        consecutive_fast_flushes = 0;
        continue;
      }
    }

    if (has_fired && us_per_tick > 0.0) {
      const int64_t elapsed_us = static_cast<int64_t>(
          static_cast<double>(now.QuadPart - last_fire.QuadPart) * us_per_tick);
      if (elapsed_us < kTargetIntervalUs) {
        continue;
      }
    }

    HWND hwnd = GetHandle();
    if (!hwnd || !::IsWindow(hwnd) || !::IsWindowVisible(hwnd) ||
        ::IsIconic(hwnd)) {
      has_fired = false;
      ::Sleep(40);
      continue;
    }

    last_fire = now;
    has_fired = true;

    bool expected = false;
    if (pacer_tick_pending_.compare_exchange_strong(
            expected, true, std::memory_order_acq_rel)) {
      const int64_t now_us =
          us_per_tick > 0.0
              ? static_cast<int64_t>(static_cast<double>(now.QuadPart) *
                                     us_per_tick)
              : static_cast<int64_t>(::GetTickCount64()) * 1000;
      pacer_tick_us_.store(now_us, std::memory_order_release);
      if (!::PostMessageW(hwnd, kWmFramePacerTick, 0, 0)) {
        pacer_tick_pending_.store(false, std::memory_order_release);
      }
    }
  }
}

bool FlutterWindow::OnCreate() {
  if (!Win32Window::OnCreate()) {
    return false;
  }

  // Win32Window::Create() invokes Destroy() -> OnDestroy() before creating the
  // window, which sets pacer_stop_ = true. Always re-arm the pacer cleanly here.
  {
    std::lock_guard<std::mutex> lock(pacer_mutex_);
    pacer_stop_ = false;
    pacer_active_ = false;
  }
  pacer_tick_pending_.store(false, std::memory_order_release);

  RECT frame = GetClientArea();

  flutter_controller_ = std::make_unique<flutter::FlutterViewController>(
      frame.right - frame.left, frame.bottom - frame.top, project_);
  if (!flutter_controller_->engine() || !flutter_controller_->view()) {
    return false;
  }
  RegisterPlugins(flutter_controller_->engine());

  HWND view_hwnd = flutter_controller_->view()->GetNativeWindow();
  SetChildContent(view_hwnd);

  // Setup native desktop drag-and-drop MethodChannel + OLE IDropTarget.
  drop_channel_ =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          flutter_controller_->engine()->messenger(),
          "com.aio.media.aio/desktop_drop",
          &flutter::StandardMethodCodec::GetInstance());
  drop_target_ = new AioDropTarget(drop_channel_.get(), &outgoing_drag_active_);
  drop_target_hwnd_ = view_hwnd;
  ::RegisterDragDrop(drop_target_hwnd_, drop_target_);

  // Setup Windows 11 DWM title bar color sync channel.
  chrome_channel_ =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          flutter_controller_->engine()->messenger(),
          "com.aio.media.aio/window_chrome",
          &flutter::StandardMethodCodec::GetInstance());
  chrome_channel_->SetMethodCallHandler(
      [this](const flutter::MethodCall<flutter::EncodableValue>& call,
             std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
                 result) {
        if (call.method_name() == "setTitleBar") {
          const auto* args =
              std::get_if<flutter::EncodableMap>(call.arguments());
          if (args) {
            bool is_dark = true;
            int64_t bg = 0xFF0F1013;
            int64_t text = 0xFFEDEBE4;
            int64_t border = 0xFF272B34;
            auto get_int = [&](const char* k, int64_t fallback) -> int64_t {
              auto it = args->find(flutter::EncodableValue(k));
              if (it == args->end()) return fallback;
              if (const auto* v32 = std::get_if<int32_t>(&it->second)) {
                return static_cast<int64_t>(static_cast<uint32_t>(*v32));
              }
              if (const auto* v64 = std::get_if<int64_t>(&it->second)) {
                return *v64;
              }
              return fallback;
            };
            auto it_dark = args->find(flutter::EncodableValue("isDark"));
            if (it_dark != args->end()) {
              if (const auto* b = std::get_if<bool>(&it_dark->second)) {
                is_dark = *b;
              }
            }
            bg = get_int("bg", bg);
            text = get_int("text", text);
            border = get_int("border", border);
            this->ApplyTitleBarColors(is_dark, ArgbToColorRef(bg),
                                      ArgbToColorRef(text),
                                      ArgbToColorRef(border));
          }
          result->Success();
        } else if (call.method_name() == "startWindowDrag") {
          HWND top = GetHandle();
          if (top) {
            ::ReleaseCapture();
            ::SendMessageW(top, WM_NCLBUTTONDOWN, HTCAPTION, 0);
          }
          result->Success();
        } else if (call.method_name() == "windowMinimize") {
          if (HWND top = GetHandle()) {
            ::ShowWindow(top, SW_MINIMIZE);
          }
          result->Success();
        } else if (call.method_name() == "windowToggleMaximize") {
          if (HWND top = GetHandle()) {
            ::ShowWindow(top, ::IsZoomed(top) ? SW_RESTORE : SW_MAXIMIZE);
          }
          result->Success();
        } else if (call.method_name() == "windowClose") {
          if (HWND top = GetHandle()) {
            ::PostMessageW(top, WM_CLOSE, 0, 0);
          }
          result->Success();
        } else if (call.method_name() == "isWindowMaximized") {
          bool max = GetHandle() && (::IsZoomed(GetHandle()) != FALSE);
          result->Success(flutter::EncodableValue(max));
        } else if (call.method_name() == "setMinimizeToTray") {
          if (const auto* enabled = std::get_if<bool>(call.arguments())) {
            this->SetMinimizeToTrayOnClose(*enabled);
          }
          result->Success();
        } else if (call.method_name() == "prepareExit") {
          this->RemoveTrayIcon();
          result->Success();
        } else if (call.method_name() == "finishExit") {
          result->Success();
          this->ExitApplication();
        } else if (call.method_name() == "getAutoStart") {
          result->Success(flutter::EncodableValue(IsAutoStartEnabled()));
        } else if (call.method_name() == "setAutoStart") {
          bool ok = false;
          if (const auto* enabled = std::get_if<bool>(call.arguments())) {
            ok = SetAutoStartEnabled(*enabled);
          }
          result->Success(flutter::EncodableValue(ok));
        } else if (call.method_name() == "setKeepScreenOn") {
          bool enable = false;
          if (const auto* b = std::get_if<bool>(call.arguments())) {
            enable = *b;
          }
          ::SetThreadExecutionState(
              enable ? (ES_CONTINUOUS | ES_DISPLAY_REQUIRED | ES_SYSTEM_REQUIRED)
                     : ES_CONTINUOUS);
          result->Success();
        } else if (call.method_name() == "getBatteryInfo") {
          flutter::EncodableMap info;
          SYSTEM_POWER_STATUS sps{};
          int32_t level = -1;
          bool charging = false;
          if (::GetSystemPowerStatus(&sps) &&
              (sps.BatteryFlag & 128) == 0 &&
              sps.BatteryLifePercent <= 100) {
            level = static_cast<int32_t>(sps.BatteryLifePercent);
            charging = (sps.ACLineStatus == 1);
          }
          info[flutter::EncodableValue("level")] = flutter::EncodableValue(level);
          info[flutter::EncodableValue("charging")] =
              flutter::EncodableValue(charging);
          result->Success(flutter::EncodableValue(info));
        } else if (call.method_name() == "getAppVersion") {
          flutter::EncodableMap info;
          std::string ver_name = std::to_string(FLUTTER_VERSION_MAJOR) + "." +
                                 std::to_string(FLUTTER_VERSION_MINOR) + "." +
                                 std::to_string(FLUTTER_VERSION_PATCH);
          info[flutter::EncodableValue("versionName")] =
              flutter::EncodableValue(ver_name);
          info[flutter::EncodableValue("versionCode")] =
              flutter::EncodableValue(
                  static_cast<int32_t>(FLUTTER_VERSION_BUILD));
          result->Success(flutter::EncodableValue(info));
        } else if (call.method_name() == "launchUpdater") {
          bool ok = false;
          if (const auto* args =
                  std::get_if<flutter::EncodableMap>(call.arguments())) {
            auto get_str = [&](const char* k) -> std::wstring {
              auto it = args->find(flutter::EncodableValue(k));
              if (it == args->end()) return {};
              if (const auto* s = std::get_if<std::string>(&it->second)) {
                return Utf8ToWide(*s);
              }
              return {};
            };
            std::wstring script = get_str("scriptPath");
            std::wstring job = get_str("jobFile");
            std::wstring work_dir = get_str("workDir");
            if (!script.empty() && !job.empty()) {
              std::wstring params =
                  L"-NoProfile -NonInteractive -InputFormat None "
                  L"-ExecutionPolicy Bypass -WindowStyle Hidden -File \"" +
                  script + L"\" -JobFile \"" + job + L"\"";
              HINSTANCE h = ::ShellExecuteW(
                  nullptr, L"open",
                  L"C:\\Windows\\System32\\WindowsPowerShell\\v1.0\\powershell.exe",
                  params.c_str(),
                  work_dir.empty() ? nullptr : work_dir.c_str(), SW_HIDE);
              ok = reinterpret_cast<INT_PTR>(h) > 32;
            }
          }
          result->Success(flutter::EncodableValue(ok));
        } else if (call.method_name() == "setFramePacerActive") {
          bool active = false;
          if (const auto* b = std::get_if<bool>(call.arguments())) {
            active = *b;
          }
          bool ok = this->SetFramePacerActive(active);
          result->Success(flutter::EncodableValue(ok));
        } else if (call.method_name() == "sealVaultSession") {
          if (const auto* bytes =
                  std::get_if<std::vector<uint8_t>>(call.arguments())) {
            auto sealed = SealWithDpapi(*bytes);
            if (sealed.has_value()) {
              result->Success(flutter::EncodableValue(std::move(*sealed)));
            } else {
              result->Success();
            }
          } else {
            result->Success();
          }
        } else if (call.method_name() == "unsealVaultSession") {
          if (const auto* bytes =
                  std::get_if<std::vector<uint8_t>>(call.arguments())) {
            auto plain = UnsealWithDpapi(*bytes);
            if (plain.has_value()) {
              result->Success(flutter::EncodableValue(std::move(*plain)));
            } else {
              result->Success();
            }
          } else {
            result->Success();
          }
        } else if (call.method_name() == "clearVaultSession") {
          result->Success(flutter::EncodableValue(true));
        } else if (call.method_name() == "copyRgbaImageToClipboard") {
          bool ok = false;
          if (const auto* args =
                  std::get_if<flutter::EncodableMap>(call.arguments())) {
            int width = 0;
            int height = 0;
            const std::vector<uint8_t>* rgba = nullptr;
            auto it_w = args->find(flutter::EncodableValue("width"));
            if (it_w != args->end()) {
              if (const auto* v32 = std::get_if<int32_t>(&it_w->second)) {
                width = *v32;
              } else if (const auto* v64 = std::get_if<int64_t>(&it_w->second)) {
                width = static_cast<int>(*v64);
              }
            }
            auto it_h = args->find(flutter::EncodableValue("height"));
            if (it_h != args->end()) {
              if (const auto* v32 = std::get_if<int32_t>(&it_h->second)) {
                height = *v32;
              } else if (const auto* v64 = std::get_if<int64_t>(&it_h->second)) {
                height = static_cast<int>(*v64);
              }
            }
            auto it_b = args->find(flutter::EncodableValue("rgba"));
            if (it_b != args->end()) {
              rgba = std::get_if<std::vector<uint8_t>>(&it_b->second);
            }
            if (rgba != nullptr) {
              ok = CopyRgbaImageToClipboard(GetHandle(), width, height, *rgba);
            }
          }
          result->Success(flutter::EncodableValue(ok));
        } else if (call.method_name() == "pickSaveFilePath") {
          std::wstring title;
          std::wstring suggested;
          std::wstring filter_label;
          std::wstring ext;
          if (const auto* args =
                  std::get_if<flutter::EncodableMap>(call.arguments())) {
            auto get_wstr = [&](const char* k) -> std::wstring {
              auto it = args->find(flutter::EncodableValue(k));
              if (it == args->end()) return {};
              if (const auto* s = std::get_if<std::string>(&it->second)) {
                return Utf8ToWide(*s);
              }
              return {};
            };
            title = get_wstr("dialogTitle");
            suggested = get_wstr("suggestedName");
            filter_label = get_wstr("filterLabel");
            ext = get_wstr("extension");
          }
          auto chosen = PickSaveFilePathWin32(GetHandle(), title, suggested,
                                              filter_label, ext);
          if (chosen.has_value() && !chosen->empty()) {
            result->Success(flutter::EncodableValue(*chosen));
          } else {
            result->Success();
          }
        } else if (call.method_name() == "startFileDrag") {
          bool scheduled = false;
          if (!outgoing_drag_active_.load(std::memory_order_acquire)) {
            if (const auto* path_utf8 =
                    std::get_if<std::string>(call.arguments())) {
              std::wstring wpath = Utf8ToWide(*path_utf8);
              for (auto& ch : wpath) {
                if (ch == L'/') ch = L'\\';
              }
              if (!wpath.empty() &&
                  ::GetFileAttributesW(wpath.c_str()) != INVALID_FILE_ATTRIBUTES) {
                pending_drag_file_path_ = std::move(wpath);
                if (HWND top = GetHandle()) {
                  ::PostMessageW(top, kWmStartFileDrag, 0, 0);
                  scheduled = true;
                }
              }
            }
          }
          result->Success(flutter::EncodableValue(scheduled));
        } else {
          result->NotImplemented();
        }
      });

  // Native Windows WinRT PDF renderer channel (0 external DLL overhead).
  pdf_bridge_ = std::make_unique<WindowsPdfBridge>(GetHandle(), kWmPdfResult);
  pdf_channel_ =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          flutter_controller_->engine()->messenger(),
          "com.aio.media.aio/pdf_renderer",
          &flutter::StandardMethodCodec::GetInstance());
  pdf_channel_->SetMethodCallHandler(
      [this](const flutter::MethodCall<flutter::EncodableValue>& call,
             std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
                 result) {
        if (pdf_bridge_) {
          pdf_bridge_->HandleMethodCall(call, std::move(result));
        } else {
          result->Error("UNAVAILABLE", "PDF bridge destroyed");
        }
      });

  // Native Windows GDI+ layered transparent desktop lyrics overlay.
  lyrics_channel_ =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          flutter_controller_->engine()->messenger(),
          "com.aio.media.aio/floating_lyrics",
          &flutter::StandardMethodCodec::GetInstance());
  lyrics_window_ = std::make_unique<DesktopLyricsWindow>(
      [this](const std::string& action) {
        if (lyrics_channel_) {
          lyrics_channel_->InvokeMethod(
              "onAction",
              std::make_unique<flutter::EncodableValue>(action));
        }
      });
  lyrics_channel_->SetMethodCallHandler(
      [this](const flutter::MethodCall<flutter::EncodableValue>& call,
             std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
                 result) {
        if (call.method_name() == "hasPermission") {
          result->Success(flutter::EncodableValue(true));
        } else if (call.method_name() == "requestPermission") {
          result->Success(flutter::EncodableValue(true));
        } else if (call.method_name() == "resetPosition") {
          if (lyrics_window_) lyrics_window_->ResetPosition();
          result->Success(flutter::EncodableValue(true));
        } else if (call.method_name() == "update") {
          const auto* args =
              std::get_if<flutter::EncodableMap>(call.arguments());
          if (args && lyrics_window_) {
            auto get_bool = [&](const char* k, bool fb) -> bool {
              auto it = args->find(flutter::EncodableValue(k));
              if (it == args->end()) return fb;
              if (const auto* b = std::get_if<bool>(&it->second)) return *b;
              return fb;
            };
            auto get_int = [&](const char* k, int fb) -> int {
              auto it = args->find(flutter::EncodableValue(k));
              if (it == args->end()) return fb;
              if (const auto* v32 = std::get_if<int32_t>(&it->second)) {
                return static_cast<int>(*v32);
              }
              if (const auto* v64 = std::get_if<int64_t>(&it->second)) {
                return static_cast<int>(*v64);
              }
              return fb;
            };
            auto get_wstr = [&](const char* k) -> std::wstring {
              auto it = args->find(flutter::EncodableValue(k));
              if (it == args->end()) return {};
              if (const auto* s = std::get_if<std::string>(&it->second)) {
                return Utf8ToWide(*s);
              }
              return {};
            };
            auto get_double = [&](const char* k, double fb) -> double {
              auto it = args->find(flutter::EncodableValue(k));
              if (it == args->end()) return fb;
              if (const auto* d = std::get_if<double>(&it->second)) return *d;
              if (const auto* v32 = std::get_if<int32_t>(&it->second)) {
                return static_cast<double>(*v32);
              }
              if (const auto* v64 = std::get_if<int64_t>(&it->second)) {
                return static_cast<double>(*v64);
              }
              return fb;
            };
            bool visible = get_bool("visible", false);
            bool user_enabled = get_bool("enabled", visible);
            bool playing = get_bool("playing", false);
            bool locked = get_bool("locked", false);
            int size_level = get_int("sizeLevel", 1);
            int active_slot = get_int("activeSlot", 0);
            bool staggered_align = get_bool("staggeredAlign", false);
            double progress = get_double("progress", 0.0);
            int duration_ms = get_int("durationMs", 0);
            std::wstring primary = get_wstr("primary");
            std::wstring secondary = get_wstr("secondary");
            lyrics_user_enabled_ = user_enabled;
            lyrics_window_->Update(visible, primary, secondary, playing,
                                   locked, size_level, active_slot,
                                   staggered_align, progress, duration_ms);
          }
          result->Success(flutter::EncodableValue(true));
        } else {
          result->NotImplemented();
        }
      });

  // Install Win+V clipboard history paste fix subclass on Flutter view HWND.
  key_patch_state_ = std::make_unique<AioKeyPatchState>();
  key_patch_state_->chrome_channel = chrome_channel_.get();
  key_subclass_installed_ =
      ::SetWindowSubclass(view_hwnd, FlutterViewKeySubclassProc,
                          kAioKeySubclassId,
                          reinterpret_cast<DWORD_PTR>(key_patch_state_.get())) !=
      FALSE;

  // Watch Windows IP interface / VPN TUN adapter hot-toggle changes.
  ::NotifyIpInterfaceChange(AF_UNSPEC, OnIpInterfaceChanged,
                            reinterpret_cast<PVOID>(GetHandle()), FALSE,
                            &net_notify_handle_);

  flutter_controller_->engine()->SetNextFrameCallback([&]() {
    this->Show();
  });

  flutter_controller_->ForceRedraw();

  return true;
}

void FlutterWindow::OnTrayExitRequested() {
  if (lyrics_window_) {
    lyrics_window_->Destroy();
  }
  if (chrome_channel_) {
    ArmTrayExitFallbackTimer();
    chrome_channel_->InvokeMethod("trayExit", nullptr);
  } else {
    ExitApplication();
  }
}

bool FlutterWindow::IsTrayLyricsEnabled() const {
  return lyrics_user_enabled_;
}

bool FlutterWindow::IsTrayLyricsLocked() const {
  return lyrics_window_ && lyrics_user_enabled_ && lyrics_window_->IsLocked();
}

void FlutterWindow::OnTrayToggleLyrics() {
  if (lyrics_channel_) {
    lyrics_channel_->InvokeMethod(
        "onAction",
        std::make_unique<flutter::EncodableValue>("toggleVisible"));
  }
}

void FlutterWindow::OnTrayUnlockLyrics() {
  if (lyrics_channel_) {
    lyrics_channel_->InvokeMethod(
        "onAction", std::make_unique<flutter::EncodableValue>("unlock"));
  }
}

void FlutterWindow::OnDestroy() {
  StopFramePacerThread();
  ::SetThreadExecutionState(ES_CONTINUOUS);
  if (net_notify_handle_) {
    ::CancelMibChangeNotify2(net_notify_handle_);
    net_notify_handle_ = nullptr;
  }
  if (key_subclass_installed_ && drop_target_hwnd_) {
    ::RemoveWindowSubclass(drop_target_hwnd_, FlutterViewKeySubclassProc,
                           kAioKeySubclassId);
    key_subclass_installed_ = false;
  }
  if (key_patch_state_) {
    key_patch_state_->chrome_channel = nullptr;
    key_patch_state_.reset();
  }
  if (drop_target_) {
    drop_target_->DetachChannel();
    if (drop_target_hwnd_) {
      ::RevokeDragDrop(drop_target_hwnd_);
      drop_target_hwnd_ = nullptr;
    }
    drop_target_->Release();
    drop_target_ = nullptr;
  }
  drop_channel_.reset();
  chrome_channel_.reset();
  pdf_channel_.reset();
  lyrics_channel_.reset();
  if (lyrics_window_) {
    lyrics_window_->Destroy();
    lyrics_window_.reset();
  }
  if (pdf_bridge_) {
    pdf_bridge_->Shutdown();
    pdf_bridge_.reset();
  }

  if (flutter_controller_) {
    flutter_controller_ = nullptr;
  }

  Win32Window::OnDestroy();
}

LRESULT
FlutterWindow::MessageHandler(HWND hwnd, UINT const message,
                              WPARAM const wparam,
                              LPARAM const lparam) noexcept {
  if (flutter_controller_) {
    std::optional<LRESULT> result =
        flutter_controller_->HandleTopLevelWindowProc(hwnd, message, wparam,
                                                      lparam);
    if (result) {
      return *result;
    }
  }

  switch (message) {
    case WM_SIZE: {
      if (chrome_channel_) {
        if (wparam == SIZE_MAXIMIZED || wparam == SIZE_RESTORED) {
          bool is_max = (wparam == SIZE_MAXIMIZED);
          chrome_channel_->InvokeMethod(
              "windowMaximizedChanged",
              std::make_unique<flutter::EncodableValue>(is_max));
        }
        bool render_active = (wparam != SIZE_MINIMIZED) &&
                             (::IsWindowVisible(hwnd) != FALSE);
        chrome_channel_->InvokeMethod(
            "windowRenderActiveChanged",
            std::make_unique<flutter::EncodableValue>(render_active));
      }
      break;
    }
    case WM_ACTIVATE: {
      bool focused = (LOWORD(wparam) != WA_INACTIVE) &&
                     ::IsWindowVisible(hwnd) && !::IsIconic(hwnd);
      if (chrome_channel_) {
        chrome_channel_->InvokeMethod(
            "windowFocusChanged",
            std::make_unique<flutter::EncodableValue>(focused));
      }
      if (lyrics_channel_) {
        lyrics_channel_->InvokeMethod(
            "onWindowFocusChanged",
            std::make_unique<flutter::EncodableValue>(focused));
      }
      break;
    }
    case WM_SHOWWINDOW: {
      bool showing = (wparam != FALSE);
      if (chrome_channel_) {
        bool render_active = showing && !::IsIconic(hwnd);
        chrome_channel_->InvokeMethod(
            "windowRenderActiveChanged",
            std::make_unique<flutter::EncodableValue>(render_active));
      }
      if (lyrics_channel_) {
        bool focused = showing && (::GetForegroundWindow() == hwnd) &&
                       !::IsIconic(hwnd);
        lyrics_channel_->InvokeMethod(
            "onWindowFocusChanged",
            std::make_unique<flutter::EncodableValue>(focused));
      }
      break;
    }
    case WM_FONTCHANGE:
      flutter_controller_->engine()->ReloadSystemFonts();
      break;
    case kWmNetworkChanged: {
      ULONGLONG now = ::GetTickCount64();
      if (now - last_net_notify_tick_ >= 1000) {
        last_net_notify_tick_ = now;
        if (chrome_channel_) {
          chrome_channel_->InvokeMethod("networkChanged", nullptr);
        }
      }
      return 0;
    }
    case kWmPdfResult: {
      if (pdf_bridge_) {
        pdf_bridge_->DrainUiCallbacks();
      }
      return 0;
    }
    case kWmFramePacerTick: {
      pacer_tick_pending_.store(false, std::memory_order_release);
      if (chrome_channel_ && ::IsWindowVisible(hwnd) && !::IsIconic(hwnd)) {
        bool active = false;
        {
          std::lock_guard<std::mutex> lock(pacer_mutex_);
          active = pacer_active_;
        }
        if (active) {
          const int64_t now_us = pacer_tick_us_.load(std::memory_order_acquire);
          chrome_channel_->InvokeMethod(
              "framePacerTick",
              std::make_unique<flutter::EncodableValue>(now_us));
        }
      }
      return 0;
    }
    case kWmStartFileDrag: {
      std::wstring path = std::move(pending_drag_file_path_);
      pending_drag_file_path_.clear();
      if (path.empty() || outgoing_drag_active_.load(std::memory_order_acquire)) {
        return 0;
      }
      if ((::GetAsyncKeyState(VK_LBUTTON) & 0x8000) == 0) {
        return 0;
      }
      PIDLIST_ABSOLUTE pidl = nullptr;
      if (SUCCEEDED(::SHParseDisplayName(path.c_str(), nullptr, &pidl, 0,
                                         nullptr)) &&
          pidl != nullptr) {
        IShellFolder* folder = nullptr;
        PCUITEMID_CHILD child = nullptr;
        if (SUCCEEDED(::SHBindToParent(pidl, IID_IShellFolder,
                                       reinterpret_cast<void**>(&folder),
                                       &child)) &&
            folder != nullptr) {
          IDataObject* data_obj = nullptr;
          if (SUCCEEDED(folder->GetUIObjectOf(
                  hwnd, 1, &child, IID_IDataObject, nullptr,
                  reinterpret_cast<void**>(&data_obj))) &&
              data_obj != nullptr) {
            auto* drop_source = new AioDropSource();
            outgoing_drag_active_.store(true, std::memory_order_release);
            ::ReleaseCapture();
            DWORD effect = DROPEFFECT_NONE;
            ::DoDragDrop(data_obj, drop_source, DROPEFFECT_COPY, &effect);
            outgoing_drag_active_.store(false, std::memory_order_release);
            drop_source->Release();
            data_obj->Release();

            // Notify Flutter view that mouse button was released during native drag loop
            if (drop_target_hwnd_ && ::IsWindow(drop_target_hwnd_)) {
              POINT pt{};
              ::GetCursorPos(&pt);
              ::ScreenToClient(drop_target_hwnd_, &pt);
              ::PostMessageW(drop_target_hwnd_, WM_LBUTTONUP, 0,
                             MAKELPARAM(pt.x, pt.y));
            }
          }
          folder->Release();
        }
        ::CoTaskMemFree(pidl);
      }
      return 0;
    }
  }

  return Win32Window::MessageHandler(hwnd, message, wparam, lparam);
}
