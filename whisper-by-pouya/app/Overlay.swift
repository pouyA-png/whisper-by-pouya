// Floating recording pill: red dot + live level bars while recording, dots while transcribing.
import Cocoa

enum Cue { case start, stop, learned }

private let startSound: NSSound? = {
    let s = NSSound(contentsOfFile: "/System/Library/Sounds/Tink.aiff", byReference: true)
    s?.volume = 0.35
    return s
}()
private let stopSound: NSSound? = {
    let s = NSSound(contentsOfFile: "/System/Library/Sounds/Pop.aiff", byReference: true)
    s?.volume = 0.35
    return s
}()

private let learnedSound: NSSound? = {
    let s = NSSound(contentsOfFile: "/System/Library/Sounds/Glass.aiff", byReference: true)
    s?.volume = 0.25
    return s
}()

func playSound(_ cue: Cue) {
    let snd: NSSound?
    switch cue {
    case .start: snd = startSound
    case .stop: snd = stopSound
    case .learned: snd = learnedSound
    }
    guard let s = snd else { return }
    s.stop()
    s.play()
}

final class PillView: NSView {
    enum Mode { case recording, processing, message }
    var mode: Mode = .recording
    var message = ""
    var levels = [CGFloat](repeating: 0, count: 9)
    var phase: CGFloat = 0

    override func draw(_ dirtyRect: NSRect) {
        let r = bounds.insetBy(dx: 1, dy: 1)
        let pill = NSBezierPath(roundedRect: r, xRadius: r.height / 2, yRadius: r.height / 2)
        NSColor(calibratedWhite: 0.07, alpha: 0.92).setFill()
        pill.fill()
        NSColor(calibratedWhite: 1, alpha: 0.14).setStroke()
        pill.lineWidth = 1
        pill.stroke()

        let midY = r.midY
        switch mode {
        case .recording:
            // pulsing red dot
            let pulse = 0.75 + 0.25 * sin(phase * 2 * .pi)
            let d: CGFloat = 10
            let dot = NSRect(x: r.minX + 13, y: midY - d / 2, width: d, height: d)
            NSColor.systemRed.withAlphaComponent(0.35 * pulse).setFill()
            NSBezierPath(ovalIn: dot.insetBy(dx: -3 * pulse, dy: -3 * pulse)).fill()
            NSColor.systemRed.setFill()
            NSBezierPath(ovalIn: dot).fill()
            // level bars
            let barW: CGFloat = 3, gap: CGFloat = 3
            var x = r.minX + 34
            for l in levels {
                let h = max(3, l * (r.height - 12))
                let bar = NSRect(x: x, y: midY - h / 2, width: barW, height: h)
                NSColor.white.withAlphaComponent(0.9).setFill()
                NSBezierPath(roundedRect: bar, xRadius: 1.5, yRadius: 1.5).fill()
                x += barW + gap
            }
        case .message:
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 12, weight: .medium),
                .foregroundColor: NSColor.white,
            ]
            let str = NSAttributedString(string: "✓ " + message, attributes: attrs)
            let sz = str.size()
            str.draw(at: NSPoint(x: r.midX - sz.width / 2, y: midY - sz.height / 2))
        case .processing:
            let d: CGFloat = 6
            for i in 0..<3 {
                let a = 0.3 + 0.7 * max(0, sin((phase - CGFloat(i) * 0.18) * 2 * .pi))
                let cx = r.midX + CGFloat(i - 1) * 13
                NSColor.white.withAlphaComponent(a).setFill()
                NSBezierPath(ovalIn: NSRect(x: cx - d / 2, y: midY - d / 2, width: d, height: d)).fill()
            }
        }
    }
}

final class Overlay {
    private let recordSize = NSSize(width: 102, height: 32)
    private var size = NSSize(width: 102, height: 32)
    private var hideWork: DispatchWorkItem?
    private lazy var panel: NSPanel = {
        let p = NSPanel(contentRect: NSRect(origin: .zero, size: size),
                        styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.level = .screenSaver
        p.ignoresMouseEvents = true
        p.hidesOnDeactivate = false
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        p.contentView = view
        p.alphaValue = 0
        return p
    }()
    private let view = PillView()
    private var timer: Timer?
    private var meter: (() -> Float)?
    private var visible = false

    func showRecording(meter: @escaping () -> Float) {
        self.meter = meter
        hideWork?.cancel()
        setSize(recordSize)
        view.mode = .recording
        view.levels = view.levels.map { _ in 0 }
        appear()
    }

    func showProcessing() {
        meter = nil
        hideWork?.cancel()
        setSize(recordSize)
        view.mode = .processing
        if visible { view.needsDisplay = true } else { appear() }
    }

    /// Short confirmation pill, e.g. "Gelernt: Cristiano"; hides itself after 2.5 s.
    func showMessage(_ text: String) {
        meter = nil
        view.message = text
        view.mode = .message
        let w = NSAttributedString(string: "✓ " + text,
            attributes: [.font: NSFont.systemFont(ofSize: 12, weight: .medium)]).size().width
        setSize(NSSize(width: min(420, ceil(w) + 32), height: 32))
        if visible { view.needsDisplay = true } else { appear() }
        hideWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.hide() }
        hideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5, execute: work)
    }

    private func setSize(_ s: NSSize) {
        size = s
        if visible {
            var f = panel.frame
            f.origin.x = f.midX - s.width / 2
            f.size = s
            panel.setFrame(f, display: true)
        }
    }

    func hide() {
        guard visible else { return }
        visible = false
        timer?.invalidate(); timer = nil
        meter = nil
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.15
            panel.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            guard let self, !self.visible else { return }
            self.panel.orderOut(nil)
        })
    }

    private func appear() {
        // bottom centre of the screen the mouse is on
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main
        if let f = screen?.visibleFrame {
            panel.setFrame(NSRect(x: f.midX - size.width / 2, y: f.minY + 24,
                                  width: size.width, height: size.height), display: true)
        }
        visible = true
        panel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.12
            panel.animator().alphaValue = 1
        }
        if timer == nil {
            let t = Timer(timeInterval: 1.0 / 30, repeats: true) { [weak self] _ in self?.tick() }
            RunLoop.main.add(t, forMode: .common)
            timer = t
        }
    }

    private func tick() {
        view.phase += 1.0 / 30 / 1.1
        if let meter {
            let db = meter()  // -160 … 0
            let lvl = CGFloat(max(0, min(1, (db + 50) / 45)))
            view.levels.removeFirst()
            view.levels.append(lvl)
        }
        view.needsDisplay = true
    }
}
