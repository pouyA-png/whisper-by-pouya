// FnDiktat — hold Fn to record, release to transcribe (local Whisper) and paste.
import AVFoundation
import ApplicationServices
import Cocoa

let home = FileManager.default.homeDirectoryForCurrentUser.path
let baseDir = home + "/fn-diktat"
let recDir = home + "/Library/Caches/FnDiktat"
let logPath = home + "/Library/Logs/FnDiktat.log"

func log(_ msg: String) {
    let line = "\(ISO8601DateFormatter().string(from: Date())) \(msg)\n"
    if let h = FileHandle(forWritingAtPath: logPath) {
        h.seekToEndOfFile(); h.write(line.data(using: .utf8)!); h.closeFile()
    } else {
        FileManager.default.createFile(atPath: logPath, contents: line.data(using: .utf8))
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    var statusItem: NSStatusItem!
    var statusLine: NSMenuItem!
    var langItems: [NSMenuItem] = []
    var tap: CFMachPort?

    var fnDown = false
    var otherKeyWhileFn = false
    var recorder: AVAudioRecorder?
    var recPath = ""
    var recStart = Date()

    var worker: Process?
    var workerIn: FileHandle?
    var outBuf = Data()
    var workerReady = false
    var pending = 0
    var lastText = ""
    var quitting = false
    let overlay = Overlay()
    let learner = Learner()
    var testNoPaste = false

    var lang: String {
        get { UserDefaults.standard.string(forKey: "lang") ?? "auto" }
        set { UserDefaults.standard.set(newValue, forKey: "lang") }
    }

    // MARK: start-up

    func applicationDidFinishLaunching(_ n: Notification) {
        try? FileManager.default.createDirectory(atPath: recDir, withIntermediateDirectories: true)
        buildMenu()
        setIcon("hourglass", "Lädt Modell …")
        log("start")

        AVCaptureDevice.requestAccess(for: .audio) { ok in log("mic access: \(ok)") }
        // Listening to keys needs Input Monitoring, sending Cmd+V needs Accessibility.
        if !CGPreflightListenEventAccess() { CGRequestListenEventAccess() }
        if !CGPreflightPostEventAccess() { CGRequestPostEventAccess() }

        // Test hooks: simulate Fn down/up (used for self-tests from the shell).
        let dnc = DistributedNotificationCenter.default()
        dnc.addObserver(forName: .init("com.pouya.fndiktat.test.down"), object: nil, queue: .main) { [weak self] _ in
            if self?.fnDown == false { self?.testNoPaste = true; self?.fnPressed() }
        }
        dnc.addObserver(forName: .init("com.pouya.fndiktat.test.up"), object: nil, queue: .main) { [weak self] _ in
            if self?.fnDown == true { self?.fnUp() }
        }
        learner.onLearned = { [weak self] pairs in
            guard let self, self.recorder == nil else { return }
            playSound(.learned)
            self.overlay.showMessage("Gelernt: " + pairs.map(\.new).joined(separator: ", "))
        }
        dnc.addObserver(forName: .init("com.pouya.fndiktat.test.learn"), object: nil, queue: .main) { [weak self] n in
            guard let p = n.userInfo?["pasted"] as? String, let now = n.userInfo?["now"] as? String else { return }
            let pairs = Learner.corrections(pasted: p, now: now, caret: nil)
            log("test learn: \(pairs.map { $0.map { "\($0.old)→\($0.new)/\($0.autoReplace)" } } ?? ["nicht gefunden"])")
            if let pairs, !pairs.isEmpty, n.userInfo?["store"] != nil { Learner.store(pairs); self?.learner.onLearned?(pairs) }
        }
        startWorker()
        installTapWhenAllowed()
        // Keep the menu status current when permissions change in System Settings.
        Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in self?.refreshIdle() }
    }

    func installTapWhenAllowed() {
        if installTap() { return }
        setIcon("exclamationmark.triangle", "Fehlt: Eingabeüberwachung erlauben")
        Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] t in
            guard let self else { t.invalidate(); return }
            if self.installTap() { t.invalidate(); self.refreshIdle() }
        }
    }

    func installTap() -> Bool {
        if tap != nil { return true }
        guard CGPreflightListenEventAccess() else { return false }
        let mask = (1 << CGEventType.flagsChanged.rawValue) | (1 << CGEventType.keyDown.rawValue)
        let me = Unmanaged.passUnretained(self).toOpaque()
        guard let t = CGEvent.tapCreate(
            tap: .cgSessionEventTap, place: .headInsertEventTap, options: .listenOnly,
            eventsOfInterest: CGEventMask(mask),
            callback: { _, type, event, refcon in
                let app = Unmanaged<AppDelegate>.fromOpaque(refcon!).takeUnretainedValue()
                app.handle(type: type, event: event)
                return Unmanaged.passUnretained(event)
            }, userInfo: me)
        else { return false }
        tap = t
        let src = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, t, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), src, .commonModes)
        CGEvent.tapEnable(tap: t, enable: true)
        log("event tap installed")
        return true
    }

    // MARK: Fn key

    func handle(type: CGEventType, event: CGEvent) {
        switch type {
        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            log("tap re-enabled")
        case .keyDown:
            if fnDown && !otherKeyWhileFn {  // Fn+key shortcut, not dictation
                otherKeyWhileFn = true
                overlay.hide()
            }
        case .flagsChanged:
            let down = event.flags.contains(.maskSecondaryFn)
            // Only react to the Fn/Globe key itself, not to other modifiers.
            let code = event.getIntegerValueField(.keyboardEventKeycode)
            guard code == 63 || code == 179 else {
                if fnDown && !down { fnUp() }  // safety: Fn flag vanished
                return
            }
            if down && !fnDown { fnPressed() } else if !down && fnDown { fnUp() }
        default: break
        }
    }

    func fnPressed() {
        fnDown = true
        otherKeyWhileFn = false
        learner.finish()  // learn from edits to the previous dictation first
        startRecording()
        // Short delay so Fn+key shortcuts and accidental taps stay silent and invisible.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            guard let self, self.fnDown, !self.otherKeyWhileFn, let rec = self.recorder else { return }
            playSound(.start)
            self.overlay.showRecording {
                rec.updateMeters()
                return rec.averagePower(forChannel: 0)
            }
        }
    }

    func fnUp() {
        fnDown = false
        guard let rec = recorder else { return }
        let dur = Date().timeIntervalSince(recStart)
        rec.stop()
        recorder = nil
        if otherKeyWhileFn || dur < 0.3 {
            try? FileManager.default.removeItem(atPath: recPath)
            overlay.hide()
            refreshIdle()
            return
        }
        playSound(.stop)
        overlay.showProcessing()
        send(path: recPath)
    }

    // MARK: recording

    func startRecording() {
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
            setIcon("mic.slash", "Fehlt: Mikrofon erlauben"); NSSound.beep(); return
        }
        recPath = recDir + "/rec-\(Int(Date().timeIntervalSince1970 * 1000)).wav"
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 16000,
            AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false,
        ]
        do {
            let r = try AVAudioRecorder(url: URL(fileURLWithPath: recPath), settings: settings)
            r.isMeteringEnabled = true
            guard r.record() else { throw NSError(domain: "rec", code: 1) }
            recorder = r
            recStart = Date()
            setIcon("mic.fill", "Nimmt auf …", tint: .systemRed)
        } catch {
            log("record failed: \(error)")
            setIcon("exclamationmark.triangle", "Aufnahme fehlgeschlagen")
        }
    }

    // MARK: worker

    func startWorker() {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: baseDir + "/.venv/bin/python")
        p.arguments = [baseDir + "/worker.py"]
        p.environment = ["HOME": home, "PATH": "/usr/bin:/bin", "HF_HUB_OFFLINE": "1"]
        let inPipe = Pipe(), outPipe = Pipe()
        p.standardInput = inPipe
        p.standardOutput = outPipe
        if let errLog = FileHandle(forWritingAtPath: logPath) {
            errLog.seekToEndOfFile(); p.standardError = errLog
        } else { p.standardError = FileHandle.nullDevice }
        outPipe.fileHandleForReading.readabilityHandler = { [weak self] h in
            let d = h.availableData
            if d.isEmpty { h.readabilityHandler = nil; return }
            DispatchQueue.main.async { self?.received(d) }
        }
        p.terminationHandler = { [weak self] proc in
            DispatchQueue.main.async {
                guard let self, !self.quitting else { return }
                log("worker exited (\(proc.terminationStatus)), restarting")
                self.workerReady = false; self.pending = 0; self.outBuf = Data()
                self.setIcon("hourglass", "Lädt Modell neu …")
                DispatchQueue.main.asyncAfter(deadline: .now() + 2) { self.startWorker() }
            }
        }
        do {
            try p.run()
            worker = p
            workerIn = inPipe.fileHandleForWriting
        } catch {
            log("worker start failed: \(error)")
            setIcon("exclamationmark.triangle", "Worker startet nicht")
        }
    }

    func send(path: String) {
        guard let workerIn else { setIcon("exclamationmark.triangle", "Worker läuft nicht"); return }
        let req: [String: Any] = ["path": path, "lang": lang]
        var d = try! JSONSerialization.data(withJSONObject: req)
        d.append(0x0A)
        pending += 1
        setIcon("ellipsis.circle", "Schreibt ab …", tint: .systemBlue)
        workerIn.write(d)
    }

    func received(_ d: Data) {
        if d.isEmpty { return }
        outBuf.append(d)
        while let nl = outBuf.firstIndex(of: 0x0A) {
            let line = outBuf.subdata(in: outBuf.startIndex..<nl)
            outBuf.removeSubrange(outBuf.startIndex...nl)
            guard let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { continue }
            if obj["ready"] != nil {
                workerReady = true; log("worker ready"); refreshIdle(); continue
            }
            pending = max(0, pending - 1)
            if let err = obj["error"] as? String {
                log("worker error: \(err)"); NSSound(named: "Basso")?.play()
            } else if let text = obj["text"] as? String, !text.isEmpty {
                log("ok \(obj["ms"] ?? 0) ms, \(text.count) Zeichen")
                if testNoPaste { log("test text: \(text)"); testNoPaste = false } else { paste(text) }
            }
            if pending == 0 && recorder == nil { overlay.hide() }
            refreshIdle()
        }
    }

    // MARK: output

    func paste(_ text: String) {
        lastText = text
        learner.startWatching(pastedText: text)
        let out = text + " "
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(out, forType: .string)
        guard CGPreflightPostEventAccess() else {
            log("no accessibility: text only in clipboard"); return
        }
        // Give the pasteboard a moment, then send Cmd+V to the focused app.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
            let src = CGEventSource(stateID: .combinedSessionState)
            let vDown = CGEvent(keyboardEventSource: src, virtualKey: 9, keyDown: true)
            let vUp = CGEvent(keyboardEventSource: src, virtualKey: 9, keyDown: false)
            vDown?.flags = .maskCommand
            vUp?.flags = .maskCommand
            vDown?.post(tap: .cghidEventTap)
            vUp?.post(tap: .cghidEventTap)
        }
    }

    // MARK: menu bar

    func buildMenu() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        let m = NSMenu()
        statusLine = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        statusLine.isEnabled = false
        m.addItem(statusLine)
        m.addItem(.separator())
        m.addItem(withTitle: "Letzten Text nochmal einfügen", action: #selector(repaste), keyEquivalent: "")
        let langMenu = NSMenu()
        for (code, name) in [("auto", "Automatisch"), ("de", "Deutsch"), ("en", "Englisch")] {
            let it = NSMenuItem(title: name, action: #selector(pickLang(_:)), keyEquivalent: "")
            it.representedObject = code
            langMenu.addItem(it); langItems.append(it)
        }
        let langRoot = NSMenuItem(title: "Sprache", action: nil, keyEquivalent: "")
        langRoot.submenu = langMenu
        m.addItem(langRoot)
        m.addItem(withTitle: "Eigene Wörter bearbeiten …", action: #selector(editWords), keyEquivalent: "")
        m.addItem(withTitle: "Gelernte Korrekturen bearbeiten …", action: #selector(editFixes), keyEquivalent: "")
        m.addItem(withTitle: "Protokoll öffnen", action: #selector(openLog), keyEquivalent: "")
        m.addItem(.separator())
        m.addItem(withTitle: "FnDiktat beenden", action: #selector(quit), keyEquivalent: "q")
        for it in m.items where it.action != nil { it.target = self }
        for it in langItems { it.target = self }
        statusItem.menu = m
        markLang()
    }

    func setIcon(_ symbol: String, _ status: String, tint: NSColor? = nil) {
        var img = NSImage(systemSymbolName: symbol, accessibilityDescription: status)
        if let tint, let base = img {
            img = base.withSymbolConfiguration(.init(paletteColors: [tint]))
            img?.isTemplate = false
        } else {
            img?.isTemplate = true
        }
        statusItem.button?.image = img
        statusItem.button?.toolTip = "FnDiktat: \(status)"
        statusLine.title = status
    }

    var lastPerm = ""
    func refreshIdle() {
        let perm = "perms listen=\(CGPreflightListenEventAccess()) post=\(CGPreflightPostEventAccess()) mic=\(AVCaptureDevice.authorizationStatus(for: .audio).rawValue)"
        if perm != lastPerm { log(perm); lastPerm = perm }
        if recorder != nil { return }
        if !workerReady { setIcon("hourglass", "Lädt Modell …"); return }
        if pending > 0 { setIcon("ellipsis.circle", "Schreibt ab …", tint: .systemBlue); return }
        if tap == nil { setIcon("exclamationmark.triangle", "Fehlt: Eingabeüberwachung erlauben"); return }
        if !CGPreflightPostEventAccess() {
            setIcon("mic", "Bereit (nur Zwischenablage: Bedienungshilfen fehlen)"); return
        }
        setIcon("mic", "Bereit: Fn halten und sprechen")
    }

    func markLang() { for it in langItems { it.state = (it.representedObject as? String) == lang ? .on : .off } }

    @objc func pickLang(_ s: NSMenuItem) { lang = s.representedObject as? String ?? "auto"; markLang() }
    @objc func repaste() { if !lastText.isEmpty { paste(lastText) } }
    @objc func editWords() { NSWorkspace.shared.open(URL(fileURLWithPath: baseDir + "/woerter.txt")) }
    @objc func editFixes() {
        let path = baseDir + "/korrekturen.txt"
        if !FileManager.default.fileExists(atPath: path) {
            try? "# Gelernte Korrekturen: falsch → richtig (eine pro Zeile, löschen erlaubt)\n"
                .write(toFile: path, atomically: true, encoding: .utf8)
        }
        NSWorkspace.shared.open(URL(fileURLWithPath: path))
    }
    @objc func openLog() { NSWorkspace.shared.open(URL(fileURLWithPath: logPath)) }
    @objc func quit() {
        quitting = true
        worker?.terminate()
        NSApp.terminate(nil)
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
