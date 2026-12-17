#ifndef RUNNER_CLIPBOARD_FILE_DATA_H_
#define RUNNER_CLIPBOARD_FILE_DATA_H_

#include <windows.h>
#include <ole2.h>
#include <shlobj.h>
#include <shldisp.h>

#include <algorithm>
#include <atomic>
#include <functional>
#include <string>
#include <utility>
#include <vector>

namespace remote_paste {
using Paths = std::vector<std::wstring>;

// A foreground Ctrl+C can finish just after the user switches to Explorer.
// Keep this permission specific to that window, loss of focus and clipboard
// revision. Background polling and switching to another session never qualify.
class CopyHandoff {
 public:
  void ActivationChanged(bool active, DWORD stamp, ULONGLONG now) {
    lost_ = 0;
    stamp_ = active ? 0 : stamp;
    if (!active && stamp) lost_ = now;
  }

  bool Allows(bool explicit_copy, bool external_window, DWORD stamp,
              ULONGLONG now) const {
    const auto lost = lost_.load();
    return explicit_copy && external_window && lost && now >= lost &&
           now - lost <= 1500 && stamp && stamp_.load() == stamp;
  }

 private:
  std::atomic<ULONGLONG> lost_{0};
  std::atomic<DWORD> stamp_{0};
};

inline bool ValidName(const std::wstring& name) {
  return !name.empty() && name.size() <= 255 && name.back() != L'.' &&
         name.back() != L' ' && name.find_first_of(L"<>:\"/\\|?*") == name.npos &&
         std::none_of(name.begin(), name.end(), [](wchar_t c) { return c < 32; });
}

inline bool ValidNames(const Paths& names) {
  if (names.empty() || names.size() > 32) return false;
  for (auto it = names.begin(); it != names.end(); ++it) {
    if (!ValidName(*it)) return false;
    for (auto previous = names.begin(); previous != it; ++previous) {
      if (CompareStringOrdinal(previous->c_str(), -1, it->c_str(), -1, TRUE) ==
          CSTR_EQUAL) return false;
    }
  }
  return true;
}

// Paths come exclusively from the local staging service. Never offer the
// source's paths, UNC/device paths, alternate streams, or a partial batch.
inline bool MatchesItem(const std::wstring& path, const std::wstring& name) {
  if (path.size() < 4 || path.size() >= 32767 || path.compare(1, 2, L":\\") ||
      !((path[0] >= L'A' && path[0] <= L'Z') ||
        (path[0] >= L'a' && path[0] <= L'z'))) return false;
  size_t offset = 3;
  while (true) {
    const auto separator = path.find(L'\\', offset);
    const auto part = path.substr(offset, separator - offset);
    if (!ValidName(part)) return false;
    if (separator == path.npos) return part == name;
    offset = separator + 1;
  }
}

inline bool StagedBatch(const Paths& paths, const Paths& names) {
  if (paths.size() != names.size() || !ValidNames(names)) return false;
  for (size_t i = 0; i < paths.size(); ++i) {
    if (!MatchesItem(paths[i], names[i])) return false;
    const auto attrs = GetFileAttributesW(paths[i].c_str());
    if (attrs == INVALID_FILE_ATTRIBUTES || (attrs & FILE_ATTRIBUTE_REPARSE_POINT)) {
      return false;
    }
  }
  return true;
}

inline HRESULT AllocateMedium(SIZE_T size, STGMEDIUM* medium, void** bytes) {
  HGLOBAL memory = GlobalAlloc(GMEM_MOVEABLE | GMEM_ZEROINIT, size);
  if (!memory) return E_OUTOFMEMORY;
  *bytes = GlobalLock(memory);
  if (!*bytes) {
    GlobalFree(memory);
    return E_OUTOFMEMORY;
  }
  medium->tymed = TYMED_HGLOBAL;
  medium->hGlobal = memory;
  medium->pUnkForRelease = nullptr;
  return S_OK;
}

inline HRESULT WriteDrop(const Paths& paths, STGMEDIUM* medium) {
  if (paths.empty() || paths.size() > 32) return E_ABORT;
  SIZE_T count = 1;  // extra null terminates the entire wide-character list
  for (const auto& path : paths) {
    if (path.empty() || path.size() >= 32767) return E_INVALIDARG;
    count += path.size() + 1;
  }
  void* buffer;
  HRESULT hr = AllocateMedium(sizeof(DROPFILES) + sizeof(wchar_t) * count, medium, &buffer);
  if (FAILED(hr)) return hr;
  auto* header = static_cast<DROPFILES*>(buffer);
  header->pFiles = sizeof(DROPFILES);
  header->fWide = TRUE;
  auto* next = reinterpret_cast<wchar_t*>(header + 1);
  for (const auto& path : paths) {
    next = std::copy(path.begin(), path.end(), next) + 1;
  }
  GlobalUnlock(medium->hGlobal);
  return S_OK;
}

// Owned by a dedicated OLE STA. A synchronous read (including a clipboard
// preview) never authorizes a download. Only an async Shell operation can ask
// the staging service to resolve the offer.
class FileData final : public IDataObject, public IDataObjectAsyncCapability {
 public:
  using Fetch = std::function<Paths(IDataObject*)>;

  explicit FileData(Fetch fetch) : fetch_(std::move(fetch)) {}

  HRESULT STDMETHODCALLTYPE QueryInterface(REFIID iid, void** object) override {
    if (!object) return E_POINTER;
    *object = nullptr;
    if (iid == __uuidof(IUnknown) || iid == __uuidof(IDataObject)) {
      *object = static_cast<IDataObject*>(this);
    } else if (iid == __uuidof(IDataObjectAsyncCapability)) {
      *object = static_cast<IDataObjectAsyncCapability*>(this);
    } else {
      return E_NOINTERFACE;
    }
    AddRef();
    return S_OK;
  }
  ULONG STDMETHODCALLTYPE AddRef() override { return ++refs_; }
  ULONG STDMETHODCALLTYPE Release() override {
    const ULONG count = --refs_;
    if (!count) delete this;
    return count;
  }

  HRESULT STDMETHODCALLTYPE SetAsyncMode(BOOL enabled) override {
    if (in_operation_) return E_UNEXPECTED;
    asynchronous_ = enabled;
    return S_OK;
  }
  HRESULT STDMETHODCALLTYPE GetAsyncMode(BOOL* enabled) override {
    if (!enabled) return E_POINTER;
    *enabled = asynchronous_;
    return S_OK;
  }
  HRESULT STDMETHODCALLTYPE StartOperation(IBindCtx*) override {
    if (!asynchronous_ || in_operation_ || rendering_) return E_UNEXPECTED;
    in_operation_ = TRUE;
    return S_OK;
  }
  HRESULT STDMETHODCALLTYPE InOperation(BOOL* active) override {
    if (!active) return E_POINTER;
    *active = in_operation_;
    return S_OK;
  }
  HRESULT STDMETHODCALLTYPE EndOperation(HRESULT, IBindCtx*, DWORD) override {
    in_operation_ = FALSE;
    return S_OK;
  }

  HRESULT STDMETHODCALLTYPE QueryGetData(FORMATETC* format) override {
    if (!format) return E_POINTER;
    if (format->dwAspect != DVASPECT_CONTENT) return DV_E_DVASPECT;
    if (format->lindex != -1) return DV_E_LINDEX;
    if (!(format->tymed & TYMED_HGLOBAL)) return DV_E_TYMED;
    if (format->cfFormat == CF_HDROP ||
        (effect_ && format->cfFormat == effect_)) return S_OK;
    return DV_E_FORMATETC;
  }
  HRESULT STDMETHODCALLTYPE GetData(FORMATETC* format, STGMEDIUM* medium) override {
    if (!medium) return E_POINTER;
    *medium = {};
    const HRESULT hr = QueryGetData(format);
    if (FAILED(hr)) return hr;
    if (format->cfFormat == effect_) {
      void* buffer;
      const HRESULT alloc = AllocateMedium(sizeof(DWORD), medium, &buffer);
      if (FAILED(alloc)) return alloc;
      *static_cast<DWORD*>(buffer) = DROPEFFECT_COPY;
      GlobalUnlock(medium->hGlobal);
      return S_OK;
    }
    if (!in_operation_) return DV_E_FORMATETC;
    // CoWaitForMultipleHandles can re-enter this STA while Dart is working.
    if (rendering_) return E_PENDING;
    rendering_ = true;
    const auto paths = fetch_(this);
    rendering_ = false;
    return in_operation_ ? WriteDrop(paths, medium) : E_ABORT;
  }
  HRESULT STDMETHODCALLTYPE EnumFormatEtc(DWORD direction, IEnumFORMATETC** out) override {
    if (!out) return E_POINTER;
    *out = nullptr;
    if (direction != DATADIR_GET) return E_NOTIMPL;
    const FORMATETC formats[] = {
        {CF_HDROP, nullptr, DVASPECT_CONTENT, -1, TYMED_HGLOBAL},
        {effect_, nullptr, DVASPECT_CONTENT, -1, TYMED_HGLOBAL}};
    return SHCreateStdEnumFmtEtc(effect_ ? 2 : 1, formats, out);
  }
  HRESULT STDMETHODCALLTYPE GetDataHere(FORMATETC*, STGMEDIUM*) override {
    return E_NOTIMPL;
  }
  HRESULT STDMETHODCALLTYPE GetCanonicalFormatEtc(FORMATETC*, FORMATETC* out) override {
    if (!out) return E_POINTER;
    out->ptd = nullptr;
    return E_NOTIMPL;
  }
  HRESULT STDMETHODCALLTYPE SetData(FORMATETC*, STGMEDIUM*, BOOL) override {
    return E_NOTIMPL;
  }
  HRESULT STDMETHODCALLTYPE DAdvise(FORMATETC*, DWORD, IAdviseSink*, DWORD*) override {
    return OLE_E_ADVISENOTSUPPORTED;
  }
  HRESULT STDMETHODCALLTYPE DUnadvise(DWORD) override { return OLE_E_ADVISENOTSUPPORTED; }
  HRESULT STDMETHODCALLTYPE EnumDAdvise(IEnumSTATDATA**) override {
    return OLE_E_ADVISENOTSUPPORTED;
  }

 private:
  std::atomic<ULONG> refs_{1};
  const CLIPFORMAT effect_ = static_cast<CLIPFORMAT>(
      RegisterClipboardFormatW(CFSTR_PREFERREDDROPEFFECT));
  BOOL asynchronous_ = TRUE;
  BOOL in_operation_ = FALSE;
  bool rendering_ = false;
  Fetch fetch_;
};
}  // namespace remote_paste

#endif  // RUNNER_CLIPBOARD_FILE_DATA_H_
