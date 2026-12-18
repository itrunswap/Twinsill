// Standalone Windows SDK test. Never touches the live clipboard.
// cl /std:c++17 /EHsc /utf-8 /DUNICODE /D_UNICODE /DNOMINMAX file_offer_test.cpp
//    /link ole32.lib shell32.lib user32.lib
#include "../clipboard_file_data.h"

#include <cassert>
#include <cstdio>

using remote_paste::Paths;

static void FocusHandoff() {
  remote_paste::CopyHandoff handoff;
  assert(!handoff.Allows(true, true, 7, 100));
  handoff.ActivationChanged(false, 7, 100);
  assert(handoff.Allows(true, true, 7, 190));
  assert(!handoff.Allows(false, true, 7, 190));
  assert(!handoff.Allows(true, false, 7, 190));
  assert(!handoff.Allows(true, true, 8, 190));
  assert(!handoff.Allows(true, true, 7, 1601));
  handoff.ActivationChanged(true, 7, 200);
  assert(!handoff.Allows(true, true, 7, 210));
}

static void ValidateSelection() {
  using remote_paste::MatchesItem;
  using remote_paste::ValidNames;
  assert(ValidNames({L"测试文档.txt", L"空 目录"}));
  assert(!ValidNames({}));
  assert(!ValidNames(Paths(33, L"item")));
  assert(!ValidNames({L"A.txt", L"a.TXT"}));
  assert(!ValidNames({L"a", L"../b"}));
  assert(!ValidNames({L"folder\\file"}));
  assert(!ValidNames({L"file:stream"}));
  assert(!ValidNames({L"file "}));
  assert(!ValidNames({std::wstring(L"evil\0file", 9)}));
  assert(MatchesItem(L"C:\\临时文件夹\\测试文档.txt", L"测试文档.txt"));
  assert(!MatchesItem(L"D:\\stage\\b", L"a"));
  assert(!MatchesItem(L"\\\\server\\share\\a", L"a"));
  assert(!MatchesItem(L"\\\\?\\C:\\stage\\a", L"a"));
  assert(!MatchesItem(L"C:\\stage\\..\\a", L"a"));
  assert(!MatchesItem(L"C:\\stage\\a:stream", L"stream"));
  assert(!MatchesItem(L"relative\\a", L"a"));
  assert(!remote_paste::StagedBatch({L"C:\\staged\\a"}, {L"a", L"b"}));
}

static void AsyncShellOnly() {
  const Paths paths{L"C:\\暂存\\文档.txt", L"C:\\暂存\\空目录"};
  int requests = 0;
  FORMATETC drop{CF_HDROP, nullptr, DVASPECT_CONTENT, -1, TYMED_HGLOBAL};
  auto* data = new remote_paste::FileData([&](IDataObject* owner) {
    ++requests;
    STGMEDIUM nested{};
    assert(owner->GetData(&drop, &nested) == E_PENDING);
    return paths;
  });
  IDataObjectAsyncCapability* async = nullptr;
  assert(data->QueryInterface(IID_PPV_ARGS(&async)) == S_OK);
  BOOL active = TRUE;
  assert(async->GetAsyncMode(&active) == S_OK && active);
  assert(async->InOperation(&active) == S_OK && !active);
  IEnumFORMATETC* formats = nullptr;
  assert(data->EnumFormatEtc(DATADIR_GET, &formats) == S_OK);
  FORMATETC advertised{};
  ULONG count = 0;
  assert(formats->Next(1, &advertised, &count) == S_OK && count == 1);
  assert(advertised.cfFormat == CF_HDROP && data->QueryGetData(&advertised) == S_OK);
  assert(formats->Next(1, &advertised, &count) == S_OK && count == 1);
  assert(advertised.cfFormat == RegisterClipboardFormatW(CFSTR_PREFERREDDROPEFFECT));
  STGMEDIUM medium{};
  assert(data->GetData(&advertised, &medium) == S_OK);
  assert(*static_cast<DWORD*>(GlobalLock(medium.hGlobal)) == DROPEFFECT_COPY);
  GlobalUnlock(medium.hGlobal);
  ReleaseStgMedium(&medium);
  formats->Release();
  // Metadata access, plain previews and targets without async support do not
  // start a transfer or expose local paths.
  assert(data->GetData(&drop, &medium) == DV_E_FORMATETC);
  assert(async->SetAsyncMode(FALSE) == S_OK);
  assert(FAILED(async->StartOperation(nullptr)));
  assert(async->SetAsyncMode(TRUE) == S_OK);
  assert(async->StartOperation(nullptr) == S_OK);
  assert(async->InOperation(&active) == S_OK && active);
  assert(data->QueryGetData(&drop) == S_OK);
  FORMATETC bad = drop;
  bad.tymed = TYMED_ISTREAM;
  assert(data->GetData(&bad, &medium) == DV_E_TYMED);
  assert(requests == 0);
  assert(data->GetData(&drop, &medium) == S_OK && requests == 1);
  assert(medium.tymed == TYMED_HGLOBAL);
  const auto handle = reinterpret_cast<HDROP>(medium.hGlobal);
  assert(DragQueryFileW(handle, 0xFFFFFFFF, nullptr, 0) == 2);
  for (UINT i = 0; i < paths.size(); ++i) {
    wchar_t path[MAX_PATH]{};
    assert(DragQueryFileW(handle, i, path, MAX_PATH) == paths[i].size());
    assert(paths[i] == path);
  }
  ReleaseStgMedium(&medium);
  assert(async->EndOperation(S_OK, nullptr, DROPEFFECT_COPY) == S_OK);
  assert(data->GetData(&drop, &medium) == DV_E_FORMATETC && requests == 1);
  async->Release();
  assert(data->Release() == 0);
}

static void NoPartialResult() {
  auto* data = new remote_paste::FileData([](IDataObject*) { return Paths{}; });
  FORMATETC drop{CF_HDROP, nullptr, DVASPECT_CONTENT, -1, TYMED_HGLOBAL};
  STGMEDIUM medium{};
  assert(data->StartOperation(nullptr) == S_OK);
  assert(data->GetData(&drop, &medium) == E_ABORT);
  assert(medium.tymed == TYMED_NULL && !medium.hGlobal);
  assert(data->EndOperation(E_ABORT, nullptr, DROPEFFECT_NONE) == S_OK);
  assert(data->Release() == 0);
}

int main() {
  assert(SUCCEEDED(OleInitialize(nullptr)));
  FocusHandoff();
  ValidateSelection();
  AsyncShellOnly();
  NoPartialResult();
  OleUninitialize();
  std::puts("Clipboard file offer unit tests passed.");
  return 0;
}
