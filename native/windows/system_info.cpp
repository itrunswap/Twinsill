#include "dxgi_adapters.h"
#include <cstddef>
#include <cstdint>
#include <iterator>

using GpuName = void (*)(void*, const uint16_t*, size_t);

extern "C" void nexdesk_dxgi_gpu_names(GpuName name, void* context) {
  if (!name) return;
  VisitDxgiAdapters([&](auto& adapter) {
    DXGI_ADAPTER_DESC1 info{};
    if (SUCCEEDED(adapter->GetDesc1(&info)) && !(info.Flags & DXGI_ADAPTER_FLAG_SOFTWARE)) {
      uint16_t text[std::size(info.Description)]{};
      size_t length = 0;
      for (const auto unit : info.Description) {
        if (!unit) break;
        text[length++] = static_cast<uint16_t>(unit);
      }
      if (length) name(context, text, length);
    }
    return false;
  });
}
