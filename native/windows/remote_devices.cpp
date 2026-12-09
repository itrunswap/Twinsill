#include <windows.h>
#include <mfapi.h>
#include <mfidl.h>
#include <wrl/client.h>
#include <cstddef>
#include <cstdint>
#include <iterator>

namespace {
struct Foundation {
  const HRESULT started = MFStartup(MF_VERSION, MFSTARTUP_LITE);
  ~Foundation() { if (SUCCEEDED(started)) MFShutdown(); }
};

struct Sources {
  IMFActivate** values = nullptr;
  UINT32 count = 0;
  ~Sources() {
    if (!values) return;
    for (UINT32 i = 0; i < count; ++i) {
      if (values[i]) values[i]->Release();
    }
    CoTaskMemFree(values);
  }
};
}

// Called with a live COM apartment. Enumerate metadata without activating a device.
extern "C" size_t nexdesk_camera_name(uint16_t* out, size_t capacity) {
  Foundation foundation;
  if (FAILED(foundation.started) || !out || capacity == 0) return 0;
  Microsoft::WRL::ComPtr<IMFAttributes> attributes;
  Sources sources;
  if (FAILED(MFCreateAttributes(&attributes, 1)) ||
      FAILED(attributes->SetGUID(MF_DEVSOURCE_ATTRIBUTE_SOURCE_TYPE,
                                  MF_DEVSOURCE_ATTRIBUTE_SOURCE_TYPE_VIDCAP_GUID)) ||
      FAILED(MFEnumDeviceSources(attributes.Get(), &sources.values, &sources.count)) ||
      !sources.values || sources.count == 0 || !sources.values[0]) return 0;
  wchar_t name[512]{};
  UINT32 length = 0;
  if (FAILED(sources.values[0]->GetString(MF_DEVSOURCE_ATTRIBUTE_FRIENDLY_NAME,
                                       name, static_cast<UINT32>(std::size(name)), &length)) ||
      length > capacity) return 0;
  for (UINT32 i = 0; i < length; ++i) out[i] = static_cast<uint16_t>(name[i]);
  return length;
}
