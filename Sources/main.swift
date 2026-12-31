import AppKit
import SwiftUI
import IOKit.ps
import CoreAudio
import AudioToolbox
import CoreMediaIO
import Combine
import ServiceManagement
import UniformTypeIdentifiers
import ScreenCaptureKit

// MARK: - Langue

/// Français si c'est la langue préférée du système, anglais sinon.
/// Uniquement pour les textes affichés : rien de ce qui sert à détecter notifications ou minuteurs.
let isFrench = Locale.preferredLanguages.first?.hasPrefix("fr") ?? false
func tr(_ fr: String, _ en: String) -> String { isFrench ? fr : en }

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

// MARK: - Lecteurs (Spotify / Musique / Héon, le navigateur)

enum Player: String {
    case spotify = "Spotify"
    case music = "Music"
    case heon = "Héon"
    static let all: [Player] = [.spotify, .music, .heon]

    var bundleID: String {
        switch self {
        case .spotify: return "com.spotify.client"
        case .music: return "com.apple.Music"
        case .heon: return "com.andre.arco"
        }
    }

    /// Notification envoyée par l'appli à chaque changement → pas besoin de sonder en boucle
    var notification: String {
        switch self {
        case .spotify: return "com.spotify.client.PlaybackStateChanged"
        case .music: return "com.apple.Music.playerInfo"
        case .heon: return "com.andre.arco.playerInfo"
        }
    }

    var color: Color {
        switch self {
        case .spotify: return Color(red: 0.12, green: 0.84, blue: 0.38)
        case .music: return Color(red: 0.98, green: 0.24, blue: 0.40)
        case .heon: return Color(red: 0.55, green: 0.49, blue: 0.96)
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

/// AppleScript passe par osascript, hors du fil principal : un lecteur qui ne répond pas ne fige rien
enum Media {
    /// Une file par lecteur : les appels s'y suivent dans l'ordre et un lecteur bloqué ne retient que la sienne
    private final class Channel {
        let queue: DispatchQueue
        var answered = false    // lu et écrit sur la file
        var waiting = 0         // commandes pas encore finies (fil principal)
        init(_ name: String) { queue = DispatchQueue(label: "notchisland.media.\(name)", qos: .userInitiated) }
    }
    private static let channels = Dictionary(uniqueKeysWithValues: Player.all.map { ($0, Channel($0.rawValue)) })

    /// Autorisation Automatisation refusée (true) ou accordée (false), appelé sur le fil principal
    static var onAccess: ((Player, _ denied: Bool) -> Void)?

    /// À appeler sur la file du lecteur uniquement
    @discardableResult
    private static func osascript(_ source: String, _ p: Player) -> String? {
        guard let channel = channels[p] else { return nil }
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        task.arguments = ["-e", source]
        let out = Pipe(), err = Pipe()
        task.standardOutput = out
        task.standardError = err
        let done = DispatchSemaphore(value: 0)
        task.terminationHandler = { _ in done.signal() }
        guard (try? task.run()) != nil else { return nil }

        // Tant que le lecteur n'a jamais répondu, macOS attend peut-être ta réponse à la demande d'autorisation
        if done.wait(timeout: .now() + (channel.answered ? 5 : 60)) == .timedOut {
            task.terminate()
            if done.wait(timeout: .now() + 1) == .timedOut { kill(task.processIdentifier, SIGKILL) }
            return nil
        }

        let ok = task.terminationStatus == 0
        let errorText = String(data: err.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        if ok { channel.answered = true }
        if ok || errorText.contains("(-1743)") { DispatchQueue.main.async { onAccess?(p, !ok) } }
        guard ok, var s = String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) else { return nil }
        if s.hasSuffix("\n") { s.removeLast() }
        return s
    }

    /// Morceau en cours, rendu sur le fil principal
    static func current(_ done: @escaping (Track?) -> Void) {
        let group = DispatchGroup()
        var found: [Player: Track] = [:]    // fil principal
        for p in Player.all where p.isRunning {
            guard let channel = channels[p] else { continue }
            group.enter()
            channel.queue.async {
                let t = fetch(p)
                DispatchQueue.main.async {
                    found[p] = t
                    group.leave()
                }
            }
        }
        group.notify(queue: .main) {
            let tracks = Player.all.compactMap { found[$0] }
            done(tracks.first { $0.isPlaying } ?? tracks.first)
        }
    }

    private static func num(_ s: String) -> Double {
        Double(s.replacingOccurrences(of: ",", with: ".")) ?? 0
    }

    private static func fetch(_ p: Player) -> Track? {
        let art = p == .spotify ? "(artwork url of current track)" : "\"\""
        // Héon : vidéo ou musique d'un onglet (pas de durée ni de position)
        let src = p == .heon ? """
        tell application id "\(p.bundleID)"
            set s to player state
            if s is "stopped" then return ""
            return (now playing title) & "||" & (now playing artist) & "||" & (now playing artwork) & "||" & s & "||0||0"
        end tell
        """ : """
        tell application id "\(p.bundleID)"
            if player state is stopped then return ""
            return (name of current track) & "||" & (artist of current track) & "||" & \(art) & "||" & (player state as string) & "||" & ((duration of current track) as string) & "||" & ((player position) as string)
        end tell
        """
        // Revérifié ici : « tell » relancerait un lecteur quitté entre-temps
        guard p.isRunning, let s = osascript(src, p), !s.isEmpty else { return nil }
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
    /// osascript ne renvoie pas d'octets bruts : ils passent par un fichier temporaire.
    /// `done` est appelé en arrière-plan.
    static func musicArtwork(_ done: @escaping (NSImage?) -> Void) {
        channels[.music]?.queue.async {
            let file = FileManager.default.temporaryDirectory.appendingPathComponent("NotchIsland-art-\(UUID().uuidString)")
            let src = """
            tell application id "\(Player.music.bundleID)" to set d to raw data of artwork 1 of current track
            set f to open for access POSIX file "\(file.path)" with write permission
            write d to f
            close access f
            """
            var img: NSImage?
            if Player.music.isRunning, osascript(src, .music) != nil, let data = try? Data(contentsOf: file) {
                img = NSImage(data: data)
            }
            try? FileManager.default.removeItem(at: file)
            DispatchQueue.global(qos: .utility).async { done(img) }
        }
    }

    static func command(_ cmd: String, _ p: Player) {
        // Lecteur bloqué : au-delà de 3 commandes en attente, les clics sont ignorés
        guard let channel = channels[p], channel.waiting < 3 else { return }
        channel.waiting += 1
        channel.queue.async {
            if p.isRunning { osascript("tell application id \"\(p.bundleID)\" to \(cmd)", p) }
            DispatchQueue.main.async { channel.waiting -= 1 }
        }
    }

    static func seek(_ p: Player, to seconds: Double) {
        guard p != .heon else { return }   // Héon ne donne pas de position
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
/// Cadre à l'écran (coordonnées globales, origine en haut à gauche)
func axFrame(_ el: AXUIElement) -> CGRect? {
    guard let pv = axValue(el, kAXPositionAttribute), let sv = axValue(el, kAXSizeAttribute) else { return nil }
    var p = CGPoint.zero, sz = CGSize.zero
    guard AXValueGetValue(pv as! AXValue, .cgPoint, &p), AXValueGetValue(sv as! AXValue, .cgSize, &sz) else { return nil }
    return CGRect(origin: p, size: sz)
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

// MARK: - Live Activities de l'iPhone (lues via l'Accessibilité dans la barre des menus)

struct LiveActivity: Equatable {
    var key: String              // identifiant de la pastille dans la barre des menus
    var app: String
    var title: String
    var subtitle: String
    var timer: String?
    var progress: Double?        // 0…1
    var label: String?
    var icon: NSImage?
    /// Côtés gauche / droit de la pastille (ex. score de chaque équipe), comme les deux ailes de la Dynamic Island
    var lead: String? = nil
    var trail: String? = nil
    /// Logos de chaque côté (ex. équipes), recopiés depuis la pastille si l'Enregistrement de l'écran est autorisé
    var leadLogo: NSImage? = nil
    var trailLogo: NSImage? = nil
    var logoRects: [CGRect] = []
    /// Ce qui compte pour réafficher la bannière (le minuteur qui défile n'en fait pas partie)
    var content: String { [app, title, subtitle, label ?? "", lead ?? "", trail ?? ""].joined(separator: "|") }
}

/// Journal de diagnostic : ~/Library/Logs/NotchIsland/live-activities.log
/// Désactivé par défaut, textes masqués. Pour l'activer (puis relancer l'appli) :
///   defaults write com.ajoaquim.notchisland debug.liveLog -bool true
enum LiveLog {
    static let enabled = UserDefaults.standard.bool(forKey: "debug.liveLog")

    static let url: URL = {
        let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/NotchIsland")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("live-activities.log")
    }()

    static func write(_ s: String) {
        guard enabled else { return }
        let line = "[\(Date())] \(s)\n"
        guard let data = line.data(using: .utf8) else { return }
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
        if size > 512_000 { try? FileManager.default.removeItem(at: url) }
        if let h = try? FileHandle(forWritingTo: url) {
            h.seekToEndOfFile(); h.write(data); try? h.close()
        } else {
            try? data.write(to: url)
        }
    }

    static func dump(_ el: AXUIElement, depth: Int = 0) -> String {
        guard depth < 9 else { return "" }
        let attrs = [kAXRoleAttribute, kAXSubroleAttribute, kAXIdentifierAttribute, kAXTitleAttribute,
                     kAXDescriptionAttribute, kAXValueAttribute, "AXMaxValue"]
        let line = attrs.compactMap { a -> String? in
            guard let v = axValue(el, a) else { return nil }
            var s = String(describing: v)
            // Seuls la structure et les nombres sont écrits : titres, descriptions et textes sont masqués
            let structural = [kAXRoleAttribute, kAXSubroleAttribute, kAXIdentifierAttribute].contains(a)
            if !s.isEmpty, !structural, !(v is NSNumber) { s = "‹masqué›" }
            return s.isEmpty ? nil : "\(a.dropFirst(2))=\(s.prefix(120))"
        }.joined(separator: " ")
        var out = String(repeating: "  ", count: depth) + line + "\n"
        for c in axChildren(el) { out += dump(c, depth: depth + 1) }
        return out
    }
}

final class LiveActivityWatcher {
    var onChange: ((LiveActivity?) -> Void)?
    var enabled = true {
        didSet {
            guard enabled != oldValue else { return }
            if enabled { scan() } else { report(nil) }
        }
    }

    private let hosts = ["com.apple.MenuBarAgent", "com.apple.controlcenter", "com.apple.systemuiserver"]
    private let renderer = "com.apple.chrono.WidgetRenderer-Activities"
    private var observers: [pid_t: AXObserver] = [:]
    private var pending: DispatchWorkItem?
    private var poll: Timer?
    private var current: LiveActivity?
    private var seenIDs: Set<String> = []
    private var lastDump = ""

    func start() {
        if AXIsProcessTrusted() {
            attach()
        } else {
            Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] t in
                if AXIsProcessTrusted() { t.invalidate(); self?.attach() }
            }
        }
    }

    private func attach() {
        for (_, obs) in observers {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), .defaultMode)
        }
        observers = [:]
        let cb: AXObserverCallback = { _, _, _, refcon in
            guard let refcon else { return }
            Unmanaged<LiveActivityWatcher>.fromOpaque(refcon).takeUnretainedValue().scheduleScan()
        }
        let ref = Unmanaged.passUnretained(self).toOpaque()
        for id in hosts {
            for app in NSRunningApplication.runningApplications(withBundleIdentifier: id) {
                let pid = app.processIdentifier
                var obs: AXObserver?
                guard AXObserverCreate(pid, cb, &obs) == .success, let obs else { continue }
                let el = AXUIElementCreateApplication(pid)
                for n in [kAXCreatedNotification, kAXUIElementDestroyedNotification, kAXLayoutChangedNotification,
                          kAXValueChangedNotification, kAXTitleChangedNotification, kAXWindowCreatedNotification] {
                    AXObserverAddNotification(obs, el, n as CFString, ref)
                }
                CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), .defaultMode)
                observers[pid] = obs
            }
        }
        scan()
        schedulePoll()
    }

    private func scheduleScan() {
        pending?.cancel()
        let w = DispatchWorkItem { [weak self] in self?.scan() }
        pending = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2, execute: w)
    }

    /// 1 s quand une activité est affichée (minuteur), sinon un filet de sécurité toutes les 10 s
    private func schedulePoll() {
        poll?.invalidate()
        let every: TimeInterval = current == nil ? 10 : 1
        let t = Timer(timeInterval: every, repeats: true) { [weak self] _ in
            guard let self else { return }
            // MenuBarAgent redémarré → on se raccroche
            let pids = Set(self.hosts.flatMap { NSRunningApplication.runningApplications(withBundleIdentifier: $0) }
                .map(\.processIdentifier))
            if pids != Set(self.observers.keys) { self.attach(); return }
            self.scan()
        }
        t.tolerance = every * 0.2
        RunLoop.main.add(t, forMode: .common)
        poll = t
    }

    private func scan() {
        guard enabled, AXIsProcessTrusted() else { return }
        var found: LiveActivity?
        for pid in observers.keys {
            let app = AXUIElementCreateApplication(pid)
            var roots = axChildren(app, kAXWindowsAttribute)
            if let bar = axValue(app, "AXExtrasMenuBar") { roots.insert(bar as! AXUIElement, at: 0) }
            for r in roots {
                if let el = findLive(r, depth: 0) { found = parse(el); break }
            }
            if found != nil { break }
        }
        report(found)
    }

    private func isLive(_ el: AXUIElement) -> Bool {
        let sub = axString(el, kAXSubroleAttribute) ?? ""
        let ident = (axString(el, kAXIdentifierAttribute) ?? "").lowercased()
        return sub == "AXLiveActivity" || ident.hasPrefix("live-activity") || ident.contains("liveactivity")
    }

    private func findLive(_ el: AXUIElement, depth: Int) -> AXUIElement? {
        guard depth < 7 else { return nil }
        if isLive(el) { return el }
        if depth > 0, axString(el, kAXRoleAttribute) == kAXMenuBarItemRole {
            let sig = axString(el, kAXIdentifierAttribute) ?? axString(el, kAXDescriptionAttribute) ?? ""
            if !sig.isEmpty, seenIDs.insert(sig).inserted, seenIDs.count > 1, LiveLog.enabled {
                let ident = axString(el, kAXIdentifierAttribute) ?? "sans identifiant"
                LiveLog.write("Nouvel élément de la barre des menus : \(ident)\n" + LiveLog.dump(el))
            }
        }
        for c in axChildren(el) {
            if let f = findLive(c, depth: depth + 1) { return f }
        }
        return nil
    }

    private func parse(_ el: AXUIElement) -> LiveActivity {
        var texts: [String] = []
        var progress: Double?
        collect(el, depth: 0, texts: &texts, progress: &progress)
        // Le rendu de l'iPhone vit parfois dans un autre processus : on y cherche aussi du texte
        if texts.count < 2 {
            for app in NSRunningApplication.runningApplications(withBundleIdentifier: renderer) {
                let a = AXUIElementCreateApplication(app.processIdentifier)
                for w in axChildren(a, kAXWindowsAttribute) { collect(w, depth: 0, texts: &texts, progress: &progress) }
            }
        }
        let key = axString(el, kAXIdentifierAttribute) ?? "live"
        let desc = axString(el, kAXDescriptionAttribute) ?? axString(el, kAXTitleAttribute) ?? ""
        let descParts = desc.components(separatedBy: ", ").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }

        let dump = LiveLog.enabled ? LiveLog.dump(el) : ""
        if dump != lastDump {
            lastDump = dump
            LiveLog.write("Live Activity (\(key)) textes=\(texts.count) progression=\(progress.map { "\($0)" } ?? "-")\n" + dump)
        }

        var rest: [String] = []
        var timer: String?
        for t in texts {
            if timer == nil, Self.looksLikeTimer(t) { timer = t } else { rest.append(t) }
        }
        var app = descParts.first ?? ""
        if let i = rest.firstIndex(of: app), rest.count > 1 { rest.remove(at: i) }
        if app.isEmpty, rest.count >= 3 { app = rest.removeFirst() }
        if rest.isEmpty { rest = Array(descParts.dropFirst()) }
        // Score sportif (ex. Forza Live : « 5 » à gauche, « 1 » à droite) → « 5 – 1 »
        if rest.count >= 2, rest.allSatisfy({ $0.range(of: #"^\d{1,3}$"#, options: .regularExpression) != nil }) {
            rest = [rest.joined(separator: " – ")]
        }
        let title = rest.first ?? app
        let subtitle = rest.count > 1 ? rest[1] : ""
        let label = rest.count > 2 ? rest[2...].joined(separator: " · ") : nil
        let icon = NSWorkspace.shared.runningApplications.first { $0.localizedName == app }?.icon
        // Pastille en deux parties (gauche / droite) → une par aile de l'encoche
        var lead: String?, trail: String?
        let sides = axChildren(el).filter { axString($0, kAXRoleAttribute) == kAXGroupRole }
        if sides.count >= 2 {
            var l: [String] = [], r: [String] = [], p: Double?
            collect(sides[0], depth: 0, texts: &l, progress: &p)
            collect(sides[sides.count - 1], depth: 0, texts: &r, progress: &p)
            if !l.isEmpty || !r.isEmpty {
                lead = l.isEmpty ? nil : l.joined(separator: " ")
                trail = r.isEmpty ? nil : r.joined(separator: " ")
            }
        }
        var logoRects: [CGRect] = []
        if sides.count >= 2, let a = firstImage(sides[0]).flatMap(axFrame),
           let b = firstImage(sides[sides.count - 1]).flatMap(axFrame) {
            logoRects = [a, b]
        }
        var la = LiveActivity(key: key, app: app, title: title.isEmpty ? "Live Activity" : title,
                              subtitle: subtitle, timer: timer, progress: progress, label: label, icon: icon,
                              lead: lead, trail: trail, logoRects: logoRects)
        attachLogos(&la)
        return la
    }

    private func firstImage(_ el: AXUIElement, depth: Int = 0) -> AXUIElement? {
        guard depth < 6 else { return nil }
        if axString(el, kAXRoleAttribute) == kAXImageRole { return el }
        for c in axChildren(el) { if let f = firstImage(c, depth: depth + 1) { return f } }
        return nil
    }

    // Logos : capturés une fois par activité (ils ne changent pas avec le score)
    private var logos: [String: [NSImage]] = [:]
    private var capturing = false
    private var askedCapture = false

    private func attachLogos(_ la: inout LiveActivity) {
        if let l = logos[la.key], l.count == 2 { la.leadLogo = l[0]; la.trailLogo = l[1]; return }
        guard la.logoRects.count == 2, !capturing else { return }
        guard CGPreflightScreenCaptureAccess() else {
            // une seule demande : sans autorisation, pas de logos (rien sur les côtés)
            if !askedCapture { askedCapture = true; _ = CGRequestScreenCaptureAccess() }
            return
        }
        guard #available(macOS 14.0, *) else { return }
        capturing = true
        let key = la.key
        LogoCapture.capture(la.logoRects) { [weak self] imgs in
            guard let self else { return }
            self.capturing = false
            guard let imgs, imgs.count == 2 else { return }
            self.logos[key] = imgs
            self.scan()
        }
    }

    private func collect(_ el: AXUIElement, depth: Int, texts: inout [String], progress: inout Double?) {
        guard depth < 12, texts.count < 10 else { return }
        let role = axString(el, kAXRoleAttribute) ?? ""
        if role == kAXStaticTextRole || role == kAXButtonRole,
           let v = (axString(el, kAXValueAttribute) ?? axString(el, kAXTitleAttribute))?
               .trimmingCharacters(in: .whitespacesAndNewlines), !v.isEmpty, !texts.contains(v) {
            texts.append(v)
        }
        if progress == nil, role == kAXProgressIndicatorRole || role == kAXValueIndicatorRole || role == kAXLevelIndicatorRole,
           let v = (axValue(el, kAXValueAttribute) as? NSNumber)?.doubleValue {
            let maxV = (axValue(el, kAXMaxValueAttribute) as? NSNumber)?.doubleValue ?? (v > 1 ? 100 : 1)
            if maxV > 0 { progress = min(1, max(0, v / maxV)) }
        }
        for c in axChildren(el) { collect(c, depth: depth + 1, texts: &texts, progress: &progress) }
    }

    static func looksLikeTimer(_ s: String) -> Bool {
        s.range(of: #"^-?\d{1,2}(:\d{2}){1,2}$"#, options: .regularExpression) != nil ||
        s.range(of: #"^\d+\s?(min|h|s|sec)$"#, options: [.regularExpression, .caseInsensitive]) != nil
    }

    private func report(_ la: LiveActivity?) {
        guard la != current else { return }
        let wasNil = current == nil
        current = la
        if wasNil != (la == nil) { schedulePoll() }
        if la == nil { lastDump = ""; LiveLog.write("Live Activity terminée") }
        onChange?(la)
    }
}

/// Recopie des morceaux de l'écran (sans les fenêtres de NotchIsland, qui peuvent couvrir la pastille)
@available(macOS 14.0, *)
enum LogoCapture {
    static func capture(_ rects: [CGRect], done: @escaping ([NSImage]?) -> Void) {
        let finish: ([NSImage]?) -> Void = { r in DispatchQueue.main.async { done(r) } }
        SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: true) { content, _ in
            guard let content, let first = rects.first,
                  let display = content.displays.first(where: { $0.frame.contains(CGPoint(x: first.midX, y: first.midY)) })
            else { return finish(nil) }
            let mine = content.applications.filter { $0.processID == getpid() }
            let filter = SCContentFilter(display: display, excludingApplications: mine, exceptingWindows: [])
            let area = rects.dropFirst().reduce(first) { $0.union($1) }.insetBy(dx: -1, dy: -1)
            let local = area.offsetBy(dx: -display.frame.minX, dy: -display.frame.minY)
            let scale = CGFloat(filter.pointPixelScale)
            let cfg = SCStreamConfiguration()
            cfg.sourceRect = local
            cfg.width = Int(local.width * scale)
            cfg.height = Int(local.height * scale)
            cfg.showsCursor = false
            SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg) { cg, _ in
                guard let cg else { return finish(nil) }
                let imgs: [NSImage] = rects.compactMap { r in
                    let c = CGRect(x: (r.minX - area.minX) * scale, y: (r.minY - area.minY) * scale,
                                   width: r.width * scale, height: r.height * scale).integral
                    return cg.cropping(to: c).map { NSImage(cgImage: $0, size: r.size) }
                }
                finish(imgs.count == rects.count ? imgs : nil)
            }
        }
    }
}

// MARK: - Batterie

struct Battery: Equatable {
    var level: Int
    var charging: Bool
    var minutesToFull: Int?
}

func readBattery() -> Battery? {
    guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
          let list = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] else { return nil }
    for ps in list {
        guard let d = IOPSGetPowerSourceDescription(info, ps)?.takeUnretainedValue() as? [String: Any],
              let cur = d[kIOPSCurrentCapacityKey] as? Int,
              let max = d[kIOPSMaxCapacityKey] as? Int, max > 0 else { continue }
        let onAC = (d[kIOPSPowerSourceStateKey] as? String) == kIOPSACPowerValue
        let toFull = d[kIOPSTimeToFullChargeKey] as? Int ?? -1     // -1 = macOS calcule encore
        return Battery(level: cur * 100 / max, charging: onAC, minutesToFull: toFull > 0 ? toFull : nil)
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

// MARK: - Réglages

final class Prefs: ObservableObject {
    static let shared = Prefs()
    private static let d = UserDefaults.standard

    @Published var music: Bool { didSet { Self.d.set(music, forKey: "pref.music") } }
    @Published var notifications: Bool { didSet { Self.d.set(notifications, forKey: "pref.notifications") } }
    @Published var airpods: Bool { didSet { Self.d.set(airpods, forKey: "pref.airpods") } }
    @Published var lowBattery: Bool { didSet { Self.d.set(lowBattery, forKey: "pref.lowBattery") } }
    @Published var charging: Bool { didSet { Self.d.set(charging, forKey: "pref.charging") } }
    @Published var hud: Bool { didSet { Self.d.set(hud, forKey: "pref.hud") } }
    @Published var privacy: Bool { didSet { Self.d.set(privacy, forKey: "pref.privacy") } }
    @Published var autoUpdate: Bool { didSet { Self.d.set(autoUpdate, forKey: "pref.autoUpdate") } }
    @Published var downloads: Bool { didSet { Self.d.set(downloads, forKey: "pref.downloads") } }
    @Published var liveActivities: Bool { didSet { Self.d.set(liveActivities, forKey: "pref.liveActivities") } }
    /// Île dessinée en haut de l'écran principal quand aucun écran n'a d'encoche
    @Published var virtualNotch: Bool { didSet { Self.d.set(virtualNotch, forKey: "pref.virtualNotch") } }
    /// Temps de survol avant l'ouverture (s)
    @Published var hoverDelay: Double { didSet { Self.d.set(hoverDelay, forKey: "pref.hoverDelay") } }
    /// Le survol est ignoré pendant ce temps après une frappe (s)
    @Published var typingGuard: Double { didSet { Self.d.set(typingGuard, forKey: "pref.typingGuard") } }

    private init() {
        let d = Self.d
        d.register(defaults: [
            "pref.music": true, "pref.notifications": true, "pref.airpods": true, "pref.lowBattery": true,
            "pref.charging": true, "pref.hud": true, "pref.privacy": true, "pref.autoUpdate": true, "pref.downloads": true, "pref.liveActivities": true,
            "pref.hoverDelay": 0.15, "pref.typingGuard": 0.8,
        ])
        music = d.bool(forKey: "pref.music")
        notifications = d.bool(forKey: "pref.notifications")
        airpods = d.bool(forKey: "pref.airpods")
        lowBattery = d.bool(forKey: "pref.lowBattery")
        charging = d.bool(forKey: "pref.charging")
        downloads = d.bool(forKey: "pref.downloads")
        liveActivities = d.bool(forKey: "pref.liveActivities")
        virtualNotch = d.bool(forKey: "pref.virtualNotch")   // absent = désactivée
        hud = d.bool(forKey: "pref.hud")
        privacy = d.bool(forKey: "pref.privacy")
        autoUpdate = d.bool(forKey: "pref.autoUpdate")
        hoverDelay = d.double(forKey: "pref.hoverDelay")
        typingGuard = d.double(forKey: "pref.typingGuard")
    }
}

// MARK: - Volume & luminosité (remplace le HUD de macOS)

enum Volume {
    private static func address(_ sel: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: sel, mScope: kAudioDevicePropertyScopeOutput,
                                   mElement: kAudioObjectPropertyElementMain)
    }

    private static func settable(_ dev: AudioDeviceID, _ sel: AudioObjectPropertySelector) -> Bool {
        var a = address(sel)
        var ok: DarwinBoolean = false
        return AudioObjectHasProperty(dev, &a) && AudioObjectIsPropertySettable(dev, &a, &ok) == noErr && ok.boolValue
    }

    /// Volume réglable par logiciel ? (sinon HDMI & co → on laisse macOS gérer)
    static var controllable: Bool {
        guard let dev = defaultOutputDevice() else { return false }
        return settable(dev, kAudioHardwareServiceDeviceProperty_VirtualMainVolume)
    }

    static var level: Float {
        guard let dev = defaultOutputDevice() else { return 0 }
        var a = address(kAudioHardwareServiceDeviceProperty_VirtualMainVolume)
        var v = Float32(0)
        var size = UInt32(MemoryLayout<Float32>.size)
        AudioObjectGetPropertyData(dev, &a, 0, nil, &size, &v)
        return v
    }

    static var muted: Bool {
        guard let dev = defaultOutputDevice() else { return false }
        var a = address(kAudioDevicePropertyMute)
        guard AudioObjectHasProperty(dev, &a) else { return false }
        var m = UInt32(0)
        var size = UInt32(MemoryLayout<UInt32>.size)
        AudioObjectGetPropertyData(dev, &a, 0, nil, &size, &m)
        return m != 0
    }

    static func set(level: Float) {
        guard let dev = defaultOutputDevice() else { return }
        var a = address(kAudioHardwareServiceDeviceProperty_VirtualMainVolume)
        var v = Float32(min(max(level, 0), 1))
        AudioObjectSetPropertyData(dev, &a, 0, nil, UInt32(MemoryLayout<Float32>.size), &v)
    }

    static func set(muted: Bool) {
        guard let dev = defaultOutputDevice(), settable(dev, kAudioDevicePropertyMute) else { return }
        var a = address(kAudioDevicePropertyMute)
        var m = UInt32(muted ? 1 : 0)
        AudioObjectSetPropertyData(dev, &a, 0, nil, UInt32(MemoryLayout<UInt32>.size), &m)
    }
}

/// Luminosité de l'écran intégré (framework privé DisplayServices, comme le fait macOS)
enum Brightness {
    private typealias GetFn = @convention(c) (CGDirectDisplayID, UnsafeMutablePointer<Float>) -> Int32
    private typealias SetFn = @convention(c) (CGDirectDisplayID, Float) -> Int32
    private static let lib = dlopen("/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_LAZY)
    private static let getFn: GetFn? = lib.flatMap { dlsym($0, "DisplayServicesGetBrightness") }
        .map { unsafeBitCast($0, to: GetFn.self) }
    private static let setFn: SetFn? = lib.flatMap { dlsym($0, "DisplayServicesSetBrightness") }
        .map { unsafeBitCast($0, to: SetFn.self) }

    /// Écran intégré allumé (nil si capot fermé)
    private static var builtIn: CGDirectDisplayID? {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        var n: UInt32 = 0
        guard CGGetOnlineDisplayList(16, &ids, &n) == .success else { return nil }
        return ids.prefix(Int(n)).first { CGDisplayIsBuiltin($0) != 0 && CGDisplayIsAsleep($0) == 0 }
    }

    static var level: Float? {
        guard let getFn, let d = builtIn else { return nil }
        var v: Float = 0
        return getFn(d, &v) == 0 ? v : nil
    }

    static func set(_ v: Float) {
        guard let setFn, let d = builtIn else { return }
        _ = setFn(d, min(max(v, 0), 1))
    }
}

enum MediaKey { case volumeUp, volumeDown, mute, brightnessUp, brightnessDown }

/// Intercepte les touches son / luminosité avant macOS → son HUD ne s'affiche plus.
/// Nécessite l'autorisation Accessibilité (déjà demandée pour les notifications).
final class MediaKeyTap {
    /// Renvoie true si la touche est gérée : elle est alors avalée
    var handler: ((MediaKey, _ down: Bool, _ flags: NSEvent.ModifierFlags) -> Bool)?
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    var running: Bool { tap != nil }

    func start() {
        guard tap == nil, AXIsProcessTrusted() else { return }
        let mask = CGEventMask(1 << 14)                        // NX_SYSDEFINED (touches média)
            | CGEventMask(1 << CGEventType.keyDown.rawValue)
            | CGEventMask(1 << CGEventType.keyUp.rawValue)
        let ref = Unmanaged.passUnretained(self).toOpaque()
        guard let t = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
                                        eventsOfInterest: mask, callback: { _, type, event, refcon in
            guard let refcon else { return Unmanaged.passUnretained(event) }
            return Unmanaged<MediaKeyTap>.fromOpaque(refcon).takeUnretainedValue().handle(type, event)
        }, userInfo: ref) else { return }
        tap = t
        source = CFMachPortCreateRunLoopSource(nil, t, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: t, enable: true)
    }

    func stop() {
        guard let t = tap else { return }
        CGEvent.tapEnable(tap: t, enable: false)
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        CFMachPortInvalidate(t)
        tap = nil
        source = nil
    }

    private func handle(_ type: CGEventType, _ event: CGEvent) -> Unmanaged<CGEvent>? {
        let pass = Unmanaged.passUnretained(event)
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return pass
        }
        let key: MediaKey
        let down: Bool
        var flags = NSEvent.ModifierFlags(rawValue: UInt(event.flags.rawValue))
        if type.rawValue == 14 {
            guard let ns = NSEvent(cgEvent: event), ns.subtype.rawValue == 8 else { return pass }
            let code = (ns.data1 & 0xFFFF0000) >> 16
            down = ((ns.data1 & 0xFF00) >> 8) == 0x0A
            flags = ns.modifierFlags
            switch code {
            case 0: key = .volumeUp          // NX_KEYTYPE_SOUND_UP
            case 1: key = .volumeDown        // NX_KEYTYPE_SOUND_DOWN
            case 7: key = .mute              // NX_KEYTYPE_MUTE
            case 2: key = .brightnessUp      // NX_KEYTYPE_BRIGHTNESS_UP
            case 3: key = .brightnessDown    // NX_KEYTYPE_BRIGHTNESS_DOWN
            default: return pass
            }
        } else {
            // Certains claviers envoient la luminosité comme des touches normales
            switch event.getIntegerValueField(.keyboardEventKeycode) {
            case 144: key = .brightnessUp
            case 145: key = .brightnessDown
            default: return pass
            }
            down = type == .keyDown
        }
        guard let handler, handler(key, down, flags) else { return pass }
        return nil
    }
}

struct HUDState: Equatable {
    enum Kind { case volume, brightness }
    var kind: Kind
    var value: Float
    var muted = false
}

// MARK: - Micro & caméra

struct PrivacyState: Equatable {
    var mic = false
    var camera = false
    var apps: [URL] = []              // applis qui utilisent le micro (macOS 14+)
    var active: Bool { mic || camera }

    var appNames: [String] {
        apps.map { FileManager.default.displayName(atPath: $0.path).replacingOccurrences(of: ".app", with: "") }
    }
}

private func cmioAddress(_ sel: Int) -> CMIOObjectPropertyAddress {
    CMIOObjectPropertyAddress(mSelector: CMIOObjectPropertySelector(sel),
                              mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
                              mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain))
}

private func audioAddress(_ sel: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(mSelector: sel, mScope: kAudioObjectPropertyScopeGlobal,
                               mElement: kAudioObjectPropertyElementMain)
}

/// Écoute (sans sonder) quand le micro ou la caméra s'allument
final class PrivacyMonitor {
    var onChange: ((PrivacyState) -> Void)?
    var enabled = true { didSet { refresh() } }
    private(set) var state = PrivacyState()
    private var inputDev: AudioDeviceID?
    private var inputListener: AudioObjectPropertyListenerBlock?
    private var cameras: Set<CMIOObjectID> = []
    private var pending: DispatchWorkItem?

    func start() {
        var a = audioAddress(kAudioHardwarePropertyDefaultInputDevice)
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &a, .main) { [weak self] _, _ in
            self?.watchInput()
            self?.scheduleRefresh()
        }
        var c = cmioAddress(kCMIOHardwarePropertyDevices)
        CMIOObjectAddPropertyListenerBlock(CMIOObjectID(kCMIOObjectSystemObject), &c, .main) { [weak self] _, _ in
            self?.watchCameras()
            self?.scheduleRefresh()
        }
        watchInput()
        watchCameras()
        refresh()
    }

    /// Plusieurs événements arrivent d'un coup → un seul calcul
    func scheduleRefresh() {
        pending?.cancel()
        let w = DispatchWorkItem { [weak self] in self?.refresh() }
        pending = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: w)
    }

    func refresh() {
        var s = PrivacyState()
        if enabled {
            s.mic = inputDev.map(Self.deviceRunning) ?? false
            s.camera = Self.cameraDevices().contains(where: Self.cameraRunning)
            if s.mic, #available(macOS 14.0, *) { s.apps = Self.micApps() }
        }
        guard s != state else { return }
        state = s
        onChange?(s)
    }

    private func watchInput() {
        var dev = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var a = audioAddress(kAudioHardwarePropertyDefaultInputDevice)
        let found = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &size, &dev) == noErr
            && dev != 0
        let newDev: AudioDeviceID? = found ? dev : nil
        guard newDev != inputDev else { return }

        var r = audioAddress(kAudioDevicePropertyDeviceIsRunningSomewhere)
        if let old = inputDev, let l = inputListener {
            AudioObjectRemovePropertyListenerBlock(old, &r, .main, l)
        }
        inputDev = newDev
        inputListener = nil
        guard let newDev else { return }
        let l: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.scheduleRefresh() }
        if AudioObjectAddPropertyListenerBlock(newDev, &r, .main, l) == noErr { inputListener = l }
    }

    private func watchCameras() {
        for cam in Self.cameraDevices() where !cameras.contains(cam) {
            var a = cmioAddress(kCMIODevicePropertyDeviceIsRunningSomewhere)
            let ok = CMIOObjectAddPropertyListenerBlock(cam, &a, .main) { [weak self] _, _ in
                self?.scheduleRefresh()
            }
            if ok == noErr { cameras.insert(cam) }
        }
    }

    private static func deviceRunning(_ dev: AudioDeviceID) -> Bool {
        var a = audioAddress(kAudioDevicePropertyDeviceIsRunningSomewhere)
        var v = UInt32(0)
        var size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(dev, &a, 0, nil, &size, &v) == noErr && v != 0
    }

    private static func cameraDevices() -> [CMIOObjectID] {
        let sys = CMIOObjectID(kCMIOObjectSystemObject)
        var a = cmioAddress(kCMIOHardwarePropertyDevices)
        var size: UInt32 = 0
        guard CMIOObjectGetPropertyDataSize(sys, &a, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [CMIOObjectID](repeating: 0, count: Int(size) / MemoryLayout<CMIOObjectID>.size)
        var used: UInt32 = 0
        guard CMIOObjectGetPropertyData(sys, &a, 0, nil, size, &used, &ids) == noErr else { return [] }
        return ids
    }

    private static func cameraRunning(_ id: CMIOObjectID) -> Bool {
        var a = cmioAddress(kCMIODevicePropertyDeviceIsRunningSomewhere)
        var v = UInt32(0)
        var used: UInt32 = 0
        return CMIOObjectGetPropertyData(id, &a, 0, nil, UInt32(MemoryLayout<UInt32>.size), &used, &v) == noErr
            && v != 0
    }

    @available(macOS 14.0, *)
    private static func micApps() -> [URL] {
        let sys = AudioObjectID(kAudioObjectSystemObject)
        var a = audioAddress(kAudioHardwarePropertyProcessObjectList)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(sys, &a, 0, nil, &size) == noErr, size > 0 else { return [] }
        var list = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(sys, &a, 0, nil, &size, &list) == noErr else { return [] }

        var urls: [URL] = []
        for p in list {
            var ra = audioAddress(kAudioProcessPropertyIsRunningInput)
            var running = UInt32(0)
            var rs = UInt32(MemoryLayout<UInt32>.size)
            guard AudioObjectGetPropertyData(p, &ra, 0, nil, &rs, &running) == noErr, running != 0 else { continue }
            var pa = audioAddress(kAudioProcessPropertyPID)
            var pid = pid_t(0)
            var ps = UInt32(MemoryLayout<pid_t>.size)
            guard AudioObjectGetPropertyData(p, &pa, 0, nil, &ps, &pid) == noErr, pid != getpid(),
                  let url = NSRunningApplication(processIdentifier: pid)?.bundleURL else { continue }
            let app = outerApp(url)
            if !urls.contains(app) { urls.append(app) }
        }
        return urls
    }

    /// "Chrome.app/Contents/Frameworks/…/Helper.app" → "Chrome.app"
    private static func outerApp(_ url: URL) -> URL {
        let comps = url.pathComponents
        guard let i = comps.firstIndex(where: { $0.hasSuffix(".app") }) else { return url }
        return URL(fileURLWithPath: NSString.path(withComponents: Array(comps[...i])))
    }
}

// MARK: - Mises à jour (GitHub Releases)

final class Updater: ObservableObject {
    static let shared = Updater()
    static let repo = "Andre27aj/NotchIsland"

    enum Status: Equatable { case idle, checking, upToDate, available(String), failed(String) }
    @Published var status: Status = .idle
    var onAvailable: ((String) -> Void)?
    private var releaseURL: URL?

    var current: String { Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0" }

    func check(silent: Bool) {
        guard status != .checking,
              let api = URL(string: "https://api.github.com/repos/\(Self.repo)/releases/latest") else { return }
        status = .checking
        var req = URLRequest(url: api)
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        req.setValue("NotchIsland-Updater", forHTTPHeaderField: "User-Agent")
        URLSession.shared.dataTask(with: req) { [weak self] data, _, _ in
            DispatchQueue.main.async {
                guard let self else { return }
                guard let data,
                      let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let tag = json["tag_name"] as? String,
                      let link = json["html_url"] as? String,
                      let url = URL(string: link), url.scheme == "https", url.host == "github.com" else {
                    self.status = silent ? .idle : .failed(tr("GitHub injoignable", "GitHub unreachable"))
                    return
                }
                let version = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
                if Self.isNewer(version, than: self.current) {
                    self.releaseURL = url
                    self.status = .available(version)
                    self.onAvailable?(version)
                } else {
                    self.status = .upToDate
                }
            }
        }.resume()
    }

    static func isNewer(_ a: String, than b: String) -> Bool {
        let x = a.split(separator: ".").map { Int($0) ?? 0 }
        let y = b.split(separator: ".").map { Int($0) ?? 0 }
        for i in 0..<max(x.count, y.count) {
            let l = i < x.count ? x[i] : 0, r = i < y.count ? y[i] : 0
            if l != r { return l > r }
        }
        return false
    }

    /// Pas d'installation automatique tant que les versions ne sont pas signées avec une clé :
    /// on ouvre la page de la version, le téléchargement se fait à la main
    func openRelease() {
        guard case .available = status, let url = releaseURL else { return }
        if !NSWorkspace.shared.open(url) { status = .failed(tr("Impossible d'ouvrir le navigateur", "Couldn't open the browser")) }
    }
}

// MARK: - Modèle

enum Banner: Equatable {
    case airpods(AirPodsInfo)
    case notification(NotifInfo)
    case lowBattery(Int)
    case charging(level: Int, minutes: Int?)
    case privacy(PrivacyState)
    case update(String)
    case download(String)
    case live(LiveActivity)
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
            Media.musicArtwork(apply)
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
    @Published var hud: HUDState?
    @Published var privacy = PrivacyState()
    @Published var updateVersion: String?
    @Published var live: LiveActivity?
    /// Fermée avec ✕ : masquée jusqu'à la prochaine activité
    @Published var liveHidden = false

    let wing: CGFloat = 40
    let audio = AudioMonitor()
    private var hudWork: DispatchWorkItem?

    /// Lecteurs que macOS nous interdit de contrôler (affiché dans les réglages)
    @Published var automationDenied: Set<Player> = []

    init() {
        audio.onActiveChange = { [weak self] a in self?.audioActive = a }
        Media.onAccess = { [weak self] p, denied in
            guard let self, self.automationDenied.contains(p) != denied else { return }
            if denied { self.automationDenied.insert(p) } else { self.automationDenied.remove(p) }
        }
    }

    func showHUD(_ h: HUDState) {
        guard !expanded else { return }
        hud = h
        hudWork?.cancel()
        let w = DispatchWorkItem { [weak self] in self?.hud = nil }
        hudWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6, execute: w)
    }

    var isActive: Bool { audioActive || track?.isPlaying == true }
    var liveShown: Bool { live != nil && !liveHidden }
    var showWings: Bool { isActive || !shelf.isEmpty || privacy.active || liveShown }
    var showShelf: Bool { !shelf.isEmpty || dropTargeted || externalDrag }

    var collapsedSize: CGSize {
        showWings ? CGSize(width: notch.width + (liveShown ? LiveLayout.wing : wing) * 2, height: notch.height) : notch
    }

    private var expandedWidth: CGFloat { max(notch.width + 280, 480) }
    private var baseHeight: CGFloat { notch.height + 124 }

    var expandedSize: CGSize { CGSize(width: expandedWidth, height: baseHeight + (showShelf ? 70 : 0)) }
    var maxExpandedSize: CGSize { CGSize(width: expandedWidth, height: baseHeight + 70) }
    var bannerSize: CGSize { CGSize(width: expandedWidth - 40, height: notch.height + 66) }
    var hudSize: CGSize { CGSize(width: max(notch.width + 120, 300), height: notch.height + 34) }

    var size: CGSize {
        if expanded { return expandedSize }
        if hud != nil { return hudSize }
        if banner != nil { return bannerSize }
        return collapsedSize
    }

    private var refreshing = false
    private var refreshAgain = false

    /// Accueil du premier lancement ouvert : on ne déclenche aucune demande d'autorisation avant de l'avoir expliquée
    var onboarding = false
    /// Une île est affichée (vraie encoche ou virtuelle)
    @Published var islandVisible = false
    private var previewWork: [DispatchWorkItem] = []

    func refreshMedia() {
        guard !onboarding else { return }
        guard Prefs.shared.music else { setTrack(nil); return }
        // Une seule lecture à la fois ; les demandes arrivées pendant ce temps en donnent une de plus
        guard !refreshing else { refreshAgain = true; return }
        refreshing = true
        Media.current { [weak self] t in
            guard let self else { return }
            self.refreshing = false
            if Prefs.shared.music { self.setTrack(t) }
            if self.refreshAgain {
                self.refreshAgain = false
                self.refreshMedia()
            }
        }
    }

    private func setTrack(_ t: Track?) {
        if t != track { track = t }
        updateArtwork(t)
    }

    private var lastLowAlert = 101   // dernier seuil d'alerte affiché

    func refreshBattery() {
        let b = readBattery()
        if let b, b.charging {
            if let old = battery, !old.charging, Prefs.shared.charging {
                showBanner(.charging(level: b.level, minutes: b.minutesToFull), duration: 4.5)
            } else if case .charging? = banner {
                // macOS vient de calculer le temps restant → on met la bannière à jour
                banner = .charging(level: b.level, minutes: b.minutesToFull)
            }
        }
        if let b { checkLowBattery(b) }
        if b != battery { battery = b }
    }

    /// Alerte à 20 % puis à 10 %, une seule fois par seuil (réarmée quand tu branches)
    private func checkLowBattery(_ b: Battery) {
        if b.charging { lastLowAlert = 101; return }
        guard Prefs.shared.lowBattery else { return }
        for threshold in [10, 20] where b.level <= threshold && lastLowAlert > threshold {
            lastLowAlert = threshold
            showBanner(.lowBattery(b.level), duration: 5)
            NSHapticFeedbackManager.defaultPerformer.perform(.levelChange, performanceTime: .now)
            return
        }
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

extension NotchModel {
    /// Aperçu : chaque bannière à la suite, avec de fausses données
    func demoBanners() {
        previewWork.forEach { $0.cancel() }
        let banners: [Banner] = [
            .airpods(AirPodsInfo(name: "AirPods Pro", left: 82, right: 79, caseLevel: 54)),
            .notification(NotifInfo(app: "Messages", title: "Camille",
                                    body: tr("On se retrouve à 18 h ?", "See you at 6?"), icon: nil)),
            .charging(level: 64, minutes: 48),
            .lowBattery(18),
            .privacy(PrivacyState(mic: true, camera: true)),
            .download(tr("Vacances.zip", "Holiday.zip")),
            .update("9.9"),
        ]
        let step = 2.5
        previewWork = banners.enumerated().map { i, banner -> DispatchWorkItem in
            let w = DispatchWorkItem { [weak self] in self?.showBanner(banner, duration: step) }
            DispatchQueue.main.asyncAfter(deadline: .now() + Double(i) * step, execute: w)
            return w
        }
        // La Live Activity ferme la marche
        let last = DispatchWorkItem { [weak self] in
            if Prefs.shared.liveActivities { self?.demoLive() }
        }
        previewWork.append(last)
        DispatchQueue.main.asyncAfter(deadline: .now() + Double(banners.count) * step, execute: last)
    }

    /// Fausse Live Activity de 30 s (bouton « Tester » des réglages, ou --demo-live)
    func demoLive() {
        guard live?.key != "demo" else { return }   // une seule à la fois
        var left = 12 * 60 + 4
        let end = left - 30
        func make() -> LiveActivity {
            LiveActivity(key: "demo", app: tr("Livraison", "Delivery"), title: tr("Livraison", "Delivery"),
                         subtitle: tr("Arrive dans 12 min", "Arriving in 12 min"),
                         timer: String(format: "%d:%02d", left / 60, left % 60),
                         progress: 0.62, label: tr("Étape 2 sur 3", "Step 2 of 3"), icon: nil)
        }
        liveHidden = false
        let la = make()
        live = la
        showBanner(.live(la), duration: 5)
        Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] t in
            guard let self, self.live?.key == "demo" else { t.invalidate(); return }
            left -= 1
            if left <= end {
                t.invalidate()
                self.live = nil
                self.liveHidden = false
                return
            }
            let la = make()
            self.live = la
            if case .live? = self.banner { self.banner = .live(la) }
        }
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
                } else if let h = model.hud {
                    HUDView(hud: h, notchHeight: model.notch.height).transition(.opacity)
                } else if case .live(let la)? = model.banner, la.lead != nil || la.trail != nil {
                    LiveScoreView(activity: la, notchHeight: model.notch.height).transition(.opacity)
                } else if case .live(let la)? = model.banner {
                    LiveCanvas(activity: la, elements: LiveLayout.banner, designWidth: LiveLayout.bannerWidth,
                               notchHeight: model.notch.height).transition(.opacity)
                } else if let b = model.banner {
                    BannerView(banner: b, notchHeight: model.notch.height).transition(.opacity)
                } else if model.liveShown, let la = model.live, la.lead != nil || la.trail != nil {
                    LiveSidesCompact(activity: la, notchWidth: model.notch.width, wing: LiveLayout.wing)
                        .transition(.opacity)
                } else if model.liveShown, let la = model.live {
                    LiveCanvas(activity: la, elements: LiveLayout.compact, designWidth: LiveLayout.compactWidth,
                               notchHeight: model.notch.height, compact: true).transition(.opacity)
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
        .animation(notchSpring, value: model.liveShown)
        .animation(notchSpring, value: model.hud != nil)
    }
}

// Volume / luminosité : remplace le HUD de macOS
struct HUDView: View {
    let hud: HUDState
    let notchHeight: CGFloat

    private var shown: Float { hud.muted ? 0 : hud.value }

    private var icon: String {
        switch hud.kind {
        case .brightness:
            return hud.value < 0.5 ? "sun.min.fill" : "sun.max.fill"
        case .volume:
            if hud.muted || hud.value <= 0 { return "speaker.slash.fill" }
            if hud.value < 0.34 { return "speaker.wave.1.fill" }
            if hud.value < 0.67 { return "speaker.wave.2.fill" }
            return "speaker.wave.3.fill"
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            Color.clear.frame(height: notchHeight)
            HStack(spacing: 10) {
                Image(systemName: icon)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 22)
                GeometryReader { g in
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.white.opacity(0.18))
                        Capsule().fill(Color.white).frame(width: g.size.width * CGFloat(shown))
                    }
                }
                .frame(height: 6)
                .animation(.easeOut(duration: 0.12), value: shown)
                Text("\(Int((shown * 100).rounded()))")
                    .font(.system(size: 12, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(.white.opacity(0.9))
                    .frame(width: 26, alignment: .trailing)
            }
            .padding(.horizontal, 18)
            .frame(maxHeight: .infinity)
        }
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
                case .charging(let level, let minutes): ChargingCard(level: level, minutes: minutes)
                case .privacy(let s): PrivacyCard(state: s)
                case .update(let v): UpdateCard(version: v)
                case .download(let name): DownloadCard(name: name)
                case .live: EmptyView()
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
                Text(tr("Connectés", "Connected")).font(.system(size: 12)).foregroundStyle(.white.opacity(0.75))
            }
            .foregroundStyle(.white)
            Spacer(minLength: 0)
            if let l = info.left { BatteryRing(value: l, label: tr("G", "L")) }
            if let r = info.right { BatteryRing(value: r, label: tr("D", "R")) }
            if let c = info.caseLevel { BatteryRing(value: c, label: tr("Boîtier", "Case")) }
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
                Text(tr("Batterie faible", "Low battery")).font(.system(size: 13, weight: .semibold)).foregroundStyle(.white)
                Text(tr("Branche ton chargeur", "Plug in your charger")).font(.system(size: 12)).foregroundStyle(.white.opacity(0.75))
            }
            Spacer(minLength: 0)
            Text(tr("\(level) %", "\(level)%"))
                .font(.system(size: 20, weight: .bold, design: .rounded))
                .foregroundStyle(.red)
                .monospacedDigit()
        }
        .onAppear {
            withAnimation(.easeInOut(duration: 0.7).repeatForever(autoreverses: true)) { pulse = true }
        }
    }
}

struct ChargingCard: View {
    let level: Int
    let minutes: Int?
    @State private var fill = false
    @State private var glow = false

    private var subtitle: String {
        if level >= 100 { return tr("Batterie pleine", "Fully charged") }
        guard let m = minutes else { return tr("Calcul du temps restant…", "Calculating time left…") }
        let mm = String(format: "%02d", m % 60)
        return m >= 60 ? tr("Pleine dans \(m / 60) h \(mm)", "Full in \(m / 60) h \(mm)")
                       : tr("Pleine dans \(m) min", "Full in \(m) min")
    }

    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: "bolt.fill")
                .font(.system(size: 26, weight: .bold))
                .foregroundStyle(.green)
                .shadow(color: .green.opacity(glow ? 0.9 : 0.2), radius: glow ? 12 : 3)
                .scaleEffect(fill ? 1 : 0.4)
                .frame(width: 34)
            VStack(alignment: .leading, spacing: 2) {
                Text(tr("En charge", "Charging")).font(.system(size: 13, weight: .semibold)).foregroundStyle(.white)
                Text(subtitle).font(.system(size: 12)).foregroundStyle(.white.opacity(0.75))
            }
            Spacer(minLength: 0)
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: 6)
                    .stroke(Color.white.opacity(0.35), lineWidth: 1.5)
                    .frame(width: 48, height: 24)
                RoundedRectangle(cornerRadius: 3.5)
                    .fill(Color.green)
                    .frame(width: max(4, 42 * CGFloat(fill ? level : 0) / 100), height: 18)
                    .padding(.leading, 3)
            }
            Text(tr("\(level) %", "\(level)%"))
                .font(.system(size: 18, weight: .bold, design: .rounded))
                .foregroundStyle(.green)
                .monospacedDigit()
        }
        .onAppear {
            withAnimation(.spring(response: 0.6, dampingFraction: 0.7)) { fill = true }
            withAnimation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true)) { glow = true }
        }
    }
}

struct PrivacyDots: View {
    let state: PrivacyState

    var body: some View {
        HStack(spacing: 3) {
            if state.mic { Circle().fill(Color.orange).frame(width: 6, height: 6) }
            if state.camera { Circle().fill(Color.green).frame(width: 6, height: 6) }
        }
    }
}

struct PrivacyCard: View {
    let state: PrivacyState

    private var title: String {
        if state.mic && state.camera { return tr("Micro et caméra actifs", "Microphone and camera in use") }
        return state.camera ? tr("Caméra active", "Camera in use") : tr("Micro actif", "Microphone in use")
    }

    var body: some View {
        HStack(spacing: 12) {
            Group {
                if let app = state.apps.first {
                    Image(nsImage: NSWorkspace.shared.icon(forFile: app.path)).resizable()
                } else {
                    Image(systemName: state.camera ? "video.fill" : "mic.fill")
                        .font(.system(size: 22))
                        .foregroundStyle(state.camera ? Color.green : Color.orange)
                }
            }
            .frame(width: 34, height: 34)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 13, weight: .semibold)).foregroundStyle(.white)
                Text(state.apps.isEmpty ? tr("Utilisé par une application", "Used by an app") : state.appNames.joined(separator: ", "))
                    .font(.system(size: 12))
                    .foregroundStyle(.white.opacity(0.75))
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
            PrivacyDots(state: state)
        }
    }
}

struct DownloadCard: View {
    let name: String
    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: "arrow.down.circle.fill")
                .font(.system(size: 28, weight: .medium))
                .foregroundStyle(.green)
            VStack(alignment: .leading, spacing: 2) {
                Text(tr("Téléchargement terminé", "Download complete")).font(.system(size: 13, weight: .semibold)).foregroundStyle(.white)
                Text(name).font(.system(size: 12)).foregroundStyle(.white.opacity(0.75)).lineLimit(1).truncationMode(.middle)
            }
            Spacer(minLength: 0)
        }
    }
}

struct UpdateCard: View {
    let version: String

    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: "arrow.down.circle.fill")
                .font(.system(size: 28))
                .foregroundStyle(.green)
            VStack(alignment: .leading, spacing: 2) {
                Text(tr("Mise à jour \(version) disponible", "Update \(version) available")).font(.system(size: 13, weight: .semibold)).foregroundStyle(.white)
                Text(tr("Ouvre le notch pour voir la version", "Open the notch to view it")).font(.system(size: 12)).foregroundStyle(.white.opacity(0.75))
            }
            Spacer(minLength: 0)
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
                Text("\(value)").font(.system(size: 11, weight: .bold)).foregroundStyle(.white)
            }
            .frame(width: 32, height: 32)
            if !label.isEmpty {
                Text(label).font(.system(size: 11, weight: .medium)).foregroundStyle(.white.opacity(0.85))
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
                Text(info.app).font(.system(size: 12)).foregroundStyle(.white.opacity(0.75)).lineLimit(1)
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
        if model.isActive {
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
        } else if model.privacy.active {
            if let app = model.privacy.apps.first {
                Image(nsImage: NSWorkspace.shared.icon(forFile: app.path))
                    .resizable()
                    .frame(width: 18, height: 18)
            } else {
                Image(systemName: model.privacy.camera ? "video.fill" : "mic.fill")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(model.privacy.camera ? Color.green : Color.orange)
                    .frame(width: 20, height: 20)
            }
        }
    }

    @ViewBuilder private var right: some View {
        HStack(spacing: 6) {
            if model.isActive {
                Equalizer(audio: model.audio, playing: true,
                          color: model.track?.isPlaying == true ? model.accent : .white)
            } else if !model.shelf.isEmpty {
                Text("\(model.shelf.count)")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white)
            }
            if model.privacy.active { PrivacyDots(state: model.privacy) }
        }
    }
}

// Notch ouvert
// Live Activity : disposition dessinée dans l'Atelier Live Activities (points, encoche de 32 pt)
struct LiveEl: Identifiable {
    enum Kind { case icon, title, sub, timer, progress, label, close }
    let kind: Kind
    let rect: CGRect
    var font: CGFloat = 12
    var id: String { "\(kind)-\(rect.minX)-\(rect.minY)" }
    var isText: Bool { [.title, .sub, .label].contains(kind) }
}

enum LiveLayout {
    static let wing: CGFloat = 48
    static let designNotch: CGFloat = 32
    static let compactWidth: CGFloat = 246
    static let bannerWidth: CGFloat = 440
    static let expandedWidth: CGFloat = 480

    static let compact: [LiveEl] = [
        LiveEl(kind: .icon, rect: CGRect(x: 17, y: 5, width: 20, height: 20)),
        LiveEl(kind: .timer, rect: CGRect(x: 204, y: 8, width: 37, height: 15), font: 13),
    ]
    static let banner: [LiveEl] = [
        LiveEl(kind: .icon, rect: CGRect(x: 46, y: 19, width: 53, height: 55)),
        LiveEl(kind: .title, rect: CGRect(x: 178, y: 38, width: 84, height: 27), font: 20),
        LiveEl(kind: .sub, rect: CGRect(x: 174, y: 65, width: 95, height: 16), font: 12),
        LiveEl(kind: .timer, rect: CGRect(x: 344, y: 26, width: 72, height: 42), font: 25),
    ]
    static let expanded: [LiveEl] = [
        LiveEl(kind: .icon, rect: CGRect(x: 34, y: 38, width: 40, height: 40)),
        LiveEl(kind: .title, rect: CGRect(x: 199, y: 42, width: 84, height: 25), font: 20),
        LiveEl(kind: .sub, rect: CGRect(x: 193, y: 65, width: 95, height: 20), font: 12),
        LiveEl(kind: .timer, rect: CGRect(x: 368, y: 48, width: 74, height: 27), font: 25),
        LiveEl(kind: .progress, rect: CGRect(x: 24, y: 104, width: 432, height: 6)),
        LiveEl(kind: .label, rect: CGRect(x: 211, y: 120, width: 72, height: 19), font: 12),
        LiveEl(kind: .close, rect: CGRect(x: 434, y: 8, width: 22, height: 22)),
    ]

    /// Les cadres de texte ont la taille du texte d'exemple : on les élargit autour de leur centre
    /// jusqu'aux éléments voisins (icône, minuteur…), pour les titres plus longs.
    static func textRect(_ el: LiveEl, in all: [LiveEl], width: CGFloat) -> CGRect {
        let r = el.rect, c = r.midX
        var left: CGFloat = 12, right = width - 12
        for o in all where !o.isText && o.kind != .progress {
            let q = o.rect
            guard q.maxY > r.minY, q.minY < r.maxY else { continue }
            if q.maxX <= c { left = max(left, q.maxX + 10) }
            if q.minX >= c { right = min(right, q.minX - 10) }
        }
        let half = max(r.width / 2, min(c - left, right - c))
        return CGRect(x: c - half, y: r.minY, width: half * 2, height: r.height)
    }
}

let liveOrange = Color(red: 1, green: 0.624, blue: 0.039)

struct LiveCanvas: View {
    let activity: LiveActivity
    let elements: [LiveEl]
    let designWidth: CGFloat
    let notchHeight: CGFloat
    var compact = false
    var onClose: (() -> Void)?

    private var visible: [LiveEl] {
        elements.filter { el in
            switch el.kind {
            case .sub: return !activity.subtitle.isEmpty
            case .progress: return activity.progress != nil
            case .label: return activity.label != nil
            case .close: return onClose != nil
            default: return true
            }
        }
    }

    var body: some View {
        GeometryReader { g in
            ZStack(alignment: .topLeading) {
                ForEach(visible) { el in
                    let r = place(el, width: g.size.width)
                    view(el)
                        .frame(width: r.width, height: r.height)
                        .offset(x: r.minX, y: r.minY)
                }
            }
            .frame(width: g.size.width, height: g.size.height, alignment: .topLeading)
        }
    }

    /// Coordonnées de l'atelier → vraie encoche (largeur et hauteur de l'encoche varient selon le Mac)
    private func place(_ el: LiveEl, width: CGFloat) -> CGRect {
        var r = el.isText ? LiveLayout.textRect(el, in: visible, width: designWidth) : el.rect
        // Les vraies encoches font au moins 32 pt ; l'encoche virtuelle peut être plus basse
        let dy = max(0, notchHeight - LiveLayout.designNotch)
        if compact {
            // ailes : à gauche on garde x, à droite on s'accroche au bord droit
            if r.midX > designWidth / 2 { r.origin.x = width - (designWidth - r.minX) }
            r.origin.y += dy / 2
        } else {
            let sx = width / designWidth
            r = CGRect(x: r.minX * sx, y: r.minY, width: r.width * sx, height: r.height)
            if r.minY >= LiveLayout.designNotch { r.origin.y += dy }
        }
        return r
    }

    @ViewBuilder private func view(_ el: LiveEl) -> some View {
        switch el.kind {
        case .icon:
            LiveIcon(image: activity.icon)
        case .title:
            Text(activity.title)
                .font(.system(size: el.font, weight: .semibold))
                .foregroundStyle(.white)
                .lineLimit(1).minimumScaleFactor(0.6)
        case .sub:
            Text(activity.subtitle)
                .font(.system(size: el.font))
                .foregroundStyle(Color(white: 0.63))
                .lineLimit(1).minimumScaleFactor(0.8)
        case .label:
            Text(activity.label ?? "")
                .font(.system(size: el.font, weight: .medium))
                .foregroundStyle(.white)
                .lineLimit(1).minimumScaleFactor(0.8)
        case .timer:
            if let t = activity.timer {
                Text(t)
                    .font(.system(size: el.font, weight: .semibold))
                    .monospacedDigit()
                    .foregroundStyle(liveOrange)
                    .lineLimit(1).minimumScaleFactor(0.5)
            }
        case .progress:
            GeometryReader { g in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color(white: 0.23))
                    Capsule().fill(liveOrange).frame(width: g.size.width * CGFloat(activity.progress ?? 0))
                }
            }
            .animation(.easeOut(duration: 0.3), value: activity.progress)
        case .close:
            Button(action: { onClose?() }) {
                ZStack {
                    Circle().fill(Color(white: 0.17))
                    Image(systemName: "xmark").font(.system(size: 10, weight: .bold)).foregroundStyle(Color(white: 0.82))
                }
            }
            .buttonStyle(.plain)
            .help(tr("Masquer cette Live Activity", "Hide this Live Activity"))
        }
    }
}

/// Bannière / encoche ouverte pour un score : logos de part et d'autre, score au centre, nom de l'app au-dessus
struct LiveScoreView: View {
    let activity: LiveActivity
    let notchHeight: CGFloat
    var onClose: (() -> Void)?

    var body: some View {
        VStack(spacing: 0) {
            Color.clear.frame(height: notchHeight)
            HStack(spacing: 0) {
                logo(activity.leadLogo)
                VStack(spacing: 2) {
                    if !activity.app.isEmpty {
                        Text(activity.app)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(Color(white: 0.75))
                            .lineLimit(1)
                    }
                    HStack(spacing: 14) {
                        score(activity.lead)
                        Text("–").font(.system(size: 26, weight: .semibold)).foregroundStyle(Color(white: 0.45))
                        score(activity.trail)
                    }
                }
                .frame(maxWidth: .infinity)
                logo(activity.trailLogo)
            }
            .padding(.horizontal, 34)
            .frame(maxHeight: .infinity)
        }
        .overlay(alignment: .topTrailing) {
            if let onClose {
                Button(action: onClose) {
                    ZStack {
                        Circle().fill(Color(white: 0.17))
                        Image(systemName: "xmark").font(.system(size: 10, weight: .bold)).foregroundStyle(Color(white: 0.82))
                    }
                    .frame(width: 22, height: 22)
                }
                .buttonStyle(.plain)
                .help(tr("Masquer cette Live Activity", "Hide this Live Activity"))
                .padding(.top, 8).padding(.trailing, 22)
            }
        }
    }

    private func score(_ s: String?) -> some View {
        Text(s ?? "")
            .font(.system(size: 32, weight: .bold, design: .rounded))
            .monospacedDigit()
            .foregroundStyle(.white)
            .contentTransition(.numericText())
            .animation(.snappy, value: s)
    }

    @ViewBuilder private func logo(_ img: NSImage?) -> some View {
        if let img {
            Image(nsImage: img).resizable().interpolation(.high).aspectRatio(contentMode: .fit)
                .frame(width: 38, height: 38)
        }
    }
}

/// Encoche compacte façon Dynamic Island : côté gauche de la pastille dans l'aile gauche, côté droit dans l'aile droite
struct LiveSidesCompact: View {
    let activity: LiveActivity
    let notchWidth: CGFloat
    let wing: CGFloat

    var body: some View {
        HStack(spacing: 0) {
            side(activity.lead, icon: true).frame(width: wing)
            Spacer(minLength: notchWidth)
            side(activity.trail, icon: false).frame(width: wing)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder private func side(_ text: String?, icon: Bool) -> some View {
        HStack(spacing: 5) {
            if icon, let img = activity.leadLogo {
                Image(nsImage: img).resizable().aspectRatio(contentMode: .fit).frame(width: 18, height: 18)
            }
            Text(text ?? "")
                .font(.system(size: 15, weight: .bold))
                .monospacedDigit()
                .foregroundStyle(.white)
                .lineLimit(1).minimumScaleFactor(0.5)
                .contentTransition(.numericText())
            if !icon, let img = activity.trailLogo {
                Image(nsImage: img).resizable().aspectRatio(contentMode: .fit).frame(width: 18, height: 18)
            }
        }
        .animation(.snappy, value: text)
    }
}

struct LiveIcon: View {
    let image: NSImage?

    var body: some View {
        GeometryReader { g in
            let s = min(g.size.width, g.size.height)
            Group {
                if let image {
                    Image(nsImage: image).resizable().aspectRatio(contentMode: .fit)
                } else {
                    Color.clear      // pas de vraie icône → rien, plutôt qu'une icône inventée
                }
            }
            .frame(width: s, height: s)
            .frame(width: g.size.width, height: g.size.height)
        }
    }
}

struct ExpandedView: View {
    @ObservedObject var model: NotchModel

    var body: some View {
        Group {
            if model.liveShown, let la = model.live, la.lead != nil || la.trail != nil {
                LiveScoreView(activity: la, notchHeight: model.notch.height) {
                    withAnimation(notchSpring) { model.liveHidden = true }
                }
            } else if model.liveShown, let la = model.live {
                LiveCanvas(activity: la, elements: LiveLayout.expanded, designWidth: LiveLayout.expandedWidth,
                           notchHeight: model.notch.height) {
                    withAnimation(notchSpring) { model.liveHidden = true }
                }
            } else {
                content
            }
        }
        .contextMenu { menu }
    }

    @ViewBuilder private var content: some View {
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
    }

    @ViewBuilder private var menu: some View {
        Button(tr("Réglages…", "Settings…")) { SettingsWindow.show(model: model) }
        if let v = model.updateVersion {
            Button(tr("Voir la mise à jour \(v) sur GitHub", "View update \(v) on GitHub")) { Updater.shared.openRelease() }
        }
        Button((model.launchAtLogin ? "✓ " : "") + tr("Lancer au démarrage", "Launch at login")) {
            model.toggleLaunchAtLogin()
        }
        Divider()
        Button(tr("Quitter NotchIsland", "Quit NotchIsland")) { NSApp.terminate(nil) }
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
            if let v = model.updateVersion {
                Button { Updater.shared.openRelease() } label: {
                    Label(v, systemImage: "arrow.down.circle.fill").foregroundStyle(.green)
                }
                .buttonStyle(.plain)
                .help(tr("Voir la mise à jour \(v) sur GitHub", "View update \(v) on GitHub"))
            }
            if model.privacy.active { PrivacyDots(state: model.privacy) }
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
                    .frame(width: 38, alignment: .trailing)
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
                    .frame(width: 38, alignment: .leading)
            }
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(.white.opacity(0.75))
        }
    }
}

struct EmptyMedia: View {
    @ObservedObject var model: NotchModel

    var body: some View {
        HStack(spacing: 10) {
            if model.audioActive {
                Image(systemName: "speaker.wave.2.fill")
                Text(tr("Son en cours", "Audio playing"))
                Equalizer(audio: model.audio, playing: true, color: .white)
            } else {
                Image(systemName: "music.note.list")
                Text(tr("Rien en lecture", "Nothing playing"))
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
                    Text(tr("Dépose tes fichiers ici", "Drop your files here"))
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
                    smallButton("xmark", help: tr("Vider", "Clear")) { model.shelf.removeAll() }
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
                .font(.system(size: 11))
                .foregroundStyle(.white.opacity(0.9))
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(width: 58)
        }
        .onDrag { NSItemProvider(contentsOf: url) ?? NSItemProvider() }
        .onTapGesture(count: 2) { NSWorkspace.shared.open(url) }
        .contextMenu {
            Button(tr("Ouvrir", "Open")) { NSWorkspace.shared.open(url) }
            Button(tr("Afficher dans le Finder", "Show in Finder")) { NSWorkspace.shared.activateFileViewerSelecting([url]) }
            Button(tr("Retirer", "Remove")) { model.shelf.removeAll { $0 == url } }
        }
    }
}

func openApp(_ bundleID: String) {
    if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
        NSWorkspace.shared.openApplication(at: url, configuration: .init())
    }
}

// MARK: - Fenêtre de réglages

struct SettingsView: View {
    @ObservedObject var prefs: Prefs
    @ObservedObject var model: NotchModel
    @ObservedObject var updater: Updater

    var body: some View {
        Form {
            Section("Modules") {
                Toggle(tr("Musique (Spotify, Musique, Héon)", "Music (Spotify, Music, Héon)"), isOn: $prefs.music)
                if prefs.music {
                    ForEach(Player.all.filter { model.automationDenied.contains($0) }, id: \.self) { p in
                        Text(tr("Autorise NotchIsland à contrôler \(p.rawValue) dans Réglages Système › Confidentialité et sécurité › Automatisation.",
                                "Allow NotchIsland to control \(p.rawValue) in System Settings › Privacy & Security › Automation."))
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                }
                Toggle(tr("Téléchargements terminés", "Finished downloads"), isOn: $prefs.downloads)
                Toggle("Notifications", isOn: $prefs.notifications)
                Toggle(tr("AirPods et casques", "AirPods and headphones"), isOn: $prefs.airpods)
                Toggle(tr("Alerte batterie faible", "Low battery alert"), isOn: $prefs.lowBattery)
                Toggle(tr("Animation de charge", "Charging animation"), isOn: $prefs.charging)
                Toggle(tr("Indicateur micro et caméra", "Microphone and camera indicator"), isOn: $prefs.privacy)
                Toggle(tr("Volume et luminosité dans le notch", "Volume and brightness in the notch"), isOn: $prefs.hud)
                HStack {
                    Toggle(tr("Live Activities de l'iPhone", "iPhone Live Activities"), isOn: $prefs.liveActivities)
                    Spacer()
                    Button(tr("Tester", "Test")) { model.demoLive() }.disabled(!prefs.liveActivities || !model.islandVisible)
                }
                if prefs.liveActivities && !CGPreflightScreenCaptureAccess() {
                    HStack {
                        Text(tr("Logos (équipes…) : autoriser l'Enregistrement de l'écran.",
                                "Logos (teams…): allow Screen Recording.")).font(.caption)
                        Spacer()
                        Button(tr("Autoriser", "Allow")) { _ = CGRequestScreenCaptureAccess() }
                    }
                }
                Button(tr("Aperçu des bannières", "Preview the banners")) { model.demoBanners() }
                    .disabled(!model.islandVisible)
                if (prefs.hud || prefs.notifications || prefs.liveActivities) && !AXIsProcessTrusted() {
                    Text(tr("Autorise NotchIsland dans Réglages Système › Confidentialité › Accessibilité.",
                            "Allow NotchIsland in System Settings › Privacy & Security › Accessibility."))
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            }
            Section(tr("Ouverture au survol", "Open on hover")) {
                slider(tr("Délai avant ouverture", "Delay before opening"), value: $prefs.hoverDelay, range: 0...0.6, step: 0.05)
                slider(tr("Ignorer après une frappe", "Ignore after typing"), value: $prefs.typingGuard, range: 0...2, step: 0.1)
            }
            Section(tr("Général", "General")) {
                Toggle(tr("Lancer au démarrage", "Launch at login"), isOn: Binding(get: { model.launchAtLogin },
                                                                                   set: { _ in model.toggleLaunchAtLogin() }))
                Toggle(tr("Encoche virtuelle (Mac sans encoche ou capot fermé)",
                          "Virtual notch (Mac without a notch, or lid closed)"), isOn: $prefs.virtualNotch)
            }
            Section(tr("Mises à jour", "Updates")) {
                Toggle(tr("Vérifier automatiquement", "Check automatically"), isOn: $prefs.autoUpdate)
                HStack {
                    Text("Version \(updater.current)").foregroundStyle(.secondary)
                    Spacer()
                    updateControls
                }
            }
            HStack {
                Spacer()
                Button(tr("Quitter NotchIsland", "Quit NotchIsland")) { NSApp.terminate(nil) }
            }
        }
        .formStyle(.grouped)
        .frame(width: 460, height: 640)
    }

    @ViewBuilder private var updateControls: some View {
        switch updater.status {
        case .checking:
            ProgressView().controlSize(.small)
        case .available(let v):
            Button(tr("Voir la version \(v)", "View version \(v)")) { updater.openRelease() }.buttonStyle(.borderedProminent)
        case .upToDate:
            Text(tr("À jour", "Up to date")).foregroundStyle(.green)
            Button(tr("Vérifier", "Check")) { updater.check(silent: false) }
        case .failed(let msg):
            Text(msg).foregroundStyle(.red)
            Button(tr("Réessayer", "Retry")) { updater.check(silent: false) }
        case .idle:
            Button(tr("Vérifier", "Check")) { updater.check(silent: false) }
        }
    }

    private func slider(_ title: String, value: Binding<Double>, range: ClosedRange<Double>, step: Double) -> some View {
        LabeledContent(title) {
            HStack {
                Slider(value: value, in: range, step: step).frame(width: 160)
                Text(String(format: "%.2f s", value.wrappedValue).replacingOccurrences(of: ".", with: tr(",", ".")))
                    .monospacedDigit()
                    .frame(width: 52, alignment: .trailing)
            }
        }
    }
}

enum SettingsWindow {
    private static var window: NSWindow?

    static func show(model: NotchModel) {
        if window == nil {
            let host = NSHostingController(rootView: SettingsView(prefs: .shared, model: model, updater: .shared))
            let w = NSWindow(contentViewController: host)
            w.title = tr("Réglages NotchIsland", "NotchIsland Settings")
            w.styleMask = [.titled, .closable]
            w.isReleasedWhenClosed = false
            w.center()
            window = w
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }
}

// MARK: - Accueil (premier lancement)

struct WelcomeView: View {
    @ObservedObject var prefs: Prefs
    @ObservedObject var model: NotchModel
    let done: () -> Void

    private var hasNotch: Bool { NSScreen.screens.contains { $0.safeAreaInsets.top > 0 } }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text(tr("Bienvenue dans NotchIsland", "Welcome to NotchIsland")).font(.title2.bold())
                Text(tr("macOS va te demander certaines autorisations. Voici à quoi elles servent.",
                        "macOS will ask you for a few permissions. Here is what they are for."))
                    .foregroundStyle(.secondary)
            }
            VStack(alignment: .leading, spacing: 12) {
                row("accessibility", tr("Accessibilité", "Accessibility"),
                    tr("Pour afficher tes notifications et Live Activities, et gérer les touches de volume et de luminosité.",
                       "To show your notifications and Live Activities, and handle the volume and brightness keys."))
                row("music.note", tr("Automatisation", "Automation"),
                    tr("Pour lire le morceau en cours et contrôler la lecture.",
                       "To read the current track and control playback."))
                row("waveform", tr("Enregistrement audio", "Audio recording"),
                    tr("Pour animer l'onde avec le niveau du son ; rien n'est enregistré.",
                       "To animate the wave with the sound level; nothing is recorded."))
                row("airpodspro", "Bluetooth",
                    tr("Pour afficher la batterie de tes AirPods à la connexion.",
                       "To show your AirPods battery when they connect."))
                row("rectangle.dashed.badge.record", tr("Enregistrement de l'écran (facultatif)", "Screen Recording (optional)"),
                    tr("Pour recopier les logos des Live Activities, par exemple ceux des équipes.",
                       "To copy the logos from Live Activities, such as team logos."))
            }
            if !hasNotch {
                Toggle(tr("Afficher une encoche virtuelle (aucun écran à encoche détecté)",
                          "Show a virtual notch (no screen with a notch detected)"), isOn: $prefs.virtualNotch)
            }
            HStack {
                Button(tr("Voir l'aperçu", "Show preview")) { model.demoBanners() }
                    .disabled(!model.islandVisible)
                Spacer()
                Button(tr("Continuer", "Continue"), action: done).keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
        .frame(width: 460)
    }

    private func row(_ icon: String, _ name: String, _ why: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: icon).font(.system(size: 18)).frame(width: 26)
            VStack(alignment: .leading, spacing: 2) {
                Text(name).font(.system(size: 13, weight: .semibold))
                Text(why).font(.system(size: 12)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

enum WelcomeWindow {
    private static var window: NSWindow?
    private static var observer: NSObjectProtocol?

    /// `onClose` est appelé que l'on clique sur Continuer ou sur la croix
    static func show(model: NotchModel, onClose: @escaping () -> Void) {
        let view = WelcomeView(prefs: .shared, model: model) { window?.close() }
        let w = NSWindow(contentViewController: NSHostingController(rootView: view))
        w.title = "NotchIsland"
        w.styleMask = [.titled, .closable]
        w.isReleasedWhenClosed = false
        w.center()
        window = w
        observer = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification,
                                                          object: w, queue: .main) { _ in
            if let observer { NotificationCenter.default.removeObserver(observer) }
            observer = nil
            onClose()
        }
        NSApp.activate(ignoringOtherApps: true)
        w.makeKeyAndOrderFront(nil)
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
    let liveWatcher = LiveActivityWatcher()
    let prefs = Prefs.shared
    let mediaKeys = MediaKeyTap()
    let privacyMonitor = PrivacyMonitor()
    var bag: Set<AnyCancellable> = []
    var lastBTName: String?

    /// Double-clic sur l'appli alors qu'elle tourne déjà → réglages
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        SettingsWindow.show(model: model)
        return false
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Une seule instance
        let me = NSRunningApplication.current
        if NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "")
            .contains(where: { $0.processIdentifier != me.processIdentifier }) {
            NSApp.terminate(nil)
            return
        }

        // Tout premier lancement (pas une mise à jour) : accueil à montrer, jusqu'à ce qu'il soit fermé
        if !UserDefaults.standard.bool(forKey: "didSetupLoginItem") {
            UserDefaults.standard.set(true, forKey: "welcomePending")
        }
        model.onboarding = UserDefaults.standard.bool(forKey: "welcomePending")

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

        layout()   // affiche le panneau s'il y a un écran à encoche, ou si l'encoche virtuelle est activée
        prefs.$virtualNotch.dropFirst().sink { [weak self] _ in
            DispatchQueue.main.async { self?.layout() }   // après l'enregistrement de la nouvelle valeur
        }.store(in: &bag)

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
        for p in Player.all {
            dnc.addObserver(self, selector: #selector(playerChanged(_:)), name: Notification.Name(p.notification), object: nil)
        }
        // Téléchargement terminé (Héon, Safari…) : petite bannière avec le nom du fichier
        dnc.addObserver(self, selector: #selector(downloadFinished(_:)), name: Notification.Name("com.apple.DownloadFileFinished"), object: nil)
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
        notifs.onNotification = { [weak self] n in
            guard let self, self.prefs.notifications else { return }
            self.model.showBanner(.notification(n), duration: 4.5)
        }
        if !model.onboarding { notifs.start() }   // sinon après l'accueil

        // Live Activities de l'iPhone (pastille de la barre des menus) → dans l'encoche
        liveWatcher.onChange = { [weak self] la in
            guard let self else { return }
            let old = self.model.live
            self.model.live = la
            guard let la else {
                self.model.liveHidden = false
                if case .live? = self.model.banner { self.model.banner = nil }
                return
            }
            if old?.key != la.key { self.model.liveHidden = false }
            if self.model.liveHidden { return }
            if old?.key != la.key || old?.content != la.content {
                self.model.showBanner(.live(la), duration: 5)
            } else if case .live? = self.model.banner {
                self.model.banner = .live(la)          // minuteur à jour pendant la bannière
            }
        }
        liveWatcher.enabled = prefs.liveActivities
        liveWatcher.start()
        prefs.$liveActivities.dropFirst().sink { [weak self] on in
            self?.liveWatcher.enabled = on
            if !on { self?.model.live = nil }
        }.store(in: &bag)
        if CommandLine.arguments.contains("--demo-score") {
            // Score simulé (sans logos) : bannière puis encoche compacte, un but au bout de 8 s
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
                guard let self else { return }
                var la = LiveActivity(key: "demo-score", app: "Forza Live", title: "6 – 1", subtitle: "",
                                      timer: nil, progress: nil, label: nil, icon: nil, lead: "6", trail: "1")
                self.model.live = la
                self.model.showBanner(.live(la), duration: 5)
                DispatchQueue.main.asyncAfter(deadline: .now() + 8) { la.trail = "2"; self.model.live = la }
                DispatchQueue.main.asyncAfter(deadline: .now() + 20) { self.model.live = nil }
            }
        }
        if CommandLine.arguments.contains("--demo-live") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.model.demoLive() }
        }

        // Volume / luminosité : on avale les touches → plus de HUD macOS
        mediaKeys.handler = { [weak self] key, down, flags in
            self?.handleMediaKey(key, down: down, flags: flags) ?? false
        }
        prefs.$hud.sink { [weak self] on in
            if on { self?.mediaKeys.start() } else { self?.mediaKeys.stop() }
        }.store(in: &bag)

        // Micro / caméra
        privacyMonitor.onChange = { [weak self] s in
            guard let self else { return }
            let wasActive = self.model.privacy
            self.model.privacy = s
            if (s.mic && !wasActive.mic) || (s.camera && !wasActive.camera) {
                self.model.showBanner(.privacy(s), duration: 3.5)
            }
        }
        privacyMonitor.enabled = prefs.privacy
        privacyMonitor.start()
        prefs.$privacy.dropFirst().sink { [weak self] on in self?.privacyMonitor.enabled = on }.store(in: &bag)

        // Musique désactivée / réactivée
        prefs.$music.dropFirst().sink { [weak self] _ in
            DispatchQueue.main.async { self?.model.refreshMedia() }
        }.store(in: &bag)

        // Mises à jour : au démarrage puis toutes les 6 h
        Updater.shared.onAvailable = { [weak self] v in
            guard let self else { return }
            self.model.updateVersion = v
            let key = "update.notified"
            if UserDefaults.standard.string(forKey: key) != v {
                UserDefaults.standard.set(v, forKey: key)
                self.model.showBanner(.update(v), duration: 5)
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 20) { [weak self] in self?.checkUpdates() }
        addTimer(6 * 3600, tolerance: 600, #selector(checkUpdates))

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

        if model.onboarding {
            WelcomeWindow.show(model: model) { [weak self] in self?.finishOnboarding() }
        }
    }

    private func finishOnboarding() {
        UserDefaults.standard.set(false, forKey: "welcomePending")
        model.onboarding = false
        notifs.start()
        model.refreshMedia()
    }

    func outputChanged() {
        let name = Bluetooth.outputName()
        defer { lastBTName = name }
        guard prefs.airpods, let name, name != lastBTName else { return }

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

    @objc func tickAudio() { if !model.onboarding { model.audio.tick() } }

    @objc func downloadFinished(_ n: Notification) {
        guard prefs.downloads, let path = n.object as? String, !path.isEmpty else { return }
        let name = (path as NSString).lastPathComponent
        DispatchQueue.main.async { self.model.showBanner(.download(name), duration: 3.5) }
    }

    @objc func tickMediaSafety() {
        if Player.all.contains(where: \.isRunning) || model.track != nil { model.refreshMedia() }
        // L'Accessibilité vient peut-être d'être accordée
        if prefs.hud, !mediaKeys.running { mediaKeys.start() }
    }

    @objc func checkUpdates() {
        guard prefs.autoUpdate else { return }
        Updater.shared.check(silent: true)
    }

    // MARK: Touches volume / luminosité

    private func handleMediaKey(_ key: MediaKey, down: Bool, flags: NSEvent.ModifierFlags) -> Bool {
        // Pas de notch visible → on laisse macOS afficher son HUD
        guard prefs.hud, screen != nil else { return false }
        // ⌥ + touche = ouvrir les Réglages Son / Moniteurs : on laisse faire macOS
        if flags.contains(.option), !flags.contains(.shift) { return false }
        let step: Float = flags.contains([.option, .shift]) ? 1 / 64 : 1 / 16

        func stepped(_ v: Float, _ dir: Float) -> Float {
            min(max(((v / step).rounded() + dir) * step, 0), 1)
        }

        switch key {
        case .volumeUp, .volumeDown, .mute:
            guard Volume.controllable else { return false }
            guard down else { return true }
            var level = Volume.level
            var muted = Volume.muted
            switch key {
            case .mute:
                muted.toggle()
            case .volumeUp:
                level = stepped(level, 1)
                muted = false
                Volume.set(level: level)
            default:
                level = stepped(level, -1)
                muted = level <= 0
                Volume.set(level: level)
            }
            Volume.set(muted: muted)
            model.showHUD(HUDState(kind: .volume, value: level, muted: muted))
        case .brightnessUp, .brightnessDown:
            guard let cur = Brightness.level else { return false }
            guard down else { return true }
            let v = stepped(cur, key == .brightnessUp ? 1 : -1)
            Brightness.set(v)
            model.showHUD(HUDState(kind: .brightness, value: v))
        }
        return true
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
        // Écran avec encoche (ex. MacBook) ; sinon écran principal si l'encoche virtuelle est activée ; sinon on se cache
        let notched = NSScreen.screens.first(where: { $0.safeAreaInsets.top > 0 })
        guard let target = notched ?? (prefs.virtualNotch ? NSScreen.screens.first : nil) else {
            screen = nil
            model.islandVisible = false
            cancelHover()
            model.expanded = false
            panel.ignoresMouseEvents = true
            panel.orderOut(nil)
            return
        }
        screen = target
        model.islandVisible = true
        let f = screen.frame
        if notched == nil {
            // Hauteur de la barre des menus, bornée (elle vaut 0 quand la barre est masquée)
            let bar = f.maxY - screen.visibleFrame.maxY
            model.notch = CGSize(width: 185, height: min(max(bar, 24), 32))
        } else if let l = screen.auxiliaryTopLeftArea, let r = screen.auxiliaryTopRightArea {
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
        CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .keyDown) < prefs.typingGuard
    }

    private var hoverWork: DispatchWorkItem?

    private func cancelHover() {
        hoverWork?.cancel()
        hoverWork = nil
    }

    private func setExpanded(_ inside: Bool) {
        model.expanded = inside
        if inside {
            model.banner = nil
            model.hud = nil
        }
        panel.ignoresMouseEvents = !inside
        if inside {
            NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
            if model.track != nil { model.refreshMedia() }
        }
    }

    private func rect(_ s: CGSize, pad: CGFloat = 0) -> NSRect {
        let f = screen.frame
        return NSRect(x: f.midX - s.width / 2 - pad, y: f.maxY - s.height - pad,
                      width: s.width + pad * 2, height: s.height + pad + 1)   // +1 : le bord haut de l'écran compte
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
        DispatchQueue.main.asyncAfter(deadline: .now() + max(prefs.hoverDelay, 0.01), execute: w)
    }
}

// MARK: - Démarrage

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
