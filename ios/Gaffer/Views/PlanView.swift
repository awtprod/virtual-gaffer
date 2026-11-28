import GafferKit
import SwiftUI

struct PlanView: View {
    @Environment(ShootModel.self) private var shoot
    @Environment(LightStore.self) private var lights

    var body: some View {
        if let plan = shoot.plan {
            content(plan)
        } else {
            VStack(spacing: 16) {
                Text("No plan yet. Describe the look, or ask for suggestions.")
                    .font(.body)
                    .foregroundStyle(Theme.dimChalk)
                    .multilineTextAlignment(.center)
                Button("Go to Look") { shoot.step = .look }
                    .buttonStyle(SpikeButtonStyle())
            }
            .padding(24)
        }
    }

    private func content(_ plan: Plan) -> some View {
        VStack(spacing: 0) {
            TourScroll {
                VStack(alignment: .leading, spacing: 14) {
                    Text(plan.lookTitle)
                        .font(Theme.tape(.title))
                        .foregroundStyle(Theme.chalk)
                        .fixedSize(horizontal: false, vertical: true)
                    FloorSketch(fixtures: fixtures(plan)).id("sketch")
                    Text(plan.summary)
                        .font(.body)
                        .foregroundStyle(Theme.chalk.opacity(0.9))
                        .fixedSize(horizontal: false, vertical: true)
                    let unmapped = plan.placements.filter { $0.map == nil && $0.role != .unused }
                    if !unmapped.isEmpty {
                        Text("Not on the sketch: " + unmapped.map { label($0.lightId) }.joined(separator: ", "))
                            .font(.footnote)
                            .foregroundStyle(Theme.dimChalk)
                    }

                    if case let .failed(why) = shoot.planPhase { NoticeView(kind: .failure, text: why) }

                    ForEach(plan.placements, id: \.lightId) { p in
                        LightCard(placement: p, light: lights.light(p.lightId), state: shoot.sendResults[p.lightId])
                            .id(p.lightId == plan.placements.first?.lightId ? "cards" : p.lightId)
                    }
                    if plan.placements.isEmpty {
                        NoticeView(kind: .info, text: "Advice only — no lights were in the plan. Add your lights on the Lights tab and plan again.")
                    }

                    if !plan.warnings.isEmpty {
                        SectionTitle(text: "Watch out for")
                        ForEach(plan.warnings, id: \.self) { NoticeView(kind: .warning, text: $0) }
                    }

                    if !plan.steps.isEmpty {
                        SectionTitle(text: "Setup order").id("steps")
                        ForEach(Array(plan.steps.enumerated()), id: \.offset) { i, step in
                            HStack(alignment: .firstTextBaseline, spacing: 12) {
                                Text("\(i + 1)")
                                    .font(Theme.tape(.headline).monospacedDigit())
                                    .foregroundStyle(.black)
                                    .frame(width: 28, height: 28)
                                    .background(Circle().fill(Theme.spike))
                                Text(step)
                                    .font(.body)
                                    .foregroundStyle(Theme.chalk)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }

                    if let camera = plan.camera, !camera.isEmpty || plan.cameraNote != nil {
                        SectionTitle(text: "Camera")
                        CameraAdvice(camera: camera, note: plan.cameraNote)
                    } else if let note = plan.cameraNote {
                        SectionTitle(text: "Camera")
                        CameraAdvice(camera: CameraSettings(), note: note)
                    }

                    if !plan.alternatives.isEmpty {
                        SectionTitle(text: "Other looks for this location").id("alternatives")
                        ForEach(plan.alternatives, id: \.self) { alt in
                            Button {
                                shoot.pickAlternative(alt)
                            } label: {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(alt.title).font(.headline).foregroundStyle(Theme.spike)
                                    Text(alt.description).font(.subheadline).foregroundStyle(Theme.chalk)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                                .frame(maxWidth: .infinity, minHeight: Theme.minTap, alignment: .leading)
                                .padding(12)
                                .background(RoundedRectangle(cornerRadius: 10).strokeBorder(Theme.plotLine, lineWidth: 1.5))
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .disabled(shoot.planPhase != .idle && !isFailed)
                            .accessibilityHint("Plans this look instead")
                        }
                    }
                }
                .padding(16)
            }
            ActionBar {
                if case let .working(text) = shoot.planPhase {
                    WorkingView(text: text) { shoot.cancelPlan() }
                } else if shoot.isSending {
                    WorkingView(text: "Sending to lights…") {}
                        .disabled(true)
                } else {
                    let used = plan.placements.filter { $0.role != .unused }.map(\.lightId)
                    let sentAll = !shoot.sendResults.isEmpty && used.allSatisfy { shoot.sendResults[$0] == .sent }
                    if sentAll {
                        Button("Next: live guide") { shoot.step = .live }
                            .buttonStyle(SpikeButtonStyle())
                    } else {
                        Button(shoot.sendResults.isEmpty ? "Send to lights" : "Send again") {
                            Task { await shoot.sendPlanToLights() }
                        }
                        .buttonStyle(SpikeButtonStyle())
                        .disabled(plan.placements.isEmpty)
                    }
                }
            }
        }
    }

    private var isFailed: Bool {
        if case .failed = shoot.planPhase { return true }
        return false
    }

    private func label(_ id: String) -> String { lights.light(id)?.label ?? "Unknown light" }

    private func fixtures(_ plan: Plan) -> [FloorSketch.Fixture] {
        plan.placements.compactMap { p in
            guard let m = p.map, p.role != .unused else { return nil }
            return FloorSketch.Fixture(id: p.lightId, label: label(p.lightId), role: p.role, map: m, setting: p.setting)
        }
    }
}

struct LightCard: View {
    var placement: Placement
    var light: ManagedLight?
    var state: SendState?

    var body: some View {
        HStack(spacing: 0) {
            Rectangle()
                .fill(Color.emitted(by: placement.setting))
                .frame(width: 10)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .center) {
                    TapeLabel(text: light?.label ?? "Unknown light")
                    Spacer(minLength: 8)
                    Text(placement.role.label)
                        .font(Theme.tape(.title3))
                        .foregroundStyle(placement.role == .unused ? Theme.dimChalk : Theme.spike)
                }
                Text(placement.position)
                    .font(.body)
                    .foregroundStyle(Theme.chalk)
                    .fixedSize(horizontal: false, vertical: true)
                if let m = placement.modifier, !m.isEmpty {
                    Label(m, systemImage: "square.dashed.inset.filled")
                        .font(.subheadline)
                        .foregroundStyle(Theme.chalk.opacity(0.85))
                }
                HStack {
                    Text(placement.setting.summary)
                        .font(.headline.monospacedDigit())
                        .foregroundStyle(Theme.chalk)
                    Spacer()
                    stateView
                }
                if let light {
                    if let blocker = light.blocker { NoticeView(kind: .warning, text: blocker) }
                } else {
                    NoticeView(kind: .warning, text: "This light isn't in your list any more. Plan again.")
                }
                if case let .failed(why) = state {
                    NoticeView(kind: .failure, text: why)
                }
            }
            .padding(12)
        }
        .background(Theme.plot)
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private var stateView: some View {
        switch state {
        case .none: EmptyView()
        case .sending: ProgressView().tint(Theme.spike)
        case .sent: Label("Set", systemImage: "checkmark.circle.fill").foregroundStyle(Theme.ok).font(.subheadline.weight(.semibold))
        case .failed: Label("Failed", systemImage: "xmark.octagon.fill").foregroundStyle(Theme.fail).font(.subheadline.weight(.semibold))
        }
    }
}

struct CameraAdvice: View {
    var camera: CameraSettings
    var note: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(camera.lines, id: \.0) { k, v in
                HStack {
                    Text(k).foregroundStyle(Theme.dimChalk)
                    Spacer()
                    Text(v).font(.body.monospacedDigit().weight(.semibold)).foregroundStyle(Theme.chalk)
                }
                .font(.body)
            }
            if let note {
                Text(note).font(.subheadline).foregroundStyle(Theme.chalk.opacity(0.9))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 10).fill(Theme.plot))
    }
}
