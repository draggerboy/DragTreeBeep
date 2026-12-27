import SwiftUI
import UIKit
import AVFoundation
import MWDATCore
import MWDATCamera
import MWDATInputs

@main
struct DragTreeBeepApp: App {
    init() { try? Wearables.configure() }
    var body: some Scene {
        WindowGroup {
            ContentView().onOpenURL { url in
                guard URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.contains(where: { $0.name == "metaWearablesAction" }) == true else { return }
                                Task { _ = try? await Wearables.shared.handleUrl(url) }
            }
        }
    }
}

@MainActor
final class Model: ObservableObject {
    @Published var status = "Not registered"
    @Published var intervalMs: Double = UserDefaults.standard.double(forKey: "intervalMs") == 0 ? 500 : UserDefaults.standard.double(forKey: "intervalMs") {
        didSet { UserDefaults.standard.set(intervalMs, forKey: "intervalMs") }
    }
        @Published var delayMs: Double = UserDefaults.standard.object(forKey: "delayMs") == nil ? 1000 : UserDefaults.standard.double(forKey: "delayMs") {
        didSet { UserDefaults.standard.set(delayMs, forKey: "delayMs") }
    }
    private var session: DeviceSession?
    private var deviceSelector: AutoDeviceSelector?
    private var tokens: [Any] = []
    private var pending: DispatchWorkItem?
    private let audio = AVAudioEngine()
    private let player = AVAudioPlayerNode()

    init() {
        tokens.append(Task { for await s in Wearables.shared.registrationStateStream() { status = "\(s)" } })
        setupAudio()
    }

    func register() { Task { do { try await Wearables.shared.startRegistration() } catch { status = "Register error: \(error)" } } }

    func start() {
        Task { do {
            status = "Connecting..."
            let w = Wearables.shared
            if try await w.checkPermissionStatus(.camera) != .granted {
                guard try await w.requestPermission(.camera) == .granted else { status = "Camera permission denied"; return }
            }
            let selector = AutoDeviceSelector(wearables: w); deviceSelector = selector
            status = "Finding glasses..."
            let deadline = Date().addingTimeInterval(15)
            while selector.activeDevice == nil && Date() < deadline { try await Task.sleep(for: .milliseconds(50)) }
            guard selector.activeDevice != nil else { status = "Glasses not found"; return }
            let s = try w.createSession(deviceSelector: selector)
            let states = s.stateStream()
            try s.start()
            for await st in states { if st == .started { break } }
            session = s
            status = "Connected - press photo button on first yellow"
            do {
                if let inputs = try s.addInputs(configuration: InputsConfiguration(consumeBack: false)) {
                    tokens.append(inputs.errorPublisher.listen { e in Task { @MainActor in self.status = "Inputs error: \(e)" } })
                    let events = inputs.events
                    tokens.append(Task { for await event in events {
                                                switch event {
                        case .capture(_, _, _), .button(_, _, _), .select, .nav(_, _, _):
                            self.press()
                        default:
                            break
                        }
                    } })
                } else { status = "Inputs unavailable" }
            } catch { status = "Inputs unavailable: \(error)" }
        } catch { status = "Start error: \(error)" } }
    }

    func stop() { pending?.cancel(); pending = nil; session = nil; tokens = []; status = "Stopped" }

    func press() {
        if pending != nil {
            pending?.cancel(); pending = nil; status = "Cancelled - ready"; return
        }
                let delay = delayMs / 1000
        status = "Counting..."
        let work = DispatchWorkItem { [weak self] in
            Task { @MainActor in self?.pending = nil; self?.status = "BEEP - ready"; self?.beep() }
        }
        pending = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    func setupAudio() {
        try? AVAudioSession.sharedInstance().setCategory(.playback, options: [.mixWithOthers])
        try? AVAudioSession.sharedInstance().setActive(true)
        audio.attach(player); audio.connect(player, to: audio.mainMixerNode, format: nil); try? audio.start()
    }

    func beep() {
        let sr = 44100.0, n = Int(sr * 0.20)
        guard let buf = AVAudioPCMBuffer(pcmFormat: audio.mainMixerNode.outputFormat(forBus: 0), frameCapacity: AVAudioFrameCount(n)) else { return }
        buf.frameLength = AVAudioFrameCount(n)
        for c in 0..<Int(buf.format.channelCount) { if let d = buf.floatChannelData?[c] { for i in 0..<n { d[i] = Float(sin(2 * Double.pi * 1500 * Double(i) / sr)) * 0.75 } } }
        if !audio.isRunning { try? audio.start() }
        player.scheduleBuffer(buf, at: nil, options: .interrupts); player.play()
    }
}

struct ContentView: View {
    @StateObject var m = Model()
    var body: some View {
        VStack(spacing: 16) {
            Text("Drag Tree Beep").font(.title2.bold())
            Text(m.status).font(.headline).multilineTextAlignment(.center)
            HStack {
                Button("Register") { m.register() }
                Button("Start") { m.start() }
                Button("Stop") { m.stop() }
                Button("Beep") { m.beep() }
            }.buttonStyle(.bordered)
            Text("Press the photo button on the glasses when you see the first yellow. Press again to cancel.").font(.footnote).multilineTextAlignment(.center)
            HStack { Text("Interval"); Slider(value: $m.intervalMs, in: 300...700, step: 10); Text("\(Int(m.intervalMs)) ms").frame(width: 70) }
            HStack { Text("Delay"); Slider(value: $m.delayMs, in: 0...2000, step: 10); Text("\(Int(m.delayMs)) ms").frame(width: 70) }
            HStack {
                                Button("Delay -10") { m.delayMs = max(0, m.delayMs - 10) }
                Button("Delay +10") { m.delayMs = min(2000, m.delayMs + 10) }
            }.buttonStyle(.bordered)
            Button("TEST TIMER") { m.press() }
                .font(.title3.bold()).buttonStyle(.borderedProminent).tint(.green)
        }.padding()
    }
}
