import SwiftUI

/// Result of the mic test: play Original or Enhanced (A/B at the same position), each with a tiny
/// envelope, and a shared dB scale with the voice level (dot) and the noise floor (ring).
struct TestResultView: View {
    @Bindable var controller: AppController
    let test: MicTest

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Your test").font(.system(size: 12.5, weight: .semibold))
                Spacer()
                HStack(spacing: 5) {
                    Image(systemName: "headphones").font(.system(size: 11))
                    Text(hint).lineLimit(1)
                }
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            }
            .frame(height: 16)
            if let result = test.result {
                TimelineView(.animation(minimumInterval: 1.0 / 30, paused: test.playing == nil || !controller.panelVisible)) { _ in
                    let position = test.playbackProgress
                    VStack(alignment: .leading, spacing: 0) {
                        VStack(spacing: 6) {
                            TakeRow(take: .original, levels: result.original, test: test, position: position)
                            TakeRow(take: .enhanced, levels: result.enhanced, test: test, position: position)
                        }
                        .padding(.top, 10)
                        LevelMap(result: result, playing: test.playing, position: position)
                            .padding(.top, 10)
                    }
                }
            }
        }
    }

    private var hint: String {
        switch test.playing {
        case .original: "Tap Enhanced to switch"
        case .enhanced: "Tap Original to switch"
        case nil: AudioDevices.defaultOutputName().map { "Plays on \($0)" } ?? "Plays on the default output"
        }
    }
}

struct TakeRow: View {
    let take: MicTest.Take
    let levels: TakeLevels
    let test: MicTest
    let position: Double

    private var isPlaying: Bool { test.playing == take }
    private var enhanced: Bool { take == .enhanced }

    var body: some View {
        HStack(spacing: 8) {
            Button { test.toggle(take) } label: {
                Circle()
                    .fill(enhanced ? AnyShapeStyle(Palette.accent) : AnyShapeStyle(Palette.fill2))
                    .overlay {
                        Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(enhanced ? Color.white : Color.primary)
                            .offset(x: isPlaying ? 0 : 1) // optical centring of the triangle
                    }
                    .background {
                        Circle()
                            .fill(enhanced ? Palette.accentSoft : Palette.fill)
                            .padding(-3)
                            .opacity(isPlaying ? 1 : 0)
                    }
                    .frame(width: 28, height: 28)
                    .contentShape(Circle().inset(by: -8))
            }
            .buttonStyle(PressScaleButtonStyle())
            .accessibilityLabel("\(isPlaying ? "Pause" : "Play") \(enhanced ? "enhanced" : "original")")
            Text(enhanced ? "Enhanced" : "Original")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(enhanced ? Color.primary : Color.secondary)
                .lineLimit(1)
                .fixedSize()
                .frame(width: 62, alignment: .leading)
            TakeStrip(levels: levels.frames, color: enhanced ? Palette.accent : Color.secondary,
                      progress: isPlaying ? position : nil, dimmed: test.playing != nil && !isPlaying)
                .frame(height: 26)
        }
        .frame(height: 28)
    }
}

/// Envelope of a take: 100 bars, the part not yet played is faded while this take plays.
struct TakeStrip: View {
    let levels: [Float]
    let color: Color
    let progress: Double?
    let dimmed: Bool

    var body: some View {
        Canvas { context, size in
            let bars = 100, perBar = max(1, levels.count / bars)
            let w = size.width, mid = size.height / 2, half = size.height / 2 - 1
            let pitch = w / CGFloat(bars), barWidth = max(1.1, pitch * 0.58)
            var played = Path(), rest = Path()
            for i in 0..<bars where i * perBar < levels.count {
                let level = levels[(i * perBar)..<min(levels.count, (i + 1) * perBar)].max() ?? -120
                let a = max(0.5, waveformLevel(level) * half)
                let rect = CGRect(x: CGFloat(i) * pitch + pitch / 2 - barWidth / 2, y: mid - a, width: barWidth, height: a * 2)
                let corner = CGSize(width: barWidth / 2, height: barWidth / 2)
                if let progress, Double(i) / Double(bars) > progress {
                    rest.addRoundedRect(in: rect, cornerSize: corner)
                } else {
                    played.addRoundedRect(in: rect, cornerSize: corner)
                }
            }
            context.fill(played, with: .color(color.opacity(dimmed ? 0.4 : 1)))
            context.fill(rest, with: .color(color.opacity(0.4)))
            if let progress {
                let x = (CGFloat(progress) * w).rounded() - 0.5
                context.fill(Path(CGRect(x: x, y: 1, width: 1, height: size.height - 2)), with: .color(.primary))
            }
        }
    }
}

/// Shared dB scale (-80...0) for both takes: span from the noise floor (ring) to the voice level (dot).
struct LevelMap: View {
    let result: TakeResult
    let playing: MicTest.Take?
    let position: Double

    private static func fraction(_ db: Float) -> CGFloat { CGFloat(min(1, max(0, (db + 80) / 80))) }
    private static func label(_ db: Float) -> String { db < -80 ? "<\u{2212}80" : Format.signed(db) }

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            VStack(alignment: .trailing, spacing: 0) {
                HStack(spacing: 8) {
                    HStack(spacing: 3) { Circle().strokeBorder(Palette.tertiary, lineWidth: 1.25).frame(width: 7, height: 7); Text("Noise") }
                    HStack(spacing: 3) { Circle().fill(Palette.tertiary).frame(width: 7, height: 7); Text("Voice") }
                }
                .font(.system(size: 10))
                .frame(height: 12)
                Text("Original").frame(height: 14).opacity(playing == .enhanced ? 0.4 : 1)
                Text("Enhanced").frame(height: 14).padding(.top, 8).opacity(playing == .original ? 0.4 : 1)
            }
            .font(.system(size: 10.5))
            .foregroundStyle(Palette.tertiary)
            .frame(width: 92, alignment: .trailing)

            VStack(spacing: 0) {
                labels(result.original).frame(height: 12)
                lanes.frame(height: 36)
                labels(result.enhanced).frame(height: 12).padding(.top, 1)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(String(format: "Voice %+.0f dB, noise %.0f dB quieter",
                                   result.enhanced.voiceDb - result.original.voiceDb,
                                   result.original.noiseDb - result.enhanced.noiseDb))
    }

    private func labels(_ levels: TakeLevels) -> some View {
        GeometryReader { geo in
            let w = geo.size.width
            ForEach([levels.noiseDb, levels.voiceDb].enumerated().map { $0 }, id: \.offset) { item in
                Text(Self.label(item.element))
                    .font(.system(size: 10))
                    .monospacedDigit()
                    .foregroundStyle(Palette.tertiary)
                    .fixedSize()
                    .position(x: min(max(Self.fraction(item.element) * w, 10), w - 10), y: 6)
            }
        }
    }

    private var lanes: some View {
        Canvas { context, size in
            let w = size.width
            let lanes: [(TakeLevels, CGFloat, Bool)] = [(result.original, 0, false), (result.enhanced, 22, true)]
            let x = { (db: Float) in Self.fraction(db) * w }

            // Dashed links between the two lanes' markers.
            var links = Path()
            for db in [(result.original.noiseDb, result.enhanced.noiseDb), (result.original.voiceDb, result.enhanced.voiceDb)] {
                links.move(to: CGPoint(x: x(db.0), y: 7))
                links.addLine(to: CGPoint(x: x(db.1), y: 29))
            }
            context.stroke(links, with: .color(Palette.tertiary), style: StrokeStyle(lineWidth: 1, dash: [2, 2.5]))

            for (levels, top, enhanced) in lanes {
                var lane = context
                if let playing, (playing == .enhanced) != enhanced { lane.opacity = 0.4 }
                lane.fill(Path(CGRect(x: 0, y: top + 6.75, width: w, height: 0.5)), with: .color(Palette.hair))
                let a = x(levels.noiseDb), b = x(levels.voiceDb)
                let span = Path(roundedRect: CGRect(x: min(a, b), y: top + 5, width: abs(b - a), height: 4), cornerRadius: 2)
                if enhanced {
                    lane.fill(span, with: .linearGradient(Gradient(colors: [Palette.accent.opacity(0.15), Palette.accent]),
                                                          startPoint: CGPoint(x: min(a, b), y: 0), endPoint: CGPoint(x: max(a, b), y: 0)))
                } else {
                    lane.fill(span, with: .color(Palette.before))
                }
                let ring = Path(ellipseIn: CGRect(x: a - 3.75, y: top + 3.25, width: 7.5, height: 7.5))
                lane.stroke(ring, with: .color(enhanced ? Palette.accent : Palette.tertiary), lineWidth: 1.5)
                lane.fill(Path(ellipseIn: CGRect(x: b - 4.5, y: top + 2.5, width: 9, height: 9)),
                          with: .color(enhanced ? Palette.accent : Color.secondary.opacity(0.8)))

                // Live level while this take plays.
                if let playing, (playing == .enhanced) == enhanced, !levels.frames.isEmpty {
                    let i = min(levels.frames.count - 1, Int(position * Double(levels.frames.count)))
                    let level = levels.frames[max(0, i - 4)...i].max() ?? -120
                    lane.fill(Path(roundedRect: CGRect(x: x(level) - 1, y: top, width: 2, height: 14), cornerRadius: 1),
                              with: .color(Color.primary.opacity(0.85)))
                }
            }
        }
    }
}
