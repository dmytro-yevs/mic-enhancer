import SwiftUI

// MARK: - Mic test row

struct TestRow: View {
    @Bindable var controller: AppController
    let test: MicTest

    private var available: Bool { controller.enabled && controller.driverInstalled }

    private var subtitle: String {
        guard available else { return "Turn on Mic Enhancer to run a test" }
        return test.failure ?? "Record 5 seconds and hear the difference"
    }

    var body: some View {
        ZStack {
            switch test.phase {
            case .idle: start.transition(.opacity)
            case .recording: recording.transition(.opacity)
            case .result: result.transition(.opacity)
            }
        }
        .animation(.easeOut(duration: 0.2), value: test.phase)
        .frame(height: 44)
        .card()
    }

    private var start: some View {
        Button { test.start() } label: {
            HStack(spacing: 10) {
                Circle()
                    .fill(Palette.redSoft)
                    .frame(width: 28, height: 28)
                    .overlay { Circle().fill(Palette.red).frame(width: 10, height: 10) }
                    .opacity(available ? 1 : 0.45)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Test your mic")
                        .font(.system(size: 13, weight: .semibold))
                        .opacity(available ? 1 : 0.45)
                    Text(subtitle)
                        .font(.system(size: 11))
                        .foregroundStyle(test.failure != nil && available ? AnyShapeStyle(Palette.orange) : AnyShapeStyle(.secondary))
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.right")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Palette.tertiary)
            }
            .padding(.leading, 8)
            .padding(.trailing, 10)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .buttonStyle(HoverButtonStyle(radius: 12))
        .disabled(!available)
    }

    private var recording: some View {
        HStack(spacing: 8) {
            Text("Talk like you would on a call, then pause.")
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
            Spacer(minLength: 0)
            Button("Cancel") { test.cancel() }
                .buttonStyle(PillButtonStyle())
        }
        .padding(.leading, 12)
        .padding(.trailing, 9)
    }

    private var result: some View {
        HStack(spacing: 8) {
            Text("Try both while it plays.")
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
            Spacer(minLength: 0)
            Button("Record again") { test.start() }
                .buttonStyle(PillButtonStyle())
                .disabled(!available)
            Button("Done") { test.dismiss() }
                .buttonStyle(PillButtonStyle(prominent: true))
        }
        .padding(.leading, 12)
        .padding(.trailing, 9)
    }
}

// MARK: - Microphone

struct MicrophoneCard: View {
    @Bindable var controller: AppController

    private var chosenAvailable: Bool { controller.chosenDeviceUID != nil }

    /// Selects the chosen microphone's current entry even when it came back under a new UID.
    private var selection: Binding<String?> {
        Binding(get: { controller.chosenDeviceUID ?? controller.deviceUID },
                set: { controller.deviceUID = $0 })
    }

    /// The chosen microphone is unavailable and another one stands in for it.
    private var standIn: String? {
        guard !chosenAvailable, let active = controller.activeDeviceUID else { return nil }
        return controller.name(ofDevice: active)
    }

    private var deviceName: String {
        guard let uid = controller.deviceUID else { return "No microphone" }
        if let standIn { return standIn }
        if let chosen = controller.chosenDeviceUID { return controller.name(ofDevice: chosen) }
        return "\(controller.name(ofDevice: uid)) (disconnected)"
    }

    var body: some View {
        VStack(spacing: 0) {
            Menu {
                Picker("Microphone to enhance", selection: selection) {
                    ForEach(controller.devices) { Text($0.name).tag(Optional($0.uid)) }
                    if let uid = controller.deviceUID, !chosenAvailable {
                        Text("\(controller.name(ofDevice: uid)) (disconnected)").tag(Optional(uid))
                    }
                }
                .pickerStyle(.inline)
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "mic")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                        .frame(width: 16)
                    Text(deviceName)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(Palette.tertiary)
                }
                .padding(.horizontal, 6)
                .frame(height: 28)
                .contentShape(Rectangle())
            }
            .menuStyle(.button)
            .buttonStyle(HoverButtonStyle(radius: 7, pressedScale: 1))
            .menuIndicator(.hidden)
            .padding(.horizontal, -4)

            if standIn != nil, let uid = controller.deviceUID {
                Text("\(controller.name(ofDevice: uid)) is disconnected. Switches back when it reconnects.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.leading, 26)
                    .padding(.bottom, 2)
            }

            HStack(spacing: 10) {
                Text("Input boost")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .frame(width: 70, alignment: .leading)
                BoostSlider(value: $controller.inputGainDb, controller: controller)
                Text("+\(Int(controller.inputGainDb.rounded())) dB")
                    .font(.system(size: 11))
                    .foregroundStyle(Palette.tertiary)
                    .monospacedDigit()
                    .frame(width: 40, alignment: .trailing)
            }
            .padding(.top, 6)
        }
        .padding(.top, 6)
        .padding(.horizontal, 10)
        .padding(.bottom, 10)
        .card()
    }
}

/// 0...+36 dB pill slider. A soft accent glow inside the track follows the live level after boost.
struct BoostSlider: View {
    @Binding var value: Float
    @Bindable var controller: AppController

    private static let range: ClosedRange<Float> = 0...36
    private var live: Bool { controller.panelVisible && controller.status.isRunning }

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let fraction = CGFloat((value - Self.range.lowerBound) / (Self.range.upperBound - Self.range.lowerBound))
            ZStack(alignment: .leading) {
                Capsule().fill(Palette.track)
                Capsule()
                    .fill(Palette.sliderFill)
                    .frame(width: 24 + (w - 24) * fraction)
                    .shadow(color: .black.opacity(0.14), radius: 1, y: 1)
                TimelineView(.animation(minimumInterval: 1.0 / 30, paused: !live)) { _ in
                    Canvas { context, size in
                        let level = live ? (controller.monitor.latest(8).records.map(\.boosted_rms_dbfs).max() ?? -120) : -120
                        let width = size.width * waveformLevel(level)
                        guard width > 1 else { return }
                        context.fill(Path(roundedRect: CGRect(x: 0, y: 0, width: width, height: size.height),
                                          cornerRadius: size.height / 2),
                                     with: .linearGradient(Gradient(colors: [Palette.accent.opacity(0.04), Palette.accent.opacity(0.38)]),
                                                           startPoint: .zero, endPoint: CGPoint(x: width, y: 0)))
                    }
                }
                .allowsHitTesting(false)
                Image(systemName: "cellularbars")
                    .font(.system(size: 9))
                    .foregroundStyle(Palette.sliderIcon)
                    .padding(.leading, 6)
            }
            .clipShape(Capsule())
            .contentShape(Capsule())
            .gesture(DragGesture(minimumDistance: 0).onChanged { drag in
                let f = Float(min(1, max(0, (drag.location.x - 12) / max(1, w - 24))))
                let new = (Self.range.lowerBound + f * (Self.range.upperBound - Self.range.lowerBound)).rounded()
                if new != value { value = new }
            })
        }
        .frame(height: 24)
        .accessibilityElement()
        .accessibilityLabel("Input boost")
        .accessibilityValue("+\(Int(value)) dB")
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: value = min(Self.range.upperBound, value + 1)
            case .decrement: value = max(Self.range.lowerBound, value - 1)
            @unknown default: break
            }
        }
    }
}

// MARK: - Cleanup

struct CleanupCard: View {
    @Bindable var controller: AppController

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ToggleRow(icon: "waveform", title: "Noise reduction",
                      subtitle: "Erases fans, hum and keyboard between words", isOn: $controller.denoiseEnabled)
            StrengthPicker(selection: $controller.noiseReduction)
                .padding(.leading, 38)
                .padding(.top, 7)
                .padding(.bottom, 9)
                .opacity(controller.denoiseEnabled ? 1 : 0.4)
                .disabled(!controller.denoiseEnabled)
            ToggleRow(icon: "gauge.with.needle", title: "Auto volume",
                      subtitle: "Keeps your voice at a steady level", isOn: $controller.agcEnabled)
        }
        .padding(10)
        .card()
    }
}

/// Row with a round on/off button (accent when on), title and subtitle; the whole row toggles.
struct ToggleRow: View {
    let icon: String
    let title: String
    let subtitle: String
    @Binding var isOn: Bool

    var body: some View {
        Button { isOn.toggle() } label: {
            HStack(spacing: 10) {
                Circle()
                    .fill(isOn ? AnyShapeStyle(Palette.accent) : AnyShapeStyle(Palette.fill2))
                    .frame(width: 28, height: 28)
                    .overlay {
                        Image(systemName: icon)
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(isOn ? Color.white : Color.secondary)
                    }
                    .animation(.easeOut(duration: 0.15), value: isOn)
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).font(.system(size: 13, weight: .medium))
                    Text(subtitle).font(.system(size: 11)).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
            .padding(.vertical, 1)
            .contentShape(Rectangle())
        }
        .buttonStyle(PressScaleButtonStyle(scale: 0.99))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue(isOn ? "On" : "Off")
        .accessibilityAddTraits(.isToggle)
    }
}

/// Light / Balanced / Strong / Max segmented control with a sliding thumb.
struct StrengthPicker: View {
    @Binding var selection: NoiseReductionLevel

    var body: some View {
        GeometryReader { geo in
            let segment = (geo.size.width - 4) / CGFloat(NoiseReductionLevel.allCases.count)
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Palette.track)
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(Palette.thumb)
                    .shadow(color: .black.opacity(0.14), radius: 1, y: 1)
                    .frame(width: segment, height: geo.size.height - 4)
                    .offset(x: 2 + segment * CGFloat(selection.rawValue))
                    .animation(.snappy(duration: 0.22), value: selection)
                HStack(spacing: 0) {
                    ForEach(NoiseReductionLevel.allCases) { level in
                        Button { selection = level } label: {
                            Text(level.title)
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundStyle(level == selection ? Color.primary : Color.secondary)
                                .frame(width: segment, height: geo.size.height - 4)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help("Removes up to \(Int(level.attenuationDb)) dB of noise")
                        .accessibilityAddTraits(level == selection ? .isSelected : [])
                    }
                }
                .padding(.horizontal, 2)
            }
        }
        .frame(height: 24)
    }
}

// MARK: - System microphone and footer

struct SystemMicrophoneRow: View {
    @Bindable var controller: AppController

    var body: some View {
        Group {
            if controller.isSystemMicrophone {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.circle")
                        .font(.system(size: 14))
                        .foregroundStyle(Palette.accent)
                    Text("Enhanced Microphone is your system mic")
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 8)
                .frame(height: 30)
            } else {
                Button { controller.useAsSystemMicrophone() } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "mic").font(.system(size: 13)).frame(width: 16)
                        Text("Use as system microphone").fontWeight(.medium)
                        Spacer(minLength: 0)
                    }
                    .foregroundStyle(Palette.accent)
                    .padding(.horizontal, 8)
                    .frame(height: 30)
                }
                .buttonStyle(HoverButtonStyle(radius: 8, pressedScale: 1))
                .disabled(!controller.driverInstalled)
            }
        }
        .font(.system(size: 12))
        .padding(.horizontal, 2)
    }
}

struct PanelFooter: View {
    @Bindable var controller: AppController

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Rectangle().fill(Palette.hair).frame(height: 0.5)
            HStack {
                Button { controller.setLaunchAtLogin(!controller.launchAtLogin) } label: {
                    HStack(spacing: 7) {
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .fill(controller.launchAtLogin ? AnyShapeStyle(Palette.accent) : AnyShapeStyle(Palette.fill2))
                            .frame(width: 14, height: 14)
                            .overlay {
                                Image(systemName: "checkmark")
                                    .font(.system(size: 8, weight: .heavy))
                                    .foregroundStyle(.white)
                                    .opacity(controller.launchAtLogin ? 1 : 0)
                            }
                        Text("Launch at login")
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(.isToggle)
                .accessibilityValue(controller.launchAtLogin ? "On" : "Off")
                Spacer()
                Button { NSApp.terminate(nil) } label: {
                    HStack(spacing: 8) {
                        Text("Quit")
                        Text("\u{2318}Q").foregroundStyle(Palette.tertiary)
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                }
                .buttonStyle(HoverButtonStyle(radius: 6, pressedScale: 1))
                .keyboardShortcut("q", modifiers: .command)
                .padding(.trailing, -6)
            }
            .padding(.top, 4)
            .padding(.horizontal, 6)
            if let note = controller.launchAtLoginNote {
                VStack(alignment: .leading, spacing: 4) {
                    Text(note)
                        .font(.system(size: 11))
                        .foregroundStyle(Palette.tertiary)
                        .fixedSize(horizontal: false, vertical: true)
                    Button("Open Login Items") { controller.openLoginItemsSettings() }
                        .buttonStyle(.link)
                        .font(.system(size: 11))
                }
                .padding(.horizontal, 6)
            }
        }
        .font(.system(size: 12))
        .foregroundStyle(.secondary)
        .padding(.horizontal, 4)
    }
}
