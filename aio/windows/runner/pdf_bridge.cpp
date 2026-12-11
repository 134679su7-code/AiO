#include "pdf_bridge.h"

#include <winrt/Windows.Data.Pdf.h>
#include <winrt/Windows.Foundation.h>
#include <winrt/Windows.Storage.Streams.h>
#include <winrt/Windows.Storage.h>
#include <winrt/Windows.UI.h>
#include <winrt/base.h>

#include <algorithm>
#include <condition_variable>
#include <cstdint>
#include <filesystem>
#include <mutex>
#include <queue>
#include <string>
#include <thread>
#include <vector>

namespace {

std::wstring Utf8ToWideNormalized(const std::string& utf8) {
  if (utf8.empty()) return {};
  int len = ::MultiByteToWideChar(CP_UTF8, 0, utf8.c_str(),
                                  static_cast<int>(utf8.size()), nullptr, 0);
  if (len <= 0) return {};
  std::wstring out(static_cast<size_t>(len), L'\0');
  ::MultiByteToWideChar(CP_UTF8, 0, utf8.c_str(), static_cast<int>(utf8.size()),
                        out.data(), len);
  std::replace(out.begin(), out.end(), L'/', L'\\');
  // Strip extended-length prefix if present so WinRT StorageFile accepts it.
  if (out.rfind(L"\\\\?\\", 0) == 0) {
    out = out.substr(4);
  }
  return out;
}

std::string WideToUtf8(const std::wstring& wide) {
  if (wide.empty()) return {};
  int len = ::WideCharToMultiByte(CP_UTF8, 0, wide.c_str(),
                                  static_cast<int>(wide.size()), nullptr, 0,
                                  nullptr, nullptr);
  if (len <= 0) return {};
  std::string out(static_cast<size_t>(len), '\0');
  ::WideCharToMultiByte(CP_UTF8, 0, wide.c_str(), static_cast<int>(wide.size()),
                        out.data(), len, nullptr, nullptr);
  return out;
}

}  // namespace

struct WindowsPdfBridge::Impl {
  HWND notify_hwnd = nullptr;
  UINT notify_msg = 0;

  std::mutex job_mu;
  std::condition_variable job_cv;
  std::queue<std::function<void()>> jobs;
  bool stopping = false;

  std::mutex ui_mu;
  std::queue<std::function<void()>> ui_callbacks;

  // Accessed exclusively on worker thread
  std::wstring cached_path;
  int64_t cached_mtime = 0;
  winrt::Windows::Data::Pdf::PdfDocument cached_doc{nullptr};

  std::thread worker;

  Impl(HWND hwnd, UINT msg) : notify_hwnd(hwnd), notify_msg(msg) {
    worker = std::thread([this]() { WorkerLoop(); });
  }

  ~Impl() { Shutdown(); }

  void Shutdown() {
    {
      std::lock_guard<std::mutex> lock(job_mu);
      if (stopping) return;
      stopping = true;
    }
    job_cv.notify_all();
    if (worker.joinable()) {
      worker.join();
    }
    std::lock_guard<std::mutex> ui_lock(ui_mu);
    while (!ui_callbacks.empty()) ui_callbacks.pop();
  }

  void PostToUi(std::function<void()> fn) {
    {
      std::lock_guard<std::mutex> lock(ui_mu);
      ui_callbacks.push(std::move(fn));
    }
    if (notify_hwnd && ::IsWindow(notify_hwnd)) {
      ::PostMessageW(notify_hwnd, notify_msg, 0, 0);
    }
  }

  void DrainUi() {
    std::queue<std::function<void()>> local;
    {
      std::lock_guard<std::mutex> lock(ui_mu);
      std::swap(local, ui_callbacks);
    }
    while (!local.empty()) {
      auto fn = std::move(local.front());
      local.pop();
      if (fn) fn();
    }
  }

  void Enqueue(std::function<void()> job) {
    {
      std::lock_guard<std::mutex> lock(job_mu);
      if (stopping) return;
      jobs.push(std::move(job));
    }
    job_cv.notify_one();
  }

  winrt::Windows::Data::Pdf::PdfDocument OpenDocumentCached(
      const std::wstring& path) {
    int64_t mtime = 0;
    try {
      auto ft = std::filesystem::last_write_time(path);
      mtime = ft.time_since_epoch().count();
    } catch (...) {
    }
    if (cached_doc != nullptr && cached_path == path && cached_mtime == mtime) {
      return cached_doc;
    }
    cached_doc = nullptr;
    cached_path.clear();
    cached_mtime = 0;

    auto file = winrt::Windows::Storage::StorageFile::GetFileFromPathAsync(path)
                    .get();
    auto doc =
        winrt::Windows::Data::Pdf::PdfDocument::LoadFromFileAsync(file).get();
    cached_doc = doc;
    cached_path = path;
    cached_mtime = mtime;
    return doc;
  }

  void WorkerLoop() {
    winrt::init_apartment(winrt::apartment_type::multi_threaded);
    while (true) {
      std::function<void()> job;
      {
        std::unique_lock<std::mutex> lock(job_mu);
        job_cv.wait(lock, [this]() { return stopping || !jobs.empty(); });
        if (stopping && jobs.empty()) break;
        job = std::move(jobs.front());
        jobs.pop();
      }
      if (job) job();
    }
    cached_doc = nullptr;
    winrt::uninit_apartment();
  }
};

WindowsPdfBridge::WindowsPdfBridge(HWND notify_hwnd, UINT notify_msg)
    : impl_(std::make_unique<Impl>(notify_hwnd, notify_msg)) {}

WindowsPdfBridge::~WindowsPdfBridge() = default;

void WindowsPdfBridge::DrainUiCallbacks() {
  if (impl_) impl_->DrainUi();
}

void WindowsPdfBridge::Shutdown() {
  if (impl_) impl_->Shutdown();
}

void WindowsPdfBridge::HandleMethodCall(
    const flutter::MethodCall<flutter::EncodableValue>& call,
    std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result) {
  const auto* args = std::get_if<flutter::EncodableMap>(call.arguments());
  auto get_str = [&](const char* k) -> std::string {
    if (!args) return {};
    auto it = args->find(flutter::EncodableValue(k));
    if (it == args->end()) return {};
    if (const auto* s = std::get_if<std::string>(&it->second)) return *s;
    return {};
  };
  auto get_int = [&](const char* k, int fallback) -> int {
    if (!args) return fallback;
    auto it = args->find(flutter::EncodableValue(k));
    if (it == args->end()) return fallback;
    if (const auto* v = std::get_if<int32_t>(&it->second)) return *v;
    if (const auto* v = std::get_if<int64_t>(&it->second)) {
      return static_cast<int>(*v);
    }
    return fallback;
  };

  // Share the result pointer across worker -> UI callback safely.
  auto shared_res =
      std::shared_ptr<flutter::MethodResult<flutter::EncodableValue>>(
          result.release());

  if (call.method_name() == "getInfo") {
    std::wstring path = Utf8ToWideNormalized(get_str("path"));
    if (path.empty()) {
      shared_res->Error("BAD_ARG", "Empty PDF path");
      return;
    }
    impl_->Enqueue([this, path, shared_res]() {
      try {
        auto doc = impl_->OpenDocumentCached(path);
        uint32_t count = doc.PageCount();
        double first_w = 595.0;
        double first_h = 842.0;
        if (count > 0) {
          auto p0 = doc.GetPage(0);
          auto sz = p0.Size();
          if (sz.Width > 0 && sz.Height > 0) {
            first_w = sz.Width;
            first_h = sz.Height;
          }
          p0.Close();
        }
        impl_->PostToUi([shared_res, count, first_w, first_h]() {
          flutter::EncodableMap map;
          map[flutter::EncodableValue("pageCount")] =
              flutter::EncodableValue(static_cast<int32_t>(count));
          map[flutter::EncodableValue("firstWidth")] =
              flutter::EncodableValue(first_w);
          map[flutter::EncodableValue("firstHeight")] =
              flutter::EncodableValue(first_h);
          shared_res->Success(flutter::EncodableValue(map));
        });
      } catch (const winrt::hresult_error& e) {
        std::string msg = WideToUtf8(std::wstring(e.message().c_str()));
        impl_->PostToUi([shared_res, msg]() {
          shared_res->Error("PDF_ERR", msg.empty() ? "PDF load failed" : msg);
        });
      } catch (const std::exception& e) {
        std::string msg = e.what();
        impl_->PostToUi(
            [shared_res, msg]() { shared_res->Error("PDF_ERR", msg); });
      }
    });
  } else if (call.method_name() == "renderPage") {
    std::wstring path = Utf8ToWideNormalized(get_str("path"));
    int page_idx = get_int("pageIndex", 0);
    int target_w = std::clamp(get_int("width", 1080), 180, 2600);
    if (path.empty() || page_idx < 0) {
      shared_res->Error("BAD_ARG", "Invalid PDF render arguments");
      return;
    }
    impl_->Enqueue([this, path, page_idx, target_w, shared_res]() {
      try {
        auto doc = impl_->OpenDocumentCached(path);
        uint32_t count = doc.PageCount();
        if (static_cast<uint32_t>(page_idx) >= count) {
          impl_->PostToUi([shared_res]() {
            shared_res->Error("OUT_OF_RANGE", "PDF page index out of range");
          });
          return;
        }
        auto page = doc.GetPage(static_cast<uint32_t>(page_idx));
        auto sz = page.Size();
        double aspect =
            (sz.Width > 0 && sz.Height > 0) ? (sz.Height / sz.Width) : 1.414;
        uint32_t out_w = static_cast<uint32_t>(target_w);
        uint32_t out_h = std::clamp<uint32_t>(
            static_cast<uint32_t>(out_w * aspect + 0.5), 180, 4200);

        winrt::Windows::Data::Pdf::PdfPageRenderOptions opts;
        opts.DestinationWidth(out_w);
        opts.DestinationHeight(out_h);
        opts.BackgroundColor(winrt::Windows::UI::Colors::White());

        winrt::Windows::Storage::Streams::InMemoryRandomAccessStream stream;
        page.RenderToStreamAsync(stream, opts).get();
        page.Close();

        uint64_t stream_size = stream.Size();
        stream.Seek(0);
        winrt::Windows::Storage::Streams::DataReader reader(
            stream.GetInputStreamAt(0));
        reader.LoadAsync(static_cast<uint32_t>(stream_size)).get();
        std::vector<uint8_t> bytes(static_cast<size_t>(stream_size));
        if (!bytes.empty()) {
          reader.ReadBytes(bytes);
        }
        reader.DetachStream();
        reader.Close();
        stream.Close();

        impl_->PostToUi(
            [shared_res, bytes = std::move(bytes), out_w, out_h]() mutable {
              flutter::EncodableMap map;
              map[flutter::EncodableValue("bytes")] =
                  flutter::EncodableValue(std::move(bytes));
              map[flutter::EncodableValue("width")] =
                  flutter::EncodableValue(static_cast<int32_t>(out_w));
              map[flutter::EncodableValue("height")] =
                  flutter::EncodableValue(static_cast<int32_t>(out_h));
              shared_res->Success(flutter::EncodableValue(map));
            });
      } catch (const winrt::hresult_error& e) {
        std::string msg = WideToUtf8(std::wstring(e.message().c_str()));
        impl_->PostToUi([shared_res, msg]() {
          shared_res->Error("PDF_ERR", msg.empty() ? "PDF render failed" : msg);
        });
      } catch (const std::exception& e) {
        std::string msg = e.what();
        impl_->PostToUi(
            [shared_res, msg]() { shared_res->Error("PDF_ERR", msg); });
      }
    });
  } else {
    shared_res->NotImplemented();
  }
}
