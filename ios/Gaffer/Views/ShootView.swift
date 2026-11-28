import GafferKit
import SwiftUI

/// Scout → Look → Plan → Live, with the next action pinned to the bottom (thumb reach).
struct ShootView: View {
    @Environment(ShootModel.self) private var shoot
    @State private var confirmNew = false

    var body: some View {
        @Bindable var shoot = shoot
        NavigationStack {
            VStack(spacing: 0) {
                StepBar(step: $shoot.step, enabled: enabledSteps)
                Group {
                    switch shoot.step {
                    case .scout: ScoutView()
                    case .look: LookView()
                    case .plan: PlanView()
                    case .live: LiveView()
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .background(Theme.duvetyne)
            .navigationTitle(shoot.step.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { DemoBadge() }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("New shoot") { confirmNew = true }
                        .disabled(shoot.scout.isEmpty && shoot.plan == nil)
                }
            }
            .confirmationDialog("Start a new shoot? Photos, plan and refinements are cleared; your lights stay.",
                                isPresented: $confirmNew, titleVisibility: .visible) {
                Button("Start new shoot", role: .destructive) { shoot.newShoot() }
            }
        }
    }

    private var enabledSteps: Set<ShootStep> {
        var s: Set<ShootStep> = [.scout, .look]
        if shoot.plan != nil { s.insert(.plan); s.insert(.live) }
        return s
    }
}

struct StepBar: View {
    @Binding var step: ShootStep
    var enabled: Set<ShootStep>

    var body: some View {
        HStack(spacing: 6) {
            ForEach(ShootStep.allCases) { s in
                let on = s == step
                let can = enabled.contains(s)
                Button {
                    step = s
                } label: {
                    VStack(spacing: 2) {
                        Text("\(s.rawValue + 1)")
                            .font(.caption.weight(.bold).monospacedDigit())
                        Text(s.title)
                            .font(Theme.tape(.subheadline))
                            .lineLimit(1)
                            .minimumScaleFactor(0.75)
                    }
                    .foregroundStyle(on ? Color.black : (can ? Theme.chalk : Theme.dimChalk.opacity(0.5)))
                    .frame(maxWidth: .infinity, minHeight: 48)
                    .background(RoundedRectangle(cornerRadius: 8).fill(on ? Theme.spike : Theme.plot))
                }
                .buttonStyle(.plain)
                .disabled(!can)
                .accessibilityLabel("Step \(s.rawValue + 1), \(s.title)")
                .accessibilityAddTraits(on ? .isSelected : [])
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Theme.duvetyne)
    }
}

/// Bottom action area used by every step.
struct ActionBar<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        VStack(spacing: 8) { content }
            .padding(.horizontal, 16)
            .padding(.top, 10)
            .padding(.bottom, 8)
            .background(Theme.duvetyne.shadow(.drop(color: .black.opacity(0.5), radius: 8, y: -2)))
    }
}

/// Full-width "working" strip with a cancel.
struct WorkingView: View {
    var text: String
    var cancel: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            ProgressView().tint(Theme.spike)
            Text(text).font(.callout).foregroundStyle(Theme.chalk)
            Spacer()
            Button("Cancel", action: cancel)
                .font(.headline)
                .frame(minWidth: 72, minHeight: 44)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: 10).fill(Theme.plot))
    }
}
