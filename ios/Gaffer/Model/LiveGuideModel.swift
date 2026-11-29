import AVFoundation
import Foundation
import GafferKit
import Observation
import UIKit

/// LightStore as the guide sees it.
@MainActor
final class StoreGuideLights: GuideLightControl {
    let store: LightStore
    init(_ store: LightStore) { self.store = store }

    func isConnected(_ lightId: String) -> Bool { store.light(lightId) != nil && store.state(lightId) == .connected }
    func currentSetting(_ lightId: String) -> LightSetting? { store.current[lightId] }
    func apply(_ setting: LightSetting) async throws { try await store.apply(setting, to: setting.lightId) }
}

/// Step 4: the picture source, and the guide run (engine + voice + screen lifetime).
/// The loop itself lives in GafferKit's GuideEngine; this wires it to the app.
@MainActor
@Observable
final class LiveGuideModel {
    let settings: AppSettings
    let shoot: ShootModel
    let lights: LightStore

    var sourceKind: LiveSourceKind { didSet { if sourceKind != oldValue { UserDefaults.standard.set(sourceKind.rawValue, forKey: "gaffer.liveSource") } } }
    private(set) var source: LiveSource?
    private(set) var engine: GuideEngine?
    /// The full-screen guide is up.
    var isGuiding = false
    private(set) var startProblem: String?
    private(set) var savedNote: String?
    private(set) var saveProblem: String?
    /// Guide runs with a settings save in flight. Saves finish after the user can leave or start
    /// another guide, so each save only reports to the run it came from.
    private var savingRuns: Set<ObjectIdentifier> = []
    /// The current run's save is in flight.
    var isSaving: Bool { engine.map { savingRuns.contains(ObjectIdentifier($0)) } ?? false }
    private(set) var undoNote: String?
    @ObservationIgnored let voice = GuideVoiceController()
    @ObservationIgnored private var interruptionObserver: NSObjectProtocol?
    /// Demo tour hook: freeze the guide at a given moment for a screenshot.
    @ObservationIgnored var tourFreeze: ((GuideState) -> Bool)?
    /// Measures every guide frame on the phone (contract "Measured side").
    @ObservationIgnored let measurer = FrameMeasurer()
    /// "Set up the camera for me" (Blackmagic source). In demo mode a simulated camera answers.
    private(set) var cameraSetup: CameraStreamSetup
    @ObservationIgnored private(set) var simulatedCamera: SimulatedBlackmagicCamera?

    init(settings: AppSettings, shoot: ShootModel, lights: LightStore) {
        self.settings = settings
        self.shoot = shoot
        self.lights = lights
        let saved = UserDefaults.standard.string(forKey: "gaffer.liveSource").flatMap(LiveSourceKind.init(rawValue:))
        sourceKind = saved ?? (settings.demoMode ? .demo : .blackmagic)
        cameraSetup = CameraStreamSetup(http: URLSessionCameraHTTP())
        resetCameraSetup()
    }

    // MARK: Camera stream setup

    /// A fresh runner for the current mode (demo: simulated camera on 172.20.10.2).
    func resetCameraSetup(_ behaviour: SimulatedBlackmagicCamera.Behaviour? = nil, installed: Data? = nil) {
        cameraSetup.cancel()
        if settings.demoMode {
            let cam = SimulatedBlackmagicCamera(behaviour ?? .init(), installed: installed)
            simulatedCamera = cam
            cameraSetup = CameraStreamSetup(http: cam)
        } else {
            simulatedCamera = nil
            cameraSetup = CameraStreamSetup(http: URLSessionCameraHTTP())
            cameraSetup.receiving = { [weak self] in (self?.source as? RTMPLiveSource)?.status.isReceiving ?? false }
        }
    }

    var usesSimulatedCamera: Bool { simulatedCamera != nil }

    /// Demo mode was switched since the runner was made.
    func ensureCameraSetupMode() {
        if usesSimulatedCamera != settings.demoMode { resetCameraSetup() }
    }

    /// This phone's addresses (demo mode: the Personal Hotspot address, so the screens match a real tether).
    func hostAddresses() -> [HostAddress] {
        if usesSimulatedCamera { return [HostAddress(interface: "bridge100", address: "172.20.10.1", netmask: "255.255.255.240")] }
        return HostAddress.current()
    }

    /// The address the camera should stream to: the one on the camera's network.
    func phoneAddress() -> HostAddress? {
        StreamAddressPicker.pick(cameraHost: cameraSetup.host ?? (settings.cameraHost.isEmpty ? nil : settings.cameraHost),
                                 addresses: hostAddresses())
    }

    func streamPlatform() -> GafferStreamPlatform? {
        guard let a = phoneAddress() else { return nil }
        return GafferStreamPlatform(phoneAddress: a.address, port: settings.rtmpPort, streamKey: settings.streamKey)
    }

    /// Looks for the camera's REST API: the saved address first, then the hotspot range.
    func checkCamera() {
        let hosts = [cameraSetup.host, settings.cameraHost].compactMap { $0 }.filter { !$0.isEmpty } + BlackmagicCamera.hotspotRange
        cameraSetup.check(hosts: hosts, platform: streamPlatform())
    }

    func setUpCamera() {
        guard let host = cameraSetup.host, let p = streamPlatform() else { return }
        if !usesSimulatedCamera { settings.cameraHost = host }
        cameraSetup.run(host: host, platform: p)
    }

    var availableKinds: [LiveSourceKind] {
        settings.demoMode ? [.demo, .blackmagic, .phone] : [.blackmagic, .phone]
    }

    // MARK: Source

    /// Starts the chosen source (call when step 4 appears or the choice changes).
    func activateSource() async {
        if !availableKinds.contains(sourceKind) { sourceKind = availableKinds[0] }
        if let s = source, s.kind == sourceKind { await s.start(); return }
        source?.stop()
        let s: LiveSource
        switch sourceKind {
        case .blackmagic: s = RTMPLiveSource(port: settings.rtmpPort, streamKey: settings.streamKey)
        case .phone: s = PhoneCameraFrameSource(live: true)
        case .demo: s = DemoLiveSource(lights: lights, plan: { [weak shoot] in shoot?.plan })
        }
        source = s
        updateIdleTimer()
        await s.start()
    }

    /// The screen must stay on while step 4 holds a live picture: a lock backgrounds the app, which
    /// closes the stream receiver and makes the camera report "Interrupted".
    private func updateIdleTimer() {
        UIApplication.shared.isIdleTimerDisabled = isGuiding || source != nil
    }

    func choose(_ kind: LiveSourceKind) async {
        guard kind != sourceKind || source == nil else { return }
        if isGuiding { endGuide() }
        sourceKind = kind
        await activateSource()
    }

    /// Releases the camera/listener (leaving step 4, backgrounding, or before a still check).
    func deactivateSource() {
        source?.stop()
        source = nil
        updateIdleTimer()
    }

    // MARK: Guide

    /// Order shown before starting: plan lights in setup order with whether they'll be skipped.
    var order: [(placement: Placement, name: String, connected: Bool)] {
        guard let plan = shoot.plan else { return [] }
        return plan.placements.filter { $0.role != .unused }.map { p in
            (p, lights.light(p.lightId)?.label ?? "Missing light", lights.light(p.lightId) != nil && lights.state(p.lightId) == .connected)
        }
    }

    func startGuide() {
        startProblem = nil
        savedNote = nil
        saveProblem = nil
        undoNote = nil
        guard let plan = shoot.plan else {
            startProblem = "Make a plan first (step 3)."
            return
        }
        guard let source else {
            startProblem = "Pick where the picture comes from first."
            return
        }
        let call: GuideCall
        do {
            call = try shoot.guideCall()
        } catch {
            startProblem = error.localizedDescription
            return
        }
        var names: [String: String] = [:]
        for p in plan.placements { names[p.lightId] = lights.light(p.lightId)?.label }
        let e = GuideEngine(plan: plan, names: names, lights: StoreGuideLights(lights), frames: LiveSourceFrames(source),
                            voice: voice, call: call,
                            measure: { [measurer] frame, baseline in await measurer.measure(frame: frame, baseline: baseline) })
        e.freezeWhen = tourFreeze
        FrameMeasurer.warmUp()
        engine = e
        voice.activate()
        observeInterruptions()
        isGuiding = true
        updateIdleTimer()
        e.start()
    }

    /// Leaves the guide: request cancelled, speech stopped, lights left as they are.
    func endGuide() {
        engine?.stop()
        voice.deactivate()
        if let o = interruptionObserver { NotificationCenter.default.removeObserver(o) }
        interruptionObserver = nil
        isGuiding = false
        updateIdleTimer()
    }

    /// App going to the background: pause (the user resumes) and release audio.
    func appBackgrounded() {
        engine?.pause()
        voice.stop()
        source?.stop()
    }

    func appForegrounded() async {
        await source?.start()
    }

    func pauseOrResume() {
        guard let engine else { return }
        if engine.state.paused {
            voice.activate()
            engine.resume()
        } else {
            engine.pause()
        }
    }

    func saveFinalSettings() async {
        guard let run = engine else { return }
        let id = ObjectIdentifier(run)  // `run` stays alive until the defer, so the id cannot be reused meanwhile
        guard !savingRuns.contains(id) else { return }
        let finals = run.finalSettings
        savingRuns.insert(id)
        saveProblem = nil
        defer { savingRuns.remove(id) }
        do {
            try await shoot.adoptSettings(finals)
            guard engine === run else { return }  // a newer guide is up; this note belongs to the old one
            savedNote = "Saved \(finals.count) light\(finals.count == 1 ? "" : "s") as the plan's settings. “Send to lights” in step 3 and the next check now use these."
        } catch {
            guard engine === run else { return }
            saveProblem = "Not saved: \(error.localizedDescription)"
        }
    }

    func undoLastChange() async {
        guard let engine else { return }
        undoNote = await engine.undoLastChange()
    }

    private func observeInterruptions() {
        guard interruptionObserver == nil else { return }
        interruptionObserver = NotificationCenter.default.addObserver(forName: AVAudioSession.interruptionNotification, object: nil,
                                                                      queue: .main) { [weak self] note in
            let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            guard raw == AVAudioSession.InterruptionType.began.rawValue else { return }
            Task { @MainActor in
                // A call or Siri: stop talking and wait for the user.
                self?.engine?.pause()
                self?.voice.stop()
            }
        }
    }
}
