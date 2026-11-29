import SwiftUI
import StrandDesign
import WatchKit
import WatchConnectivity
#if canImport(HealthKit)
import HealthKit
#endif

// MARK: - WatchIntervalView — silent haptic HIIT, on the wrist
//
// The watch-native sibling of the phone's Interval Timer (Strand/Screens/IntervalTimerView.swift). Same
// model: a WORK / REST state machine over a number of rounds with the session total derived from
// work*rounds + rest*(rounds-1). The difference is where the buzz lands. On the phone the strap (or the
// phone's own Taptic engine) cues the transitions; here the watch IS on your wrist, so we fire WatchKit
// haptics through StrandHaptic at every WORK<->REST flip and round change. Train hands-free and let the
// wrist tell you when to switch, never looking at the face.
//
// Defaults match the phone: 30s work / 15s rest / 8 rounds. Scaled for the watch: one big countdown ring
// is the whole screen (flat track + solid phase-tinted arc, SF-Rounded number in the centre, WHOOP-grey
// card), with the WORK/REST chip and ROUND x/N above it and compact Start/Pause + Reset below. No config
// steppers up here on the small face — the wrist is for running the session, the phone owns setup.
struct WatchIntervalView: View {

    // Cross-lane contract: a no-arg init, fully self-contained.
    init() {}

    // MARK: Config (nikhil/custom: pick a preset before starting — Classic 30/15×8, HIIT, Sprints)

    @AppStorage("custom.watchInterval.preset") private var presetID = IntervalPresets.classic.id
    private var preset: IntervalPreset {
        IntervalPresets.watch.first { $0.id == presetID } ?? IntervalPresets.classic
    }
    private var workSeconds: Int { preset.workSeconds }
    private var restSeconds: Int { preset.restSeconds }
    private var rounds: Int { preset.rounds }
    /// True while the opening rest of a rest-first session runs (it doesn't start a new round).
    @State private var leadInRest = false

    // MARK: Run state

    private enum Phase {
        case work, rest, done
        var label: String {
            switch self {
            case .work: return String(localized: "WORK")
            case .rest: return String(localized: "REST")
            case .done: return String(localized: "DONE")
            }
        }
    }

    @State private var phase: Phase = .work
    @State private var currentRound = 1
    @State private var remaining = 30      // seconds left in the current phase
    @State private var running = false
    @State private var elapsed = 0         // total elapsed seconds across the session
    /// Wall-clock instant the current phase ends, while running. The countdown is derived from this rather
    /// than counted down per tick, so a late or skipped tick (wrist down, app throttled) can never stall or
    /// stretch the session: the next tick catches up to the real time.
    @State private var phaseEndsAt: Date?

    // Sub-second tick so the displayed second flips close to the real boundary; the timing itself comes
    // from `phaseEndsAt`, not from counting ticks.
    private let ticker = Timer.publish(every: 0.25, on: .main, in: .common).autoconnect()

    // MARK: Derived

    private var phaseDuration: Int {
        switch phase {
        case .work: return max(1, workSeconds)
        case .rest: return max(1, restSeconds)
        case .done: return 1
        }
    }

    /// 0...1 progress through the current interval.
    private var intervalProgress: Double {
        guard phaseDuration > 0 else { return 0 }
        let done = Double(phaseDuration - remaining)
        return min(1, max(0, done / Double(phaseDuration)))
    }

    /// The active phase's reset token: WORK uses the Effort blue, REST the Rest blue-grey, DONE the
    /// positive green. Tints the flat ring arc + the phase chip only (no glow), matching the phone.
    private var phaseColor: Color {
        switch phase {
        case .work: return StrandPalette.effortColor
        case .rest: return StrandPalette.restColor
        case .done: return StrandPalette.statusPositive
        }
    }

    private var isFinished: Bool { phase == .done }

    // MARK: Body

    var body: some View {
        // One-screen fit: no ScrollView. A fixed compact header + a fixed control row top-and-tail the
        // face, and the countdown ring takes exactly the space left between them. Sizing the hero to the
        // remaining height means Start/Pause + Reset are always on screen, on a 41mm right up to an Ultra,
        // with nothing ever falling below the fold.
        GeometryReader { geo in
            let spacing: CGFloat = 6
            // Measured constants for the two fixed rows so we can hand the ring whatever's left over.
            let headerHeight: CGFloat = 26
            let controlsHeight: CGFloat = 34
            let available = geo.size.height
                - headerHeight - controlsHeight
                - spacing * 2          // the two gaps between the three rows
            // Clamp the ring to the smaller of the width and the leftover height, with a sane floor so it
            // never collapses to nothing on the tightest faces.
            let ringSpace = min(geo.size.width, max(available, 64))
            let diameter = max(64, min(ringSpace, 150))

            VStack(spacing: spacing) {
                header
                    .frame(height: headerHeight)
                heroRing(diameter: diameter)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                controls
                    .frame(height: controlsHeight)
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
        .padding(.horizontal, 4)
        .background(StrandPalette.surfaceBase.ignoresSafeArea())
        .onReceive(ticker) { _ in tick() }
        .onAppear { if !running && elapsed == 0 { resetToStart() } }
        .onChange(of: running) { _, on in
            WatchWaterAutoClose.shared.setBusy("intervals", on)
            // Keep the app running with the wrist down, or watchOS suspends it and the timer (and its
            // haptic cues) stop until the screen is woken.
            if on { IntervalRuntimeKeeper.shared.begin() } else { IntervalRuntimeKeeper.shared.end() }
        }
        .onDisappear { if !running { IntervalRuntimeKeeper.shared.end() } }
    }

    // MARK: Header — phase chip + round chip

    private var header: some View {
        HStack {
            if isCleanStart { presetChip } else { phaseChip }
            Spacer(minLength: 6)
            roundChip
        }
        .frame(maxWidth: .infinity)
    }

    /// Before a session starts: the selected preset; tap to cycle through the presets.
    private var presetChip: some View {
        Button {
            let all = IntervalPresets.watch
            let i = all.firstIndex { $0.id == presetID } ?? 0
            presetID = all[(i + 1) % all.count].id
            resetToStart()
            StrandHaptic.selection.play()
        } label: {
            HStack(spacing: 3) {
                Text(preset.name)
                    .font(StrandFont.rounded(13, weight: .heavy))
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 9, weight: .bold))
            }
            .foregroundStyle(StrandPalette.effortColor)
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(StrandPalette.effortColor.opacity(0.16), in: Capsule(style: .continuous))
            .overlay(Capsule(style: .continuous).strokeBorder(StrandPalette.effortColor.opacity(0.35), lineWidth: 1))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Preset \(preset.name), \(preset.summary). Tap to change.")
    }

    /// Tinted phase pill (WORK / REST / DONE).
    private var phaseChip: some View {
        Text(phase.label)
            .font(StrandFont.rounded(13, weight: .heavy))
            .tracking(1.5)
            .foregroundStyle(phaseColor)
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(phaseColor.opacity(0.16), in: Capsule(style: .continuous))
            .overlay(Capsule(style: .continuous).strokeBorder(phaseColor.opacity(0.35), lineWidth: 1))
    }

    /// "ROUND n / N" chip.
    private var roundChip: some View {
        HStack(spacing: 3) {
            Text("\(min(currentRound, rounds))")
                .font(StrandFont.number(15))
                .foregroundStyle(StrandPalette.textPrimary)
            Text("/ \(rounds)")
                .font(StrandFont.number(15))
                .foregroundStyle(StrandPalette.textTertiary)
        }
        .monospacedDigit()
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .background(StrandPalette.surfaceInset, in: Capsule(style: .continuous))
        .overlay(Capsule(style: .continuous).strokeBorder(StrandPalette.hairline, lineWidth: 1))
        .accessibilityLabel("Round \(min(currentRound, rounds)) of \(rounds)")
    }

    // MARK: Hero ring — the countdown

    /// Flat phase-progress ring (visible track + solid reset-token arc, no glow) with the countdown number
    /// + caption centred, scaled down to the wrist. Same look as the phone's heroRing, just smaller. The
    /// diameter comes from the body's GeometryReader so the ring soaks up whatever vertical space is left
    /// after the fixed header + controls, keeping every control on one screen.
    private func heroRing(diameter: CGFloat) -> some View {
        // Stroke scales with the ring so it stays proportional from a 41mm right up to an Ultra.
        let lineWidth: CGFloat = max(7, min(11, diameter * 0.085))
        let fraction = isFinished ? 1 : intervalProgress
        return ZStack {
            // Visible full-circle track so the arc reads as a fraction of a circle (WHOOP-style).
            Circle()
                .stroke(StrandPalette.textPrimary.opacity(0.10),
                        style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
            // Flat, crisp solid arc — no glow.
            Circle()
                .trim(from: 0, to: max(0.0001, CGFloat(min(max(fraction, 0), 1))))
                .rotation(.degrees(-90))
                .stroke(phaseColor, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
                .animation(.snappy, value: fraction)
            // Centred countdown number + caption.
            VStack(spacing: 2) {
                Text(isFinished ? "✓" : "\(remaining)")
                    .font(GlowRing.centerFont(diameter: diameter))
                    .foregroundStyle(StrandPalette.textPrimary)
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.5)
                    .contentTransition(.numericText())
                Text(isFinished ? String(localized: "DONE") : String(localized: "SEC"))
                    .font(StrandFont.overlineScaled(9))
                    .tracking(1.5)
                    .foregroundStyle(StrandPalette.textTertiary)
            }
            .padding(.horizontal, lineWidth + 3)
        }
        .frame(width: diameter, height: diameter)
        .animation(.snappy, value: remaining)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(isFinished ? String(localized: "Session done")
                                        : String(localized: "\(remaining) seconds remaining in \(phase.label)"))
    }

    // MARK: Controls — Start/Pause + Reset

    private var controls: some View {
        HStack(spacing: 6) {
            Button {
                if isFinished { resetToStart() }
                toggleRunning()
            } label: {
                Label(running ? String(localized: "Pause")
                              : (isFinished ? String(localized: "Restart") : String(localized: "Start")),
                      systemImage: running ? "pause.fill" : "play.fill")
                    .font(StrandFont.rounded(14, weight: .semibold))
                    .frame(maxWidth: .infinity)
            }
            .tint(phaseColor)
            // Dark ink on the bright work / done fills; the blue rest fill keeps white.
            .foregroundStyle(phase == .rest ? Color(hex: "#FFFFFF") : StrandPalette.inkOnBright)

            Button {
                stopAndReset()
            } label: {
                Image(systemName: "arrow.counterclockwise")
                    .font(.system(size: 15, weight: .semibold))
                    .frame(maxWidth: .infinity)
            }
            .tint(StrandPalette.surfaceRaised)
            .accessibilityLabel("Reset")
            .disabled(isCleanStart)
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.small)
    }

    /// True when nothing has run yet — disables Reset so it never looks active on a fresh session.
    private var isCleanStart: Bool {
        !running && currentRound == 1 && elapsed == 0
    }

    // MARK: Timer logic (reimplemented to match the phone's parameters)

    private func tick(now: Date = Date()) {
        guard running, !isFinished else { return }
        guard var endsAt = phaseEndsAt else { phaseEndsAt = now.addingTimeInterval(Double(remaining)); return }

        // Cross every phase boundary that has passed (normally at most one). Each new phase is anchored to
        // the previous phase's end, not to `now`, so a late tick does not push the rest of the session back.
        // If several boundaries were missed, only the last one's cue plays — a burst of stale cues is noise.
        var crossed = 0
        while now >= endsAt, !isFinished {
            elapsed += remaining
            advancePhase(cue: false)
            crossed += 1
            endsAt = endsAt.addingTimeInterval(Double(phaseDuration))
        }
        if crossed > 0 {
            if isFinished { finishCue() } else { phaseCue() }
            phaseEndsAt = isFinished ? nil : endsAt
            if isFinished { return }
        }

        let left = max(1, Int(ceil(endsAt.timeIntervalSince(now))))
        guard left != remaining else { return }
        elapsed += max(0, remaining - left)
        remaining = left

        // 3-2-1 countdown tick on the last seconds of the current phase — a light wrist tap.
        if remaining <= 3 && !preset.countedCues
            && IntervalPresets.countdownTicks(phaseSeconds: phaseDuration) {
            StrandHaptic.selection.play()
        }
    }

    /// The cue for entering the current phase: a strong one into WORK, a soft one into REST.
    private func phaseCue() {
        switch phase {
        case .work:
            if preset.countedCues { countedCue(1) } else { StrandHaptic.commit.play(); strapBuzz(3) }
        case .rest:
            if preset.countedCues { countedCue(2) } else { StrandHaptic.light.play(); strapBuzz(1) }
        case .done:
            break
        }
    }

    private func advancePhase(cue: Bool = true) {
        switch phase {
        case .work:
            if currentRound >= rounds {
                // Last work block finished → session complete.
                finishSession(cue: cue)
            } else {
                // Into rest — a soft single cue.
                phase = .rest
                remaining = max(1, restSeconds)
                if cue { phaseCue() }
            }
        case .rest:
            // Rest done → work — a strong cue so you feel it without looking. A rest-first session's
            // opening rest leads into round 1 rather than starting a new round.
            if leadInRest { leadInRest = false } else { currentRound += 1 }
            phase = .work
            remaining = max(1, workSeconds)
            if cue { phaseCue() }
        case .done:
            break
        }
    }

    private func finishSession(cue: Bool = true) {
        withAnimation(.snappy) {
            phase = .done
            remaining = 0
            running = false
        }
        phaseEndsAt = nil
        if cue { finishCue() }
    }

    private func finishCue() {
        StrandHaptic.success.play()         // long completion cue
        strapBuzz(5)
    }

    private func toggleRunning() {
        if isFinished { return }
        if running {
            // Freeze the countdown at the real remaining time; resume re-anchors from it.
            tick()
            running = false
            phaseEndsAt = nil
        } else {
            // Starting fresh from a clean reset → fire the opening WORK cue, like the phone does.
            let startingFresh = isCleanStart
            phaseEndsAt = Date().addingTimeInterval(Double(remaining))
            running = true
            if startingFresh { StrandHaptic.commit.play(); strapBuzz(3) }
        }
    }

    private func stopAndReset() {
        running = false
        phaseEndsAt = nil
        resetToStart()
    }

    /// Reset run state back to round 1 / start of work, using current config.
    private func resetToStart() {
        phase = preset.restFirst ? .rest : .work
        leadInRest = preset.restFirst
        currentRound = 1
        remaining = max(1, preset.restFirst ? restSeconds : workSeconds)
        elapsed = 0
    }

    /// `n` separate prominent buzzes on the wrist (0.9 s apart, so two never blur into one) plus `n` on the
    /// strap — one = rest over, two = work over.
    private func countedCue(_ n: Int) {
        for i in 0..<n {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.9 * Double(i)) {
                WKInterfaceDevice.current().play(.notification)
            }
        }
        strapBuzz(n)
    }

    /// Ask the phone to buzz the WHOOP `loops` times (the phone owns the strap link), mirroring the
    /// phone timer's strap cues. Best-effort: silently skipped when the phone isn't reachable.
    private func strapBuzz(_ loops: Int) {
        guard WCSession.isSupported() else { return }
        let session = WCSession.default
        guard session.activationState == .activated, session.isReachable else { return }
        session.sendMessage([IntervalPresets.strapBuzzMessageKey: loops], replyHandler: nil, errorHandler: nil)
    }
}

// MARK: - IntervalRuntimeKeeper — keeps the app alive while a session runs
//
// Without a runtime session, watchOS suspends a frontmost app soon after the wrist drops, so the interval
// ticker stops firing and the haptic cues never land until the screen is woken. A workout session is the
// runtime grant the app already holds (`WKBackgroundModes: workout-processing`). This one has NO live
// builder, so nothing is collected or saved to HealthKit: it only keeps the timer running. When the
// Workout / Lift Log engine is already recording, that session keeps the app alive and this one stands
// aside (watchOS runs one workout session at a time).
final class IntervalRuntimeKeeper: NSObject {
    static let shared = IntervalRuntimeKeeper()

    #if canImport(HealthKit) && os(watchOS)
    private let store = HKHealthStore()
    private var session: HKWorkoutSession?
    private var wanted = false
    #endif

    func begin() {
        #if canImport(HealthKit) && os(watchOS)
        wanted = true
        guard session == nil, HKHealthStore.isHealthDataAvailable() else { return }
        switch WatchWorkoutSession.shared.phase {
        case .active, .paused, .ending: return
        default: break
        }
        let workoutType = HKQuantityType.workoutType()
        switch store.authorizationStatus(for: workoutType) {
        case .sharingAuthorized:
            startSession()
        case .notDetermined:
            store.requestAuthorization(toShare: [workoutType], read: nil) { [weak self] _, _ in
                DispatchQueue.main.async {
                    guard let self, self.wanted,
                          self.store.authorizationStatus(for: workoutType) == .sharingAuthorized else { return }
                    self.startSession()
                }
            }
        default:
            // Denied: the timer still keeps correct time (it is wall-clock based) but cues wait for a wake.
            WatchDiag.log("intervals: workout access denied, no background runtime")
        }
        #endif
    }

    func end() {
        #if canImport(HealthKit) && os(watchOS)
        wanted = false
        session?.end()
        session = nil
        #endif
    }

    #if canImport(HealthKit) && os(watchOS)
    private func startSession() {
        guard session == nil else { return }
        let config = HKWorkoutConfiguration()
        config.activityType = .highIntensityIntervalTraining
        config.locationType = .indoor
        do {
            let s = try HKWorkoutSession(healthStore: store, configuration: config)
            s.delegate = self
            session = s
            s.startActivity(with: Date())
        } catch {
            WatchDiag.log("intervals: keep-alive session failed: \(error.localizedDescription)")
        }
    }
    #endif
}

#if canImport(HealthKit) && os(watchOS)
extension IntervalRuntimeKeeper: HKWorkoutSessionDelegate {
    func workoutSession(_ workoutSession: HKWorkoutSession, didChangeTo toState: HKWorkoutSessionState,
                        from fromState: HKWorkoutSessionState, date: Date) {}

    func workoutSession(_ workoutSession: HKWorkoutSession, didFailWithError error: Error) {
        WatchDiag.log("intervals: keep-alive session failed: \(error.localizedDescription)")
        DispatchQueue.main.async { [weak self] in
            if self?.session === workoutSession { self?.session = nil }
        }
    }
}
#endif

#if DEBUG
#Preview("Watch Interval") {
    WatchIntervalView()
}
#endif
