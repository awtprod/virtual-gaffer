import SwiftUI

@main
struct GafferApp: App {
    @State private var settings: AppSettings
    @State private var lights: LightStore
    @State private var shoot: ShootModel
    @State private var live: LiveGuideModel
    @State private var router = Router()

    init() {
        let s = AppSettings()
        let l = LightStore(demoMode: s.demoMode)
        let sh = ShootModel(settings: s, lights: l)
        _settings = State(initialValue: s)
        _lights = State(initialValue: l)
        _shoot = State(initialValue: sh)
        _live = State(initialValue: LiveGuideModel(settings: s, shoot: sh, lights: l))
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(settings)
                .environment(lights)
                .environment(shoot)
                .environment(live)
                .environment(router)
                .onOpenURL { url in
                    Task { await DemoTour.handle(url, settings: settings, shoot: shoot, lights: lights, live: live, router: router) }
                }
                .task {
                    // `-GafferTour <screen>` launch argument: same as gaffer://tour/<screen> (demo mode only).
                    let args = ProcessInfo.processInfo.arguments
                    if let i = args.firstIndex(of: "-GafferTour"), i + 1 < args.count, let url = URL(string: "gaffer://tour/\(args[i + 1])") {
                        await DemoTour.handle(url, settings: settings, shoot: shoot, lights: lights, live: live, router: router)
                    }
                }
                .preferredColorScheme(.dark)
                .tint(Theme.spike)
                .onChange(of: settings.demoMode) { _, on in lights.demoMode = on }
        }
    }
}

@MainActor
@Observable
final class Router {
    var tab: RootView.Tab = .shoot
    var lightsPath = NavigationPath()
    var settingsPath = NavigationPath()
    /// Demo tour: scroll the visible screen to this anchor id.
    var scrollTarget: String?
    /// Step 4's "Check a still instead" sheet (the old refine screen).
    var showStillCheck = false
}

/// ScrollView that honours `Router.scrollTarget` (demo tour).
struct TourScroll<Content: View>: View {
    @Environment(Router.self) private var router
    @ViewBuilder var content: Content

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView { content }
                .onAppear { scroll(proxy) }
                .onChange(of: router.scrollTarget) { _, _ in scroll(proxy) }
        }
    }

    private func scroll(_ proxy: ScrollViewProxy) {
        guard let t = router.scrollTarget else { return }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(400))
            proxy.scrollTo(t, anchor: .top)
        }
    }
}

enum LightsRoute: Hashable {
    case diagnostics(String?)
}

enum SettingsRoute: Hashable {
    case cameraLink
}

struct RootView: View {
    @Environment(Router.self) private var router

    enum Tab: Hashable { case shoot, lights, settings }

    init() {
        let appearance = UITabBarAppearance()
        appearance.configureWithOpaqueBackground()
        appearance.backgroundColor = UIColor(Theme.duvetyne)
        UITabBar.appearance().standardAppearance = appearance
        UITabBar.appearance().scrollEdgeAppearance = appearance
        let nav = UINavigationBarAppearance()
        nav.configureWithOpaqueBackground()
        nav.backgroundColor = UIColor(Theme.duvetyne)
        nav.shadowColor = .clear
        nav.titleTextAttributes = [.foregroundColor: UIColor(Theme.chalk)]
        nav.largeTitleTextAttributes = [.foregroundColor: UIColor(Theme.chalk)]
        UINavigationBar.appearance().standardAppearance = nav
        UINavigationBar.appearance().scrollEdgeAppearance = nav
    }

    var body: some View {
        @Bindable var router = router
        TabView(selection: $router.tab) {
            ShootView()
                .tabItem { Label("Shoot", systemImage: "camera.metering.spot") }
                .tag(Tab.shoot)
            LightsView()
                .tabItem { Label("Lights", systemImage: "lightbulb.2") }
                .tag(Tab.lights)
            SettingsView()
                .tabItem { Label("Settings", systemImage: "gearshape") }
                .tag(Tab.settings)
        }
    }
}

/// Small marker in the navigation bar while demo mode is on.
struct DemoBadge: View {
    @Environment(AppSettings.self) private var settings

    var body: some View {
        if settings.demoMode {
            Text("Demo")
                .font(.caption.weight(.bold))
                .foregroundStyle(.black)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Capsule().fill(Theme.spike))
                .fixedSize()
                .accessibilityLabel("Demo mode: simulated lights and sample plans")
        }
    }
}
