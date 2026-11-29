import GafferKit
import SwiftUI

/// The live guide, full screen: picture on top, a status band you can read from across the room,
/// the instruction in big type, and big controls at the bottom. Sound and speech carry it; this confirms.
struct LiveGuideScreen: View {
    @Environment(LiveGuideModel.self) private var live

    var body: some View {
        Group {
            if let engine = live.engine {
                GuideRunView(engine: engine)
            } else {
                Color.clear
            }
        }
        .background(Theme.duvetyne.ignoresSafeArea())
    }
}

private struct GuideRunView: View {
    let engine: GuideEngine
    @Environment(LiveGuideModel.self) private var live

    var body: some View {
        let st = engine.state
        VStack(spacing: 0) {
            topBar(st)
            ZStack {
                Color.black
                if let s = live.source { s.livePreview } else { SourceMessage(text: "No picture source") }
            }
            .aspectRatio(16 / 9, contentMode: .fit)
            .frame(maxWidth: .infinity, minHeight: 150, maxHeight: 211)
            .clipped()
            StatusBand(indicator: st.indicator, lightName: st.phase == .position ? st.currentLight?.name : nil,
                       balancing: st.phase == .balance)
            if st.phase == .finished {
                FinishedPanel(engine: engine)
            } else {
                GuidingPanel(engine: engine)
            }
        }
    }

    private func topBar(_ st: GuideState) -> some View {
        HStack {
            Button("End") { live.endGuide() }
                .font(.headline)
                .foregroundStyle(Theme.chalk)
                .frame(minWidth: 64, minHeight: 44, alignment: .leading)
                .accessibilityHint("Stops guiding; the lights stay as they are")
            Spacer()
            Text(progress(st))
                .font(Theme.tape(.headline))
                .foregroundStyle(Theme.chalk)
                .lineLimit(1)
            Spacer()
            Text(live.sourceKind.title)
                .font(.caption)
                .foregroundStyle(Theme.dimChalk)
                .lineLimit(1)
                .frame(minWidth: 64, alignment: .trailing)
        }
        .padding(.horizontal, 16)
        .frame(minHeight: 44)
    }

    private func progress(_ st: GuideState) -> String {
        switch st.phase {
        case .position:
            guard let i = st.index else { return "" }
            return "Light \(i + 1) of \(st.lights.count)"
        case .balance: return "Balancing \(st.setCount) lights"
        case .finished: return "Finished"
        case .ready, .stopped: return "Live guide"
        }
    }
}

/// The colour band: colour + icon shape + word, never colour alone.
struct StatusBand: View {
    var indicator: GuideIndicator
    var lightName: String?
    var balancing: Bool

    var body: some View {
        HStack(spacing: 10) {
            if indicator == .working {
                ProgressView().tint(fg)
            } else {
                Image(systemName: icon).font(.title2.weight(.bold))
            }
            Text(word)
                .font(Theme.tape(.title2))
                .lineLimit(1)
            Spacer(minLength: 8)
            if let lightName {
                Text(lightName)
                    .font(Theme.tape(.title3))
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
            }
        }
        .foregroundStyle(fg)
        .padding(.horizontal, 16)
        .frame(maxWidth: .infinity, minHeight: 52)
        .background(bg)
        .animation(.easeOut(duration: 0.2), value: indicator)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(word)\(lightName.map { ", \($0)" } ?? "")")
    }

    private var word: String {
        switch indicator {
        case .working: return balancing ? "Checking the balance" : "Looking"
        case .move: return "Move"
        case .good: return "Good, hold"
        case .cantTell: return "Can't tell"
        case .locked: return "Set"
        case .problem: return "Problem"
        case .paused: return "Paused"
        case .done: return "Done"
        }
    }

    private var icon: String {
        switch indicator {
        case .working: return "eye"
        case .move: return "arrow.up.and.down.and.arrow.left.and.right"
        case .good: return "checkmark.circle.fill"
        case .cantTell: return "eye.slash"
        case .locked: return "lock.fill"
        case .problem: return "exclamationmark.octagon.fill"
        case .paused: return "pause.fill"
        case .done: return "checkmark.seal.fill"
        }
    }

    private var bg: Color {
        switch indicator {
        case .working: return Theme.plotLine
        case .move: return Theme.move
        case .good, .locked, .done: return Theme.ok
        case .cantTell: return Theme.dimChalk
        case .problem: return Theme.fail
        case .paused: return Theme.chalk
        }
    }

    private var fg: Color { indicator == .working ? Theme.chalk : .black }
}

private struct GuidingPanel: View {
    let engine: GuideEngine
    @Environment(LiveGuideModel.self) private var live
    @ScaledMetric(relativeTo: .largeTitle) private var heroSize: CGFloat = 40
    @State private var typing = false
    @State private var typed = ""

    private let chips = ["I can't go higher", "No room on that side", "Too bright"]

    var body: some View {
        let st = engine.state
        VStack(alignment: .leading, spacing: 8) {
            Text(st.instruction)
                .font(.system(size: heroSize, weight: .heavy).width(.condensed))
                .foregroundStyle(Theme.chalk)
                .lineLimit(2)
                .minimumScaleFactor(0.55)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 10)
                .accessibilityAddTraits(.updatesFrequently)
            if let d = st.detail {
                Text(d).font(.callout).foregroundStyle(Theme.dimChalk).lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let m = st.measure { MeasuredLine(outcome: m) }
            if let p = st.problem {
                NoticeView(kind: .failure, text: p).lineLimit(3)
            } else if let issue = st.lightIssues.last {
                NoticeView(kind: .warning, text: issue).lineLimit(2)
            }
            if st.phase == .balance, !st.changes.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(st.changes.suffix(2)) { c in
                        Label(c.text, systemImage: "slider.horizontal.3")
                            .font(.headline.monospacedDigit())
                            .foregroundStyle(Theme.spike)
                            .lineLimit(1)
                            .minimumScaleFactor(0.7)
                    }
                }
            }
            Spacer(minLength: 4)
            feedbackRow(st)
            controls(st)
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 8)
        .alert("Tell the guide", isPresented: $typing) {
            TextField("What's in the way?", text: $typed)
            Button("Send") {
                engine.sendFeedback(typed)
                typed = ""
            }
            Button("Cancel", role: .cancel) { typed = "" }
        } message: {
            Text("Sent with the next check.")
        }
    }

    @ViewBuilder private func feedbackRow(_ st: GuideState) -> some View {
        if let fb = st.pendingFeedback {
            HStack {
                Text("Next check includes “\(fb)”").font(.footnote).foregroundStyle(Theme.chalk).lineLimit(1)
                Spacer()
                Button("Clear") { engine.sendFeedback("") }.font(.footnote.weight(.semibold)).frame(minHeight: 32)
            }
        }
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(chips, id: \.self) { c in
                    Button(c) { engine.sendFeedback(c) }.buttonStyle(ChipStyle(on: st.pendingFeedback == c))
                }
                Button("Type…") { typing = true }.buttonStyle(ChipStyle(on: false))
            }
        }
    }

    @ViewBuilder private func controls(_ st: GuideState) -> some View {
        HStack(spacing: 10) {
            Button {
                engine.back()
            } label: {
                Label("Back", systemImage: "chevron.backward")
            }
            .buttonStyle(OutlineButtonStyle())
            .disabled(st.phase == .position && (st.index ?? 0) == 0)
            Button {
                live.pauseOrResume()
            } label: {
                Label(st.paused ? "Resume" : "Pause", systemImage: st.paused ? "play.fill" : "pause.fill")
            }
            .buttonStyle(OutlineButtonStyle(tint: st.paused ? Theme.spike : Theme.chalk))
        }
        if st.phase == .position {
            Button {
                engine.next()
            } label: {
                Label("Looks good, next", systemImage: "checkmark")
                    .font(.title3.weight(.bold))
            }
            .buttonStyle(SpikeButtonStyle())
            .frame(minHeight: 60)
        }
    }
}

/// What the phone itself measured on the frame behind the current answer: the lit side as a number, so a
/// wrong-side "good" can be caught at a glance. Not a chart, one line.
struct MeasuredLine: View {
    var outcome: MeasureOutcome

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            switch outcome {
            case let .measured(m, _):
                let s = m.summary
                Label(s.text, systemImage: m.face ? "circle.lefthalf.filled" : "person.crop.circle.badge.questionmark")
                    .font(.subheadline.weight(.semibold).monospacedDigit())
                    .foregroundStyle(m.face ? Theme.chalk : Theme.dimChalk)
                    .lineLimit(2)
                    .minimumScaleFactor(0.8)
                if let w = s.clipWarning {
                    Label(w, systemImage: "exclamationmark.triangle.fill")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(Theme.spike)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
            case let .skipped(why):
                Label("Not measured this time: \(why)", systemImage: "circle.dashed")
                    .font(.footnote)
                    .foregroundStyle(Theme.dimChalk)
                    .lineLimit(1)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

struct ChipStyle: ButtonStyle {
    var on: Bool
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(on ? Color.black : Theme.chalk)
            .padding(.horizontal, 14)
            .frame(minHeight: 40)
            .background(Capsule().fill(on ? Theme.spike : Theme.plot))
            .overlay(Capsule().strokeBorder(Theme.plotLine, lineWidth: on ? 0 : 1))
            .opacity(configuration.isPressed ? 0.7 : 1)
    }
}

private struct FinishedPanel: View {
    let engine: GuideEngine
    @Environment(LiveGuideModel.self) private var live
    @Environment(LightStore.self) private var lights

    var body: some View {
        let st = engine.state
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    Text(st.instruction)
                        .font(Theme.tape(.largeTitle))
                        .foregroundStyle(Theme.chalk)
                        .padding(.top, 10)
                    if let d = st.detail { Text(d).font(.callout).foregroundStyle(Theme.dimChalk) }
                    ForEach(engine.finalSettings, id: \.lightId) { s in
                        HStack(spacing: 10) {
                            Rectangle().fill(Color.emitted(by: s)).frame(width: 8, height: 30)
                            Text(lights.light(s.lightId)?.label ?? "Light").font(.headline).foregroundStyle(Theme.chalk)
                            Spacer()
                            Text(s.summary).font(.subheadline.monospacedDigit()).foregroundStyle(Theme.chalk)
                        }
                    }
                    if !st.changes.isEmpty {
                        Text("Changes made").font(.subheadline.weight(.semibold)).foregroundStyle(Theme.dimChalk).padding(.top, 4)
                        ForEach(st.changes) { c in
                            Text(c.text)
                                .font(.subheadline.monospacedDigit())
                                .foregroundStyle(c.undone ? Theme.dimChalk : Theme.chalk)
                                .strikethrough(c.undone)
                        }
                    }
                    ForEach(st.lightIssues, id: \.self) { NoticeView(kind: .warning, text: $0) }
                    if let n = live.savedNote { NoticeView(kind: .success, text: n) }
                    if let n = live.saveProblem { NoticeView(kind: .failure, text: n) }
                    if let n = live.undoNote { NoticeView(kind: .failure, text: n) }
                }
                .padding(.horizontal, 16)
            }
            ActionBar {
                Button(live.isSaving ? "Saving…" : "Save these as the plan's settings") { Task { await live.saveFinalSettings() } }
                    .buttonStyle(SpikeButtonStyle())
                    .disabled(engine.finalSettings.isEmpty || live.savedNote != nil || live.isSaving)
                HStack(spacing: 10) {
                    Button("Undo last change") { Task { await live.undoLastChange() } }
                        .buttonStyle(OutlineButtonStyle())
                        .disabled(!st.changes.contains { !$0.undone })
                    Button("Done") { live.endGuide() }
                        .buttonStyle(OutlineButtonStyle())
                }
            }
        }
    }
}
