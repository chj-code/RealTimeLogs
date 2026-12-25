#include "flutter_window.h"

#include <optional>
#include <flutter/method_channel.h>
#include <flutter/standard_method_codec.h>
#include <cstring>
#include <vector>
#include <utility>

namespace {
// Clipboard screenshots may only expose a CF_DIB. Supply the BMP file header
// Flutter's decoder expects, without keeping the clipboard open while decoding.
std::vector<uint8_t> ClipboardImage() {
  std::vector<uint8_t> bytes;
  if (!OpenClipboard(nullptr)) return bytes;
  const UINT png = RegisterClipboardFormatW(L"PNG");
  const bool is_png = png != 0 && IsClipboardFormatAvailable(png);
  const auto handle = static_cast<HGLOBAL>(GetClipboardData(is_png ? png : static_cast<UINT>(CF_DIB)));
  if (handle) {
    const auto size = GlobalSize(handle);
    const auto* data = static_cast<const uint8_t*>(GlobalLock(handle));
    if (data && size > 0 && size <= 24u * 1024u * 1024u) {
      if (is_png) {
        bytes.assign(data, data + size);
      } else if (size >= sizeof(BITMAPINFOHEADER)) {
        BITMAPINFOHEADER info{};
        std::memcpy(&info, data, sizeof(info));
        BITMAPFILEHEADER header{};
        header.bfType = 0x4D42;
        header.bfSize = static_cast<DWORD>(sizeof(header) + size);
        const DWORD masks = (info.biSize == sizeof(info) &&
            info.biCompression == BI_BITFIELDS) ? 12u : 0u;
        if (info.biSize >= sizeof(info) && info.biSize <= size &&
            info.biBitCount >= 16 && info.biClrUsed == 0) {
          header.bfOffBits = static_cast<DWORD>(sizeof(header)) + info.biSize + masks;
          bytes.resize(sizeof(header));
          std::memcpy(bytes.data(), &header, sizeof(header));
          bytes.insert(bytes.end(), data, data + size);
        }
      }
    }
    if (data) GlobalUnlock(handle);
  }
  CloseClipboard();
  return bytes;
}
}  // namespace

#include "flutter/generated_plugin_registrant.h"

FlutterWindow::FlutterWindow(const flutter::DartProject& project)
    : project_(project) {}

FlutterWindow::~FlutterWindow() {}

bool FlutterWindow::OnCreate() {
  if (!Win32Window::OnCreate()) {
    return false;
  }

  RECT frame = GetClientArea();

  // The size here must match the window dimensions to avoid unnecessary surface
  // creation / destruction in the startup path.
  flutter_controller_ = std::make_unique<flutter::FlutterViewController>(
      frame.right - frame.left, frame.bottom - frame.top, project_);
  // Ensure that basic setup of the controller was successful.
  if (!flutter_controller_->engine() || !flutter_controller_->view()) {
    return false;
  }
  RegisterPlugins(flutter_controller_->engine());
  flutter::MethodChannel<flutter::EncodableValue> image_channel(
      flutter_controller_->engine()->messenger(), "flutter_app_console/note_image",
      &flutter::StandardMethodCodec::GetInstance());
  image_channel.SetMethodCallHandler([](const auto& call, auto result) {
    if (call.method_name() != "png") { result->NotImplemented(); return; }
    auto bytes = ClipboardImage();
    if (bytes.empty()) { result->Success(); return; }
    result->Success(flutter::EncodableValue(std::move(bytes)));
  });
  SetChildContent(flutter_controller_->view()->GetNativeWindow());

  flutter_controller_->engine()->SetNextFrameCallback([&]() {
    this->Show();
  });

  // Flutter can complete the first frame before the "show window" callback is
  // registered. The following call ensures a frame is pending to ensure the
  // window is shown. It is a no-op if the first frame hasn't completed yet.
  flutter_controller_->ForceRedraw();

  return true;
}

void FlutterWindow::OnDestroy() {
  if (flutter_controller_) {
    flutter_controller_ = nullptr;
  }

  Win32Window::OnDestroy();
}

LRESULT
FlutterWindow::MessageHandler(HWND hwnd, UINT const message,
                              WPARAM const wparam,
                              LPARAM const lparam) noexcept {
  // Give Flutter, including plugins, an opportunity to handle window messages.
  if (flutter_controller_) {
    std::optional<LRESULT> result =
        flutter_controller_->HandleTopLevelWindowProc(hwnd, message, wparam,
                                                      lparam);
    if (result) {
      return *result;
    }
  }

  switch (message) {
    case WM_FONTCHANGE:
      flutter_controller_->engine()->ReloadSystemFonts();
      break;
  }

  return Win32Window::MessageHandler(hwnd, message, wparam, lparam);
}
