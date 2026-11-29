import Foundation
import GafferKit
import SwiftUI

/// `gaffer://tour/<screen>` — drives the real demo flow (demo backend, simulated lights) to a screen.
/// Used to exercise and screenshot every screen without taps. Ignored unless demo mode is on.
/// Screens: scout, look, plan, sent, live, live-camera, guide, guide-locked, guide-balance, guide-done,
/// refine, applied (the still check), lights, light, diagnostics, settings, cameralink, reset.
/// `guide*` run the real live guide on the demo backend, demo picture and simulated lights, and freeze it
/// at the named moment; `live-camera` shows the Blackmagic stream setup (the RTMP receiver really listens);
/// `live-camera-setup` runs "Set up the camera for me" against the simulated camera, `live-camera-manual`
/// shows the on-camera steps (no camera answers), `live-camera-stale` a camera holding an old address.
@MainActor
enum DemoTour {
    static func handle(_ url: URL, settings: AppSettings, shoot: ShootModel, lights: LightStore, live: LiveGuideModel,
                       router: Router) async {
        guard url.scheme == "gaffer", url.host == "tour" else { return }
        guard settings.demoMode else { return }
        let parts = Array(url.pathComponents.dropFirst())
        let screen = parts.first ?? "scout"
        router.scrollTarget = nil
        router.lightsPath = NavigationPath()
        router.settingsPath = NavigationPath()
        if live.isGuiding { live.endGuide() }
        router.showStillCheck = false

        func ensureScout() async {
            if shoot.scout.isEmpty {
                for i in 1...3 {
                    if let data = DemoFrameSource.render(round: i).jpegData(compressionQuality: 0.8),
                       let item = try? ScoutMedia.photo(data: data, source: nil) {
                        shoot.addScout(item)
                    }
                }
            }
            while shoot.uploadsInFlight { try? await Task.sleep(for: .milliseconds(100)) }
        }
        func ensurePlan() async {
            await ensureScout()
            if shoot.plan == nil {
                shoot.look = "Moody interview, warm key, teal background"
                shoot.makePlan(look: shoot.look)
                await shoot.planTask?.value
            }
        }

        switch screen {
        case "reset":
            shoot.newShoot()
            router.tab = .shoot
        case "scout":
            router.tab = .shoot
            await ensureScout()
            shoot.step = .scout
        case "look":
            router.tab = .shoot
            await ensureScout()
            if shoot.look.isEmpty { shoot.look = "Moody interview, warm key, teal background" }
            shoot.step = .look
        case "plan", "sent":
            router.tab = .shoot
            await ensurePlan()
            shoot.step = .plan
            if screen == "sent" { await shoot.sendPlanToLights() }
        case "live", "live-camera":
            router.tab = .shoot
            await ensurePlan()
            if shoot.sendResults.isEmpty { await shoot.sendPlanToLights() }
            shoot.step = .live
            await live.choose(screen == "live-camera" ? .blackmagic : .demo)
        case "live-camera-setup", "live-camera-manual", "live-camera-stale":
            router.tab = .shoot
            await ensurePlan()
            if shoot.sendResults.isEmpty { await shoot.sendPlanToLights() }
            shoot.step = .live
            await live.choose(.blackmagic)
            try? await Task.sleep(for: .milliseconds(300))
            var behaviour = SimulatedBlackmagicCamera.Behaviour()
            var installed: Data?
            switch screen {
            case "live-camera-manual": behaviour.hosts = []
            case "live-camera-stale":
                installed = Data(GafferStreamPlatform(phoneAddress: "172.20.10.3", port: settings.rtmpPort, streamKey: settings.streamKey).xml().utf8)
            default: break
            }
            live.resetCameraSetup(behaviour, installed: installed)
            live.checkCamera()
            while live.cameraSetup.isBusy { try? await Task.sleep(for: .milliseconds(100)) }
            if screen == "live-camera-setup" {
                live.setUpCamera()
                while live.cameraSetup.isBusy { try? await Task.sleep(for: .milliseconds(100)) }
            }
            if parts.count < 2 {
                try? await Task.sleep(for: .milliseconds(300))
                router.scrollTarget = screen == "live-camera-manual" ? "camera-manual" : "camera-setup"
            }
        case "guide", "guide-locked", "guide-balance", "guide-done", "guide-camera":
            router.tab = .shoot
            await ensurePlan()
            if shoot.sendResults.isEmpty { await shoot.sendPlanToLights() }
            shoot.step = .live
            await live.choose(screen == "guide-camera" ? .blackmagic : .demo)
            switch screen {
            case "guide", "guide-camera":
                // A tick that carries a measurement (the first one may be skipped while Vision loads).
                live.tourFreeze = { $0.indicator == .move && $0.index == 0 && (screen == "guide-camera" || $0.measure?.measure != nil) }
            case "guide-locked": live.tourFreeze = { $0.indicator == .locked }
            case "guide-balance": live.tourFreeze = { $0.phase == .balance && !$0.changes.isEmpty && $0.indicator == .move }
            default: live.tourFreeze = nil
            }
            try? await Task.sleep(for: .milliseconds(500))
            live.startGuide()
        case "refine", "applied":
            router.tab = .shoot
            await ensurePlan()
            if shoot.sendResults.isEmpty { await shoot.sendPlanToLights() }
            shoot.step = .live
            try? await Task.sleep(for: .milliseconds(300))
            live.deactivateSource()
            router.showStillCheck = true
            if shoot.rounds.isEmpty {
                let img = DemoFrameSource.render(round: 1)
                if let data = img.jpegData(compressionQuality: 0.8) {
                    shoot.refine(frame: data, preview: img, source: nil, capturedAt: Date(), feedback: "Too hot on the forehead",
                                 camera: nil, cameraReadAt: nil)
                    await shoot.refineTask?.value
                }
            }
            if screen == "applied", let r = shoot.rounds.first { await shoot.applyRound(r.id) }
        case "lights":
            router.tab = .lights
        case "light":
            router.tab = .lights
            if let first = lights.activeLights.first { router.lightsPath.append(first.id) }
        case "diagnostics":
            await ensurePlan()
            await shoot.sendPlanToLights()
            router.tab = .lights
            router.lightsPath.append(LightsRoute.diagnostics(nil))
        case "settings":
            router.tab = .settings
        case "cameralink":
            router.tab = .settings
            router.settingsPath.append(SettingsRoute.cameraLink)
        default:
            break
        }
        if parts.count > 1 {
            try? await Task.sleep(for: .milliseconds(300))
            router.scrollTarget = parts[1]
        }
    }
}
