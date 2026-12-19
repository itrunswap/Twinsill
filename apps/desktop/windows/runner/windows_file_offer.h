#ifndef RUNNER_WINDOWS_FILE_OFFER_H_
#define RUNNER_WINDOWS_FILE_OFFER_H_

#include "clipboard_file_data.h"

#include <flutter/encodable_value.h>
#include <flutter/method_channel.h>
#include <flutter/method_result_functions.h>
#include <flutter/standard_method_codec.h>
#include <process.h>

#include <cstdint>
#include <memory>

namespace remote_paste {
using Value = flutter::EncodableValue;

// This message carries no pointers. The engine thread consults only the
// pending/installed offers it still owns when it receives a wake-up.
constexpr UINT kOfferEvent = WM_APP + 65;

inline Paths DecodeList(const Value* value, size_t max_bytes) {
  const auto* list = value ? std::get_if<flutter::EncodableList>(value) : nullptr;
  if (!list || list->empty() || list->size() > 32) return {};
  Paths paths;
  for (const auto& item : *list) {
    const auto* text = std::get_if<std::string>(&item);
    if (!text || text->empty() || text->size() > max_bytes ||
        text->find('\0') != text->npos) return {};
    const auto length = static_cast<int>(text->size());
    std::wstring wide(text->size(), 0);
    const int size = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, text->data(),
                                         length, wide.data(), length);
    if (!size) return {};
    wide.resize(size);
    paths.emplace_back(std::move(wide));
  }
  return paths;
}

inline const Value* Field(const Value* args, const char* key) {
  const auto* map = args ? std::get_if<flutter::EncodableMap>(args) : nullptr;
  if (!map) return nullptr;
  const auto it = map->find(Value(key));
  return it != map->end() ? &it->second : nullptr;
}

inline bool CanPublish(HWND hwnd, DWORD stamp, bool explicit_copy,
                       const CopyHandoff& handoff) {
  const HWND foreground = GetForegroundWindow();
  if (!foreground || !IsWindow(hwnd) || stamp != GetClipboardSequenceNumber()) {
    return false;
  }
  if (foreground == hwnd) return true;
  DWORD process = 0;
  GetWindowThreadProcessId(foreground, &process);
  return handoff.Allows(explicit_copy, process && process != GetCurrentProcessId(),
                        stamp, GetTickCount64());
}

// Owned jointly by the platform thread, its OLE STA and the result callback.
// No Flutter pointers are touched off the platform thread.
struct Offer {
  Offer(HWND window, std::string token, DWORD sequence, Paths items,
        std::shared_ptr<void> shutdown, std::shared_ptr<CopyHandoff> activation,
        bool explicit_copy)
      : hwnd(window), id(std::move(token)), stamp(sequence), names(std::move(items)),
        closed(std::move(shutdown)), handoff(std::move(activation)),
        requested_copy(explicit_copy) {}
  ~Offer() {
    if (cancel) CloseHandle(cancel);
    if (ready) CloseHandle(ready);
  }
  Offer(const Offer&) = delete;
  Offer& operator=(const Offer&) = delete;

  const HWND hwnd;
  const std::string id;
  const DWORD stamp;
  const Paths names;
  const std::shared_ptr<void> closed;
  const std::shared_ptr<CopyHandoff> handoff;
  const bool requested_copy;
  const HANDLE cancel = CreateEventW(nullptr, TRUE, FALSE, nullptr);
  const HANDLE ready = CreateEventW(nullptr, TRUE, FALSE, nullptr);
  std::atomic<int64_t> published{0};  // 0 pending, -1 failed, otherwise sequence
  std::atomic<bool> requested{false};
  Paths paths;  // Written once on the platform thread, before ready is signalled.
  bool started = false;  // STA only
  bool dispatched = false;  // Platform thread only

  bool Cancelled() const { return WaitForSingleObject(cancel, 0) != WAIT_TIMEOUT; }
  bool Notify() const { return PostMessageW(hwnd, kOfferEvent, 0, 0) != 0; }

  Paths Fetch(IDataObject* owner) {
    if (Cancelled() || OleIsCurrentClipboard(owner) != S_OK) return {};
    if (!started) {
      started = true;
      requested = true;
      if (!Notify()) return {};
    }
    // Replacing a selection only revokes future requests. A paste that has
    // already started must retain its own batch, even across a new copy.
    HANDLE signals[] = {closed.get(), ready};
    DWORD index = 0;
    // Keep the owning STA dispatching OLE messages, even for large batches.
    // Only the async Shell caller waits. Never pump the Flutter thread here.
    const auto hr = CoWaitForMultipleHandles(COWAIT_DISPATCH_WINDOW_MESSAGES,
                                              30 * 60 * 1000, 2, signals, &index);
    if (hr != S_OK || index != 1 || !StagedBatch(paths, names)) return {};
    return paths;
  }

  void Serve(IDataObject* owner) {
    // Recheck both conditions immediately before changing clipboard ownership.
    if (Cancelled() || !CanPublish(hwnd, stamp, requested_copy, *handoff) ||
        FAILED(OleSetClipboard(owner))) {
      published = -1;
      Notify();
      return;
    }
    const auto sequence = GetClipboardSequenceNumber();
    published = sequence && OleIsCurrentClipboard(owner) == S_OK
                    ? static_cast<int64_t>(sequence) : -1;
    if (Notify() && published > 0) {
      while (!Cancelled() && OleIsCurrentClipboard(owner) == S_OK) {
        const auto status = MsgWaitForMultipleObjects(1, &cancel, FALSE, 500, QS_ALLINPUT);
        if (status == WAIT_TIMEOUT) continue;
        if (status != WAIT_OBJECT_0 + 1) break;
        MSG message;
        while (PeekMessageW(&message, nullptr, 0, 0, PM_REMOVE)) {
          TranslateMessage(&message);
          DispatchMessageW(&message);
        }
      }
    }
    // Never flush an unmaterialized promise or clear another app's clipboard.
    if (OleIsCurrentClipboard(owner) == S_OK) OleSetClipboard(nullptr);
  }

  static unsigned __stdcall Worker(void* parameter) {
    std::unique_ptr<std::shared_ptr<Offer>> argument(
        static_cast<std::shared_ptr<Offer>*>(parameter));
    const auto offer = *argument;
    if (FAILED(OleInitialize(nullptr))) {
      offer->published = -1;
      offer->Notify();
      return 0;
    }
    auto* data = new FileData([offer](IDataObject* obj) { return offer->Fetch(obj); });
    offer->Serve(data);
    data->Release();
    OleUninitialize();
    return 0;
  }

  static bool Start(const std::shared_ptr<Offer>& offer) {
    if (!offer->cancel || !offer->ready || !offer->closed) return false;
    auto* argument = new std::shared_ptr<Offer>(offer);
    const auto handle = _beginthreadex(nullptr, 0, Worker, argument, 0, nullptr);
    if (!handle) {
      delete argument;
      return false;
    }
    CloseHandle(reinterpret_cast<HANDLE>(handle));
    return true;
  }
};
}  // namespace remote_paste

class WindowsFileOffer {
  using Value = remote_paste::Value;
  using Offer = remote_paste::Offer;
  using Result = std::unique_ptr<flutter::MethodResult<Value>>;

 public:
  WindowsFileOffer(HWND hwnd, flutter::BinaryMessenger* messenger)
      : hwnd_(hwnd),
        channel_(messenger, "dev.nexdesk/paste", &flutter::StandardMethodCodec::GetInstance()) {
    channel_.SetMethodCallHandler([this](const auto& call, Result result) {
      if (call.method_name() == "installFileOffer") {
        Install(call.arguments(), std::move(result));
      } else if (call.method_name() == "revokeFileOffer") {
        const auto* id = call.arguments() ? std::get_if<std::string>(call.arguments()) : nullptr;
        const bool pending = id && pending_ && pending_->id == *id;
        const bool active = id && active_ && active_->id == *id;
        if (pending) CancelPending();
        if (active) CancelActive();
        result->Success(Value(pending || active));
      } else {
        result->NotImplemented();
      }
    });
  }
  ~WindowsFileOffer() {
    channel_.SetMethodCallHandler(nullptr);
    if (closed_) SetEvent(closed_.get());
    CancelPending();
    CancelActive();
  }

  void ActivationChanged(bool active) {
    handoff_->ActivationChanged(active, active ? 0 : GetClipboardSequenceNumber(),
                                GetTickCount64());
  }

  void HandleEvent() {
    if (pending_) {
      const auto sequence = pending_->published.load();
      if (sequence > 0) {
        CancelActive();
        active_ = std::move(pending_);
        auto result = std::move(reply_);
        result->Success(Value(sequence));
      } else if (sequence < 0) {
        CancelPending();
      }
    }
    const auto offer = active_;
    if (!offer || !offer->requested.exchange(false) || offer->Cancelled()) return;
    offer->dispatched = true;
    auto complete = [offer](const Value* reply) {
      offer->paths = remote_paste::DecodeList(reply, 32767 * 4);
      SetEvent(offer->ready);
    };
    channel_.InvokeMethod("materialize", std::make_unique<Value>(offer->id),
        std::make_unique<flutter::MethodResultFunctions<Value>>(
          complete,
          [complete](const auto&, const auto&, const auto*) { complete(nullptr); },
          [complete]() { complete(nullptr); }));
  }

 private:
  void Install(const Value* args, Result result) {
    const auto* token = remote_paste::Field(args, "id");
    const auto* id = token ? std::get_if<std::string>(token) : nullptr;
    const auto* version = remote_paste::Field(args, "stamp");
    const int64_t stamp = version ? version->TryGetLongValue().value_or(-1) : -1;
    const auto* requested = remote_paste::Field(args, "explicitCopy");
    const auto* flag = requested ? std::get_if<bool>(requested) : nullptr;
    const bool explicit_copy = flag && *flag;
    auto names = remote_paste::DecodeList(remote_paste::Field(args, "items"), 255);
    if (pending_ || !id || id->empty() || id->size() > 256 ||
        id->find('\0') != id->npos || stamp <= 0 || !remote_paste::ValidNames(names) ||
        stamp > MAXDWORD ||
        !remote_paste::CanPublish(hwnd_, static_cast<DWORD>(stamp), explicit_copy, *handoff_)) {
      result->Success(Value(-1));
      return;
    }
    pending_ = std::make_shared<Offer>(hwnd_, *id, static_cast<DWORD>(stamp),
                                       std::move(names), closed_, handoff_, explicit_copy);
    reply_ = std::move(result);
    if (!Offer::Start(pending_)) CancelPending();
  }
  void CancelPending() {
    if (!pending_) return;
    if (pending_->cancel) SetEvent(pending_->cancel);
    if (pending_->ready) SetEvent(pending_->ready);
    pending_.reset();
    auto result = std::move(reply_);
    result->Success(Value(-1));
  }
  void CancelActive() {
    if (!active_) return;
    SetEvent(active_->cancel);
    if (!active_->dispatched) SetEvent(active_->ready);
    active_.reset();
  }

  const HWND hwnd_;
  flutter::MethodChannel<Value> channel_;
  std::shared_ptr<void> closed_{CreateEventW(nullptr, TRUE, FALSE, nullptr),
                                [](HANDLE value) { if (value) CloseHandle(value); }};
  const std::shared_ptr<remote_paste::CopyHandoff> handoff_ =
      std::make_shared<remote_paste::CopyHandoff>();
  std::shared_ptr<Offer> active_;
  std::shared_ptr<Offer> pending_;
  Result reply_;
};

#endif  // RUNNER_WINDOWS_FILE_OFFER_H_
