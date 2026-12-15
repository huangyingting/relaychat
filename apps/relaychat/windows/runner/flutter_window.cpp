#include "flutter_window.h"

#include <bcrypt.h>
#include <shlobj.h>
#include <wincrypt.h>

#include <filesystem>
#include <fstream>
#include <optional>
#include <string>
#include <vector>

#include <flutter/method_channel.h>
#include <flutter/standard_method_codec.h>

#include "flutter/generated_plugin_registrant.h"

namespace {

std::string Base64Encode32(const unsigned char* bytes, size_t len) {
  static constexpr char kTable[] =
      "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
  std::string out;
  out.reserve(((len + 2) / 3) * 4);
  for (size_t i = 0; i < len; i += 3) {
    unsigned int v = static_cast<unsigned int>(bytes[i]) << 16;
    if (i + 1 < len) v |= static_cast<unsigned int>(bytes[i + 1]) << 8;
    if (i + 2 < len) v |= static_cast<unsigned int>(bytes[i + 2]);
    out.push_back(kTable[(v >> 18) & 0x3F]);
    out.push_back(kTable[(v >> 12) & 0x3F]);
    out.push_back(i + 1 < len ? kTable[(v >> 6) & 0x3F] : '=');
    out.push_back(i + 2 < len ? kTable[v & 0x3F] : '=');
  }
  return out;
}

// Issue #46: Stores/loads a 32-byte Vault KEK protected by Windows DPAPI
// (`CRYPTPROTECT_LOCAL_MACHINE` intentionally omitted so it is bound to the
// current Windows user credential).
std::optional<std::string> GetOrCreateWindowsDpapiVaultKek() {
  PWSTR local_app_data = nullptr;
  if (FAILED(SHGetKnownFolderPath(FOLDERID_LocalAppData, 0, nullptr,
                                  &local_app_data)) ||
      local_app_data == nullptr) {
    return std::nullopt;
  }
  std::filesystem::path dir(local_app_data);
  CoTaskMemFree(local_app_data);
  dir /= L"RelayChat";
  std::error_code ec;
  std::filesystem::create_directories(dir, ec);
  std::filesystem::path blob_path = dir / L"vault.kek.dpapi";

  if (std::filesystem::is_regular_file(blob_path, ec)) {
    std::ifstream in(blob_path, std::ios::binary);
    std::vector<unsigned char> cipher((std::istreambuf_iterator<char>(in)),
                                      std::istreambuf_iterator<char>());
    if (!cipher.empty()) {
      DATA_BLOB enc{static_cast<DWORD>(cipher.size()), cipher.data()};
      DATA_BLOB dec{};
      if (CryptUnprotectData(&enc, nullptr, nullptr, nullptr, nullptr,
                             CRYPTPROTECT_UI_FORBIDDEN, &dec)) {
        std::optional<std::string> b64;
        if (dec.cbData == 32 && dec.pbData != nullptr) {
          b64 = Base64Encode32(dec.pbData, 32);
        }
        if (dec.pbData != nullptr) {
          SecureZeroMemory(dec.pbData, dec.cbData);
          LocalFree(dec.pbData);
        }
        if (b64.has_value()) return b64;
      }
    }
  }

  unsigned char raw[32];
  if (BCryptGenRandom(nullptr, raw, sizeof(raw),
                      BCRYPT_USE_SYSTEM_PREFERRED_RNG) != 0) {
    return std::nullopt;
  }
  DATA_BLOB plain{sizeof(raw), raw};
  DATA_BLOB protected_blob{};
  if (!CryptProtectData(&plain, L"RelayChat Vault Master KEK", nullptr, nullptr,
                        nullptr, CRYPTPROTECT_UI_FORBIDDEN, &protected_blob)) {
    SecureZeroMemory(raw, sizeof(raw));
    return std::nullopt;
  }
  std::ofstream out(blob_path, std::ios::binary | std::ios::trunc);
  out.write(reinterpret_cast<const char*>(protected_blob.pbData),
            protected_blob.cbData);
  out.flush();
  const bool write_ok = out.good();
  out.close();
  LocalFree(protected_blob.pbData);
  std::optional<std::string> res;
  if (write_ok) {
    res = Base64Encode32(raw, sizeof(raw));
  }
  SecureZeroMemory(raw, sizeof(raw));
  return res;
}

}  // namespace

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

  auto host_channel =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          flutter_controller_->engine()->messenger(),
          "io.relaychat.media/host",
          &flutter::StandardMethodCodec::GetInstance());
  host_channel->SetMethodCallHandler(
      [](const flutter::MethodCall<flutter::EncodableValue>& call,
         std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
             result) {
        if (call.method_name() == "getOrCreateVaultKek") {
          auto kek = GetOrCreateWindowsDpapiVaultKek();
          if (kek.has_value()) {
            result->Success(flutter::EncodableValue(*kek));
          } else {
            result->Success(flutter::EncodableValue());
          }
        } else {
          result->NotImplemented();
        }
      });
  host_channel.release();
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
      if (flutter_controller_) {
        flutter_controller_->engine()->ReloadSystemFonts();
      }
      break;
  }

  return Win32Window::MessageHandler(hwnd, message, wparam, lparam);
}
