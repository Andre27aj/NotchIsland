import AppKit
import SwiftUI
import IOKit.ps
import CoreAudio
import ServiceManagement
import UniformTypeIdentifiers

// MARK: - Lancement au démarrage

enum LoginItem {
    static var enabled: Bool { SMAppService.mainApp.status == .enabled }

    static func set(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            NSLog("NotchIsland login item: \(error)")
        }
    }

    static func setupOnFirstLaunch() {
        let key = "didSetupLoginItem"
        guard !UserDefaults.standard.bool(forKey: key) else { return }
        set(true)
        UserDefaults.standard.set(true, forKey: key)
    }
}

// MARK: - Lecteurs (Spotify / Musique)

enum Player: String {
    case spotify = "Spotify"
    case music = "Music"

    var bundleID: String {
        switch self {
        case .spotify: return "com.spotify.client"
        case .music: return "com.apple.Music"
        }
    }

    /// Notification envoyée par l'appli à chaque changement → pas besoin de sonder en boucle
    var notification: String {
        switch self {
        case .spotify: return "com.spotify.client.PlaybackStateChanged"
        case .music: return "com.apple.Music.playerInfo"
        }
    }

    var color: Color {
        switch self {
        case .spotify: return Color(red: 0.12, green: 0.84, blue: 0.38)
        case .music: return Color(red: 0.98, green: 0.24, blue: 0.40)
        }
    }

    var isRunning: Bool {
        !NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).isEmpty
    }
}

struct Track: Equatable {
    var title: String
    var artist: String
    var artworkURL: URL?
    var isPlaying: Bool
    var player: Player
    var duration: Double
    var position: Double
    var fetchedAt: Date

    /// Position calculée localement → aucune requête par seconde
    func currentPosition(at now: Date) -> Double {
        guard duration > 0 else { return 0 }
        let p = isPlaying ? position + now.timeIntervalSince(fetchedAt) : position
        return min(max(p, 0), duration)
    }
}

enum Media {
    @discardableResult
    static func run(_ source: String) -> String? {
        var err: NSDictionary?
        guard let script = NSAppleScript(source: source) else { return nil }
        let out = script.executeAndReturnError(&err)
        return err == nil ? out.stringValue : nil
    }

    static func current() -> Track? {
        var paused: Track?
        for p in [Player.spotify, .music] where p.isRunning {
            guard let t = fetch(p) else { continue }
            if t.isPlaying { return t }
            if paused == nil { paused = t }
        }
        return paused
    }

    private static func num(_ s: String) -> Double {
        Double(s.replacingOccurrences(of: ",", with: ".")) ?? 0
    }

    private static func fetch(_ p: Player) -> Track? {
        let art = p == .spotify ? "(artwork url of current track)" : "\"\""
        let src = """
        tell application "\(p.rawValue)"
            if player state is stopped then return ""
            return (name of current track) & "||" & (artist of current track) & "||" & \(art) & "||" & (player state as string) & "||" & ((duration of current track) as string) & "||" & ((player position) as string)
        end tell
        """
        guard let s = run(src), !s.isEmpty else { return nil }
        let parts = s.components(separatedBy: "||")
        guard parts.count == 6 else { return nil }
        var duration = num(parts[4])
        if p == .spotify { duration /= 1000 }   // Spotify donne des ms
        return Track(title: parts[0], artist: parts[1],
                     artworkURL: URL(string: parts[2]),
                     isPlaying: parts[3] == "playing", player: p,
                     duration: duration, position: num(parts[5]), fetchedAt: Date())
    }

    /// Pochette de Musique (l'appli ne donne pas d'URL, on récupère les octets de l'image)
    static func musicArtworkImage() -> NSImage? {
        var err: NSDictionary?
        guard let s = NSAppleScript(source: "tell application \"Music\" to get data of artwork 1 of current track") else { return nil }
        let d = s.executeAndReturnError(&err)
        guard err == nil else { return nil }
        return NSImage(data: d.data)
    }

    static func command(_ cmd: String, _ p: Player) {
        run("tell application \"\(p.rawValue)\" to \(cmd)")
    }

    static func seek(_ p: Player, to seconds: Double) {
        command("set player position to \(String(format: "%.2f", seconds))", p)
    }
}

func formatTime(_ s: Double) -> String {
    let t = max(0, Int(s.rounded()))
    return String(format: "%d:%02d", t / 60, t % 60)
}

// MARK: - Couleur dominante de la pochette

func dominantColor(_ img: NSImage) -> NSColor? {
    guard let cg = img.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
    let w = 24, h = 24
    var px = [UInt8](repeating: 0, count: w * h * 4)
    let drawn = px.withUnsafeMutableBytes { (buf: UnsafeMutableRawBufferPointer) -> Bool in
        guard let ctx = CGContext(data: buf.baseAddress, width: w, height: h, bitsPerComponent: 8,
                                  bytesPerRow: w * 4, space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        return true
    }
    guard drawn else { return nil }

    // On regroupe les pixels colorés par teinte et on garde le groupe le plus "présent"
    var rs = [Double](repeating: 0, count: 12), gs = rs, bs = rs, ws = rs
    for i in stride(from: 0, to: px.count, by: 4) {
        let r = Double(px[i]) / 255, g = Double(px[i + 1]) / 255, b = Double(px[i + 2]) / 255
        let c = NSColor(srgbRed: r, green: g, blue: b, alpha: 1)
        var hue: CGFloat = 0, sat: CGFloat = 0, bri: CGFloat = 0, a: CGFloat = 0
        c.getHue(&hue, saturation: &sat, brightness: &bri, alpha: &a)
        guard sat > 0.2, bri > 0.2 else { continue }
        let k = min(Int(hue * 12), 11)
        let weight = Double(sat * bri)
        rs[k] += r * weight; gs[k] += g * weight; bs[k] += b * weight; ws[k] += weight
    }
    guard let best = ws.indices.max(by: { ws[$0] < ws[$1] }), ws[best] > 0.5 else { return nil }
    let avg = NSColor(srgbRed: rs[best] / ws[best], green: gs[best] / ws[best], blue: bs[best] / ws[best], alpha: 1)
    var hue: CGFloat = 0, sat: CGFloat = 0, bri: CGFloat = 0, a: CGFloat = 0
    avg.getHue(&hue, saturation: &sat, brightness: &bri, alpha: &a)
    // Plus vif et lumineux pour bien ressortir sur le noir
    return NSColor(hue: hue, saturation: max(sat, 0.6), brightness: max(bri, 0.9), alpha: 1)
}

// MARK: - AirPods / casque Bluetooth

struct AirPodsInfo: Equatable {
    var name: String
    var left: Int? = nil
    var right: Int? = nil
    var caseLevel: Int? = nil
    var main: Int? = nil

    var symbol: String {
        if name.localizedCaseInsensitiveContains("max") { return "airpodsmax" }
        if name.localizedCaseInsensitiveContains("pro") { return "airpodspro" }
        if name.localizedCaseInsensitiveContains("airpods") { return "airpods" }
        return "headphones"
    }
}

enum Bluetooth {
    /// Nom de la sortie audio si c'est un appareil Bluetooth
    static func outputName() -> String? {
        guard let dev = defaultOutputDevice() else { return nil }
        var transport: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyTransportType,
                                              mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyData(dev, &addr, 0, nil, &size, &transport) == noErr,
              transport == kAudioDeviceTransportTypeBluetooth || transport == kAudioDeviceTransportTypeBluetoothLE
        else { return nil }

        addr.mSelector = kAudioObjectPropertyName
        var name: Unmanaged<CFString>?
        size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(dev, &addr, 0, nil, &size, &name) == noErr, let n = name else { return nil }
        return n.takeRetainedValue() as String
    }

    /// Batteries via system_profiler (appelé seulement à la connexion, jamais en boucle)
    static func batteries(for name: String) -> AirPodsInfo? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/sbin/system_profiler")
        p.arguments = ["SPBluetoothDataType", "-json"]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()

        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let sections = root["SPBluetoothDataType"] as? [[String: Any]] else { return nil }

        func pct(_ v: Any?) -> Int? {
            guard let s = v as? String else { return nil }
            return Int(s.replacingOccurrences(of: "%", with: "").trimmingCharacters(in: .whitespaces))
        }

        var fallback: AirPodsInfo?
        for section in sections {
            guard let connected = section["device_connected"] as? [[String: Any]] else { continue }
            for entry in connected {
                for (devName, value) in entry {
                    guard let props = value as? [String: Any] else { continue }
                    let info = AirPodsInfo(name: devName,
                                           left: pct(props["device_batteryLevelLeft"]),
                                           right: pct(props["device_batteryLevelRight"]),
                                           caseLevel: pct(props["device_batteryLevelCase"]),
                                           main: pct(props["device_batteryLevelMain"]))
                    guard info.left != nil || info.right != nil || info.main != nil else { continue }
                    if devName == name { return info }
                    if fallback == nil { fallback = info }
                }
            }
        }
        return fallback
    }
}

// MARK: - Notifications (lues via l'Accessibilité sur le Centre de notifications)

struct NotifInfo: Equatable {
    var app: String
    var title: String
    var body: String
    var icon: NSImage?
}

func axValue(_ el: AXUIElement, _ attr: String) -> CFTypeRef? {
    var v: CFTypeRef?
    return AXUIElementCopyAttributeValue(el, attr as CFString, &v) == .success ? v : nil
}
func axString(_ el: AXUIElement, _ attr: String) -> String? { axValue(el, attr) as? String }
func axChildren(_ el: AXUIElement, _ attr: String = kAXChildrenAttribute) -> [AXUIElement] {
    (axValue(el, attr) as? [AXUIElement]) ?? []
}

final class NotificationWatcher {
    var onNotification: ((NotifInfo) -> Void)?
    private var observer: AXObserver?
    private var pid: pid_t = 0
    private var seen: [String: Date] = [:]
    private var pending: DispatchWorkItem?
    private var retryTimer: Timer?

    typealias RawBanner = (desc: String, texts: [String])

    func start() {
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        if AXIsProcessTrustedWithOptions(opts) {
            attach()
        } else {
            // On attend que tu coches NotchIsland dans Réglages > Confidentialité > Accessibilité
            retryTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] t in
                if AXIsProcessTrusted() {
                    t.invalidate()
                    self?.attach()
                }
            }
        }
    }

    func reattach() {
        if let obs = observer {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), .defaultMode)
        }
        observer = nil
        if AXIsProcessTrusted() { attach() }
    }

    private func attach() {
        guard observer == nil,
              let nc = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.notificationcenterui").first
        else { return }
        pid = nc.processIdentifier

        var obs: AXObserver?
        let cb: AXObserverCallback = { _, _, _, refcon in
            guard let refcon else { return }
            Unmanaged<NotificationWatcher>.fromOpaque(refcon).takeUnretainedValue().scheduleScan()
        }
        guard AXObserverCreate(pid, cb, &obs) == .success, let obs else { return }
        let appEl = AXUIElementCreateApplication(pid)
        let ref = Unmanaged.passUnretained(self).toOpaque()
        for n in [kAXWindowCreatedNotification, kAXCreatedNotification, kAXLayoutChangedNotification] {
            AXObserverAddNotification(obs, appEl, n as CFString, ref)
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), .defaultMode)
        observer = obs
        scan(report: false)   // ce qui est déjà affiché ne compte pas
    }

    private func scheduleScan() {
        pending?.cancel()
        let w = DispatchWorkItem { [weak self] in self?.scan(report: true) }
        pending = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: w)
    }

    private func scan(report: Bool) {
        let app = AXUIElementCreateApplication(pid)
        let windows = axChildren(app, kAXWindowsAttribute)
        var banners: [RawBanner] = []
        for w in windows { collectBanners(w, depth: 0, into: &banners) }
        if banners.isEmpty {
            for w in windows {
                var texts: [String] = []
                collectTexts(w, depth: 0, into: &texts)
                if !texts.isEmpty { banners.append((desc: "", texts: texts)) }
            }
        }

        let now = Date()
        let fresh = banners.filter { seen[key($0)] == nil }
        for b in banners { seen[key(b)] = now }
        if seen.count > 400 { seen = seen.filter { now.timeIntervalSince($0.value) < 3600 } }

        // Plus de 2 "nouvelles" d'un coup = tu as ouvert le Centre de notifs → on ignore
        guard report, !fresh.isEmpty, fresh.count <= 2, let b = fresh.first else { return }
        onNotification?(parse(b))
    }

    private func key(_ b: RawBanner) -> String { b.desc + "|" + b.texts.joined(separator: "|") }

    private func collectBanners(_ el: AXUIElement, depth: Int, into out: inout [RawBanner]) {
        guard depth < 10 else { return }
        let sub = axString(el, kAXSubroleAttribute) ?? ""
        if sub.hasPrefix("AXNotificationCenter"), sub.contains("Banner") || sub.contains("Alert") {
            var texts: [String] = []
            collectTexts(el, depth: 0, into: &texts)
            if !texts.isEmpty { out.append((desc: axString(el, kAXDescriptionAttribute) ?? "", texts: texts)) }
            return
        }
        for c in axChildren(el) { collectBanners(c, depth: depth + 1, into: &out) }
    }

    private func collectTexts(_ el: AXUIElement, depth: Int, into out: inout [String]) {
        guard depth < 12, out.count < 8 else { return }
        if axString(el, kAXRoleAttribute) == kAXStaticTextRole,
           let v = axString(el, kAXValueAttribute)?.trimmingCharacters(in: .whitespacesAndNewlines), !v.isEmpty {
            out.append(v)
        }
        for c in axChildren(el) { collectTexts(c, depth: depth + 1, into: &out) }
    }

    private func parse(_ b: RawBanner) -> NotifInfo {
        var texts = b.texts
        var app = b.desc.components(separatedBy: ", ").first ?? ""
        if app.isEmpty, texts.count >= 3 {
            app = texts.removeFirst()
        } else if !app.isEmpty, texts.first == app, texts.count > 1 {
            texts.removeFirst()
        }
        let title = texts.first ?? app
        let body = texts.dropFirst().joined(separator: " ")
        let icon = NSWorkspace.shared.runningApplications.first { $0.localizedName == app }?.icon
        return NotifInfo(app: app, title: title, body: body, icon: icon)
    }
}

// MARK: - Batterie

struct Battery: Equatable {
    var level: Int
    var charging: Bool
}

func readBattery() -> Battery? {
    guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
          let list = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] else { return nil }
    for ps in list {
        guard let d = IOPSGetPowerSourceDescription(info, ps)?.takeUnretainedValue() as? [String: Any],
              let cur = d[kIOPSCurrentCapacityKey] as? Int,
              let max = d[kIOPSMaxCapacityKey] as? Int, max > 0 else { continue }
        let onAC = (d[kIOPSPowerSourceStateKey] as? String) == kIOPSACPowerValue
        return Battery(level: cur * 100 / max, charging: onAC)
    }
    return nil
}

// MARK: - Audio système

func defaultOutputDevice() -> AudioDeviceID? {
    var dev = AudioDeviceID(0)
    var size = UInt32(MemoryLayout<AudioDeviceID>.size)
    var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                          mScope: kAudioObjectPropertyScopeGlobal,
                                          mElement: kAudioObjectPropertyElementMain)
    guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &dev) == noErr,
          dev != 0 else { return nil }
    return dev
}

/// Une appli a ouvert la sortie audio (même si elle joue du silence)
func isOutputRunning() -> Bool {
    guard let dev = defaultOutputDevice() else { return false }
    var running: UInt32 = 0
    var size = UInt32(MemoryLayout<UInt32>.size)
    var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDeviceIsRunningSomewhere,
                                          mScope: kAudioObjectPropertyScopeGlobal,
                                          mElement: kAudioObjectPropertyElementMain)
    guard AudioObjectGetPropertyData(dev, &addr, 0, nil, &size, &running) == noErr else { return false }
    return running != 0
}

func deviceUID(_ dev: AudioDeviceID) -> String? {
    var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDeviceUID,
                                          mScope: kAudioObjectPropertyScopeGlobal,
                                          mElement: kAudioObjectPropertyElementMain)
    var uid: Unmanaged<CFString>?
    var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    guard AudioObjectGetPropertyData(dev, &addr, 0, nil, &size, &uid) == noErr, let u = uid else { return nil }
    return u.takeRetainedValue() as String
}

/// Écoute le VRAI son qui sort du Mac (tap Core Audio, macOS 14.2+)
@available(macOS 14.2, *)
final class SystemAudioTap {
    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?
    private let queue = DispatchQueue(label: "notchisland.tap", qos: .userInitiated)
    var onLevel: ((Float) -> Void)?

    var running: Bool { procID != nil }

    func start() -> Bool {
        guard !running else { return true }
        let desc = CATapDescription(stereoGlobalTapButExcludeProcesses: [])
        desc.isPrivate = true
        desc.muteBehavior = .unmuted
        guard AudioHardwareCreateProcessTap(desc, &tapID) == noErr else { stop(); return false }
        guard let out = defaultOutputDevice(), let outUID = deviceUID(out) else { stop(); return false }

        let dict: [String: Any] = [
            kAudioAggregateDeviceNameKey: "NotchIsland Tap",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceMainSubDeviceKey: outUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: outUID]],
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapDriftCompensationKey: true,
                                               kAudioSubTapUIDKey: desc.uuid.uuidString]],
        ]
        guard AudioHardwareCreateAggregateDevice(dict as CFDictionary, &aggID) == noErr else { stop(); return false }

        var pid: AudioDeviceIOProcID?
        let err = AudioDeviceCreateIOProcIDWithBlock(&pid, aggID, queue) { [weak self] _, inData, _, _, _ in
            self?.process(inData)
        }
        guard err == noErr, let pid else { stop(); return false }
        procID = pid
        guard AudioDeviceStart(aggID, pid) == noErr else { stop(); return false }
        return true
    }

    func stop() {
        if let p = procID {
            AudioDeviceStop(aggID, p)
            AudioDeviceDestroyIOProcID(aggID, p)
            procID = nil
        }
        if aggID != AudioObjectID(kAudioObjectUnknown) {
            AudioHardwareDestroyAggregateDevice(aggID)
            aggID = AudioObjectID(kAudioObjectUnknown)
        }
        if tapID != AudioObjectID(kAudioObjectUnknown) {
            AudioHardwareDestroyProcessTap(tapID)
            tapID = AudioObjectID(kAudioObjectUnknown)
        }
    }

    private func process(_ inData: UnsafePointer<AudioBufferList>) {
        let abl = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inData))
        var sum: Float = 0
        var n = 0
        for buf in abl {
            guard let d = buf.mData else { continue }
            let count = Int(buf.mDataByteSize) / MemoryLayout<Float>.size
            let p = d.assumingMemoryBound(to: Float.self)
            var i = 0
            while i < count {          // 1 échantillon sur 4 : largement suffisant, 4× moins de calcul
                let v = p[i]
                sum += v * v
                n += 1
                i += 4
            }
        }
        guard n > 0 else { return }
        onLevel?((sum / Float(n)).squareRoot())
    }
}

/// Décide s'il y a VRAIMENT du son. Le tap ne tourne que quand une appli
/// utilise la sortie audio, et se coupe tout seul après quelques secondes de silence.
final class AudioMonitor {
    var onActiveChange: ((Bool) -> Void)?
    private(set) var active = false
    var rawLevel: Float = 0              // écrit par le thread audio

    private var tap: AnyObject?
    private var silentSince: Date?
    private var cooldownUntil = Date.distantPast
    private var backoff: TimeInterval = 2

    /// 0…1, échelle en dB
    var normalizedLevel: Float {
        let r = rawLevel
        guard r > 0.0001 else { return 0 }
        let db = 20 * log10(r)
        return min(max((db + 50) / 42, 0), 1)
    }

    func tick() {
        guard #available(macOS 14.2, *) else { return }
        let t: SystemAudioTap
        if let existing = tap as? SystemAudioTap {
            t = existing
        } else {
            t = SystemAudioTap()
            t.onLevel = { [weak self] v in
                guard let self else { return }
                // attaque rapide, relâche douce
                self.rawLevel = v > self.rawLevel ? v : self.rawLevel * 0.9 + v * 0.1
            }
            tap = t
        }

        let now = Date()
        if !t.running {
            guard now >= cooldownUntil, isOutputRunning() else { return }
            if t.start() { silentSince = nil } else { cooldownUntil = now.addingTimeInterval(30) }
            return
        }

        if rawLevel > 0.002 {
            silentSince = nil
            backoff = 2
            setActive(true)
        } else {
            let since = silentSince ?? now
            silentSince = since
            let silentFor = now.timeIntervalSince(since)
            if silentFor > 1.2 { setActive(false) }
            if silentFor > 3 {
                // silence : on coupe le tap pour économiser, on revérifie plus tard
                t.stop()
                rawLevel = 0
                cooldownUntil = now.addingTimeInterval(backoff)
                backoff = min(backoff * 2, 8)
            }
        }
    }

    func shutdown() {
        if #available(macOS 14.2, *) { (tap as? SystemAudioTap)?.stop() }
    }

    private func setActive(_ a: Bool) {
        guard a != active else { return }
        active = a
        onActiveChange?(a)
    }
}

// MARK: - Modèle

enum Banner: Equatable {
    case airpods(AirPodsInfo)
    case notification(NotifInfo)
    case lowBattery(Int)
}

final class NotchModel: ObservableObject {
    @Published var banner: Banner?
    @Published var artwork: NSImage?
    @Published var accent: Color = Player.spotify.color
    private var artKey = ""
    private var bannerWork: DispatchWorkItem?

    func showBanner(_ b: Banner, duration: TimeInterval = 4) {
        guard !expanded else { return }
        banner = b
        bannerWork?.cancel()
        let w = DispatchWorkItem { [weak self] in self?.banner = nil }
        bannerWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + duration, execute: w)
    }

    private func updateArtwork(_ t: Track?) {
        guard let t else {
            artKey = ""
            artwork = nil
            return
        }
        let key = "\(t.player.rawValue)|\(t.title)|\(t.artist)|\(t.artworkURL?.absoluteString ?? "")"
        guard key != artKey else { return }
        artKey = key
        let fallback = t.player.color
        let apply: (NSImage?) -> Void = { [weak self] img in
            let c = img.flatMap(dominantColor)          // calcul hors du thread principal
            DispatchQueue.main.async {
                guard let self, self.artKey == key else { return }
                self.artwork = img
                self.accent = c.map { Color(nsColor: $0) } ?? fallback
            }
        }
        if t.player == .music {
            let img = Media.musicArtworkImage()
            DispatchQueue.global(qos: .utility).async { apply(img) }
        } else if let url = t.artworkURL {
            URLSession.shared.dataTask(with: url) { data, _, _ in
                apply(data.flatMap { NSImage(data: $0) })
            }.resume()
        } else {
            apply(nil)
        }
    }

    @Published var expanded = false
    @Published var track: Track?
    @Published var battery: Battery?
    @Published var notch = CGSize(width: 185, height: 32)
    @Published var audioActive = false
    @Published var launchAtLogin = LoginItem.enabled
    @Published var shelf: [URL] = []
    @Published var dropTargeted = false
    @Published var externalDrag = false
    @Published var chargingFlash = false

    let wing: CGFloat = 40
    let audio = AudioMonitor()

    init() {
        audio.onActiveChange = { [weak self] a in self?.audioActive = a }
    }

    var isActive: Bool { audioActive || track?.isPlaying == true }
    var showWings: Bool { chargingFlash || isActive || !shelf.isEmpty }
    var showShelf: Bool { !shelf.isEmpty || dropTargeted || externalDrag }

    var collapsedSize: CGSize {
        showWings ? CGSize(width: notch.width + wing * 2, height: notch.height) : notch
    }

    private var expandedWidth: CGFloat { max(notch.width + 280, 480) }
    private var baseHeight: CGFloat { notch.height + 124 }

    var expandedSize: CGSize { CGSize(width: expandedWidth, height: baseHeight + (showShelf ? 70 : 0)) }
    var maxExpandedSize: CGSize { CGSize(width: expandedWidth, height: baseHeight + 70) }
    var bannerSize: CGSize { CGSize(width: expandedWidth - 40, height: notch.height + 66) }

    var size: CGSize {
        if expanded { return expandedSize }
        if banner != nil { return bannerSize }
        return collapsedSize
    }

    func refreshMedia() {
        let t = Media.current()
        if t != track { track = t }
        updateArtwork(t)
    }

    private var lastLowAlert = 101   // dernier seuil d'alerte affiché

    func refreshBattery() {
        let b = readBattery()
        if let b, let old = battery, b.charging, !old.charging { flashCharging() }
        if let b { checkLowBattery(b) }
        if b != battery { battery = b }
    }

    /// Alerte à 20 % puis à 10 %, une seule fois par seuil (réarmée quand tu branches)
    private func checkLowBattery(_ b: Battery) {
        if b.charging { lastLowAlert = 101; return }
        for threshold in [10, 20] where b.level <= threshold && lastLowAlert > threshold {
            lastLowAlert = threshold
            showBanner(.lowBattery(b.level), duration: 5)
            NSHapticFeedbackManager.defaultPerformer.perform(.levelChange, performanceTime: .now)
            return
        }
    }

    private func flashCharging() {
        chargingFlash = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in self?.chargingFlash = false }
    }

    func toggleLaunchAtLogin() {
        LoginItem.set(!launchAtLogin)
        launchAtLogin = LoginItem.enabled
    }

    func loadDrop(_ providers: [NSItemProvider]) {
        for p in providers {
            _ = p.loadObject(ofClass: URL.self) { [weak self] url, _ in
                guard let url else { return }
                DispatchQueue.main.async {
                    guard let self, !self.shelf.contains(url) else { return }
                    self.shelf.append(url)
                }
            }
        }
    }

    func airDropShelf() {
        NSSharingService(named: .sendViaAirDrop)?.perform(withItems: shelf)
    }
}

// MARK: - Vues

let notchSpring = Animation.spring(response: 0.38, dampingFraction: 0.78)

struct NotchShape: Shape {
    var radius: CGFloat
    var animatableData: CGFloat {
        get { radius }
        set { radius = newValue }
    }

    func path(in rect: CGRect) -> Path {
        let r = min(radius, rect.height / 2, rect.width / 2)
        var p = Path()
        p.move(to: CGPoint(x: rect.minX, y: rect.minY))
        p.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
        p.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - r))
        p.addQuadCurve(to: CGPoint(x: rect.maxX - r, y: rect.maxY), control: CGPoint(x: rect.maxX, y: rect.maxY))
        p.addLine(to: CGPoint(x: rect.minX + r, y: rect.maxY))
        p.addQuadCurve(to: CGPoint(x: rect.minX, y: rect.maxY - r), control: CGPoint(x: rect.minX, y: rect.maxY))
        p.closeSubpath()
        return p
    }
}

struct Artwork: View {
    let image: NSImage?
    let size: CGFloat

    var body: some View {
        Group {
            if let image {
                Image(nsImage: image).resizable().aspectRatio(contentMode: .fill)
            } else {
                placeholder
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: size * 0.22, style: .continuous))
    }

    private var placeholder: some View {
        ZStack {
            LinearGradient(colors: [.pink, .purple], startPoint: .topLeading, endPoint: .bottomTrailing)
            Image(systemName: "music.note").font(.system(size: size * 0.45)).foregroundStyle(.white)
        }
    }
}

/// Onde façon iPhone. Suit le vrai niveau sonore quand il est dispo.
struct Equalizer: View {
    let audio: AudioMonitor
    var playing: Bool
    var color: Color

    private static let speeds: [Double] = [5.1, 7.3, 6.2, 8.4, 5.7]
    private static let phases: [Double] = [0, 1.3, 2.6, 0.7, 2.0]

    var body: some View {
        // 30 i/s seulement, et en pause complète quand rien ne joue
        TimelineView(.animation(minimumInterval: 1.0 / 30, paused: !playing)) { ctx in
            let t = ctx.date.timeIntervalSinceReferenceDate
            let lvl = audio.active ? Double(audio.normalizedLevel) : 0.7
            HStack(alignment: .center, spacing: 2.5) {
                ForEach(0..<5, id: \.self) { i in
                    Capsule()
                        .fill(color)
                        .frame(width: 3, height: Self.height(i, t, lvl, playing))
                }
            }
            .frame(height: 16)
        }
    }

    private static func height(_ i: Int, _ t: Double, _ lvl: Double, _ playing: Bool) -> CGFloat {
        guard playing else { return 3 }
        let a = sin(t * speeds[i] + phases[i])
        let b = sin(t * speeds[(i + 2) % 5] * 0.6 + phases[i] * 2)
        let wave = 0.45 + 0.55 * (a * 0.6 + b * 0.4 + 1) / 2
        let center = 1 - abs(Double(i) - 2) * 0.15
        return CGFloat(3 + 13 * lvl * wave * center)
    }
}

struct NotchView: View {
    @ObservedObject var model: NotchModel

    var body: some View {
        VStack(spacing: 0) {
            ZStack(alignment: .top) {
                NotchShape(radius: model.expanded ? 28 : 12).fill(Color.black)
                if model.expanded {
                    ExpandedView(model: model).transition(.opacity)
                } else if let b = model.banner {
                    BannerView(banner: b, notchHeight: model.notch.height).transition(.opacity)
                } else {
                    CollapsedView(model: model).transition(.opacity)
                }
            }
            .frame(width: model.size.width, height: model.size.height)
            .clipped()
            .onDrop(of: [UTType.fileURL], isTargeted: $model.dropTargeted) { providers in
                model.loadDrop(providers)
                return true
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .animation(notchSpring, value: model.expanded)
        .animation(notchSpring, value: model.showWings)
        .animation(notchSpring, value: model.showShelf)
        .animation(notchSpring, value: model.banner)
    }
}

// Bannières temporaires (AirPods, notifications)
struct BannerView: View {
    let banner: Banner
    let notchHeight: CGFloat

    var body: some View {
        VStack(spacing: 0) {
            Color.clear.frame(height: notchHeight)
            Group {
                switch banner {
                case .airpods(let a): AirPodsCard(info: a)
                case .notification(let n): NotifCard(info: n)
                case .lowBattery(let level): LowBatteryCard(level: level)
                }
            }
            .padding(.horizontal, 18)
            .frame(maxHeight: .infinity)
        }
    }
}

struct AirPodsCard: View {
    let info: AirPodsInfo
    @State private var pop = false

    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: info.symbol)
                .font(.system(size: 30))
                .foregroundStyle(.white)
                .scaleEffect(pop ? 1 : 0.5)
                .opacity(pop ? 1 : 0)
            VStack(alignment: .leading, spacing: 2) {
                Text(info.name).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                Text("Connectés").font(.system(size: 11)).foregroundStyle(.gray)
            }
            .foregroundStyle(.white)
            Spacer(minLength: 0)
            if let l = info.left { BatteryRing(value: l, label: "G") }
            if let r = info.right { BatteryRing(value: r, label: "D") }
            if let c = info.caseLevel { BatteryRing(value: c, label: "Boîtier") }
            if info.left == nil, info.right == nil, let m = info.main { BatteryRing(value: m, label: "") }
        }
        .onAppear { withAnimation(.spring(response: 0.45, dampingFraction: 0.6)) { pop = true } }
    }
}

struct LowBatteryCard: View {
    let level: Int
    @State private var pulse = false

    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: level <= 10 ? "battery.0" : "battery.25")
                .font(.system(size: 30, weight: .medium))
                .foregroundStyle(.red)
                .opacity(pulse ? 0.45 : 1)
            VStack(alignment: .leading, spacing: 2) {
                Text("Batterie faible").font(.system(size: 13, weight: .semibold)).foregroundStyle(.white)
                Text("Branche ton chargeur").font(.system(size: 11)).foregroundStyle(.gray)
            }
            Spacer(minLength: 0)
            Text("\(level) %")
                .font(.system(size: 20, weight: .bold, design: .rounded))
                .foregroundStyle(.red)
                .monospacedDigit()
        }
        .onAppear {
            withAnimation(.easeInOut(duration: 0.7).repeatForever(autoreverses: true)) { pulse = true }
        }
    }
}

struct BatteryRing: View {
    let value: Int
    let label: String
    @State private var shown = false

    var body: some View {
        VStack(spacing: 3) {
            ZStack {
                Circle().stroke(Color.white.opacity(0.15), lineWidth: 4)
                Circle()
                    .trim(from: 0, to: shown ? CGFloat(value) / 100 : 0)
                    .stroke(value <= 20 ? Color.red : Color.green, style: StrokeStyle(lineWidth: 4, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                Text("\(value)").font(.system(size: 10, weight: .bold)).foregroundStyle(.white)
            }
            .frame(width: 32, height: 32)
            if !label.isEmpty {
                Text(label).font(.system(size: 9)).foregroundStyle(.gray)
            }
        }
        .onAppear { withAnimation(.easeOut(duration: 0.8).delay(0.15)) { shown = true } }
    }
}

struct NotifCard: View {
    let info: NotifInfo

    var body: some View {
        HStack(spacing: 12) {
            Group {
                if let icon = info.icon {
                    Image(nsImage: icon).resizable()
                } else {
                    Image(systemName: "bell.badge.fill").resizable().scaledToFit().foregroundStyle(.white)
                }
            }
            .frame(width: 34, height: 34)
            VStack(alignment: .leading, spacing: 2) {
                Text(info.title).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                if !info.body.isEmpty {
                    Text(info.body).font(.system(size: 12)).foregroundStyle(.white.opacity(0.75)).lineLimit(2)
                }
            }
            .foregroundStyle(.white)
            Spacer(minLength: 0)
            if !info.app.isEmpty {
                Text(info.app).font(.system(size: 10)).foregroundStyle(.gray).lineLimit(1)
            }
        }
    }
}

// Notch replié : petites ailes
struct CollapsedView: View {
    @ObservedObject var model: NotchModel

    var body: some View {
        HStack {
            left
            Spacer()
            right
        }
        .padding(.horizontal, 10)
        .frame(height: model.notch.height)
        .opacity(model.showWings ? 1 : 0)
    }

    @ViewBuilder private var left: some View {
        if model.chargingFlash {
            Image(systemName: "bolt.fill")
                .font(.system(size: 13, weight: .bold))
                .foregroundStyle(.green)
                .frame(width: 20, height: 20)
        } else if model.isActive {
            if let t = model.track, t.isPlaying {
                Artwork(image: model.artwork, size: 20)
            } else {
                Image(systemName: "speaker.wave.2.fill")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 20, height: 20)
            }
        } else if !model.shelf.isEmpty {
            Image(systemName: "tray.full.fill")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 20, height: 20)
        }
    }

    @ViewBuilder private var right: some View {
        if model.chargingFlash, let b = model.battery {
            Text("\(b.level)%")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.green)
        } else if model.isActive {
            Equalizer(audio: model.audio, playing: true,
                      color: model.track?.isPlaying == true ? model.accent : .white)
        } else if !model.shelf.isEmpty {
            Text("\(model.shelf.count)")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.white)
        }
    }
}

// Notch ouvert
struct ExpandedView: View {
    @ObservedObject var model: NotchModel

    var body: some View {
        VStack(spacing: 8) {
            HeaderRow(model: model)
            if let t = model.track {
                MediaRow(model: model, track: t)
            } else {
                EmptyMedia(model: model)
            }
            if model.showShelf {
                ShelfRow(model: model).transition(.opacity)
            }
            Spacer(minLength: 0)
        }
        .contextMenu {
            Button(model.launchAtLogin ? "✓ Lancer au démarrage" : "Lancer au démarrage") {
                model.toggleLaunchAtLogin()
            }
            Divider()
            Button("Quitter NotchIsland") { NSApp.terminate(nil) }
        }
    }
}

struct HeaderRow: View {
    @ObservedObject var model: NotchModel

    var body: some View {
        HStack {
            TimelineView(.periodic(from: .now, by: 1)) { ctx in
                Text(ctx.date, format: .dateTime.weekday(.abbreviated).day().month(.abbreviated).hour().minute())
            }
            Spacer()
            if let b = model.battery {
                HStack(spacing: 4) {
                    Text("\(b.level)%")
                    Image(systemName: b.charging ? "battery.100.bolt" : batteryIcon(b.level))
                        .foregroundStyle(b.level <= 20 && !b.charging ? .red : .green)
                }
            }
        }
        .font(.system(size: 12, weight: .medium))
        .foregroundStyle(.white.opacity(0.85))
        .padding(.horizontal, 20)
        .frame(height: model.notch.height)
    }

    private func batteryIcon(_ l: Int) -> String {
        switch l {
        case 88...: return "battery.100"
        case 63..<88: return "battery.75"
        case 38..<63: return "battery.50"
        case 13..<38: return "battery.25"
        default: return "battery.0"
        }
    }
}

struct MediaRow: View {
    @ObservedObject var model: NotchModel
    let track: Track

    var body: some View {
        VStack(spacing: 6) {
            HStack(spacing: 14) {
                Artwork(image: model.artwork, size: 58)
                    .shadow(color: model.accent.opacity(0.45), radius: 10)
                    .onTapGesture { openApp(track.player.bundleID) }
                VStack(alignment: .leading, spacing: 3) {
                    Text(track.title).font(.system(size: 14, weight: .semibold)).lineLimit(1)
                    Text(track.artist).font(.system(size: 12)).foregroundStyle(.gray).lineLimit(1)
                }
                .foregroundStyle(.white)
                Spacer(minLength: 8)
                Equalizer(audio: model.audio, playing: track.isPlaying, color: model.accent)
                HStack(spacing: 14) {
                    control("backward.fill") { Media.command("previous track", track.player) }
                    control(track.isPlaying ? "pause.fill" : "play.fill", size: 22) {
                        Media.command("playpause", track.player)
                    }
                    control("forward.fill") { Media.command("next track", track.player) }
                }
            }
            ProgressBar(track: track, color: model.accent) { refreshSoon() }
        }
        .padding(.horizontal, 20)
    }

    private func control(_ icon: String, size: CGFloat = 16, action: @escaping () -> Void) -> some View {
        Button {
            action()
            refreshSoon()
        } label: {
            Image(systemName: icon)
                .font(.system(size: size))
                .foregroundStyle(.white)
                .frame(width: 28, height: 28)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func refreshSoon() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { model.refreshMedia() }
    }
}

struct ProgressBar: View {
    let track: Track
    let color: Color
    let onSeek: () -> Void
    @State private var dragFraction: Double?

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { ctx in
            let pos = track.currentPosition(at: ctx.date)
            let frac = dragFraction ?? (track.duration > 0 ? pos / track.duration : 0)
            HStack(spacing: 8) {
                Text(formatTime(dragFraction.map { $0 * track.duration } ?? pos))
                    .monospacedDigit()
                    .frame(width: 34, alignment: .trailing)
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.white.opacity(0.18))
                        Capsule().fill(color).frame(width: geo.size.width * CGFloat(frac))
                    }
                    .frame(height: dragFraction == nil ? 4 : 6)
                    .frame(maxHeight: .infinity)
                    .contentShape(Rectangle())
                    .gesture(
                        DragGesture(minimumDistance: 0)
                            .onChanged { v in
                                dragFraction = Double(min(max(v.location.x / geo.size.width, 0), 1))
                            }
                            .onEnded { v in
                                let f = Double(min(max(v.location.x / geo.size.width, 0), 1))
                                Media.seek(track.player, to: f * track.duration)
                                dragFraction = nil
                                onSeek()
                            }
                    )
                }
                .frame(height: 12)
                Text(formatTime(track.duration))
                    .monospacedDigit()
                    .frame(width: 34, alignment: .leading)
            }
            .font(.system(size: 10, weight: .medium))
            .foregroundStyle(.gray)
        }
    }
}

struct EmptyMedia: View {
    @ObservedObject var model: NotchModel

    var body: some View {
        HStack(spacing: 10) {
            if model.audioActive {
                Image(systemName: "speaker.wave.2.fill")
                Text("Son en cours")
                Equalizer(audio: model.audio, playing: true, color: .white)
            } else {
                Image(systemName: "music.note.list")
                Text("Rien en lecture")
            }
        }
        .font(.system(size: 13, weight: .medium))
        .foregroundStyle(model.audioActive ? .white : .gray)
        .frame(maxWidth: .infinity)
        .frame(height: 82)
    }
}

// Étagère : glisse des fichiers sur le notch, ressors-les où tu veux
struct ShelfRow: View {
    @ObservedObject var model: NotchModel

    var body: some View {
        HStack(spacing: 10) {
            if model.shelf.isEmpty {
                HStack(spacing: 8) {
                    Image(systemName: "tray.and.arrow.down.fill")
                    Text("Dépose tes fichiers ici")
                }
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(model.dropTargeted ? Color.green : Color.gray)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(
                    RoundedRectangle(cornerRadius: 12)
                        .strokeBorder(style: StrokeStyle(lineWidth: 1.5, dash: [5]))
                        .foregroundStyle(model.dropTargeted ? Color.green : Color.gray.opacity(0.5))
                )
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(model.shelf, id: \.self) { url in
                            ShelfItem(url: url, model: model)
                        }
                    }
                }
                VStack(spacing: 4) {
                    smallButton("square.and.arrow.up", help: "AirDrop") { model.airDropShelf() }
                    smallButton("xmark", help: "Vider") { model.shelf.removeAll() }
                }
            }
        }
        .padding(.horizontal, 20)
        .frame(height: 60)
    }

    private func smallButton(_ icon: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 26, height: 26)
                .background(Circle().fill(Color.white.opacity(0.12)))
        }
        .buttonStyle(.plain)
        .help(help)
    }
}

struct ShelfItem: View {
    let url: URL
    @ObservedObject var model: NotchModel

    var body: some View {
        VStack(spacing: 2) {
            Image(nsImage: NSWorkspace.shared.icon(forFile: url.path))
                .resizable()
                .frame(width: 34, height: 34)
            Text(url.lastPathComponent)
                .font(.system(size: 9))
                .foregroundStyle(.white.opacity(0.8))
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(width: 58)
        }
        .onDrag { NSItemProvider(contentsOf: url) ?? NSItemProvider() }
        .onTapGesture(count: 2) { NSWorkspace.shared.open(url) }
        .contextMenu {
            Button("Ouvrir") { NSWorkspace.shared.open(url) }
            Button("Afficher dans le Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
            Button("Retirer") { model.shelf.removeAll { $0 == url } }
        }
    }
}

func openApp(_ bundleID: String) {
    if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
        NSWorkspace.shared.openApplication(at: url, configuration: .init())
    }
}

// MARK: - Fenêtre & app

final class NotchPanel: NSPanel {
    override var canBecomeKey: Bool { true }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    let model = NotchModel()
    var panel: NotchPanel!
    var screen: NSScreen!
    var monitors: [Any] = []
    var timers: [Timer] = []
    let notifs = NotificationWatcher()
    var lastBTName: String?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Une seule instance
        let me = NSRunningApplication.current
        if NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "")
            .contains(where: { $0.processIdentifier != me.processIdentifier }) {
            NSApp.terminate(nil)
            return
        }

        LoginItem.setupOnFirstLaunch()
        model.launchAtLogin = LoginItem.enabled

        panel = NotchPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                           backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.mainMenuWindow)) + 3)
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        panel.ignoresMouseEvents = true
        panel.acceptsMouseMovedEvents = true
        panel.contentView = NSHostingView(rootView: NotchView(model: model))

        layout()   // affiche le panneau seulement s'il y a un écran à encoche

        NotificationCenter.default.addObserver(self, selector: #selector(layout),
                                               name: NSApplication.didChangeScreenParametersNotification, object: nil)

        // Souris : uniquement sur événement, aucun sondage
        let mask: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDragged, .leftMouseUp]
        if let g = NSEvent.addGlobalMonitorForEvents(matching: mask, handler: { [weak self] e in
            self?.handleMouse(e, external: true)
        }) { monitors.append(g) }
        if let l = NSEvent.addLocalMonitorForEvents(matching: mask, handler: { [weak self] e in
            self?.handleMouse(e, external: false)
            return e
        }) { monitors.append(l) }

        // Lecteurs : notifications push → zéro AppleScript en boucle
        let dnc = DistributedNotificationCenter.default()
        for p in [Player.spotify, .music] {
            dnc.addObserver(self, selector: #selector(playerChanged(_:)), name: Notification.Name(p.notification), object: nil)
        }
        let ws = NSWorkspace.shared.notificationCenter
        ws.addObserver(self, selector: #selector(playerChanged(_:)), name: NSWorkspace.didLaunchApplicationNotification, object: nil)
        ws.addObserver(self, selector: #selector(playerChanged(_:)), name: NSWorkspace.didTerminateApplicationNotification, object: nil)
        ws.addObserver(self, selector: #selector(didWake), name: NSWorkspace.didWakeNotification, object: nil)

        // Batterie : notification système à chaque changement
        let ctx = Unmanaged.passUnretained(self).toOpaque()
        if let src = IOPSNotificationCreateRunLoopSource({ ctx in
            guard let ctx else { return }
            Unmanaged<AppDelegate>.fromOpaque(ctx).takeUnretainedValue().model.refreshBattery()
        }, ctx)?.takeRetainedValue() {
            CFRunLoopAddSource(CFRunLoopGetMain(), src, .defaultMode)
        }

        // Timers peu fréquents, avec tolérance pour que macOS les regroupe
        addTimer(0.5, tolerance: 0.15, #selector(tickAudio))
        addTimer(15, tolerance: 5, #selector(tickMediaSafety))

        // Notifications Discord / iMessage / etc.
        notifs.onNotification = { [weak self] n in self?.model.showBanner(.notification(n), duration: 4.5) }
        notifs.start()

        // AirPods : on écoute les changements de sortie audio (zéro sondage)
        lastBTName = Bluetooth.outputName()
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                              mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &addr, DispatchQueue.main) { [weak self] _, _ in
            self?.outputChanged()
        }

        model.refreshMedia()
        model.refreshBattery()
    }

    func outputChanged() {
        let name = Bluetooth.outputName()
        defer { lastBTName = name }
        guard let name, name != lastBTName else { return }

        // Animation tout de suite, batteries dès que macOS les connaît
        model.showBanner(.airpods(AirPodsInfo(name: name)), duration: 5)
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1.5) { [weak self] in
            let info = Bluetooth.batteries(for: name)
            DispatchQueue.main.async {
                guard let self, let info, case .airpods? = self.model.banner else { return }
                self.model.showBanner(.airpods(info), duration: 4)
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        model.audio.shutdown()
    }

    private func addTimer(_ interval: TimeInterval, tolerance: TimeInterval, _ sel: Selector) {
        let t = Timer.scheduledTimer(timeInterval: interval, target: self, selector: sel, userInfo: nil, repeats: true)
        t.tolerance = tolerance
        timers.append(t)
    }

    @objc func tickAudio() { model.audio.tick() }

    @objc func tickMediaSafety() {
        if Player.spotify.isRunning || Player.music.isRunning || model.track != nil { model.refreshMedia() }
    }

    @objc func didWake() {
        model.refreshMedia()
        model.refreshBattery()
    }

    @objc func playerChanged(_ n: Notification) {
        if let app = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication {
            if app.bundleIdentifier == "com.apple.notificationcenterui",
               n.name == NSWorkspace.didLaunchApplicationNotification {
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.notifs.reattach() }
                return
            }
            let ids = [Player.spotify.bundleID, Player.music.bundleID]
            guard ids.contains(app.bundleIdentifier ?? "") else { return }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in self?.model.refreshMedia() }
    }

    @objc func layout() {
        // Uniquement sur un écran avec encoche (ex. MacBook) : sinon on se cache
        guard let notched = NSScreen.screens.first(where: { $0.safeAreaInsets.top > 0 }) else {
            screen = nil
            cancelHover()
            model.expanded = false
            panel.ignoresMouseEvents = true
            panel.orderOut(nil)
            return
        }
        screen = notched
        let f = screen.frame
        if let l = screen.auxiliaryTopLeftArea, let r = screen.auxiliaryTopRightArea {
            model.notch = CGSize(width: f.width - l.width - r.width, height: screen.safeAreaInsets.top)
        } else {
            model.notch = CGSize(width: 185, height: screen.safeAreaInsets.top)
        }
        let s = model.maxExpandedSize
        panel.setFrame(NSRect(x: f.midX - s.width / 2, y: f.maxY - s.height, width: s.width, height: s.height),
                       display: true)
        panel.orderFrontRegardless()
    }

    // MARK: Anti-déclenchement accidentel

    /// Pendant la frappe, un frôlement du trackpad ne doit pas ouvrir le notch
    private var isTyping: Bool {
        CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .keyDown) < 0.8
    }

    private var hoverWork: DispatchWorkItem?

    private func cancelHover() {
        hoverWork?.cancel()
        hoverWork = nil
    }

    private func setExpanded(_ inside: Bool) {
        model.expanded = inside
        if inside { model.banner = nil }
        panel.ignoresMouseEvents = !inside
        if inside {
            NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
            if model.track != nil { model.refreshMedia() }
        }
    }

    private func rect(_ s: CGSize, pad: CGFloat = 0) -> NSRect {
        let f = screen.frame
        return NSRect(x: f.midX - s.width / 2 - pad, y: f.maxY - s.height - pad,
                      width: s.width + pad * 2, height: s.height + pad)
    }

    func handleMouse(_ e: NSEvent, external: Bool) {
        guard screen != nil else { return }
        let p = NSEvent.mouseLocation

        if e.type == .leftMouseUp, model.externalDrag { model.externalDrag = false }
        // Rejet immédiat si la souris est loin du haut de l'écran
        if !model.expanded, p.y < screen.frame.maxY - 120 { return }

        let dragging = e.type == .leftMouseDragged
        if dragging, external, !model.externalDrag { model.externalDrag = true }

        let inside = model.expanded
            ? rect(model.expandedSize, pad: 8).contains(p)
            : rect(model.size, pad: 2).contains(p)

        // Pendant un glisser (fichier qui sort de l'étagère), on reste ouvert
        if model.expanded, !inside, dragging { return }
        guard inside != model.expanded else {
            if !inside { cancelHover() }
            return
        }

        if !inside {
            cancelHover()
            setExpanded(false)
            return
        }

        // Fichier glissé depuis le Finder : ouverture immédiate
        if dragging {
            cancelHover()
            setExpanded(true)
            return
        }

        // On ignore pendant la frappe, et il faut rester un court instant dessus
        guard !isTyping, hoverWork == nil else { return }
        let w = DispatchWorkItem { [weak self] in
            guard let self, self.screen != nil else { return }
            self.hoverWork = nil
            guard !self.model.expanded, !self.isTyping,
                  self.rect(self.model.size, pad: 2).contains(NSEvent.mouseLocation) else { return }
            self.setExpanded(true)
        }
        hoverWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: w)
    }
}

// MARK: - Démarrage

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
