import SwiftUI

/// Content of the status panel: header, live waveform, mic test, microphone, cleanup and footer.
struct PopoverView: View {
    @Bindable var controller: AppController
    let test: MicTest

    var body: some View {
        VStack(spacing: 8) {
            PanelHeader(controller: controller, test: test)
            LiveCard(controller: controller, test: test)
            TestRow(controller: controller, test: test)
            Group {
                MicrophoneCard(controller: controller)
                CleanupCard(controller: controller)
            }
            .opacity(controller.enabled ? 1 : 0.55)
            SystemMicrophoneRow(controller: controller)
            PanelFooter(controller: controller)
        }
        .padding(10)
        .frame(width: 340)
        .font(.system(size: 13))
        .tint(Palette.accent)
        // Keyboard navigation still works; the system focus ring only clashes with the custom controls.
        .focusEffectDisabled()
        .onChange(of: controller.enabled) { _, enabled in
            if !enabled { test.dismiss() }
        }
    }
}

/// Header status, derived from the controller and the mic test.
struct HeaderStatus: Equatable {
    enum Kind { case active, monitoring, recording, standby, off, problem }
    let kind: Kind
    let text: String

    @MainActor
    init(controller: AppController, test: MicTest) {
        if !controller.enabled {
            (kind, text) = (.off, "Off")
        } else if test.phase == .recording, controller.status.isRunning {
            (kind, text) = (.recording, "Recording a test")
        } else if controller.status.isRunning, controller.clientActive {
            (kind, text) = (.active, Self.inUseText(controller.clientNames))
        } else if controller.status.isRunning {
            (kind, text) = (.monitoring, "Monitoring")
        } else {
            switch controller.status {
            case .standby: (kind, text) = (.standby, "Standby")
            case .off: (kind, text) = (.off, "Off")
            case .waitingForPermission: (kind, text) = (.standby, "Waiting for microphone permission")
            default: (kind, text) = (.problem, controller.status.text)
            }
        }
    }

    private static func inUseText(_ names: [String]) -> String {
        switch names.count {
        case 0: "In use"
        case 1: "In use by \(names[0])"
        case 2: "In use by \(names[0]) and \(names[1])"
        default: "In use by \(names[0]) and \(names.count - 1) more"
        }
    }
}

struct PanelHeader: View {
    @Bindable var controller: AppController
    let test: MicTest

    var body: some View {
        let status = HeaderStatus(controller: controller, test: test)
        HStack(spacing: 10) {
            AppGlyph()
            VStack(alignment: .leading, spacing: 2) {
                Text("Mic Enhancer")
                    .font(.system(size: 13, weight: .semibold))
                HStack(spacing: 6) {
                    StatusDot(kind: status.kind)
                    Text(status.text)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
            Spacer(minLength: 8)
            Toggle("Enhancement", isOn: $controller.enabled)
                .toggleStyle(.switch)
                .controlSize(.small)
                .labelsHidden()
        }
        .padding(.horizontal, 4)
        .frame(height: 36)
    }
}

/// App icon tile: accent gradient with the microphone glyph.
struct AppGlyph: View {
    var body: some View {
        RoundedRectangle(cornerRadius: 7.5, style: .continuous)
            .fill(.white)
            .overlay {
                RoundedRectangle(cornerRadius: 7.5, style: .continuous)
                    .fill(LinearGradient(colors: [Palette.accent.opacity(0.78), Palette.accent],
                                         startPoint: .top, endPoint: .bottom))
            }
            .overlay {
                RoundedRectangle(cornerRadius: 7.5, style: .continuous)
                    .strokeBorder(.white.opacity(0.25), lineWidth: 0.5)
            }
            .overlay {
                Image(systemName: "waveform")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.white)
            }
            .frame(width: 28, height: 28)
            .shadow(color: .black.opacity(0.2), radius: 1, y: 1)
    }
}

struct StatusDot: View {
    let kind: HeaderStatus.Kind

    var body: some View {
        ZStack {
            switch kind {
            case .active:
                Circle().fill(Palette.accentSoft).frame(width: 12, height: 12)
                Circle().fill(Palette.accent)
            case .recording:
                Circle().fill(Palette.redSoft).frame(width: 12, height: 12)
                Circle().fill(Palette.red)
            case .monitoring:
                Circle().strokeBorder(.secondary, lineWidth: 1.25)
            case .problem:
                Circle().fill(Palette.orange)
            case .standby, .off:
                Circle().fill(Palette.tertiary)
            }
        }
        .frame(width: 6, height: 6)
        .frame(width: 12, height: 12)
        .padding(-3)
        .animation(.easeOut(duration: 0.2), value: kind)
    }
}
