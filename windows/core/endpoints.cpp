// Endpoint discovery: physical microphones, the VB-CABLE pair, defaults and active streams.
#include <initguid.h>

#include "audio_core.h"
#include "com_util.h"

#include <cfgmgr32.h>
#include <functiondiscoverykeys_devpkey.h>

#include <string>
#include <utility>
#include <vector>

// Name of the bus driver that reported the device: USB, HDAUDIO, BTHENUM, ROOT (software), ...
DEFINE_PROPERTYKEY(kDeviceEnumerator, 0xa45c254e, 0xdf1c, 0x4efd, 0x80, 0x20, 0x67, 0xd1, 0x46, 0xa8, 0x50, 0xe0, 24);
// "{1}.<device instance ID>" of the audio device behind the endpoint.
DEFINE_PROPERTYKEY(kDeviceInstance, 0xb3f8fa53, 0x0004, 0x438e, 0x90, 0x03, 0x51, 0xa4, 0x6e, 0x13, 0x9b, 0xfc, 2);
// Product name of that device, without the "2- " prefix Windows adds to its other names.
DEFINE_PROPERTYKEY(kDeviceName, 0xb3f8fa53, 0x0004, 0x438e, 0x90, 0x03, 0x51, 0xa4, 0x6e, 0x13, 0x9b, 0xfc, 6);

// PKEY_AudioEndpoint_FormFactor
DEFINE_PROPERTYKEY(kFormFactor, 0x1da5d803, 0xd492, 0x4edd, 0x8c, 0x23, 0xe0, 0xc0, 0xff, 0xee, 0x7f, 0x0e, 0);

namespace {

constexpr wchar_t kCableHardwareId[] = L"VBAudioVACWDM"; // VB-CABLE; the vendor's other cables differ

// Undocumented, but unchanged since Windows 7; audio switchers rely on it. Only the last two
// methods are called, the others keep their slots.
struct __declspec(uuid("f8679f50-850a-41cf-9c72-430f290290c8")) IPolicyConfig : IUnknown {
    virtual HRESULT STDMETHODCALLTYPE GetMixFormat(PCWSTR, WAVEFORMATEX **) = 0;
    virtual HRESULT STDMETHODCALLTYPE GetDeviceFormat(PCWSTR, INT, WAVEFORMATEX **) = 0;
    virtual HRESULT STDMETHODCALLTYPE ResetDeviceFormat(PCWSTR) = 0;
    virtual HRESULT STDMETHODCALLTYPE SetDeviceFormat(PCWSTR, WAVEFORMATEX *, WAVEFORMATEX *) = 0;
    virtual HRESULT STDMETHODCALLTYPE GetProcessingPeriod(PCWSTR, INT, INT64 *, INT64 *) = 0;
    virtual HRESULT STDMETHODCALLTYPE SetProcessingPeriod(PCWSTR, INT64 *) = 0;
    virtual HRESULT STDMETHODCALLTYPE GetShareMode(PCWSTR, void *) = 0;
    virtual HRESULT STDMETHODCALLTYPE SetShareMode(PCWSTR, void *) = 0;
    virtual HRESULT STDMETHODCALLTYPE GetPropertyValue(PCWSTR, INT, const PROPERTYKEY &, PROPVARIANT *) = 0;
    virtual HRESULT STDMETHODCALLTYPE SetPropertyValue(PCWSTR, INT, const PROPERTYKEY &, PROPVARIANT *) = 0;
    virtual HRESULT STDMETHODCALLTYPE SetDefaultEndpoint(PCWSTR, ERole) = 0;
    virtual HRESULT STDMETHODCALLTYPE SetEndpointVisibility(PCWSTR, INT) = 0;
};
class __declspec(uuid("870af99c-171d-4f9e-af0d-e63df40c2bc9")) PolicyConfigClient;

struct Endpoint {
    std::wstring id, name, friendly_name, device_name, enumerator, instance;
    UINT32 form_factor = UnknownFormFactor;
};

std::wstring ReadString(IPropertyStore *store, const PROPERTYKEY &key) {
    PROPVARIANT v;
    PropVariantInit(&v);
    std::wstring s;
    if (SUCCEEDED(store->GetValue(key, &v)) && v.vt == VT_LPWSTR && v.pwszVal) s = v.pwszVal;
    PropVariantClear(&v);
    return s;
}

bool Describe(IMMDevice *device, Endpoint &out) {
    LPWSTR id = nullptr;
    if (FAILED(device->GetId(&id))) return false;
    out.id = id;
    CoTaskMemFree(id);
    ComPtr<IPropertyStore> store;
    if (FAILED(device->OpenPropertyStore(STGM_READ, &store))) return false;
    out.name = ReadString(store.Get(), PKEY_Device_DeviceDesc);
    out.friendly_name = ReadString(store.Get(), PKEY_Device_FriendlyName);
    out.device_name = ReadString(store.Get(), kDeviceName);
    out.enumerator = ReadString(store.Get(), kDeviceEnumerator);
    out.instance = ReadString(store.Get(), kDeviceInstance);
    PROPVARIANT form;
    PropVariantInit(&form);
    if (SUCCEEDED(store->GetValue(kFormFactor, &form)) && form.vt == VT_UI4) out.form_factor = form.ulVal;
    PropVariantClear(&form);
    const size_t dot = out.instance.find(L"}.");
    if (dot != std::wstring::npos) out.instance.erase(0, dot + 2);
    return true;
}

std::vector<Endpoint> ActiveEndpoints(EDataFlow flow) {
    std::vector<Endpoint> list;
    const auto enumerator = CreateEnumerator();
    ComPtr<IMMDeviceCollection> collection;
    UINT count = 0;
    if (!enumerator || FAILED(enumerator->EnumAudioEndpoints(flow, DEVICE_STATE_ACTIVE, &collection)) ||
        FAILED(collection->GetCount(&count))) return list;
    for (UINT i = 0; i < count; ++i) {
        ComPtr<IMMDevice> device;
        Endpoint e;
        if (SUCCEEDED(collection->Item(i, &device)) && Describe(device.Get(), e)) list.push_back(std::move(e));
    }
    return list;
}

// Whether a present device, given by its instance ID, is VB-CABLE.
bool IsCableDevice(const wchar_t *instance) {
    DEVINST node = 0;
    if (!*instance || CM_Locate_DevNodeW(&node, const_cast<DEVINSTID_W>(instance), CM_LOCATE_DEVNODE_NORMAL) != CR_SUCCESS) return false;
    wchar_t ids[1024] = {};
    ULONG bytes = sizeof ids - 2 * sizeof(wchar_t); // keeps the list terminated
    if (CM_Get_DevNode_Registry_PropertyW(node, CM_DRP_HARDWAREID, nullptr, ids, &bytes, 0) != CR_SUCCESS) return false;
    for (const wchar_t *p = ids; *p; p += wcslen(p) + 1)
        if (_wcsicmp(p, kCableHardwareId) == 0) return true;
    return false;
}

bool IsCable(const Endpoint &e) { return IsCableDevice(e.instance.c_str()); }

// VB-CABLE has a second playback side with 16 channels ("CABLE In 16ch"). It reports itself as a
// line output, the main one as speakers; users can change the names but not this.
bool IsExtraCableInput(const Endpoint &e) { return e.form_factor == LineLevel; }

bool StartsWith(const std::wstring &s, const wchar_t *prefix) {
    return _wcsnicmp(s.c_str(), prefix, wcslen(prefix)) == 0;
}

template <size_t N> void Copy(wchar_t (&dst)[N], const std::wstring &src) { wcsncpy_s(dst, src.c_str(), _TRUNCATE); }

ComPtr<IPolicyConfig> CreatePolicyConfig() {
    ComPtr<IPolicyConfig> p;
    CoCreateInstance(__uuidof(PolicyConfigClient), nullptr, CLSCTX_ALL, IID_PPV_ARGS(&p));
    return p;
}

int32_t KindOf(const Endpoint &e) {
    if (StartsWith(e.enumerator, L"BTH")) return ME_KIND_BLUETOOTH;
    if (StartsWith(e.enumerator, L"HDAUDIO") || StartsWith(e.enumerator, L"INTELAUDIO")) return ME_KIND_BUILT_IN;
    return ME_KIND_OTHER;
}

} // namespace

int32_t me_list_microphones(me_microphone *out, int32_t capacity) {
    ComScope com;
    std::vector<Endpoint> list;
    for (Endpoint &e : ActiveEndpoints(eCapture))
        if (!StartsWith(e.enumerator, L"ROOT") && !StartsWith(e.enumerator, L"SWD") && !IsCable(e))
            list.push_back(std::move(e));

    int32_t n = 0;
    for (const Endpoint &e : list) {
        if (n == capacity) break;
        me_microphone &m = out[n++];
        m = {};
        Copy(m.id, e.id);
        // USB\VID_1038&PID_12E0&MI_00\7&27364E6B&0&0000: the last part belongs to the unit and port. All
        // Bluetooth headsets share the rest, and all inputs of a sound card the whole ID, so add the names.
        Copy(m.model, e.instance.substr(0, e.instance.find_last_of(L'\\')) + L"|" + e.device_name + L"|" + e.name);
        m.kind = KindOf(e);
        // An external microphone is known by its product name. Sound cards (several inputs behind
        // one name) and equal products need the full name.
        bool product_name = !e.device_name.empty() && m.kind != ME_KIND_BUILT_IN;
        for (const Endpoint &other : list)
            if (&other != &e && other.device_name == e.device_name) product_name = false;
        Copy(m.name, product_name ? e.device_name : e.friendly_name);
    }
    return n;
}

int32_t me_find_cable(me_cable *out) {
    ComScope com;
    *out = {};
    for (const Endpoint &e : ActiveEndpoints(eCapture))
        if (!out->mic_id[0] && IsCable(e)) Copy(out->mic_id, e.id);
    for (const Endpoint &e : ActiveEndpoints(eRender)) {
        if (!IsCable(e)) continue;
        if (IsExtraCableInput(e)) Copy(out->extra_id, e.id);
        else if (!out->sink_id[0]) Copy(out->sink_id, e.id);
    }
    if (!out->sink_id[0]) std::swap(out->sink_id, out->extra_id); // the main side is disabled
    return out->mic_id[0] && out->sink_id[0];
}

int32_t me_cable_installed(void) {
    constexpr ULONG filter = CM_GETIDLIST_FILTER_ENUMERATOR | CM_GETIDLIST_FILTER_PRESENT;
    ULONG chars = 0;
    if (CM_Get_Device_ID_List_SizeW(&chars, L"ROOT", filter) != CR_SUCCESS || chars == 0) return 0;
    std::vector<wchar_t> ids(chars + 1);
    if (CM_Get_Device_ID_ListW(L"ROOT", ids.data(), chars, filter) != CR_SUCCESS) return 0;
    for (const wchar_t *id = ids.data(); *id; id += wcslen(id) + 1)
        if (IsCableDevice(id)) return 1;
    return 0;
}

int32_t me_default_endpoint(int32_t flow, int32_t role, wchar_t *id, wchar_t *name) {
    ComScope com;
    id[0] = name[0] = 0;
    const auto enumerator = CreateEnumerator();
    ComPtr<IMMDevice> device;
    Endpoint e;
    if (!enumerator || FAILED(enumerator->GetDefaultAudioEndpoint(EDataFlow(flow), ERole(role), &device)) ||
        !Describe(device.Get(), e)) return 0;
    wcsncpy_s(id, ME_ID_CHARS, e.id.c_str(), _TRUNCATE);
    wcsncpy_s(name, ME_NAME_CHARS, e.friendly_name.c_str(), _TRUNCATE);
    return 1;
}

HRESULT me_set_default_endpoint(const wchar_t *id, int32_t role) {
    ComScope com;
    const auto policy = CreatePolicyConfig();
    return policy ? policy->SetDefaultEndpoint(id, ERole(role)) : E_NOINTERFACE;
}

HRESULT me_set_endpoint_visible(const wchar_t *id, int32_t visible) {
    ComScope com;
    const auto policy = CreatePolicyConfig();
    return policy ? policy->SetEndpointVisibility(id, visible) : E_NOINTERFACE;
}

int32_t me_active_clients(const wchar_t *id, uint32_t *pids, int32_t capacity, int32_t *pid_count) {
    ComScope com;
    *pid_count = 0;
    const auto enumerator = CreateEnumerator();
    ComPtr<IMMDevice> device;
    ComPtr<IAudioSessionManager2> manager;
    ComPtr<IAudioSessionEnumerator> sessions;
    int count = 0;
    if (!enumerator || FAILED(enumerator->GetDevice(id, &device)) ||
        FAILED(device->Activate(__uuidof(IAudioSessionManager2), CLSCTX_ALL, nullptr, &manager)) ||
        FAILED(manager->GetSessionEnumerator(&sessions)) || FAILED(sessions->GetCount(&count))) return 0;
    int32_t active = 0;
    for (int i = 0; i < count; ++i) {
        ComPtr<IAudioSessionControl> control;
        ComPtr<IAudioSessionControl2> control2;
        AudioSessionState state;
        if (FAILED(sessions->GetSession(i, &control)) || FAILED(control->GetState(&state)) ||
            state != AudioSessionStateActive) continue;
        ++active;
        DWORD pid = 0;
        if (SUCCEEDED(control.As(&control2)) && SUCCEEDED(control2->GetProcessId(&pid)) && pid && *pid_count < capacity)
            pids[(*pid_count)++] = pid;
    }
    return active;
}
