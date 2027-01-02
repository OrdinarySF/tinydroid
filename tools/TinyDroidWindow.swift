import AppKit
import AVFoundation
import Accelerate
import IOSurface

// The link between the device and this window: a stream of messages of one byte for the kind, four for the length, and the rest.
// Writing and reading are on queues of their own, so neither waits for the other.
final class Link {
    let fd: Int32
    private static let writeQ = DispatchQueue(label: "tinydroid.link.write")
    private static let readQ = DispatchQueue(label: "tinydroid.link.read")
    init(fd: Int32) { self.fd = fd }

    func send(_ kind: UInt8, _ data: Data) {
        var packet = Data(capacity: 5 + data.count)
        packet.append(kind)
        let n = UInt32(data.count)
        packet.append(UInt8(n & 255)); packet.append(UInt8((n >> 8) & 255)); packet.append(UInt8((n >> 16) & 255)); packet.append(UInt8((n >> 24) & 255))
        packet.append(data)
        let fd = self.fd
        Link.writeQ.async { Link.writeAll(fd, packet) }
    }
    func send(_ text: String) { send(1, Data(text.utf8)) }

    private static func writeAll(_ fd: Int32, _ data: Data) {
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var off = 0
            while off < raw.count {
                let n = Darwin.write(fd, base + off, raw.count - off)
                if n > 0 { off += n; continue }
                if n < 0 && errno == EINTR { continue }
                return
            }
        }
    }
    private static func readFull(_ fd: Int32, _ buf: UnsafeMutablePointer<UInt8>, _ n: Int) -> Bool {
        var off = 0
        while off < n {
            let r = Darwin.read(fd, buf + off, n - off)
            if r > 0 { off += r; continue }
            if r < 0 && errno == EINTR { continue }
            return false
        }
        return true
    }
    func start(onMessage: @escaping (UInt8, Data) -> Void, onClose: @escaping () -> Void) {
        let fd = self.fd
        Link.readQ.async {
            while true {
                var head = [UInt8](repeating: 0, count: 5)
                let ok = head.withUnsafeMutableBufferPointer { b in Link.readFull(fd, b.baseAddress!, 5) }
                if !ok { break }
                let kind = head[0]
                let n = Int(UInt32(head[1]) | UInt32(head[2]) << 8 | UInt32(head[3]) << 16 | UInt32(head[4]) << 24)
                if n > 1 << 20 { break }
                var payload = Data(count: n)
                if n > 0 {
                    let ok2 = payload.withUnsafeMutableBytes { raw in Link.readFull(fd, raw.bindMemory(to: UInt8.self).baseAddress!, n) }
                    if !ok2 { break }
                }
                let k = kind, p = payload
                DispatchQueue.main.async { onMessage(k, p) }
            }
            DispatchQueue.main.async { onClose() }
        }
    }
}

final class Screen: NSView, NSWindowDelegate, NSApplicationDelegate {
    var link: Link?
    // The picture lies in memory that the window server reads itself, so nobody makes a copy of it. While it shows one surface the next picture goes into another.
    // `old`: the part of a surface that has changed since it was the one in front
    struct Sheet { let s: IOSurface; var old: NSRect }
    var sheets: [Sheet] = []
    var front = -1
    var size = NSSize.zero
    var shared: UnsafeMutableRawPointer?
    var sharedMapped = false
    let sharedSize = 16 << 20
    private func mapShared() -> UnsafeMutableRawPointer? {
        guard let s = ProcessInfo.processInfo.environment["TINYDROID_FRAME_FD"], let fd = Int32(s), fd >= 0 else { return nil }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o077 == 0,
              info.st_mode & S_IFMT == S_IFREG, info.st_size == sharedSize else { return nil }
        let p = mmap(nil, sharedSize, PROT_READ, MAP_SHARED, fd, 0)
        return p == MAP_FAILED ? nil : p
    }
    override init(frame: NSRect) {
        super.init(frame: frame)
        shared = mapShared()
        sharedMapped = shared != nil
        let l = CALayer()
        l.backgroundColor = .black
        l.isOpaque = true
        l.contentsGravity = .resizeAspect
        layer = l
        wantsLayer = true
    }
    required init?(coder: NSCoder) { fatalError("not used") }
    deinit { if sharedMapped, let p = shared { munmap(p, sharedSize) } }
    var audio: AVAudioEngine?, player: AVAudioPlayerNode?, format: AVAudioFormat?
    var queued = 0
    // Does the window fill the screen, is it on the way from one to the other, and what does somebody want? macOS takes no order while it is on the way.
    var isFull = false, turning = false, wish = false
    func fill(_ on: Bool) { wish = on; if !turning, isFull != on { window?.toggleFullScreen(nil) } }
    func arrived(_ full: Bool) {
        isFull = full; turning = false
        send(full ? "full 1" : "full 0")
        // (somebody has changed their mind meanwhile)
        if wish != full { DispatchQueue.main.async { self.fill(self.wish) } }
    }
    var closing = false
    var quitting = false
    override var acceptsFirstResponder: Bool { true }
    override var isFlipped: Bool { true }
    var area: NSRect {
        guard front >= 0 else { return .zero }
        let scale = min(bounds.width / size.width, bounds.height / size.height)
        let w = size.width * scale, h = size.height * scale
        return NSRect(x: (bounds.width - w) / 2, y: (bounds.height - h) / 2, width: w, height: h)
    }
    // How high the bar below the picture is
    static let bar: CGFloat = 44
    static func shapeSize(_ w: Int, _ h: Int, from old: (Int, Int), content: NSSize, room: NSSize) -> NSSize {
        guard w > 0, h > 0, room.width > 0, room.height > 0 else { return content }
        // Keep the same scale when the device turns; on the first frame the current height says how tall it may be.
        let zoom = old.0 > 0 && old.1 > 0 ? min(content.width / CGFloat(old.0), content.height / CGFloat(old.1)) : content.height / CGFloat(h)
        let k = min(zoom, room.width * 0.9 / CGFloat(w), room.height * 0.85 / CGFloat(h))
        return NSSize(width: max(1, (CGFloat(w) * k).rounded()), height: max(1, (CGFloat(h) * k).rounded()))
    }
    // The picture that the window has its shape from
    var shaped = (0, 0)
    func shape(_ w: Int, _ h: Int) {
        // (one that fills the screen keeps its size, and gets the shape when it is a window again)
        guard let window, !isFull, !turning else { return }
        var room = ((window.screen ?? NSScreen.main)?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900))
        let all = room
        room.size.height -= Screen.bar
        let size = Screen.shapeSize(w, h, from: shaped, content: bounds.size, room: room.size)
        shaped = (w, h)
        let before = window.frame
        window.setContentSize(NSSize(width: size.width, height: size.height + Screen.bar))
        // Around the same center, as far as the screen allows
        let after = window.frame
        let x = min(max(before.midX - after.width / 2, all.minX), all.maxX - after.width)
        let y = min(max(before.midY - after.height / 2, all.minY), all.maxY - after.height)
        window.setFrameOrigin(NSPoint(x: x, y: y))
    }
    // A picture of this shape in a window that somebody pulls from one size to another: the side that is pulled more says how big it gets.
    static func pulled(_ size: NSSize, from old: NSSize, to new: NSSize) -> NSSize {
        let (a, b) = (new.width / size.width, new.height / size.height)
        let k = max(abs(a - old.width / size.width) > abs(b - old.height / size.height) ? a : b, 160 / min(size.width, size.height))
        return NSSize(width: (size.width * k).rounded(), height: (size.height * k).rounded())
    }
    func windowWillResize(_ sender: NSWindow, to frameSize: NSSize) -> NSSize {
        guard front >= 0, !isFull, !turning else { return frameSize }
        var c = sender.contentRect(forFrameRect: NSRect(origin: .zero, size: frameSize)).size
        c.height -= Screen.bar
        var p = Screen.pulled(size, from: bounds.size, to: c)
        p.height += Screen.bar
        return sender.frameRect(forContentRect: NSRect(origin: .zero, size: p)).size
    }
    // A surface that can be written to, with everything in it that the one in front has. There are two: the window server may still read the one that is not in front, and then this waits a moment for it instead of taking another few megabytes.
    func back() -> Int? {
        var i = sheets.indices.first { $0 != front && !sheets[$0].s.isInUse }
        if i == nil {
            if sheets.count < 2 {
                guard let s = IOSurface(properties: [.width: Int(size.width), .height: Int(size.height), .bytesPerElement: 4, .pixelFormat: kCVPixelFormatType_32BGRA]) else { return nil }
                sheets.append(Sheet(s: s, old: NSRect(origin: .zero, size: size)))
                i = sheets.count - 1
            } else if let k = sheets.indices.first(where: { $0 != front }) {
                var spins = 0
                while sheets[k].s.isInUse && spins < 500 { usleep(200); spins += 1 }
                i = k
            }
        }
        guard let i else { return nil }
        let to = sheets[i].s, r = sheets[i].old
        to.lock(options: [], seed: nil)
        if front >= 0, !r.isEmpty {
            let from = sheets[front].s
            from.lock(options: .readOnly, seed: nil)
            for y in Int(r.minY)..<Int(r.maxY) { memcpy(to.baseAddress + y * to.bytesPerRow + Int(r.minX) * 4, from.baseAddress + y * from.bytesPerRow + Int(r.minX) * 4, Int(r.width) * 4) }
            from.unlock(options: .readOnly, seed: nil)
            sheets[i].old = .zero
        }
        return i
    }
    func show(_ i: Int, _ changed: NSRect) {
        for k in sheets.indices where k != i { sheets[k].old = sheets[k].old.union(changed) }
        sheets[i].old = .zero
        front = i
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.contents = sheets[i].s
        CATransaction.commit()
    }
    func send(_ text: String) { link?.send(text) }
    func room() -> String {
        guard let s = NSScreen.main ?? NSScreen.screens.first else { return "1440 900" }
        // (the title and the bar are not for the picture)
        let f = s.visibleFrame, k = s.backingScaleFactor
        return "\(Int(f.width * k)) \(Int((f.height - 28 - Screen.bar) * k))"
    }
    func connect() -> Bool {
        guard let s = ProcessInfo.processInfo.environment["TINYDROID_WINDOW_FD"], let fd = Int32(s), fd >= 0 else { return false }
        let l = Link(fd: fd)
        link = l
        l.start(onMessage: { [weak self] kind, data in self?.got(kind, data) }, onClose: { [weak self] in self?.closed() })
        l.send("screen " + room())
        l.send("sound")
        return true
    }
    func got(_ kind: UInt8, _ d: Data) {
        switch kind {
        case 1: handle(String(decoding: d, as: UTF8.self))
        case 2: sound(d)
        case 3:
            if frameData(d) { link?.send("ok") }
            else { NSLog("Invalid frame"); link = nil; closed() }
        case 4: buildMenu(String(decoding: d, as: UTF8.self))
        default: break
        }
    }
    func closed() {
        guard !quitting else { return }
        quitting = true
        NSApp.terminate(nil)
    }
    func handle(_ s: String) {
        let f = s.split(separator: Character("\0"), omittingEmptySubsequences: false).map(String.init)
        if s.hasPrefix("title ") { window?.title = String(s.dropFirst(6)) }
        else if s.hasPrefix("typing ") { typing = s.hasSuffix("1") }
        else if f[0] == "pick" { pick(f.count > 1 ? f[1] : "") }
        else if s == "toggle" { fill(!wish) }
        else if s.hasPrefix("fullscreen ") { if !turning { fill(s.hasSuffix("1")) } }
        else if s.hasPrefix("reveal ") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: String(s.dropFirst(7)))]) }
        else if f[0] == "askurl", f.count == 5, let window, let url = URL(string: f[2]), ["http", "https"].contains(url.scheme?.lowercased()) {
            let a = NSAlert()
            a.messageText = f[1]
            a.informativeText = String(f[2].prefix(300))
            a.addButton(withTitle: f[3])
            a.addButton(withTitle: f[4])
            // (the picture and the sound go on meanwhile)
            a.beginSheetModal(for: window) { if $0 == .alertFirstButtonReturn { NSWorkspace.shared.open(url) } }
        }
    }
    // Files go to the device as a path: the device copies them, where they belong.
    var picking = false
    static func isApp(_ u: URL) -> Bool { ["apk", "xapk", "apks", "apkm", "apk+"].contains(u.pathExtension.lowercased()) }
    // An app opens as soon as it is there, and nothing that comes behind it would arrive: it goes last, and alone.
    static func order(_ l: [URL]) -> [URL]? {
        let apps = l.filter(isApp)
        guard !l.isEmpty, apps.count < 2, l.allSatisfy({ (try? $0.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true }) else { return nil }
        return l.filter { !isApp($0) } + apps
    }
    func pick(_ say: String) {
        guard !picking, let window else { return }
        picking = true
        let panel = NSOpenPanel()
        panel.message = say
        panel.beginSheetModal(for: window) { answer in
            self.picking = false
            if answer == .OK { self.put(panel.urls) }
        }
    }
    func put(_ l: [URL]) {
        guard link != nil, let l = Screen.order(l) else { NSSound.beep(); return }
        for u in l { link?.send("file " + u.path) }
    }
    func dropped(_ s: NSDraggingInfo) -> [URL]? {
        Screen.order(s.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? [])
    }
    override func draggingEntered(_ s: NSDraggingInfo) -> NSDragOperation { dropped(s) == nil ? [] : .copy }
    override func performDragOperation(_ s: NSDraggingInfo) -> Bool {
        guard let l = dropped(s) else { return false }
        put(l)
        return true
    }
    // The engine takes memory and processor time, so it exists only while something is heard.
    var heard = 0, deaf = false
    func listen() -> Bool {
        if let a = audio, a.isRunning { return true }
        if deaf { return false }
        if audio == nil {
            let a = AVAudioEngine(), p = AVAudioPlayerNode(), f = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2)!
            a.attach(p)
            a.connect(p, to: a.mainMixerNode, format: f)
            audio = a; player = p; format = f
        }
        do { try audio!.start(); player!.play(); return true }
        catch { NSLog("Audio: %@", error.localizedDescription); deaf = true; audio = nil; player = nil; format = nil; return false }
    }
    func quiet() {
        let last = heard
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let self, self.heard == last, self.queued == 0 else { return }
            self.player?.stop()
            self.audio?.stop()
            self.audio = nil; self.player = nil; self.format = nil
        }
    }
    func sound(_ d: Data) {
        guard listen(), let format, let player else { return }
        let n = d.count / 4
        guard n > 0, n <= 48000, queued < 9600, let b = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: UInt32(n)) else { return }
        b.frameLength = UInt32(n)
        var scale: Float = 1 / 32768
        d.withUnsafeBytes { raw in
            let p = raw.bindMemory(to: Int16.self)
            guard let base = p.baseAddress else { return }
            for ch in 0...1 {
                let dest = b.floatChannelData![ch]
                vDSP_vflt16(base + ch, 2, dest, 1, vDSP_Length(n))
                vDSP_vsmul(dest, 1, &scale, dest, 1, vDSP_Length(n))
            }
        }
        queued += n
        heard += 1
        player.scheduleBuffer(b) { DispatchQueue.main.async { [weak self] in guard let self else { return }; self.queued -= n; if self.queued == 0 { self.quiet() } } }
    }
    // One picture: where it changed in the device, read from the memory both have open.
    func frameData(_ d: Data) -> Bool {
        guard d.count == 12, let sh = shared else { return false }
        return d.withUnsafeBytes { raw in
            let h = raw.bindMemory(to: UInt16.self)
            let w = Int(h[0]), height = Int(h[1]), x = Int(h[2]), y = Int(h[3]), width = Int(h[4]), rows = Int(h[5])
            guard w > 0, height > 0, w * height <= 4194304, width > 0, rows > 0, x >= 0, y >= 0, x + width <= w, y + rows <= height else { return false }
            if Int(size.width) != w || Int(size.height) != height || front < 0 {
                sheets = []; front = -1
                size = NSSize(width: w, height: height)
                shape(w, height)
                NSLog("Frame %dx%d", w, height)
            }
            guard let i = back() else { return false }
            let s = sheets[i].s, line = s.bytesPerRow, pixels = s.baseAddress
            let changed = NSRect(x: x, y: y, width: width, height: rows)
            sheets[i].old = changed
            // Red and blue change places on the way.
            var src = vImage_Buffer(data: UnsafeMutableRawPointer(mutating: sh + (y * w + x) * 4), height: vImagePixelCount(rows), width: vImagePixelCount(width), rowBytes: w * 4)
            var dst = vImage_Buffer(data: pixels + y * line + x * 4, height: vImagePixelCount(rows), width: vImagePixelCount(width), rowBytes: line)
            let ok = vImagePermuteChannels_ARGB8888(&src, &dst, [2, 1, 0, 3], vImage_Flags(kvImageDoNotTile)) == kvImageNoError
            s.unlock(options: [], seed: nil)
            guard ok else { return false }
            show(i, changed)
            return true
        }
    }
    func point(_ event: NSEvent) -> String? {
        guard front >= 0, area.width > 0 else { return nil }
        let p = convert(event.locationInWindow, from: nil)
        let x = max(0, min(Int(size.width) - 1, Int((p.x - area.minX) * size.width / area.width)))
        let y = max(0, min(Int(size.height) - 1, Int((p.y - area.minY) * size.height / area.height)))
        return "\(x) \(y)"
    }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func rightMouseDown(with event: NSEvent) { tap(4) }
    var pressed = false
    var release: String?
    func finishTouch() {
        if let p = release { send("t 1 " + p); release = nil }
    }
    var gesture = 0
    var downAt = 0.0
    override func mouseDown(with e: NSEvent) {
        if area.contains(convert(e.locationInWindow, from: nil)), let p = point(e) { finishTouch(); gesture += 1; pressed = true; downAt = ProcessInfo.processInfo.systemUptime; send("t 0 " + p) }
    }
    override func mouseDragged(with e: NSEvent) { if pressed, let p = point(e) { send("t 2 " + p) } }
    override func mouseUp(with e: NSEvent) {
        guard pressed, let p = point(e) else { return }
        pressed = false
        release = p
        // Keep a quick click down until the game can sample it on another frame.
        let id = gesture
        let delay = max(0, 0.24 - (ProcessInfo.processInfo.systemUptime - downAt))
        if delay > 0.10 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.10) {
                if self.gesture == id, self.release != nil { self.send("t 2 " + p) }
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { if self.gesture == id { self.finishTouch() } }
    }
    override func scrollWheel(with e: NSEvent) {
        let scale: CGFloat = e.hasPreciseScrollingDeltas ? 1.4 : 46
        if let p = point(e) { send("w \(p) \(scale * e.scrollingDeltaX) \(scale * e.scrollingDeltaY) 0") }
    }
    func tap(_ k: Int) { send("k 0 \(k) 0"); send("k 1 \(k) 0") }
    // (the device takes no message longer than 16 MiB)
    static func pasted(_ b: NSPasteboard) -> String? {
        guard let t = b.string(forType: .string), !t.isEmpty, t.utf8.count < (16 << 20) - 2 else { return nil }
        return "x " + t
    }
    func paste() { if let m = Screen.pasted(.general) { send(m) } else { NSSound.beep() } }
    // A key is down for as long as somebody holds it, and comes up as what it went down as: by then it may stand for something else.
    var held: [UInt16:Int] = [:]
    // Does somebody write text? Then the keys with characters on them are text, otherwise they are keys, as games want them.
    var typing = false
    static let always: [UInt16:Int] = [53:4,36:66,76:66,51:67,48:61,117:112,115:122,119:123,116:92,121:93,123:21,124:22,125:20,126:19]
    static let signs: [UInt16:Int] = [49:62,43:55,47:56,27:69,24:70,33:71,30:72,42:73,41:74,39:75,44:76,50:68,29:7,18:8,19:9,20:10,21:11,23:12,22:13,26:14,28:15,25:16,
        82:144,83:145,84:146,85:147,86:148,87:149,88:150,89:151,91:152,92:153,65:158,67:155,69:157,75:154,78:156,122:131,120:132,99:133,118:134,96:135,97:136,98:137,100:138,101:139,111:142]
    // Shift and Ctrl on both sides, and which bit says that they are down
    static let sides: [UInt16:(Int,UInt)] = [56:(59,0x2),60:(60,0x4),59:(113,0x1),62:(114,0x2000)]
    static func code(_ key: UInt16, _ text: String?, _ typing: Bool) -> Int? {
        if let k = always[key] { return k }
        if typing { return nil }
        // A letter goes by what stands on the key: other keyboards have them elsewhere.
        if let t = text?.uppercased().utf8, t.count == 1, let c = t.first, c >= 65, c <= 90 { return Int(c)-65+29 }
        return signs[key]
    }
    // Shift, Ctrl and Caps Lock as Android counts them
    static func meta(_ f: NSEvent.ModifierFlags) -> Int { (f.contains(.shift) ? 0x41 : 0) | (f.contains(.control) ? 0x3000 : 0) | (f.contains(.capsLock) ? 0x100000 : 0) }
    // Function keys have characters of their own on a Mac, which are no text.
    static func isText(_ t: String) -> Bool { !t.isEmpty && t.unicodeScalars.allSatisfy { $0.value >= 32 && $0.value != 127 && !(0xf700...0xf8ff).contains($0.value) } }
    func letGo() { for k in held.values { send("k 1 \(k) 0") }; held = [:] }
    // Somebody else gets the keys from now on.
    func windowDidResignKey(_ notification: Notification) { letGo() }
    override func keyDown(with e: NSEvent) {
        let f = e.modifierFlags
        if f.contains(.command) { return }
        // (Ctrl+Shift+F9 is for the keys of a game and never a text: core/src/keymap.rs)
        let text = typing && !(e.keyCode == 101 && f.contains(.control) && f.contains(.shift))
        // Option with a key writes a character of its own.
        let k = held[e.keyCode] ?? (f.contains(.option) ? Screen.always[e.keyCode] : Screen.code(e.keyCode,e.charactersIgnoringModifiers,text))
        if let k { held[e.keyCode] = k; send("k 0 \(k) \(Screen.meta(f))") }
        else if let t = e.characters, Screen.isText(t) { send("x "+t) }
    }
    override func keyUp(with e: NSEvent) { if let k = held.removeValue(forKey:e.keyCode) { send("k 1 \(k) \(Screen.meta(e.modifierFlags))") } }
    override func flagsChanged(with e: NSEvent) {
        // While Command is down macOS does not say that another key comes up.
        if e.modifierFlags.contains(.command) { letGo(); return }
        guard let (k,bit) = Screen.sides[e.keyCode] else { return }
        if e.modifierFlags.rawValue & bit == 0 { keyUp(with:e) } else if !typing { held[e.keyCode] = k; send("k 0 \(k) \(Screen.meta(e.modifierFlags))") }
    }
    // The menu bar: the device sends the words and keys of everything it offers; this window puts them where a Mac expects them.
    @objc func menuAction(_ sender: NSMenuItem) { if let id = sender.representedObject as? String { act(id) } }
    func act(_ id: String) {
        switch id {
        case "hide": NSApp.hide(nil)
        case "quit": NSApp.terminate(nil)
        case "paste": paste()
        case "full": fill(!wish)
        case "back": tap(4)
        case "home": tap(3)
        default: send(id)
        }
    }
    // The buttons of the bar, which have the words of the menu
    var keys: [String: Key] = [:]
    private static func keyChar(_ k: String) -> String {
        if k.hasPrefix("F"), let n = Int(k.dropFirst()), n >= 1, n <= 35 { return String(UnicodeScalar(0xF703 + n)!) }
        return k.lowercased()
    }
    private static func mods(_ s: String) -> NSEvent.ModifierFlags {
        var f: NSEvent.ModifierFlags = []
        if s.contains("P") { f.insert(.command) }
        if s.contains("C") { f.insert(.control) }
        return f
    }
    func buildMenu(_ text: String) {
        let main = NSMenu()
        var menus: [String: NSMenu] = [:]
        for line in text.split(separator: "\n") {
            let f = line.split(separator: Character("\0"), omittingEmptySubsequences: false).map(String.init)
            if f[0] == "group", f.count == 3 {
                let it = NSMenuItem(title: f[2], action: nil, keyEquivalent: ""), m = NSMenu(title: f[2])
                it.submenu = m
                main.addItem(it)
                menus[f[1]] = m
            } else if f[0] == "item", f.count == 6, let m = menus[f[1]] {
                let it = NSMenuItem(title: f[3], action: #selector(menuAction(_:)), keyEquivalent: Screen.keyChar(f[4]))
                it.target = self
                it.representedObject = f[2]
                it.keyEquivalentModifierMask = Screen.mods(f[5])
                m.addItem(it)
                keys[f[2]]?.named(f[3])
            }
        }
        NSApp.mainMenu = main
    }
    func windowWillEnterFullScreen(_ notification: Notification) { turning = true; wish = true }
    func windowWillExitFullScreen(_ notification: Notification) { turning = true; wish = false }
    func windowDidFailToEnterFullScreen(_ window: NSWindow) { turning = false; wish = isFull }
    func windowDidFailToExitFullScreen(_ window: NSWindow) { turning = false; wish = isFull }
    func windowDidEnterFullScreen(_ notification: Notification) { arrived(true) }
    func windowDidExitFullScreen(_ notification: Notification) {
        arrived(false)
        if front >= 0, shaped != (Int(size.width), Int(size.height)) { shape(Int(size.width), Int(size.height)) }
    }
    func windowWillClose(_ notification: Notification) { if !closing { closing = true; send("close") } }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // The app in front gets a moment to save, and then the device ends. Who asks twice does not want to wait.
        if quitting || closing || link == nil { return .terminateNow }
        closing = true
        send("close")
        return .terminateCancel
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
}

// A button below the picture, drawn as in the other windows (host/src/bar.rs)
final class Key: NSButton {
    static let lit = CGColor(red:24/255,green:36/255,blue:67/255,alpha:1)
    var act: () -> Void = {}
    convenience init(_ name: String, _ lines: NSBezierPath, _ act: @escaping () -> Void) {
        self.init(frame:NSRect(x:0,y:4,width:56,height:36))
        self.act = act
        isBordered = false
        title = ""
        imagePosition = .imageOnly
        // The keyboard stays with the device.
        refusesFirstResponder = true
        named(name)
        target = self
        action = #selector(pressed)
        wantsLayer = true
        layer?.cornerRadius = 18
        image = NSImage(size:NSSize(width:24,height:24),flipped:true) { _ in
            lines.lineWidth = 1.9
            lines.lineJoinStyle = .round
            NSColor(srgbRed:219/255,green:231/255,blue:1,alpha:1).setStroke()
            lines.stroke()
            return true
        }
        addTrackingArea(NSTrackingArea(rect:.zero,options:[.mouseEnteredAndExited,.activeAlways,.inVisibleRect],owner:self,userInfo:nil))
    }
    func named(_ s: String) { toolTip = s; setAccessibilityLabel(s) }
    @objc func pressed() { act() }
    override func mouseEntered(with e: NSEvent) { layer?.backgroundColor = Key.lit }
    override func mouseExited(with e: NSEvent) { layer?.backgroundColor = nil }
    static func ring(_ r: CGFloat) -> NSBezierPath { NSBezierPath(ovalIn:NSRect(x:12-r,y:12-r,width:2*r,height:2*r)) }
    static func lines(_ p: [(CGFloat,CGFloat)]) -> NSBezierPath {
        let b = NSBezierPath()
        for (i,q) in p.enumerated() { let to = NSPoint(x:12+q.0,y:12+q.1); if i == 0 { b.move(to:to) } else { b.line(to:to) } }
        b.close()
        return b
    }
    // Three of them, one below the other
    static func dots() -> NSBezierPath {
        let b = NSBezierPath()
        for y in [5.5,12.0,18.5] { b.append(NSBezierPath(ovalIn:NSRect(x:11.05,y:y-0.95,width:1.9,height:1.9))) }
        return b
    }
}
// The picture with the bar below it: Back and Home on the left, three dots with the quick settings on the right
func desk(_ screen: Screen, _ r: NSRect) -> NSView {
    let all = NSView(frame: NSRect(origin: .zero, size: r.size)), bar = Screen.bar
    all.wantsLayer = true
    all.layer?.backgroundColor = CGColor(red: 10/255, green: 15/255, blue: 28/255, alpha: 1)
    screen.frame = NSRect(x: 0, y: bar, width: r.width, height: max(1, r.height - bar))
    screen.autoresizingMask = [.width, .height]
    all.addSubview(screen)
    // (the words come with the menu)
    for (id, lines, x) in [("back", Key.lines([(5,-8),(-6,0),(5,8)]), 4), ("home", Key.ring(7.5), 68), ("quick", Key.dots(), r.width - 60)] as [(String, NSBezierPath, CGFloat)] {
        let k = Key(id, lines) { screen.act(id) }
        k.frame.origin.x = x
        k.autoresizingMask = [id == "quick" ? .minXMargin : .maxXMargin, .maxYMargin]
        screen.keys[id] = k
        all.addSubview(k)
    }
    return all
}

let app = NSApplication.shared
let screen = Screen(frame: .zero)
if CommandLine.arguments.contains("--test") {
    func dot(_ x: Int, _ y: Int) -> UInt32 {
        let s = screen.sheets[screen.front].s
        s.lock(options: .readOnly, seed: nil); defer { s.unlock(options: .readOnly, seed: nil) }
        let v = (s.baseAddress + y * s.bytesPerRow + x * 4).loadUnaligned(as: UInt32.self)
        return v & 0xff00ff00 | v >> 16 & 255 | (v & 255) << 16
    }
    func header(_ w: Int, _ h: Int, _ x: Int, _ y: Int, _ cw: Int, _ rows: Int) -> Data {
        let a = [UInt16(w), UInt16(h), UInt16(x), UInt16(y), UInt16(cw), UInt16(rows)]
        return a.withUnsafeBytes { Data($0) }
    }
    // The picture comes from the memory both have open, and only the part that changed is copied.
    let buf = UnsafeMutableRawPointer.allocate(byteCount: 64, alignment: 4)
    let p = buf.bindMemory(to: UInt32.self, capacity: 16)
    p[0] = 0xff112233; p[1] = 0xff445566; p[2] = 0xff778899; p[3] = 0xffaabbcc
    screen.shared = buf; screen.sharedMapped = false
    precondition(screen.frameData(header(2, 2, 0, 0, 2, 2)))
    precondition(dot(0, 0) == 0xff112233 && dot(1, 1) == 0xffaabbcc)
    p[1] = 0xff010203
    precondition(screen.frameData(header(2, 2, 1, 0, 1, 1)))
    precondition(dot(1, 0) == 0xff010203 && dot(0, 1) == 0xff778899)
    precondition(!screen.frameData(header(2, 2, 1, 1, 2, 1)) && dot(0, 0) == 0xff112233)
    precondition(!screen.frameData(header(0, 0, 0, 0, 1, 1)))
    precondition(!screen.frameData(Data(count: 5)))
    // Small parts one after the other: each surface gets what went into the others.
    p[0] = 0xff000001; p[1] = 0xff000002; p[2] = 0xff000003; p[3] = 0xff000009
    precondition(screen.frameData(header(2, 2, 0, 0, 2, 2)))
    var want: [UInt32] = [0xff000001, 0xff000002, 0xff000003, 0xff000009]
    for n in 0..<12 {
        let (x, y, v) = (n % 2, n / 2 % 2, UInt32(0xff000064 + n))
        p[y * 2 + x] = v
        precondition(screen.frameData(header(2, 2, x, y, 1, 1)))
        want[y * 2 + x] = v
        precondition((0..<4).allSatisfy { dot($0 % 2, $0 / 2) == want[$0] })
    }
    // What is broken off does not get in front.
    precondition(!screen.frameData(header(2, 2, 1, 1, 2, 1)) && dot(0, 0) == want[0])
    precondition(screen.sheets.count == 2)
    // 3:1 picture in a 3:2 view: centered and full of width
    screen.frame = NSRect(x: 0, y: 0, width: 600, height: 400)
    precondition(screen.frameData(header(3, 1, 0, 0, 3, 1)))
    precondition(screen.area == NSRect(x: 0, y: 100, width: 600, height: 200))
    let room = NSSize(width: 2056, height: 1218)
    let upright = Screen.shapeSize(720, 1280, from: (0, 0), content: NSSize(width: 465, height: 1035), room: room)
    precondition(upright == NSSize(width: 582, height: 1035))
    let sideways = Screen.shapeSize(1280, 720, from: (720, 1280), content: upright, room: room)
    precondition(sideways == NSSize(width: 1035, height: 582))
    precondition(Screen.shapeSize(720, 1280, from: (1280, 720), content: sideways, room: room) == upright)
    precondition(Screen.shapeSize(1280, 720, from: (720, 1280), content: upright, room: NSSize(width: 1000, height: 800)) == NSSize(width: 900, height: 506))
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tinydroid-\(getpid())")
    try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let some = ["a.APK", "b.txt", "c.xapk"].map { dir.appendingPathComponent($0) }
    for u in some { try! Data().write(to: u) }
    let (one, none, two) = (Screen.order([some[0], some[1]]), Screen.order([dir]), Screen.order(some))
    try! FileManager.default.removeItem(at: dir)
    precondition(one == [some[1], some[0]] && none == nil && two == nil)
    let board = NSPasteboard.withUniqueName()
    board.declareTypes([.string], owner: nil)
    board.setString("hello world", forType: .string)
    precondition(Screen.pasted(board) == "x hello world")
    board.clearContents()
    precondition(Screen.pasted(board) == nil)
    // Letters and digits are keys only when nobody writes text, the others always. A letter goes by what stands on the key (12 is A on a French keyboard).
    precondition(Screen.code(13,"w",false) == 51 && Screen.code(13,"w",true) == nil && Screen.code(12,"a",false) == 29 && Screen.code(29,"0",false) == 7)
    precondition(Screen.code(36,"\r",true) == 66 && Screen.code(123,"\u{f702}",true) == 21 && Screen.meta([.shift,.control]) == 0x3041)
    precondition(Screen.isText("é") && !Screen.isText("\u{f704}") && !Screen.isText("\r") && !Screen.isText(""))
    // A key comes up as what it went down as, and what is held is let go when somebody else gets the keys.
    func press(_ t: NSEvent.EventType, _ n: UInt16, _ c: String) -> NSEvent { NSEvent.keyEvent(with:t,location:.zero,modifierFlags:[],timestamp:0,windowNumber:0,context:nil,characters:c,charactersIgnoringModifiers:c,isARepeat:false,keyCode:n)! }
    screen.keyDown(with:press(.keyDown,13,"w")); screen.keyDown(with:press(.keyDown,2,"d")); screen.typing = true
    precondition(screen.held == [13:51,2:32])
    screen.keyUp(with:press(.keyUp,13,"w")); screen.keyDown(with:press(.keyDown,0,"a"))
    precondition(screen.held == [2:32])
    screen.letGo()
    precondition(screen.held.isEmpty)
    // The bar stays at the lower edge, whatever size the window gets.
    let all = desk(screen, NSRect(x: 0, y: 0, width: 405, height: 900))
    all.setFrameSize(NSSize(width:800,height:500))
    precondition(screen.frame == NSRect(x:0,y:44,width:800,height:456))
    precondition(all.subviews.dropFirst().map { $0.frame } == ([4,68,740] as [CGFloat]).map { NSRect(x:$0,y:4,width:56,height:36) })
    // Whoever pulls at one side or at a corner gets a window in the shape of the picture.
    let was = NSSize(width: 360, height: 640), phone = NSSize(width: 720, height: 1280)
    precondition(Screen.pulled(phone, from: was, to: NSSize(width: 450, height: 640)) == NSSize(width: 450, height: 800))
    precondition(Screen.pulled(phone, from: was, to: NSSize(width: 360, height: 800)) == NSSize(width: 450, height: 800))
    precondition(Screen.pulled(phone, from: was, to: NSSize(width: 10, height: 10)) == NSSize(width: 160, height: 284))
    // The device says whether somebody writes.
    screen.handle("typing 0"); precondition(!screen.typing)
    screen.handle("typing 1"); precondition(screen.typing)
    // The device sends the menu, and the window puts it in the menu bar with its keys.
    screen.buildMenu("group\0file\0File\nitem\0file\0open\0Open APK\0o\0P\ngroup\0device\0Device\nitem\0device\0quick\0Quick settings\0,\0P\nitem\0device\0full\0Full screen\0f\0PC\nitem\0device\0meter\0Show FPS\0F10\0\n")
    let top = NSApp.mainMenu!.items.map { $0.submenu!.items }
    precondition(top.map { $0.count } == [1, 3])
    precondition(top[0][0].title == "Open APK" && top[0][0].keyEquivalent == "o" && top[0][0].keyEquivalentModifierMask == .command)
    precondition(top[1][1].keyEquivalentModifierMask == [.command, .control] && top[1][2].keyEquivalent == "\u{f70d}" && top[1][2].keyEquivalentModifierMask == [])
    precondition(screen.keys["quick"]?.toolTip == "Quick settings")
    buf.deallocate()
    print("Frame tests OK"); exit(0)
}
app.setActivationPolicy(.regular)
// A phone stands up: the window opens as tall as the screen allows, with the shape of a phone
let vis = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 820, height: 660)
let wh = min(1050, (vis.height * 0.85).rounded())
let shape = NSRect(x: 0, y: 0, width: ((wh - Screen.bar) * 0.5625).rounded(), height: wh)
let window = NSWindow(contentRect: shape, styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
window.title = "Tinydroid"
window.collectionBehavior.insert(.fullScreenPrimary)
window.contentView = desk(screen, shape)
window.delegate = screen
app.delegate = screen
screen.registerForDraggedTypes([.fileURL])
window.center()
window.makeKeyAndOrderFront(nil)
window.makeFirstResponder(screen)
guard screen.connect() else {
    FileHandle.standardError.write(Data("TINYDROID_WINDOW_FD is missing\n".utf8))
    exit(2)
}
app.activate(ignoringOtherApps: true)
app.run()
