// Watches audio devices, default endpoints and the streams on the cable's capture side.
// All COM registrations live on one worker thread; the notification callbacks only set an event.
#include "audio_core.h"
#include "com_util.h"

#include <atomic>
#include <memory>
#include <thread>
#include <vector>

namespace {

struct Signal {
    EventHandle wake{false}, stop{true};
    std::atomic<bool> rebind{true}; // devices changed: look the cable up again

    void Raise(bool devices) {
        if (devices) rebind = true;
        SetEvent(wake.h);
    }
};

// Reference counted, so a late callback never touches freed memory.
template <class... Interfaces> class Callback : public Interfaces... {
public:
    STDMETHODIMP_(ULONG) AddRef() override { return ++refs_; }
    STDMETHODIMP_(ULONG) Release() override {
        const ULONG n = --refs_;
        if (!n) delete this;
        return n;
    }

protected:
    explicit Callback(std::shared_ptr<Signal> signal) : signal_(std::move(signal)) {}
    virtual ~Callback() = default;
    std::shared_ptr<Signal> signal_;

private:
    std::atomic<ULONG> refs_{1};
};

class DeviceEvents final : public Callback<IMMNotificationClient> {
public:
    explicit DeviceEvents(std::shared_ptr<Signal> s) : Callback(std::move(s)) {}
    STDMETHODIMP QueryInterface(REFIID iid, void **out) override {
        const bool known = iid == __uuidof(IUnknown) || iid == __uuidof(IMMNotificationClient);
        *out = known ? static_cast<IMMNotificationClient *>(this) : nullptr;
        if (!known) return E_NOINTERFACE;
        AddRef();
        return S_OK;
    }
    STDMETHODIMP OnDeviceStateChanged(LPCWSTR, DWORD) override { signal_->Raise(true); return S_OK; }
    STDMETHODIMP OnDeviceAdded(LPCWSTR) override { signal_->Raise(true); return S_OK; }
    STDMETHODIMP OnDeviceRemoved(LPCWSTR) override { signal_->Raise(true); return S_OK; }
    STDMETHODIMP OnDefaultDeviceChanged(EDataFlow, ERole, LPCWSTR) override { signal_->Raise(false); return S_OK; }
    STDMETHODIMP OnPropertyValueChanged(LPCWSTR, const PROPERTYKEY) override { return S_OK; } // very chatty
};

class SessionEvents final : public Callback<IAudioSessionNotification, IAudioSessionEvents> {
public:
    explicit SessionEvents(std::shared_ptr<Signal> s) : Callback(std::move(s)) {}
    STDMETHODIMP QueryInterface(REFIID iid, void **out) override {
        if (iid == __uuidof(IUnknown) || iid == __uuidof(IAudioSessionNotification))
            *out = static_cast<IAudioSessionNotification *>(this);
        else if (iid == __uuidof(IAudioSessionEvents))
            *out = static_cast<IAudioSessionEvents *>(this);
        else {
            *out = nullptr;
            return E_NOINTERFACE;
        }
        AddRef();
        return S_OK;
    }
    STDMETHODIMP OnSessionCreated(IAudioSessionControl *) override { signal_->Raise(false); return S_OK; }
    STDMETHODIMP OnStateChanged(AudioSessionState) override { signal_->Raise(false); return S_OK; }
    STDMETHODIMP OnSessionDisconnected(AudioSessionDisconnectReason) override { signal_->Raise(false); return S_OK; }
    STDMETHODIMP OnDisplayNameChanged(LPCWSTR, LPCGUID) override { return S_OK; }
    STDMETHODIMP OnIconPathChanged(LPCWSTR, LPCGUID) override { return S_OK; }
    STDMETHODIMP OnSimpleVolumeChanged(float, BOOL, LPCGUID) override { return S_OK; }
    STDMETHODIMP OnChannelVolumeChanged(DWORD, float[], DWORD, LPCGUID) override { return S_OK; }
    STDMETHODIMP OnGroupingParamChanged(LPCGUID, LPCGUID) override { return S_OK; }
};

// The sessions of the cable's capture endpoint, each registered for state changes.
class CableSessions {
public:
    CableSessions(IMMDeviceEnumerator *enumerator, SessionEvents *events) : enumerator_(enumerator), events_(events) {}
    ~CableSessions() { Unbind(); }

    void Bind() {
        Unbind();
        me_cable cable;
        ComPtr<IMMDevice> device;
        if (!enumerator_ || !me_find_cable(&cable) || FAILED(enumerator_->GetDevice(cable.mic_id, &device)) ||
            FAILED(device->Activate(__uuidof(IAudioSessionManager2), CLSCTX_ALL, nullptr, &manager_))) return;
        manager_->RegisterSessionNotification(events_);
        Refresh();
    }

    // Windows reports new sessions only after the existing ones were enumerated, so this runs
    // after every change.
    void Refresh() {
        ReleaseSessions();
        ComPtr<IAudioSessionEnumerator> list;
        int count = 0;
        if (!manager_ || FAILED(manager_->GetSessionEnumerator(&list)) || FAILED(list->GetCount(&count))) return;
        for (int i = 0; i < count; ++i) {
            ComPtr<IAudioSessionControl> control;
            if (SUCCEEDED(list->GetSession(i, &control)) && SUCCEEDED(control->RegisterAudioSessionNotification(events_)))
                controls_.push_back(std::move(control));
        }
    }

private:
    void ReleaseSessions() {
        for (auto &c : controls_) c->UnregisterAudioSessionNotification(events_);
        controls_.clear();
    }
    void Unbind() {
        ReleaseSessions();
        if (manager_) manager_->UnregisterSessionNotification(events_);
        manager_.Reset();
    }

    IMMDeviceEnumerator *enumerator_;
    SessionEvents *events_;
    ComPtr<IAudioSessionManager2> manager_;
    std::vector<ComPtr<IAudioSessionControl>> controls_;
};

void Run(std::shared_ptr<Signal> signal, me_change_callback callback) {
    ComScope com;
    const auto enumerator = CreateEnumerator();
    ComPtr<DeviceEvents> devices;
    ComPtr<SessionEvents> events;
    devices.Attach(new DeviceEvents(signal));
    events.Attach(new SessionEvents(signal));
    if (enumerator) enumerator->RegisterEndpointNotificationCallback(devices.Get());
    {
        CableSessions sessions(enumerator.Get(), events.Get());
        const HANDLE handles[] = {signal->stop.h, signal->wake.h};
        SetEvent(signal->wake.h); // first pass: bind and report the initial state
        while (WaitForMultipleObjects(2, handles, FALSE, INFINITE) == WAIT_OBJECT_0 + 1) {
            if (WaitForSingleObject(signal->stop.h, 20) == WAIT_OBJECT_0) break; // merges bursts
            ResetEvent(signal->wake.h);
            if (signal->rebind.exchange(false)) sessions.Bind();
            else sessions.Refresh();
            callback();
        }
    }
    if (enumerator) enumerator->UnregisterEndpointNotificationCallback(devices.Get());
}

std::shared_ptr<Signal> g_signal;
std::thread g_thread;

} // namespace

int32_t me_watch_start(me_change_callback callback) {
    if (g_thread.joinable() || !callback) return 0;
    g_signal = std::make_shared<Signal>();
    g_thread = std::thread(Run, g_signal, callback);
    return 1;
}

void me_watch_stop(void) {
    if (!g_thread.joinable()) return;
    SetEvent(g_signal->stop.h);
    g_thread.join();
    g_signal.reset();
}
