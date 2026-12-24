import AppKit
import AVFoundation
import CoreAudio
import Observation
import OSLog
import ServiceManagement

let log = Logger(subsystem: "dev.micenhancer.app", category: "app")

enum AppStatus: Equatable {
    case off
    case standby
    case driverMissing
    case noDevice
    case deviceLost(String)
    case waitingForPermission
    case permissionDenied
    case failed(String)
    /// Running on the named device; `replacing` names the chosen microphone it stands in for.
    case running(String, replacing: String?)

    var text: String {
        switch self {
        case .off: "Off"
        case .standby: "Standby: waiting for an app to use Enhanced Microphone"
        case .driverMissing: "Driver not installed"
        case .noDevice: "No microphone available"
        case .deviceLost(let name): "Microphone disconnected: \(name)"
        case .waitingForPermission: "Waiting for microphone permission"
        case .permissionDenied: "Microphone access denied in System Settings"
        case .failed(let reason): "Error: \(reason)"
        case .running(let name, nil): "Running: \(name)"
        case .running(let name, let missing?): "Running: \(name) (\(missing) disconnected)"
        }
    }

    var isRunning: Bool { if case .running = self { true } else { false } }
}

/// Noise reduction strength steps, mapped to `vc_params.denoise_atten_db`.
enum NoiseReductionLevel: Int, CaseIterable, Identifiable {
    case light, balanced, strong, max

    var id: Int { rawValue }
    var attenuationDb: Float {
        switch self {
        case .light: 12
        case .balanced: 24
        case .strong: 40
        case .max: 100
        }
    }
    var title: String {
        switch self {
        case .light: "Light"
        case .balanced: "Balanced"
        case .strong: "Strong"
        case .max: "Max"
        }
    }

    /// The step closest to a stored attenuation (ties go to the stronger step).
    static func nearest(to db: Float) -> NoiseReductionLevel {
        allCases.reversed().min { abs($0.attenuationDb - db) < abs($1.attenuationDb - db) } ?? .max
    }
}

/// Owns settings, device discovery, the DSP chain and the audio pipeline, and keeps the actual
/// audio state in line with the desired one (`reconcile`) after any device, power or settings change.
///
/// The pipeline runs on demand: while some client records from Enhanced Microphone
/// (`kAudioDevicePropertyDeviceIsRunningSomewhere` on the driver's mic device), while the panel
/// is visible (live monitoring) or while a mic test records, so the physical microphone is
/// released otherwise. The DSP chain stays loaded across runs.
@MainActor @Observable
final class AppController {
    // MARK: Settings (persisted)

    var enabled: Bool { didSet { save(enabled, "enabled"); reconcile() } }
    /// The microphone the user chose. While it is unavailable, another one stands in (`activeDeviceUID`).
    var deviceUID: String? {
        didSet {
            save(deviceUID, "deviceUID")
            if let deviceUID {
                recentDeviceUIDs.removeAll { $0 == deviceUID }
                recentDeviceUIDs.insert(deviceUID, at: 0)
                recentDeviceUIDs = Array(recentDeviceUIDs.prefix(Self.recentDeviceLimit))
                save(recentDeviceUIDs, "recentDeviceUIDs")
            }
            reconcile()
        }
    }
    var inputGainDb: Float { didSet { save(inputGainDb, "inputGainDb"); applyParams() } }
    var denoiseEnabled: Bool { didSet { save(denoiseEnabled, "denoiseEnabled"); applyParams() } }
    var noiseReduction: NoiseReductionLevel {
        didSet { save(noiseReduction.attenuationDb, "denoiseAttenDb"); applyParams() }
    }
    var agcEnabled: Bool { didSet { save(agcEnabled, "agcEnabled"); applyParams() } }

    // MARK: Observed state

    private(set) var devices: [InputDevice] = []
    /// The available device that is the chosen microphone, possibly under a new UID; nil while it is unavailable.
    private(set) var chosenDeviceUID: String?
    /// The device the pipeline uses: the chosen one, or a stand-in while it is unavailable.
    private(set) var activeDeviceUID: String?
    private(set) var status: AppStatus = .off { didSet { if status != oldValue { statusChanged() } } }
    private(set) var driverInstalled = false
    private(set) var isSystemMicrophone = false
    private(set) var launchAtLogin = SMAppService.mainApp.status == .enabled
    private(set) var launchAtLoginNote: String?
    /// Some other app records from Enhanced Microphone right now.
    private(set) var clientActive = false { didSet { if clientActive != oldValue { onStatusChange?(status) } } }
    /// Names of those apps, when the HAL process objects can tell (may be empty while active).
    private(set) var clientNames: [String] = []

    /// The status panel is on screen: the pipeline runs for live monitoring.
    var panelVisible = false {
        didSet {
            guard panelVisible != oldValue else { return }
            if panelVisible { refreshClientNames() }
            reconcile()
        }
    }
    /// A mic test is recording: the pipeline runs even if nothing else wants it.
    @ObservationIgnored var testDemand = false { didSet { if testDemand != oldValue { reconcile() } } }

    /// Per-frame meters and the mic test take, written by the DSP thread.
    @ObservationIgnored let monitor = LiveMonitor()
    @ObservationIgnored var onStatusChange: ((AppStatus) -> Void)?

    // MARK: Internals

    @ObservationIgnored private let defaults = UserDefaults.standard
    @ObservationIgnored private var chain: OpaquePointer?
    @ObservationIgnored private var pipeline: AudioPipeline?
    @ObservationIgnored private var runningKey: String?
    @ObservationIgnored private var deviceNames: [String: String] = [:]
    /// Model UIDs of every device seen, so a device that comes back under a new UID is recognised.
    @ObservationIgnored private var deviceModels: [String: String] = [:]
    /// Microphones the user chose, most recent first; stand-ins are picked from these first.
    @ObservationIgnored private var recentDeviceUIDs: [String] = []
    @ObservationIgnored private var suspended = false
    @ObservationIgnored private var systemListeners: [() -> Void] = []
    @ObservationIgnored private var deviceListeners: [() -> Void] = []
    @ObservationIgnored private var healthTimer: Timer?
    @ObservationIgnored private var lastTicks: (Int32, Int32) = (-1, -1)
    @ObservationIgnored private var stalledChecks = 0
    @ObservationIgnored private var permissionRequested = false
    @ObservationIgnored private var watchedMic: AudioObjectID?
    @ObservationIgnored private var micListener: (() -> Void)?
    @ObservationIgnored private var demanded = false
    @ObservationIgnored private var clientNamesGeneration = 0
    @ObservationIgnored private var releaseTimer: Timer?
    /// A client recorded from `chain` since it was created, so the chain still holds that
    /// client's audio. Runs only for live monitoring or a mic test do not count: they carry
    /// over only the user's own recent mic signal, so they do not cost a spare model load.
    @ObservationIgnored private var chainUsed = false
    /// A clean chain loaded in the background while idle; the next start swaps it in.
    @ObservationIgnored private var spareChain: OpaquePointer?
    /// A spare chain is being loaded on `chainQueue`.
    @ObservationIgnored private var preparingSpare = false
    /// Loads spare chains (DF3 model load, about 1 s) off the main thread.
    @ObservationIgnored private let chainQueue = DispatchQueue(label: "dev.micenhancer.chain", qos: .utility)

    /// How long the pipeline keeps running after the last client stops recording, so an app that
    /// restarts its stream does not make the microphone flap.
    private static let releaseDelay: TimeInterval = 1.5
    private static let recentDeviceLimit = 8

    init() {
        var p = vc_params()
        vc_default_params(&p)
        defaults.register(defaults: [
            "enabled": true, "inputGainDb": p.input_gain_db, "denoiseEnabled": p.denoise_enabled != 0,
            "denoiseAttenDb": p.denoise_atten_db, "agcEnabled": p.agc_enabled != 0,
        ])
        enabled = defaults.bool(forKey: "enabled")
        deviceUID = defaults.string(forKey: "deviceUID")
        inputGainDb = defaults.float(forKey: "inputGainDb")
        denoiseEnabled = defaults.bool(forKey: "denoiseEnabled")
        // Older versions stored any attenuation in 6...100 dB: migrate it to the nearest step.
        noiseReduction = NoiseReductionLevel.nearest(to: defaults.float(forKey: "denoiseAttenDb"))
        agcEnabled = defaults.bool(forKey: "agcEnabled")
        deviceNames = defaults.dictionary(forKey: "deviceNames") as? [String: String] ?? [:]
        deviceModels = defaults.dictionary(forKey: "deviceModels") as? [String: String] ?? [:]
        recentDeviceUIDs = defaults.stringArray(forKey: "recentDeviceUIDs") ?? deviceUID.map { [$0] } ?? []
        defaults.set(noiseReduction.attenuationDb, forKey: "denoiseAttenDb")
    }

    func activate() {
        systemListeners = [
            AudioDevices.listenSystem(kAudioHardwarePropertyDevices) { [weak self] in self?.devicesChanged() },
            AudioDevices.listenSystem(kAudioHardwarePropertyDefaultInputDevice) { [weak self] in self?.refreshDefaultInput() },
        ].compactMap { $0 }
        let center = NSWorkspace.shared.notificationCenter
        center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.setSuspended(true) }
        }
        center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            // Give the HAL a moment to bring devices back after wake.
            Timer.scheduledTimer(withTimeInterval: 1.5, repeats: false) { _ in
                MainActor.assumeIsolated { self?.setSuspended(false) }
            }
        }
        healthTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.healthCheck() }
        }
        devicesChanged()
    }

    func shutdown() {
        stopPipeline()
        systemListeners.forEach { $0() }
        systemListeners = []
        micListener?()
        micListener = nil
        // A spare that is still loading is destroyed by its completion, which sees `chain == nil`.
        for c in [chain, spareChain].compactMap({ $0 }) { vc_destroy(c) }
        chain = nil
        spareChain = nil
    }

    // MARK: Actions

    func useAsSystemMicrophone() {
        guard let mic = AudioDevices.deviceID(forUID: DriverUID.mic) else { return }
        let ok = AudioDevices.setDefaultInput(mic)
        log.notice("Set Enhanced Microphone as default input: \(ok ? "ok" : "failed", privacy: .public)")
        refreshDefaultInput()
    }

    func setLaunchAtLogin(_ on: Bool) {
        let service = SMAppService.mainApp
        do {
            if on {
                do {
                    try service.register()
                } catch {
                    // A login item left by a differently signed copy of the app (for example a
                    // source build) makes register() fail; drop the stale entry and retry once.
                    log.error("Launch at login: \(error.localizedDescription, privacy: .public), retrying")
                    try? service.unregister()
                    try service.register()
                }
            } else {
                try service.unregister()
            }
            launchAtLoginNote = nil
        } catch {
            launchAtLoginNote = "Could not change it. Remove old Mic Enhancer entries in System Settings > Login Items, then try again."
            log.error("Launch at login: \(error.localizedDescription, privacy: .public)")
        }
        let state = service.status
        launchAtLogin = state == .enabled
        if state == .requiresApproval { launchAtLoginNote = "Approve Mic Enhancer in System Settings > Login Items" }
    }

    func openLoginItemsSettings() { SMAppService.openSystemSettingsLoginItems() }

    func name(ofDevice uid: String) -> String { deviceNames[uid] ?? uid }

    // MARK: Device and power events

    private func devicesChanged(_ list: [InputDevice] = AudioDevices.physicalInputDevices()) {
        devices = list
        for device in devices {
            deviceNames[device.uid] = device.name
            if let model = device.modelUID { deviceModels[device.uid] = model }
        }
        defaults.set(deviceNames, forKey: "deviceNames")
        defaults.set(deviceModels, forKey: "deviceModels")
        let names = devices.map { "\($0.name) [\($0.uid)]" }.joined(separator: ", ")
        log.notice("Input devices (\(self.devices.count)): \(names, privacy: .public)")
        if deviceUID == nil, let first = preferredDevice() { deviceUID = first } // triggers reconcile
        refreshDefaultInput()
        // The driver's mic may have been re-published (coreaudiod restart), possibly under the
        // same object ID, which drops its listeners: subscribe again.
        micListener?()
        micListener = nil
        watchedMic = nil
        reconcile()
    }

    private func preferredDevice() -> String? {
        if let current = AudioDevices.defaultInputUID(), devices.contains(where: { $0.uid == current }) { return current }
        return devices.first?.uid
    }

    /// The available device that is `uid`: the same UID, or else the same device under a new UID
    /// (USB UIDs include the port, so they change when the device is plugged in elsewhere),
    /// matched by name and, when known, model UID. The stored choice is never rewritten to the
    /// matched UID: an identical second unit can match too, and the exact UID wins once it is back.
    private func availableDevice(for uid: String) -> InputDevice? {
        if let exact = devices.first(where: { $0.uid == uid }) { return exact }
        guard let name = deviceNames[uid] else { return nil }
        let model = deviceModels[uid]
        return devices.first { device in
            device.name == name && (model == nil || device.modelUID == nil || device.modelUID == model)
        }
    }

    /// Stands in for the chosen microphone while it is unavailable: a previously chosen one, then
    /// the built-in microphone, then the system default input, then any other. Bluetooth and
    /// Continuity microphones the user never chose come last, as opening them disturbs other audio.
    private func standInDevice(for uid: String) -> InputDevice? {
        for recent in recentDeviceUIDs where recent != uid {
            if let device = availableDevice(for: recent) { return device }
        }
        let quiet = devices.filter { !$0.isBluetoothOrContinuity }
        if let builtIn = quiet.first(where: \.isBuiltIn) { return builtIn }
        if let current = AudioDevices.defaultInputUID(), let device = quiet.first(where: { $0.uid == current }) {
            return device
        }
        return quiet.first ?? devices.first
    }

    private func refreshDefaultInput() {
        isSystemMicrophone = AudioDevices.defaultInputUID() == DriverUID.mic
    }

    private func setSuspended(_ value: Bool) {
        log.notice("\(value ? "System sleep: stopping audio" : "System wake: resuming audio", privacy: .public)")
        suspended = value
        if !value { stopPipeline() } // start fresh after wake
        reconcile()
    }

    /// Restarts the pipeline when its callbacks stop advancing (device hiccup, coreaudiod restart).
    private func healthCheck() {
        // A client joining or leaving while another keeps the device running does not flip
        // its running state, so names shown in the open panel are re-read here.
        if panelVisible, clientActive { updateClientNames() }
        // Device list notifications can miss a device whose input streams or liveness change
        // without it being added or removed (e.g. still starting up when it was announced).
        let list = AudioDevices.physicalInputDevices()
        if list != devices { return devicesChanged(list) }
        guard let pipeline else { reconcile(); return }
        let ticks = (pipeline.inputTicks, pipeline.outputTicks)
        stalledChecks = (ticks.0 == lastTicks.0 || ticks.1 == lastTicks.1) ? stalledChecks + 1 : 0
        lastTicks = ticks
        if stalledChecks >= 2 {
            log.error("Audio callbacks stalled, restarting the pipeline")
            stopPipeline()
        }
        reconcile()
    }

    // MARK: Demand (is anyone recording from Enhanced Microphone?)

    /// Keeps a listener on the driver's mic device; its ID changes when coreaudiod restarts.
    /// `watchedMic` is set only once the listener is registered, so a failed attempt is retried
    /// on the next reconcile (the health check runs one every 2 s).
    private func watchMicUsage() {
        let mic = AudioDevices.deviceID(forUID: DriverUID.mic)
        guard mic != watchedMic else { return }
        micListener?()
        micListener = nil
        watchedMic = nil
        guard let mic, let remove = AudioDevices.listen(mic, kAudioDevicePropertyDeviceIsRunningSomewhere, { [weak self] in
            self?.reconcile()
        }) else { return }
        micListener = remove
        watchedMic = mic
    }

    /// The app itself never opens the mic device (only the sink), so it never counts here.
    private func micInUse() -> Bool {
        AudioDevices.deviceID(forUID: DriverUID.mic).map(AudioDevices.isRunningSomewhere) ?? false
    }

    /// Why the pipeline should run now, or nil when nothing wants it.
    private func demandReason(micInUse inUse: Bool) -> String? {
        if inUse { return "Enhanced Microphone in use" }
        if testDemand { return "mic test" }
        if panelVisible { return "panel open" }
        return nil
    }

    /// Updates `demanded` from the mic device's running state, the panel and the mic test.
    /// Turning on is immediate; turning off waits `releaseDelay` and then reconciles.
    private func refreshDemand() {
        let inUse = micInUse()
        if inUse != clientActive {
            clientActive = inUse
            refreshClientNames()
        }
        if inUse { chainUsed = true }
        if let reason = demandReason(micInUse: inUse) {
            releaseTimer?.invalidate()
            releaseTimer = nil
            if !demanded { log.notice("Pipeline wanted: \(reason, privacy: .public)") }
            demanded = true
        } else if demanded, releaseTimer == nil {
            releaseTimer = Timer.scheduledTimer(withTimeInterval: Self.releaseDelay, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.releaseTimer = nil
                    if self.demandReason(micInUse: self.micInUse()) != nil { return }
                    log.notice("Pipeline no longer wanted")
                    self.demanded = false
                    self.reconcile()
                }
            }
        }
    }

    /// Looks up which apps record from Enhanced Microphone. The HAL may publish a process's
    /// input state a moment after the device starts running, so it looks again shortly after.
    private func refreshClientNames() {
        clientNamesGeneration += 1
        let generation = clientNamesGeneration
        updateClientNames()
        guard clientActive else { return }
        for delay in [0.5, 2.0] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.clientNamesGeneration == generation else { return }
                    self.updateClientNames()
                }
            }
        }
    }

    private func updateClientNames() {
        let names = clientActive ? AudioDevices.deviceID(forUID: DriverUID.mic).map(AudioDevices.inputClientNames) ?? [] : []
        if names != clientNames {
            clientNames = names
            if !names.isEmpty { log.notice("Enhanced Microphone clients: \(names.joined(separator: ", "), privacy: .public)") }
        }
    }

    // MARK: Reconcile

    private func reconcile() {
        watchMicUsage()
        refreshDemand()
        let sink = AudioDevices.deviceID(forUID: DriverUID.sink)
        if driverInstalled != (sink != nil) {
            log.notice("Driver \(sink != nil ? "found" : "missing", privacy: .public) (sink \(DriverUID.sink, privacy: .public))")
        }
        driverInstalled = sink != nil

        let chosen = deviceUID.flatMap { availableDevice(for: $0) }
        let device = chosen ?? deviceUID.flatMap { standInDevice(for: $0) }
        if chosen?.uid != chosenDeviceUID { chosenDeviceUID = chosen?.uid }
        if device?.uid != activeDeviceUID {
            if let device, chosen == nil, let uid = deviceUID {
                log.notice("\(self.name(ofDevice: uid), privacy: .public) unavailable, using \(device.name, privacy: .public)")
            }
            activeDeviceUID = device?.uid
        }

        guard enabled, !suspended else { return idle(.off) }
        guard let sink else { return idle(.driverMissing) }
        guard let uid = deviceUID else { return idle(.noDevice) }
        guard let device, let input = AudioDevices.deviceID(forUID: device.uid),
              AudioDevices.isAlive(input) else { return idle(.deviceLost(name(ofDevice: uid))) }
        let replacing = chosen == nil ? name(ofDevice: uid) : nil

        let permission = AVCaptureDevice.authorizationStatus(for: .audio)
        if permission == .denied || permission == .restricted { return idle(.permissionDenied) }
        guard demanded else { return idle(.standby) }

        let key = "\(device.uid)|\(input)|\(sink)|\(AudioDevices.nominalSampleRate(input))"
        if key == runningKey, pipeline != nil { return updateRunningStatus(device.name, replacing: replacing) }

        switch permission {
        case .authorized: break
        case .notDetermined:
            idle(.waitingForPermission)
            guard !permissionRequested else { return }
            permissionRequested = true
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] _ in
                Task { @MainActor in self?.reconcile() }
            }
            return
        default: return idle(.permissionDenied)
        }
        start(input: input, sink: sink, key: key, name: device.name, replacing: replacing)
    }

    /// Keeps the running status in line when only the stand-in note changes (e.g. the chosen
    /// microphone was re-picked as the device already running).
    private func updateRunningStatus(_ name: String, replacing: String?) {
        if status.isRunning { status = .running(name, replacing: replacing) }
    }

    private func start(input: AudioObjectID, sink: AudioObjectID, key: String, name: String, replacing: String?) {
        stopPipeline()
        if let spareChain { // the pipeline is stopped, so the used chain can go
            if let chain { vc_destroy(chain) }
            chain = spareChain
            self.spareChain = nil
            chainUsed = false
        }
        guard let chain = makeChain() else { return status = .failed("could not load the noise model") }
        if clientActive { chainUsed = true }
        me_meter_history_clear(monitor.history) // no audio thread runs between stop and start
        let pipeline = AudioPipeline(chain: chain, monitor: monitor)
        do {
            try pipeline.start(inputDevice: input, sinkDevice: sink)
        } catch {
            log.error("Start failed: \(String(describing: error), privacy: .public)")
            return status = .failed(String(describing: error))
        }
        self.pipeline = pipeline
        runningKey = key
        lastTicks = (-1, -1)
        stalledChecks = 0
        // A device that dies drops out of the device list, so a stand-in can take over at once.
        deviceListeners = [
            AudioDevices.listen(input, kAudioDevicePropertyDeviceIsAlive) { [weak self] in self?.devicesChanged() },
            AudioDevices.listen(input, kAudioDevicePropertyNominalSampleRate) { [weak self] in self?.reconcile() },
        ].compactMap { $0 }
        log.notice("Running: \(name, privacy: .public) at \(pipeline.inputRate, privacy: .public) Hz -> \(DriverUID.sink, privacy: .public)")
        status = .running(name, replacing: replacing)
    }

    /// Stops the pipeline and keeps the chain. Restarts (device switch, rate change, stall, wake)
    /// call this directly and resume on the same chain without a DF3 reload.
    private func stopPipeline(_ newStatus: AppStatus? = nil) {
        deviceListeners.forEach { $0() }
        deviceListeners = []
        if let pipeline {
            pipeline.stop()
            log.notice("Pipeline stopped")
        }
        pipeline = nil
        runningKey = nil
        if let newStatus { status = newStatus }
    }

    /// Stops the pipeline with no restart to follow. If the chain holds a client's audio from a
    /// finished run, a clean spare is loaded in the background for the next start, so that run does not
    /// carry audio over from this one. `vc_reset` is not used: it would reload the model on the
    /// chain itself, and a start would have to wait for it.
    private func idle(_ newStatus: AppStatus) {
        stopPipeline(newStatus)
        guard chainUsed, spareChain == nil, !preparingSpare, let model = modelPath() else { return }
        preparingSpare = true
        let params = currentParams()
        chainQueue.async { [weak self] in
            var p = params
            nonisolated(unsafe) let fresh = vc_create(model, &p)
            Task { @MainActor in
                guard let self, self.chain != nil else { // after shutdown()
                    if let fresh { vc_destroy(fresh) }
                    return
                }
                self.preparingSpare = false
                guard let fresh else { return log.error("Could not load a spare noise model") }
                self.spareChain = fresh
                self.applyParams() // settings may have changed while it loaded
            }
        }
    }

    // MARK: DSP chain

    private func modelPath() -> String? {
        let path = Bundle.main.path(forResource: "DeepFilterNet3_onnx", ofType: "tar.gz")
        if path == nil { log.error("DeepFilterNet3_onnx.tar.gz is missing from the app bundle") }
        return path
    }

    private func makeChain() -> OpaquePointer? {
        if let chain { return chain }
        guard let model = modelPath() else { return nil }
        var p = currentParams()
        chain = vc_create(model, &p)
        if let chain { monitor.latencySamples = Int(vc_latency_samples(chain)) }
        else { log.error("vc_create failed for \(model, privacy: .public)") }
        return chain
    }

    private func currentParams() -> vc_params {
        var p = vc_params()
        vc_default_params(&p)
        p.input_gain_db = inputGainDb
        p.denoise_enabled = denoiseEnabled ? 1 : 0
        p.denoise_atten_db = noiseReduction.attenuationDb
        p.agc_enabled = agcEnabled ? 1 : 0
        return p
    }

    private func applyParams() {
        var p = currentParams()
        for c in [chain, spareChain].compactMap({ $0 }) { vc_set_params(c, &p) }
    }

    // MARK: Helpers

    private func statusChanged() {
        log.notice("Status: \(self.status.text, privacy: .public)")
        onStatusChange?(status)
    }

    private func save(_ value: Any?, _ key: String) { defaults.set(value, forKey: key) }
}
