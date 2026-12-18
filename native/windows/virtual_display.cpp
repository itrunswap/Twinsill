#include <windows.h>
#include <cfgmgr32.h>
#include <devguid.h>
#include <setupapi.h>
#include <cwchar>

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

extern "C" bool nexdesk_signed_display(const wchar_t *id, const wchar_t *description) {
    if (!id || !*id || !description || !*description) return false;
    HDEVINFO devices = SetupDiGetClassDevsW(&GUID_DEVCLASS_DISPLAY, nullptr, nullptr, DIGCF_PRESENT);
    if (devices == INVALID_HANDLE_VALUE) return false;
    SP_DEVINFO_DATA device = {};
    device.cbSize = sizeof(device);
    bool verified = false;
    for (DWORD n = 0; SetupDiEnumDeviceInfo(devices, n, &device); ++n) {
        ULONG status = 0, problem = 0;
        if (CM_Get_DevNode_Status(&status, &problem, device.DevInst, 0) != CR_SUCCESS ||
            !(status & DN_STARTED) || (status & DN_HAS_PROBLEM)) continue;
        wchar_t name[512] = {};
        if (!SetupDiGetDeviceRegistryPropertyW(devices, &device, SPDRP_DEVICEDESC, nullptr,
                reinterpret_cast<BYTE *>(name), sizeof(name) - sizeof(wchar_t), nullptr) ||
            _wcsicmp(name, description)) continue;
        wchar_t instance[MAX_DEVICE_ID_LEN] = {};
        bool matches = SetupDiGetDeviceInstanceIdW(devices, &device, instance,
                            MAX_DEVICE_ID_LEN, nullptr) && !_wcsicmp(instance, id);
        wchar_t ids[2048] = {};
        if (!matches && SetupDiGetDeviceRegistryPropertyW(devices, &device, SPDRP_HARDWAREID,
                nullptr, reinterpret_cast<BYTE *>(ids), sizeof(ids) - 2 * sizeof(wchar_t), nullptr)) {
            for (const wchar_t *p = ids; *p; p += wcslen(p) + 1) {
                if (!_wcsicmp(p, id)) { matches = true; break; }
            }
        }
        if (matches && signed_package(devices, &device)) {
            verified = true;
            break;
        }
    }
    SetupDiDestroyDeviceInfoList(devices);
    return verified;
}
