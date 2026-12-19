#include <windows.h>
#include <cfgmgr32.h>
#include <devguid.h>
#include <setupapi.h>
#include <cwchar>
#include <memory>
#include <new>

// Match a GDI adapter to a started display-class devnode, then verify the
// installed INF against its catalog. Never install, load or enable a driver.
static bool signed_package(HDEVINFO devices, SP_DEVINFO_DATA *device) {
    HKEY key = SetupDiOpenDevRegKey(devices, device, DICS_FLAG_GLOBAL, 0, DIREG_DRV, KEY_READ);
    if (key == INVALID_HANDLE_VALUE) return false;
    wchar_t inf[MAX_PATH] = {};
    DWORD size = sizeof(inf);
    const LSTATUS result = RegGetValueW(key, nullptr, L"InfPath", RRF_RT_REG_SZ,
                                        nullptr, inf, &size);
    RegCloseKey(key);
    if (result != ERROR_SUCCESS || !inf[0] || wcspbrk(inf, L"\\/:")) return false;
    wchar_t file[MAX_PATH] = {};
    const UINT length = GetWindowsDirectoryW(file, MAX_PATH);
    if (!length || length + 6 + wcslen(inf) >= MAX_PATH) return false;
    wcscat_s(file, L"\\INF\\");
    wcscat_s(file, inf);
    SP_INF_SIGNER_INFO_W signer = {};
    signer.cbSize = sizeof(signer);
    return SetupVerifyInfFileW(file, nullptr, &signer) != FALSE;
}

// An adapter returned by EnumDisplayDevicesW has no documented DeviceID.
// Resolve the GDI source to its exact display interface, even when inactive.
// A name or a hardware ID shared by multiple adapters is not proof of identity.
static bool signed_interface(const wchar_t *path, const wchar_t *description) {
    HDEVINFO devices = SetupDiCreateDeviceInfoList(&GUID_DEVCLASS_DISPLAY, nullptr);
    if (devices == INVALID_HANDLE_VALUE) return false;
    SP_DEVICE_INTERFACE_DATA iface = {};
    iface.cbSize = sizeof(iface);
    SP_DEVINFO_DATA device = {};
    device.cbSize = sizeof(device);
    DWORD required = 0;
    ULONG status = 0, problem = 0;
    wchar_t name[512] = {};
    // With no detail buffer SetupAPI still fills the owning devnode and
    // reports ERROR_INSUFFICIENT_BUFFER for the omitted path string.
    const bool verified =
        SetupDiOpenDeviceInterfaceW(devices, path, 0, &iface) &&
        !SetupDiGetDeviceInterfaceDetailW(devices, &iface, nullptr, 0, &required, &device) &&
        GetLastError() == ERROR_INSUFFICIENT_BUFFER &&
        CM_Get_DevNode_Status(&status, &problem, device.DevInst, 0) == CR_SUCCESS &&
        (status & DN_STARTED) && !(status & DN_HAS_PROBLEM) &&
        SetupDiGetDeviceRegistryPropertyW(devices, &device, SPDRP_DEVICEDESC, nullptr,
            reinterpret_cast<BYTE *>(name), sizeof(name) - sizeof(wchar_t), nullptr) &&
        !_wcsicmp(name, description) && signed_package(devices, &device);
    SetupDiDestroyDeviceInfoList(devices);
    return verified;
}

extern "C" bool nexdesk_signed_display(const wchar_t *gdi, const wchar_t *description) {
    if (!gdi || !*gdi || !description || !*description) return false;
    for (int attempt = 0; attempt < 3; ++attempt) {
        UINT32 pathCount = 0, modeCount = 0;
        if (GetDisplayConfigBufferSizes(QDC_ALL_PATHS, &pathCount, &modeCount) != ERROR_SUCCESS ||
            !pathCount || pathCount > 16384 || modeCount > 32768) return false;
        std::unique_ptr<DISPLAYCONFIG_PATH_INFO[]> paths(
            new (std::nothrow) DISPLAYCONFIG_PATH_INFO[pathCount]);
        std::unique_ptr<DISPLAYCONFIG_MODE_INFO[]> modes(
            new (std::nothrow) DISPLAYCONFIG_MODE_INFO[modeCount]);
        if (!paths || !modes) return false;
        const LONG result = QueryDisplayConfig(QDC_ALL_PATHS, &pathCount, paths.get(),
                                                &modeCount, modes.get(), nullptr);
        if (result == ERROR_INSUFFICIENT_BUFFER) continue;
        if (result != ERROR_SUCCESS) return false;
        for (UINT32 i = 0; i < pathCount; ++i) {
            const auto &source = paths[i].sourceInfo;
            DISPLAYCONFIG_SOURCE_DEVICE_NAME name = {};
            name.header.type = DISPLAYCONFIG_DEVICE_INFO_GET_SOURCE_NAME;
            name.header.size = sizeof(name);
            name.header.adapterId = source.adapterId;
            name.header.id = source.id;
            if (DisplayConfigGetDeviceInfo(&name.header) != ERROR_SUCCESS ||
                _wcsicmp(name.viewGdiDeviceName, gdi)) continue;

            DISPLAYCONFIG_ADAPTER_NAME adapter = {};
            adapter.header.type = DISPLAYCONFIG_DEVICE_INFO_GET_ADAPTER_NAME;
            adapter.header.size = sizeof(adapter);
            adapter.header.adapterId = source.adapterId;
            return DisplayConfigGetDeviceInfo(&adapter.header) == ERROR_SUCCESS &&
                   signed_interface(adapter.adapterDevicePath, description);
        }
        break;
    }
    return false;
}
