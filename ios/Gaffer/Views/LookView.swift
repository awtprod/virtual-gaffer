import GafferKit
import SwiftUI

struct LookView: View {
    @Environment(ShootModel.self) private var shoot
    @Environment(LightStore.self) private var lights
    @FocusState private var focused: Bool

    var body: some View {
        @Bindable var shoot = shoot
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Text("What should it look like?")
                        .font(Theme.tape(.title2))
                        .foregroundStyle(Theme.chalk)
                    TextField("Moody interview, warm key, teal background", text: $shoot.look, axis: .vertical)
                        .lineLimit(3...6)
                        .font(.title3)
                        .focused($focused)
                        .padding(14)
                        .background(RoundedRectangle(cornerRadius: 10).fill(Theme.plot))
                        .foregroundStyle(Theme.chalk)

                    Text("Anything the planner should know")
                        .font(.headline)
                        .foregroundStyle(Theme.chalk)
                        .padding(.top, 4)
                    TextField("Low ceiling, can't move the couch, window behind camera…", text: $shoot.notes, axis: .vertical)
                        .lineLimit(2...4)
                        .font(.body)
                        .focused($focused)
                        .padding(14)
                        .background(RoundedRectangle(cornerRadius: 10).fill(Theme.plot))
                        .foregroundStyle(Theme.chalk)

                    Text(lightsLine)
                        .font(.footnote)
                        .foregroundStyle(Theme.dimChalk)
                        .fixedSize(horizontal: false, vertical: true)

                    if case let .failed(why) = shoot.planPhase {
                        NoticeView(kind: .failure, text: why)
                    }
                    if shoot.uploadedScoutCount == 0 {
                        NoticeView(kind: .info, text: "No scout photos uploaded yet. Go back to Scout and add some first.")
                    }
                }
                .padding(16)
            }
            .scrollDismissesKeyboard(.interactively)
            ActionBar {
                if case let .working(text) = shoot.planPhase {
                    WorkingView(text: text) { shoot.cancelPlan() }
                } else {
                    Button("Plan this look") {
                        focused = false
                        shoot.makePlan(look: shoot.look)
                    }
                    .buttonStyle(SpikeButtonStyle())
                    .disabled(shoot.look.trimmingCharacters(in: .whitespaces).isEmpty || shoot.scout.isEmpty)

                    Button("Suggest looks for this location") {
                        focused = false
                        shoot.makePlan(look: nil)
                    }
                    .buttonStyle(OutlineButtonStyle())
                    .disabled(shoot.scout.isEmpty)
                }
            }
        }
    }

    private var lightsLine: String {
        let names = lights.activeLights.map(\.label)
        if names.isEmpty { return "No lights added — the plan will be advice only. Add lights on the Lights tab." }
        return "Planning with \(names.count) light\(names.count == 1 ? "" : "s"): \(names.joined(separator: ", "))."
    }
}
