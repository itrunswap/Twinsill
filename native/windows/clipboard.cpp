#define NOMINMAX
#include <windows.h>
#include <wincodec.h>
#include <wrl/client.h>
#include <algorithm>
#include <cstdint>
#include <cstring>
#include <memory>
#include <new>
#include <optional>

namespace {
using Microsoft::WRL::ComPtr;

struct Imaging {
  HRESULT apartment = CoInitializeEx(nullptr, COINIT_MULTITHREADED);
  ComPtr<IWICImagingFactory> factory;
  Imaging() {
    // A caller already running in an STA can use WIC in that apartment.
    if (SUCCEEDED(apartment) || apartment == RPC_E_CHANGED_MODE) {
      CoCreateInstance(CLSID_WICImagingFactory, nullptr, CLSCTX_INPROC_SERVER,
                       IID_PPV_ARGS(&factory));
    }
  }
  ~Imaging() {
    factory.Reset();
    if (SUCCEEDED(apartment)) CoUninitialize();
  }
};

struct Locked {
  HGLOBAL handle;
  BYTE* bytes;
  explicit Locked(HGLOBAL data) : handle(data), bytes(static_cast<BYTE*>(GlobalLock(data))) {}
  ~Locked() { if (bytes) GlobalUnlock(handle); }
};

struct Clipboard {
  HWND owner = nullptr;
  bool opened = false;
  explicit Clipboard(bool writing) {
    if (writing) {
      // EmptyClipboard must assign a non-null owner to allow SetClipboardData.
      owner = CreateWindowExW(0, L"STATIC", L"", 0, 0, 0, 0, 0, HWND_MESSAGE,
                              nullptr, nullptr, nullptr);
      if (!owner) return;
    }
    for (unsigned attempt = 0; attempt < 5; ++attempt) {
      if (attempt) Sleep(5);
      if (OpenClipboard(owner)) {
        opened = true;
        break;
      }
    }
  }
  ~Clipboard() {
    if (opened) CloseClipboard();
    if (owner) DestroyWindow(owner);
  }
};

struct Image {
  HGLOBAL png = nullptr;
  HGLOBAL dib = nullptr;
  std::optional<Clipboard> writer;
  ~Image() {
    if (png) GlobalFree(png);
    if (dib) GlobalFree(dib);
  }
};

UINT pngType() {
  static const UINT type = RegisterClipboardFormatW(L"PNG");
  return type;
}

UINT mimeType() {
  static const UINT type = RegisterClipboardFormatW(L"image/png");
  return type;
}

bool dimensions(UINT width, UINT height, uint64_t limit) {
  return width && height && static_cast<uint64_t>(width) * height <= limit;
}
}

extern "C" int nexdesk_os_clipboard_format() {
  if (IsClipboardFormatAvailable(CF_HDROP)) return 3;
  if (IsClipboardFormatAvailable(pngType()) || IsClipboardFormatAvailable(mimeType()) ||
      IsClipboardFormatAvailable(CF_DIBV5) || IsClipboardFormatAvailable(CF_DIB)) return 2;
  return IsClipboardFormatAvailable(CF_UNICODETEXT) ? 1 : 4;
}

// CF_DIB and CF_DIBV5 screenshots use padded BGR rows in either orientation.
// Parse just the supported uncompressed layouts, never an arbitrary BMP file.
extern "C" size_t nexdesk_os_clipboard_encode_dib(
    const BYTE* data, size_t length, BYTE* out, size_t capacity, uint64_t limit) {
  if (length < sizeof(BITMAPINFOHEADER)) return 0;
  BITMAPV5HEADER info{};
  std::memcpy(&info, data, std::min(length, sizeof(info)));
  const UINT bits = info.bV5BitCount;
  const bool masks = info.bV5Compression == BI_BITFIELDS;
  if (info.bV5Size < sizeof(BITMAPINFOHEADER) || info.bV5Size > sizeof(info) ||
      info.bV5Planes != 1 || info.bV5Width <= 0 || info.bV5Height == LONG_MIN ||
      (bits != 24 && bits != 32) || (!masks && info.bV5Compression != BI_RGB) ||
      info.bV5ClrUsed != 0) return 0;
  const UINT width = info.bV5Width;
  const UINT height = info.bV5Height < 0 ? -info.bV5Height : info.bV5Height;
  if (!dimensions(width, height, limit)) return capacity + 1;
  size_t offset = info.bV5Size;
  if (masks) {
    if (offset == sizeof(BITMAPINFOHEADER)) offset += 3 * sizeof(DWORD);
    if (offset < 52 || info.bV5RedMask != 0xff0000 || info.bV5GreenMask != 0xff00 ||
        info.bV5BlueMask != 0xff) return 0;
  }
  const size_t stride = (static_cast<size_t>(width) * (bits / 8) + 3) & ~size_t(3);
  if (offset > length || height > (length - offset) / stride) return 0;
  const bool alpha = bits == 32 && info.bV5Size >= 56 && info.bV5AlphaMask == 0xff000000;

  Imaging wic;
  ComPtr<IWICStream> stream;
  ComPtr<IWICBitmapEncoder> encoder;
  ComPtr<IWICBitmapFrameEncode> frame;
  WICPixelFormatGUID format = GUID_WICPixelFormat32bppBGRA;
  if (!wic.factory || FAILED(wic.factory->CreateStream(&stream)) ||
      FAILED(stream->InitializeFromMemory(out, static_cast<DWORD>(capacity))) ||
      FAILED(wic.factory->CreateEncoder(GUID_ContainerFormatPng, nullptr, &encoder)) ||
      FAILED(encoder->Initialize(stream.Get(), WICBitmapEncoderNoCache)) ||
      FAILED(encoder->CreateNewFrame(&frame, nullptr)) || FAILED(frame->Initialize(nullptr)) ||
      FAILED(frame->SetSize(width, height)) || FAILED(frame->SetPixelFormat(&format)) ||
      !IsEqualGUID(format, GUID_WICPixelFormat32bppBGRA)) return 0;
  std::unique_ptr<BYTE[]> row(new (std::nothrow) BYTE[width * 4]);
  if (!row) return 0;
  for (UINT y = 0; y < height; ++y) {
    const UINT src = info.bV5Height < 0 ? y : height - 1 - y;
    const BYTE* pixel = data + offset + src * stride;
    for (UINT x = 0; x < width; ++x, pixel += bits / 8) {
      std::memcpy(row.get() + 4 * x, pixel, 3);
      row[4 * x + 3] = alpha ? pixel[3] : 255;
    }
    if (FAILED(frame->WritePixels(1, width * 4, width * 4, row.get()))) return capacity + 1;
  }
  ULARGE_INTEGER end{};
  if (FAILED(frame->Commit()) || FAILED(encoder->Commit()) ||
      FAILED(stream->Seek({}, STREAM_SEEK_CUR, &end))) return capacity + 1;
  return static_cast<size_t>(end.QuadPart);
}

extern "C" size_t nexdesk_os_clipboard_read_png(BYTE* out, size_t capacity, uint64_t limit) {
  std::unique_ptr<BYTE[]> dib;
  size_t size = 0;
  {
    Clipboard board(false);
    if (!board.opened) return 0;
    for (UINT type : {pngType(), mimeType(), UINT(CF_DIBV5), UINT(CF_DIB)}) {
      if (!type || !IsClipboardFormatAvailable(type)) continue;
      HGLOBAL handle = GetClipboardData(type);
      if (!handle) continue;
      size = GlobalSize(handle);
      if (!size) continue;
      Locked data(handle);
      if (!data.bytes) continue;
      if (type == pngType() || type == mimeType()) {
        if (size > capacity) return capacity + 1;
        std::memcpy(out, data.bytes, size);
        return size;
      }
      if (size > limit * 4 + 4096) return capacity + 1;
      dib.reset(new (std::nothrow) BYTE[size]);
      if (!dib) return 0;
      std::memcpy(dib.get(), data.bytes, size);
      break;
    }
  }
  // Never keep other applications out of the clipboard while compressing.
  return dib ? nexdesk_os_clipboard_encode_dib(dib.get(), size, out, capacity, limit) : 0;
}

extern "C" void* nexdesk_os_clipboard_prepare(const BYTE* png, size_t len, uint64_t limit) {
  std::unique_ptr<Image> image(new (std::nothrow) Image);
  if (!image || !pngType()) return nullptr;
  image->png = GlobalAlloc(GHND, len);
  Locked encoded(image->png);
  if (!encoded.bytes) return nullptr;
  std::memcpy(encoded.bytes, png, len);
  Imaging wic;
  ComPtr<IWICStream> stream;
  ComPtr<IWICBitmapDecoder> decoder;
  ComPtr<IWICBitmapFrameDecode> frame;
  ComPtr<IWICBitmapSource> pixels;
  UINT width = 0, height = 0;
  if (!wic.factory || FAILED(wic.factory->CreateStream(&stream)) ||
      FAILED(stream->InitializeFromMemory(encoded.bytes, static_cast<DWORD>(len))) ||
      FAILED(wic.factory->CreateDecoder(GUID_ContainerFormatPng, nullptr, &decoder)) ||
      FAILED(decoder->Initialize(stream.Get(), WICDecodeMetadataCacheOnDemand)) ||
      FAILED(decoder->GetFrame(0, &frame)) || FAILED(frame->GetSize(&width, &height)) ||
      !dimensions(width, height, limit) ||
      FAILED(WICConvertBitmapSource(GUID_WICPixelFormat32bppBGRA, frame.Get(), &pixels)))
    return nullptr;
  BITMAPV5HEADER header{};
  header.bV5Size = sizeof(header);
  header.bV5Width = width;
  header.bV5Height = height;
  header.bV5Planes = 1;
  header.bV5BitCount = 32;
  header.bV5Compression = BI_BITFIELDS;
  header.bV5SizeImage = width * height * 4;
  header.bV5RedMask = 0xff0000;
  header.bV5GreenMask = 0xff00;
  header.bV5BlueMask = 0xff;
  header.bV5AlphaMask = 0xff000000;
  header.bV5CSType = LCS_sRGB;
  header.bV5Intent = LCS_GM_IMAGES;
  image->dib = GlobalAlloc(GHND, sizeof(header) + header.bV5SizeImage);
  Locked bitmap(image->dib);
  if (!bitmap.bytes) return nullptr;
  std::memcpy(bitmap.bytes, &header, sizeof(header));
  BYTE* rows = bitmap.bytes + sizeof(header);
  const UINT stride = width * 4;
  if (FAILED(pixels->CopyPixels(nullptr, stride, header.bV5SizeImage, rows))) return nullptr;
  // A positive-height (bottom-up) DIB also pastes into older Office editors.
  for (UINT y = 0; y < height / 2; ++y) {
    std::swap_ranges(rows + stride * y, rows + stride * (y + 1),
                     rows + stride * (height - 1 - y));
  }
  return image.release();
}

// The Rust caller rechecks session authorization after this potentially
// blocking step. Dropping a cancelled image simply closes the clipboard.
extern "C" bool nexdesk_os_clipboard_acquire(void* prepared) {
  return static_cast<Image*>(prepared)->writer.emplace(true).opened;
}

extern "C" int nexdesk_os_clipboard_publish(void* prepared, uint64_t expected) {
  auto* image = static_cast<Image*>(prepared);
  if (!image->writer || !image->writer->opened) return -1;
  if (!expected || GetClipboardSequenceNumber() != expected) return 0;
  if (!EmptyClipboard()) return -1;
  if (SetClipboardData(pngType(), image->png)) image->png = nullptr;
  if (SetClipboardData(CF_DIBV5, image->dib)) image->dib = nullptr;
  return !image->png && !image->dib ? 1 : -1;
}

extern "C" void nexdesk_os_clipboard_free(void* image) {
  delete static_cast<Image*>(image);
}
