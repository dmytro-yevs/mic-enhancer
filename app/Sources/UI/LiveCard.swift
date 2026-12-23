import SwiftUI

/// The main card: live before/after waveform, or the mic test (recording, result), or "off".
struct LiveCard: View {
    @Bindable var controller: AppController
    let test: MicTest

    var body: some View {
        ZStack {
            if !controller.enabled {
                OffView(controller: controller).transition(.opacity)
            } else {
                switch test.phase {
                case .idle: LiveView(controller: controller).transition(.opacity)
                case .recording: RecordingView(controller: controller, test: test).transition(.opacity)
                case .result: TestResultView(controller: controller, test: test).transition(.opacity)
                }
            }
        }
        .animation(.easeOut(duration: 0.2), value: test.phase)
        .animation(.easeOut(duration: 0.2), value: controller.enabled)
        .padding(12)
        .frame(maxWidth: .infinity)
        .card()
    }
}

/// Level-to-height curve shared by the waveforms: dB to 0...1, expanded so quiet noise stays visible.
func waveformLevel(_ db: Float) -> CGFloat {
    CGFloat(pow(min(1, max(0, (db + 66) / 66)), 1.6))
}

// MARK: - Live

/// Values derived from the newest meter records for one drawn frame.
struct LiveSnapshot {
    static let frames = 400 // 4 s of 10 ms records

    var records: [vc_frame_meters] = []
    var total: UInt64 = 0

    init(monitor: LiveMonitor?) {
        guard let monitor else { return }
        (records, total) = monitor.latest(Self.frames)
    }

    /// Smoothed attenuation the denoiser applies outside speech (mean over the window), nil without data.
    var removedDb: Float? {
        var sum: Float = 0
        var count = 0
        for r in records where r.speech == 0 && r.boosted_rms_dbfs > -100 {
            sum += max(0, r.boosted_rms_dbfs - r.denoised_rms_dbfs)
            count += 1
        }
        return count >= 10 ? sum / Float(count) : nil
    }

    /// Speech in the last 200 ms (a short hang keeps the badge from flickering between syllables).
    var voice: Bool { records.suffix(20).contains { $0.speech != 0 } }

    /// Highest value of a field over the last 300 ms.
    func recent(_ field: (vc_frame_meters) -> Float) -> Float {
        records.suffix(30).map(field).max() ?? -120
    }

    var agcGainDb: Float { records.last?.agc_gain_db ?? 0 }
}

struct LiveView: View {
    @Bindable var controller: AppController
    @State private var showDetails = false

    private var live: Bool { controller.panelVisible && controller.status.isRunning }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // The waveform redraws at up to 30 Hz; the numbers below refresh at 5 Hz.
            TimelineView(.animation(minimumInterval: 1.0 / 30, paused: !live)) { _ in
                LiveWaveform(snapshot: LiveSnapshot(monitor: live ? controller.monitor : nil))
            }
            .frame(height: 80)
            legend.padding(.top, 6)
            TimelineView(.animation(minimumInterval: 0.2, paused: !live)) { _ in
                let snapshot = LiveSnapshot(monitor: live ? controller.monitor : nil)
                VStack(alignment: .leading, spacing: 0) {
                    readout(snapshot).padding(.top, 8)
                    caption.padding(.top, 3)
                    if showDetails {
                        details(snapshot)
                            .padding(.top, 6)
                            .transition(.opacity.combined(with: .move(edge: .top)))
                    }
                }
            }
        }
        .clipped()
    }

    private var legend: some View {
        HStack(spacing: 12) {
            legendItem("Before") { RoundedRectangle(cornerRadius: 2.5).fill(Palette.before).frame(width: 9, height: 9) }
            legendItem("After") { RoundedRectangle(cornerRadius: 1.5).fill(Palette.accent).frame(width: 3, height: 9) }
            legendItem("Removed") { RoundedRectangle(cornerRadius: 2.5).fill(Palette.removed.opacity(0.6)).frame(width: 9, height: 9) }
            Spacer()
            Text("Last 4 s")
        }
        .font(.system(size: 10.5))
        .foregroundStyle(Palette.tertiary)
        .frame(height: 14)
    }

    private func legendItem(_ title: String, @ViewBuilder swatch: () -> some View) -> some View {
        HStack(spacing: 5) { swatch(); Text(title) }
    }

    private func readout(_ snapshot: LiveSnapshot) -> some View {
        let on = controller.denoiseEnabled
        let removed = snapshot.removedDb
        return HStack {
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(on ? removed.map { Format.signed(-$0) } ?? "\u{2013}" : "0")
                    .font(.system(size: 30, weight: .semibold))
                    .tracking(-0.75)
                    .foregroundStyle(on ? Color.primary : Palette.tertiary)
                Text("dB")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(.secondary)
            }
            .monospacedDigit()
            .frame(height: 30)
            Spacer()
            SpeechBadge(voice: live && snapshot.voice)
        }
    }

    private var caption: some View {
        HStack {
            Text(controller.denoiseEnabled ? "Noise removed" : "Noise reduction is off")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
            Spacer()
            Button {
                withAnimation(.snappy(duration: 0.22)) { showDetails.toggle() }
            } label: {
                HStack(spacing: 2) {
                    Text("Details")
                    Image(systemName: "chevron.down")
                        .font(.system(size: 9, weight: .bold))
                        .rotationEffect(.degrees(showDetails ? 180 : 0))
                }
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .padding(.leading, 6)
                .padding(.trailing, 4)
                .padding(.vertical, 2)
            }
            .buttonStyle(HoverButtonStyle(radius: 6, pressedScale: 1))
            .padding(.trailing, -4)
        }
        .frame(height: 18)
    }

    private func details(_ snapshot: LiveSnapshot) -> some View {
        let latencyMs = Double(controller.monitor.latencySamples) / AudioPipeline.engineRate * 1000
        let items: [(String, String)] = [
            ("Mic level", Format.level(snapshot.recent { $0.raw_peak_dbfs })),
            ("After boost", Format.level(snapshot.recent { $0.boosted_rms_dbfs })),
            ("After noise removal", Format.level(snapshot.recent { $0.denoised_rms_dbfs })),
            ("Auto volume", controller.agcEnabled ? "\(Format.signed(snapshot.agcGainDb)) dB" : "Off"),
            ("Output peak", Format.level(snapshot.recent { $0.out_peak_dbfs })),
            ("Latency", String(format: "%.0f ms", latencyMs)),
        ]
        return VStack(spacing: 0) {
            Rectangle().fill(Palette.hair).frame(height: 0.5)
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8, alignment: .leading), count: 3),
                      alignment: .leading, spacing: 8) {
                ForEach(items, id: \.0) { item in
                    VStack(alignment: .leading, spacing: 1) {
                        Text(item.0).font(.system(size: 10)).foregroundStyle(Palette.tertiary)
                        Text(live || item.0 == "Latency" ? item.1 : "\u{2013}")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                }
            }
            .padding(.top, 8)
        }
    }
}

struct SpeechBadge: View {
    let voice: Bool

    var body: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(voice ? Palette.accent : Color.secondary)
                .frame(width: 6, height: 6)
                .opacity(voice ? 1 : 0.7)
                .scaleEffect(voice ? 1.15 : 1)
            Text(voice ? "Voice" : "Silence")
        }
        .font(.system(size: 11.5, weight: .medium))
        .foregroundStyle(voice ? Palette.accent : Color.secondary)
        .padding(.leading, 8)
        .padding(.trailing, 10)
        .frame(height: 22)
        .background(Capsule().fill(voice ? Palette.accentSoft : Palette.fill))
        .animation(.easeOut(duration: 0.15), value: voice)
    }
}

/// Scrolling strip of the last 4 s: grey = before noise removal, blue = after, pink = removed.
struct LiveWaveform: View {
    let snapshot: LiveSnapshot

    private static let bars = 100
    private static let framesPerBar = 4

    var body: some View {
        Canvas { context, size in
            let w = size.width, h = size.height, mid = h / 2, half = h / 2 - 1
            let pitch = w / CGFloat(Self.bars)
            let perBar = UInt64(Self.framesPerBar)
            let total = snapshot.total
            let first = total - UInt64(snapshot.records.count) // frame number of records[0]
            let fraction = CGFloat(total % perBar) / CGFloat(perBar)
            let newest = Int64(total / perBar) - 1

            var xs: [CGFloat] = [], before: [CGFloat] = [], after: [CGFloat] = [], removed: [Bool] = []
            for i in 0...(Self.bars + 1) {
                let bar = newest - Int64(i)
                var maxBefore: Float = -120, maxAfter: Float = -120
                if bar >= 0 {
                    for f in 0..<Self.framesPerBar {
                        let frame = UInt64(bar) * perBar + UInt64(f)
                        guard frame >= first, frame < total else { continue }
                        let r = snapshot.records[Int(frame - first)]
                        maxBefore = max(maxBefore, r.boosted_rms_dbfs)
                        maxAfter = max(maxAfter, r.denoised_rms_dbfs)
                    }
                }
                xs.append(w - (CGFloat(i) + 0.5 + fraction) * pitch)
                let hb = waveformLevel(maxBefore) * half, ha = waveformLevel(maxAfter) * half
                before.append(hb)
                after.append(ha)
                removed.append(maxBefore - maxAfter > 6 && hb - ha > 0.8)
            }

            context.fill(Path(CGRect(x: 0, y: mid - 0.25, width: w, height: 0.5)), with: .color(Palette.hair))

            // Before: soft grey envelope.
            var envelope = Path()
            envelope.move(to: CGPoint(x: xs[0] + pitch / 2, y: mid - before[0]))
            for i in xs.indices { envelope.addLine(to: CGPoint(x: xs[i], y: mid - before[i])) }
            for i in xs.indices.reversed() { envelope.addLine(to: CGPoint(x: xs[i], y: mid + before[i])) }
            envelope.addLine(to: CGPoint(x: xs[0] + pitch / 2, y: mid + before[0]))
            envelope.closeSubpath()
            context.fill(envelope, with: .color(Palette.before))

            // Removed: the part of the grey that noise removal took away.
            var cut = Path()
            for i in xs.indices where removed[i] {
                let d = before[i] - after[i]
                cut.addRect(CGRect(x: xs[i] - pitch / 2, y: mid - before[i], width: pitch + 0.3, height: d))
                cut.addRect(CGRect(x: xs[i] - pitch / 2, y: mid + after[i], width: pitch + 0.3, height: d))
            }
            context.fill(cut, with: .color(Palette.removed.opacity(0.38)))

            // After: accent bars.
            let barWidth = max(1.4, pitch * 0.55)
            var bars = Path()
            for i in xs.indices {
                let a = max(0.6, after[i])
                bars.addRoundedRect(in: CGRect(x: xs[i] - barWidth / 2, y: mid - a, width: barWidth, height: a * 2),
                                    cornerSize: CGSize(width: barWidth / 2, height: barWidth / 2))
            }
            context.fill(bars, with: .color(Palette.accent))

            // Fade out the oldest part on the left.
            context.blendMode = .destinationOut
            context.fill(Path(CGRect(x: 0, y: 0, width: 28, height: h)),
                         with: .linearGradient(Gradient(colors: [.black, .clear]),
                                               startPoint: .zero, endPoint: CGPoint(x: 28, y: 0)))
        }
        .accessibilityLabel("Last 4 seconds: sound before noise removal in grey, after in blue, removed noise in pink")
    }
}

// MARK: - Off

struct OffView: View {
    @Bindable var controller: AppController

    var body: some View {
        VStack(spacing: 4) {
            Circle()
                .fill(Palette.fill)
                .frame(width: 40, height: 40)
                .overlay {
                    Image(systemName: "power")
                        .font(.system(size: 17, weight: .medium))
                        .foregroundStyle(Palette.tertiary)
                }
                .padding(.bottom, 6)
            Text("Mic Enhancer is off")
                .font(.system(size: 13, weight: .semibold))
            Text("Enhanced Microphone is paused. Your settings stay as they are.")
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 230)
            Button("Turn on") { controller.enabled = true }
                .buttonStyle(PillButtonStyle(prominent: true))
                .padding(.top, 10)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity)
    }
}

// MARK: - Recording

struct RecordingView: View {
    @Bindable var controller: AppController
    let test: MicTest

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 20, paused: !controller.panelVisible)) { timeline in
            let progress = test.recordingProgress
            let started = controller.monitor.takeState != Int32(ME_TAKE_ARMED)
            let frames = Int(progress * LiveMonitor.takeSeconds * 100)
            let records = frames > 0 ? controller.monitor.latest(frames).records : []
            let blink = 0.65 + 0.35 * cos(timeline.date.timeIntervalSinceReferenceDate * 2 * .pi)
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 7) {
                    Circle().fill(Palette.red).frame(width: 8, height: 8).opacity(blink)
                    Text("Recording").font(.system(size: 12.5, weight: .semibold))
                    Spacer()
                    Text("5 second test").font(.system(size: 11.5)).foregroundStyle(.secondary)
                }
                .frame(height: 16)
                HStack(spacing: 14) {
                    CountdownRing(progress: progress,
                                  seconds: max(1, Int((LiveMonitor.takeSeconds * (1 - progress)).rounded(.up))))
                    VStack(spacing: 4) {
                        RecordingStrip(levels: records.map(\.raw_rms_dbfs), progress: progress)
                            .frame(height: 48)
                        HStack {
                            Text(started ? "Your mic, as it is" : "Starting the microphone\u{2026}")
                            Spacer()
                            Text(Format.level(records.suffix(30).map(\.raw_peak_dbfs).max() ?? -120)).monospacedDigit()
                        }
                        .font(.system(size: 10.5))
                        .foregroundStyle(Palette.tertiary)
                    }
                }
                .padding(.top, 14)
                Text("Next, you can play it back as it was and as Mic Enhancer cleans it.")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 12)
            }
        }
    }
}

struct CountdownRing: View {
    let progress: Double
    let seconds: Int

    var body: some View {
        ZStack {
            Circle().stroke(Palette.track, lineWidth: 3)
            Circle()
                .trim(from: 0, to: progress)
                .stroke(Palette.red, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                .rotationEffect(.degrees(-90))
            Text("\(seconds)")
                .font(.system(size: 26, weight: .semibold))
                .tracking(-0.5)
                .monospacedDigit()
        }
        .padding(4) // ring radius 28 in a 64 pt box
        .frame(width: 64, height: 64)
    }
}

/// Raw mic levels recorded so far, filling from the left, with a play head.
struct RecordingStrip: View {
    let levels: [Float]
    let progress: Double

    var body: some View {
        Canvas { context, size in
            let bars = 100, perBar = 5
            let w = size.width, mid = size.height / 2, half = size.height / 2 - 1
            let pitch = w / CGFloat(bars), barWidth = max(1.1, pitch * 0.58)
            var path = Path()
            for i in 0..<bars where i * perBar < levels.count {
                let level = levels[(i * perBar)..<min(levels.count, (i + 1) * perBar)].max() ?? -120
                let a = max(0.5, waveformLevel(level) * half)
                path.addRoundedRect(in: CGRect(x: CGFloat(i) * pitch + pitch / 2 - barWidth / 2, y: mid - a, width: barWidth, height: a * 2),
                                    cornerSize: CGSize(width: barWidth / 2, height: barWidth / 2))
            }
            context.fill(path, with: .color(Palette.tertiary))
            let x = (CGFloat(progress) * w).rounded() - 0.5
            context.fill(Path(CGRect(x: x, y: 1, width: 1, height: size.height - 2)), with: .color(.secondary))
        }
    }
}
