#pragma once
#include <dxgi1_2.h>
#include <wrl/client.h>

// Visit adapters in their DXGI order until the visitor finds a match.
template <typename Visitor>
bool VisitDxgiAdapters(Visitor visit) {
  Microsoft::WRL::ComPtr<IDXGIFactory1> factory;
  if (FAILED(CreateDXGIFactory1(IID_PPV_ARGS(&factory)))) return false;
  for (UINT i = 0;; ++i) {
    Microsoft::WRL::ComPtr<IDXGIAdapter1> adapter;
    if (FAILED(factory->EnumAdapters1(i, &adapter))) return false;
    if (visit(adapter)) return true;
  }
}
