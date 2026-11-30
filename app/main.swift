// JARVIS – eigenes Mac-Fenster für das Dashboard.
// Anders als die Safari-Web-App erlaubt dieses Fenster das Mikrofon für JARVIS dauerhaft
// (macOS fragt nur einmal) und spielt die Stimme ohne vorherigen Klick ab.
import AVFoundation
import Carbon
import Cocoa
import CoreLocation
import WebKit

// Unsichtbare Leiste am oberen Rand: Da die Webseite das ganze Fenster füllt, gäbe es sonst keine
// Stelle, an der man das Fenster greifen kann. Ziehen verschiebt, Doppelklick zoomt.
final class Griffleiste: NSView {
    override var mouseDownCanMoveWindow: Bool { true }
    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 {
            let aktion = UserDefaults.standard.string(forKey: "AppleActionOnDoubleClick") ?? "Maximize"
            if aktion == "Minimize" { window?.performMiniaturize(nil) } else if aktion != "None" { window?.performZoom(nil) }
            return
        }
        window?.performDrag(with: event)
    }
    override func hitTest(_ point: NSPoint) -> NSView? {
        frame.contains(point) ? self : nil
    }
}

// Fenster, das Fotos und Scans aus „Vom iPhone importieren“ (Integration der iPhone-Kamera) annimmt
final class JarvisFenster: NSWindow, NSServicesMenuRequestor {
    var empfang: ((NSPasteboard) -> Bool)?
    override func validRequestor(forSendType sendType: NSPasteboard.PasteboardType?,
                                 returnType: NSPasteboard.PasteboardType?) -> Any? {
        if sendType == nil, let r = returnType,
           r == .pdf || r == .tiff || r == .png || NSImage.imageTypes.contains(r.rawValue) {
            return self
        }
        return super.validRequestor(forSendType: sendType, returnType: returnType)
    }
    func readSelection(from pboard: NSPasteboard) -> Bool { empfang?(pboard) ?? false }
}

// Absturz der App (Objective-C-Ausnahme): Grund und Aufrufstapel nach ~/.atlas/logs/app_absturz.log
func absturzProtokollAn() {
    NSSetUncaughtExceptionHandler { e in
        let f = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".atlas/logs/app_absturz.log")
        let text = "\(Date()) \(e.name.rawValue): \(e.reason ?? "")\n\(e.callStackSymbols.joined(separator: "\n"))\n\n"
        if let h = try? FileHandle(forWritingTo: f) {
            h.seekToEndOfFile(); h.write(Data(text.utf8)); h.closeFile()
        } else {
            try? text.write(to: f, atomically: true, encoding: .utf8)
        }
    }
}

// Abgerundete Maske für das Glas hinter der Antwortkarte
func glasMaske(_ r: CGFloat) -> NSImage {
    let d = r * 2 + 1
    let img = NSImage(size: NSSize(width: d, height: d), flipped: false) { rect in
        NSColor.black.setFill()
        NSBezierPath(roundedRect: rect, xRadius: r, yRadius: r).fill()
        return true
    }
    img.capInsets = NSEdgeInsets(top: r, left: r, bottom: r, right: r)
    img.resizingMode = .stretch
    return img
}

// ---------- Kompaktansicht: JARVIS klein neben der Arbeit ----------
// Schwebendes Hilfsfenster: liegt über allen Fenstern und Schreibtischen, nimmt anderen Programmen aber nie den Fokus
// (du tippst weiter, während JARVIS zuhört oder spricht).
final class KompaktPanel: NSPanel {
    override var canBecomeKey: Bool { true }          // nur für Klicks in die Antwortkarte (z. B. Bestätigung)
    override var canBecomeMain: Bool { false }
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }   // auch an die Notch
}

// Griff über dem Kern bzw. der Insel: Klick = zuhören, Doppelklick = großes Fenster, Ziehen = verschieben (Kern),
// Rechtsklick = Menü
final class KompaktGriff: NSView {
    weak var app: JarvisApp?
    var ziehbar = true
    private var startMaus = NSPoint.zero
    private var startUrsprung = NSPoint.zero
    private var gezogen = false
    private var klick: DispatchWorkItem?
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) {
        startMaus = NSEvent.mouseLocation
        startUrsprung = window?.frame.origin ?? .zero
        gezogen = false
    }
    override func mouseDragged(with event: NSEvent) {
        guard ziehbar, let w = window else { return }
        let p = NSEvent.mouseLocation
        let dx = p.x - startMaus.x, dy = p.y - startMaus.y
        if !gezogen && abs(dx) + abs(dy) < 4 { return }
        gezogen = true
        w.setFrameOrigin(NSPoint(x: startUrsprung.x + dx, y: startUrsprung.y + dy))
    }
    override func mouseUp(with event: NSEvent) {
        if gezogen { app?.kernAnkerMerken(); return }
        klick?.cancel()
        if event.clickCount >= 2 { app?.vollEin(); return }
        let k = DispatchWorkItem { [weak self] in self?.app?.zuhoeren(nil) }
        klick = k
        DispatchQueue.main.asyncAfter(deadline: .now() + NSEvent.doubleClickInterval, execute: k)
    }
    override func rightMouseDown(with event: NSEvent) {
        if let m = app?.kompaktMenue() { NSMenu.popUpContextMenu(m, with: event, for: self) }
    }
    override func resetCursorRects() { addCursorRect(bounds, cursor: ziehbar ? .openHand : .pointingHand) }
}

final class JarvisApp: NSObject, NSApplicationDelegate, WKUIDelegate, WKNavigationDelegate, NSMenuDelegate, CLLocationManagerDelegate,
                       WKScriptMessageHandler {
    var importModus = 2
    let ortung = CLLocationManager()          // Standort für Wetter & Reiseziele (nur mit Erlaubnis)
    var ortTimer: Timer?                       // 1 = Kontakt, 2 = Dokument
    var port: Int { 47000 + Int(getuid()) % 1000 }
    var token: String {
        let f = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".atlas/token")
        return (try? String(contentsOf: f, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }
    var window: NSWindow!
    var web: WKWebView!
    var leiste: Griffleiste!
    var panel: KompaktPanel?
    var griff: KompaktGriff?
    var glas: NSVisualEffectView?                 // „Glas“ hinter der Antwortkarte: der Schreibtisch scheint verschwommen durch
    var kompakt = false
    var gross = false
    var kompaktArt: String {
        get { UserDefaults.standard.string(forKey: "kompaktArt") ?? "kern" }
        set { UserDefaults.standard.set(newValue, forKey: "kompaktArt") }
    }

    var startURL: URL {
        let port = 47000 + Int(getuid()) % 1000
        let tokenFile = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".atlas/token")
        let token = (try? String(contentsOf: tokenFile, encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let encoded = token.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? ""
        return URL(string: "http://127.0.0.1:\(port)/start?token=\(encoded)")!
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        buildMenu()
        let config = WKWebViewConfiguration()
        config.mediaTypesRequiringUserActionForPlayback = []      // Stimme ohne Klick abspielen
        config.preferences.setValue(true, forKey: "developerExtrasEnabled")
        if #available(macOS 12.3, *) { config.preferences.isElementFullscreenEnabled = true }   // YouTube-Vollbild
        config.userContentController.add(self, name: "jarvis")    // Meldungen der Seite (Kompaktansicht)
        web = WKWebView(frame: .zero, configuration: config)
        vorabSkript()
        web.uiDelegate = self
        web.navigationDelegate = self
        web.setValue(false, forKey: "drawsBackground")
        web.underPageBackgroundColor = .clear                      // Kompaktansicht: nichts außer dem Kern sichtbar

        window = JarvisFenster(contentRect: NSRect(x: 0, y: 0, width: 1500, height: 920),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                          backing: .buffered, defer: false)
        window.title = "JARVIS"
        (window as? JarvisFenster)?.empfang = { [weak self] pb in self?.empfangen(pb) ?? false }
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.backgroundColor = NSColor(red: 0.008, green: 0.02, blue: 0.035, alpha: 1)
        window.minSize = NSSize(width: 900, height: 600)
        let inhalt = NSView(frame: window.contentRect(forFrameRect: window.frame))
        // Seite beginnt unter der Leiste: so verdeckt die Leiste keine Schaltflächen und die
        // Fensterknöpfe (Schließen/Minimieren/Zoomen) sitzen frei darin.
        web.frame = NSRect(x: 0, y: 0, width: inhalt.bounds.width, height: inhalt.bounds.height - 28)
        web.autoresizingMask = [.width, .height]
        inhalt.addSubview(web)
        let griff = Griffleiste(frame: NSRect(x: 0, y: inhalt.bounds.height - 28, width: inhalt.bounds.width, height: 28))
        griff.autoresizingMask = [.width, .minYMargin]
        inhalt.addSubview(griff, positioned: .above, relativeTo: web)
        leiste = griff
        window.contentView = inhalt
        window.isMovable = true
        window.center()
        window.setFrameAutosaveName("JARVIS-Fenster")
        // Immer im normalen Fenster starten (Startsequenz sichtbar und abbrechbar); umschalten mit ⌃⌥K
        UserDefaults.standard.removeObject(forKey: "kompaktAktiv")
        window.makeKeyAndOrderFront(nil)
        absturzProtokollAn()

        AVCaptureDevice.requestAccess(for: .audio) { _ in }      // macOS fragt einmal, dann nie wieder
        globaleTaste()
        ortungStarten()
        web.load(URLRequest(url: startURL, cachePolicy: .reloadIgnoringLocalCacheData))
        NSApp.activate(ignoringOtherApps: true)
    }

    // Seite neu geladen (z. B. nach einem Update): Kompaktansicht wieder herstellen
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        if kompakt { js(kompaktJS()) }
    }

    // Klick aufs Dock-Symbol in der Kompaktansicht: großes Fenster
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if kompakt { vollEin() } else { window.makeKeyAndOrderFront(nil) }
        return true
    }

    // ---------- Kompaktansicht ----------
    func vorabSkript() {
        let uc = web.configuration.userContentController
        uc.removeAllUserScripts()
        let code = "window.JARVIS_APP={kompaktArt:'\(kompaktArt)'};document.documentElement.classList.add('mac-app');"
        uc.addUserScript(WKUserScript(source: code, injectionTime: .atDocumentStart, forMainFrameOnly: true))
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let d = message.body as? [String: Any] else { return }
        if let a = d["kompaktArt"] as? String, a == "kern" || a == "insel" { artSetzen(a) }
        if let g = d["groesse"] as? String, kompakt {
            let neu = g == "gross"
            if neu != gross { gross = neu; kompaktAnordnen(animiert: true) }
        }
        if let a = d["ansicht"] as? String {
            DispatchQueue.main.async { [weak self] in if a == "kompakt" { self?.kompaktEin() } else { self?.vollEin() } }
        }
    }

    @objc func kompaktUmschalten(_ sender: Any?) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            if self.kompakt { self.vollEin() } else { self.kompaktEin() }
        }
    }

    func kompaktEin() {
        if kompakt { return }
        if window.styleMask.contains(.fullScreen) {               // erst aus dem Vollbild heraus, sonst bleibt ein leerer Raum
            var beob: NSObjectProtocol?
            beob = NotificationCenter.default.addObserver(forName: NSWindow.didExitFullScreenNotification, object: window,
                                                          queue: .main) { [weak self] _ in
                if let b = beob { NotificationCenter.default.removeObserver(b) }
                self?.kompaktEin()
            }
            window.toggleFullScreen(nil)
            return
        }
        if panel == nil { panelBauen() }
        guard let p = panel, let inhalt = p.contentView else { return }
        window.makeFirstResponder(nil)
        kompakt = true
        gross = false
        UserDefaults.standard.set(true, forKey: "kompaktAktiv")
        kompaktAnordnen(animiert: false)
        web.removeFromSuperview()
        web.frame = inhalt.bounds
        web.autoresizingMask = [.width, .height]
        inhalt.addSubview(web, positioned: .below, relativeTo: griff)
        js(kompaktJS())
        p.orderFrontRegardless()
        window.orderOut(nil)
    }

    func vollEin() {
        guard kompakt else {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        kompakt = false
        gross = false
        UserDefaults.standard.set(false, forKey: "kompaktAktiv")
        web.removeFromSuperview()
        if let inhalt = window.contentView {
            web.frame = NSRect(x: 0, y: 0, width: inhalt.bounds.width, height: inhalt.bounds.height - 28)
            web.autoresizingMask = [.width, .height]
            inhalt.addSubview(web, positioned: .below, relativeTo: leiste)
        }
        js("window.jarvisKompakt && window.jarvisKompakt('')")
        panel?.orderOut(nil)
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func panelBauen() {
        let p = KompaktPanel(contentRect: NSRect(x: 0, y: 0, width: 180, height: 180),
                             styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.isFloatingPanel = true
        p.hidesOnDeactivate = false
        p.becomesKeyOnlyIfNeeded = true
        p.backgroundColor = .clear
        p.isOpaque = false
        p.hasShadow = false
        p.isReleasedWhenClosed = false
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        let inhalt = NSView(frame: NSRect(x: 0, y: 0, width: 180, height: 180))
        inhalt.wantsLayer = true
        inhalt.layer?.backgroundColor = NSColor.clear.cgColor
        let ev = NSVisualEffectView(frame: .zero)
        ev.material = .hudWindow
        ev.blendingMode = .behindWindow
        ev.state = .active
        ev.appearance = NSAppearance(named: .darkAqua)
        ev.maskImage = glasMaske(16)
        ev.isHidden = true
        ev.alphaValue = 0
        ev.autoresizingMask = []
        inhalt.addSubview(ev)
        glas = ev
        let g = KompaktGriff(frame: NSRect(x: 0, y: 0, width: 180, height: 180))
        g.app = self
        g.autoresizingMask = []
        inhalt.addSubview(g)
        p.contentView = inhalt
        panel = p
        griff = g
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                               object: nil, queue: .main) { [weak self] _ in
            guard let self = self, self.kompakt else { return }
            self.kompaktAnordnen(animiert: false)
            self.js(self.kompaktJS())
        }
    }

    // Insel: auf dem Bildschirm mit Notch, sonst auf dem Hauptbildschirm (oben mittig, über der Menüleiste)
    func inselBildschirm() -> NSScreen {
        NSScreen.screens.first(where: { $0.safeAreaInsets.top > 0 }) ?? NSScreen.main ?? NSScreen.screens[0]
    }
    func inselNotch(_ s: NSScreen) -> CGFloat {
        guard s.safeAreaInsets.top > 0, let l = s.auxiliaryTopLeftArea, let r = s.auxiliaryTopRightArea else { return 0 }
        return max(0, s.frame.width - l.width - r.width)
    }
    func inselHoehe(_ s: NSScreen) -> CGFloat {
        s.safeAreaInsets.top > 0 ? s.safeAreaInsets.top : NSStatusBar.system.thickness + 6
    }

    func kernAnker() -> (CGFloat, CGFloat) {
        let d = UserDefaults.standard
        if d.object(forKey: "kernX") != nil {
            let x = CGFloat(d.double(forKey: "kernX")), oben = CGFloat(d.double(forKey: "kernOben"))
            if NSScreen.screens.contains(where: { $0.frame.insetBy(dx: -20, dy: -20).contains(NSPoint(x: x, y: oben - 90)) }) {
                return (x, oben)
            }
        }
        let v = (NSScreen.main ?? NSScreen.screens[0]).visibleFrame
        return (v.maxX - 130, v.minY + 230)                       // Standard: unten rechts
    }
    func kernAnkerMerken() {
        guard let p = panel, kompaktArt == "kern" else { return }
        UserDefaults.standard.set(Double(p.frame.midX), forKey: "kernX")
        UserDefaults.standard.set(Double(p.frame.maxY), forKey: "kernOben")
    }

    func kompaktAnordnen(animiert: Bool) {
        guard let p = panel, let g = griff else { return }
        var f: NSRect
        var griffRahmen: NSRect
        var glasRahmen = NSRect.zero
        if kompaktArt == "insel" {
            p.level = .statusBar                                   // über der Menüleiste, an der Notch
            let s = inselBildschirm()
            let oben = inselHoehe(s)
            let schmal = max(inselNotch(s) + 230, 260)
            let w = gross ? max(schmal, 560) : schmal
            let h = gross ? oben + 130 : oben
            f = NSRect(x: s.frame.midX - w / 2, y: s.frame.maxY - h, width: w, height: h)
            griffRahmen = NSRect(x: (w - schmal) / 2, y: h - oben, width: schmal, height: oben)
            glasRahmen = NSRect(x: 18, y: 12, width: w - 36, height: max(0, h - oben - 18))      // wie .chat im CSS
            g.ziehbar = false
        } else {
            p.level = .floating
            let (cx, oben) = kernAnker()
            let w: CGFloat = gross ? 340 : 180
            let h: CGFloat = gross ? 350 : 180
            f = NSRect(x: cx - w / 2, y: oben - h, width: w, height: h)
            if let v = (NSScreen.screens.first(where: { $0.frame.contains(NSPoint(x: cx, y: oben - 90)) }) ?? NSScreen.main)?.visibleFrame {
                f.origin.x = min(max(f.origin.x, v.minX), v.maxX - w)       // Karte bleibt auf dem Bildschirm
                f.origin.y = max(f.origin.y, v.minY)
            }
            griffRahmen = NSRect(x: w / 2 - 90, y: h - 180, width: 180, height: 180)
            glasRahmen = NSRect(x: 8, y: 8, width: w - 16, height: max(0, h - 190))                 // wie .chat im CSS
            g.ziehbar = true
        }
        if let ev = glas {
            ev.frame = glasRahmen
            if gross {
                ev.isHidden = false
                NSAnimationContext.runAnimationGroup({ c in c.duration = 0.3; ev.animator().alphaValue = 1 })
            } else {
                ev.alphaValue = 0
                ev.isHidden = true
            }
        }
        if animiert {
            NSAnimationContext.runAnimationGroup({ c in
                c.duration = 0.22
                p.animator().setFrame(f, display: true)
            }, completionHandler: { g.frame = griffRahmen; p.invalidateCursorRects(for: g) })
        } else {
            p.setFrame(f, display: true)
        }
        g.frame = griffRahmen
        p.invalidateCursorRects(for: g)
    }

    func kompaktJS() -> String {
        if kompaktArt == "insel" {
            let s = inselBildschirm()
            return "window.jarvisKompakt && window.jarvisKompakt('insel',{notch:\(Int(inselNotch(s))),oben:\(Int(inselHoehe(s)))})"
        }
        return "window.jarvisKompakt && window.jarvisKompakt('kern',{})"
    }

    func artSetzen(_ a: String) {
        kompaktArt = a
        vorabSkript()
        js("window.kompaktArtGeaendert && window.kompaktArtGeaendert('\(a)')")
        if kompakt {
            gross = false
            kompaktAnordnen(animiert: false)
            js(kompaktJS())
        }
    }

    func kompaktMenue() -> NSMenu {
        let m = NSMenu()
        func eintrag(_ titel: String, _ aktion: Selector, _ an: Bool = false) {
            let i = NSMenuItem(title: titel, action: aktion, keyEquivalent: "")
            i.target = self
            i.state = an ? .on : .off
            m.addItem(i)
        }
        eintrag("Zuhören (⌃⌥J)", #selector(zuhoeren(_:)))
        eintrag("Großes Fenster (⌃⌥K)", #selector(kompaktUmschalten(_:)))
        m.addItem(.separator())
        eintrag("Schwebender Kern", #selector(artKern(_:)), kompaktArt == "kern")
        eintrag("Insel oben", #selector(artInsel(_:)), kompaktArt == "insel")
        m.addItem(.separator())
        eintrag("Einstellungen …", #selector(einstellungenVoll(_:)))
        eintrag("JARVIS beenden", #selector(beenden(_:)))
        return m
    }
    @objc func artKern(_ sender: Any?) { artSetzen("kern") }
    @objc func artInsel(_ sender: Any?) { artSetzen("insel") }
    @objc func einstellungenVoll(_ sender: Any?) { vollEin(); einstellungen(nil) }
    @objc func beenden(_ sender: Any?) { NSApp.terminate(nil) }
    @objc func zuhoeren(_ sender: Any?) { js("window.jarvisZuhoeren && window.jarvisZuhoeren()") }

    // Mikrofon für JARVIS (nur die lokale Adresse) ohne Nachfrage freigeben
    func webView(_ webView: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin,
                 initiatedByFrame frame: WKFrameInfo, type: WKMediaCaptureType,
                 decisionHandler: @escaping (WKPermissionDecision) -> Void) {
        let lokal = origin.host == "127.0.0.1" || origin.host == "localhost"
        decisionHandler(lokal && type != .camera ? .grant : .deny)
    }

    // Kern noch nicht gestartet? Kurz warten und erneut laden.
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let self = self else { return }
            self.web.load(URLRequest(url: self.startURL, cachePolicy: .reloadIgnoringLocalCacheData))
        }
    }

    // Links mit target="_blank" (Quellen, Wikimedia) im Standardbrowser öffnen
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if let url = navigationAction.request.url { NSWorkspace.shared.open(url) }
        return nil
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        if let url = navigationAction.request.url, let host = url.host,
           host != "127.0.0.1" && host != "localhost", navigationAction.navigationType == .linkActivated {
            NSWorkspace.shared.open(url)
            decisionHandler(.cancel)
            return
        }
        decisionHandler(.allow)
    }

    // ＋-Knopf im Chat: Dateiauswahl des Mac zeigen (WKWebView braucht dafür diese Methode)
    func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping ([URL]?) -> Void) {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = parameters.allowsMultipleSelection
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        if kompakt {
            panel.begin { antwort in completionHandler(antwort == .OK ? panel.urls : nil) }
        } else {
            panel.beginSheetModal(for: window) { antwort in
                completionHandler(antwort == .OK ? panel.urls : nil)
            }
        }
    }

    // Alerts aus der Seite
    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping () -> Void) {
        let alert = NSAlert()
        alert.messageText = message
        alert.runModal()
        completionHandler()
    }

    // confirm() aus der Seite – ohne diese Methode liefert WKWebView immer „Nein“
    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (Bool) -> Void) {
        let alert = NSAlert()
        alert.messageText = message
        alert.addButton(withTitle: "OK")
        alert.addButton(withTitle: "Abbrechen")
        completionHandler(alert.runModal() == .alertFirstButtonReturn)
    }

    // prompt() aus der Seite – ohne diese Methode liefert WKWebView immer null
    func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String, defaultText: String?,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (String?) -> Void) {
        let alert = NSAlert()
        alert.messageText = prompt
        let feld = NSTextField(frame: NSRect(x: 0, y: 0, width: 300, height: 24))
        feld.stringValue = defaultText ?? ""
        alert.accessoryView = feld
        alert.addButton(withTitle: "OK")
        alert.addButton(withTitle: "Abbrechen")
        alert.window.initialFirstResponder = feld
        completionHandler(alert.runModal() == .alertFirstButtonReturn ? feld.stringValue : nil)
    }

    // Schwebende Hilfsfenster zählen für macOS nicht als Fenster: ohne diese Ausnahme beendete sich JARVIS,
    // sobald das große Fenster für die Kompaktansicht ausgeblendet wurde.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { !kompakt }

    // ---------- Vom iPhone importieren (Foto aufnehmen / Dokumente scannen) ----------
    func menuWillOpen(_ menu: NSMenu) {
        if menu.title == "Ablage" { window.makeFirstResponder(window.contentView) }   // Bild landet beim Fenster
    }
    func menu(_ menu: NSMenu, willHighlight item: NSMenuItem?) {
        if let t = item?.tag, t == 1 || t == 2 { importModus = t }
    }
    func empfangen(_ pb: NSPasteboard) -> Bool {
        var daten: Data?, name = "Foto.jpg"
        if let pdf = pb.data(forType: .pdf) {
            daten = pdf; name = "Scan.pdf"
        } else if let bild = NSImage(pasteboard: pb), let tiff = bild.tiffRepresentation,
                  let rep = NSBitmapImageRep(data: tiff),
                  let jpg = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.9]) {
            daten = jpg
        }
        guard let d = daten else { return false }
        hochladen(d, name: name, kontakt: importModus == 1)
        return true
    }
    func hochladen(_ d: Data, name: String, kontakt: Bool) {
        var req = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/\(kontakt ? "kontakt/aus-bild" : "dokument")")!)
        req.httpMethod = "POST"; req.httpBody = d; req.timeoutInterval = 120
        req.setValue(token, forHTTPHeaderField: "x-atlas-token")
        req.setValue(name, forHTTPHeaderField: "x-dateiname")
        js("window.importStatus && window.importStatus('\(kontakt ? "Lese Kontaktdaten …" : "Lese Dokument …")')")
        NSApp.activate(ignoringOtherApps: true)
        window.makeFirstResponder(web)
        URLSession.shared.dataTask(with: req) { [weak self] data, resp, _ in
            DispatchQueue.main.async {
                guard let self = self else { return }
                let ok = (resp as? HTTPURLResponse)?.statusCode == 200
                if !ok { self.js("window.importStatus && window.importStatus('Import fehlgeschlagen')"); return }
                if !kontakt, let data = data, let s = String(data: data, encoding: .utf8) {
                    self.js("window.anhangVonApp && window.anhangVonApp(\(s))")
                }
            }
        }.resume()
    }
    func js(_ code: String) { web.evaluateJavaScript(code, completionHandler: nil) }

    // ---------- Standort (Ortungsdienste) → JARVIS-Kern ----------
    func ortungStarten() {
        ortung.delegate = self
        ortung.desiredAccuracy = kCLLocationAccuracyKilometer      // Ortsgenauigkeit genügt fürs Wetter
        ortung.distanceFilter = 2000
        if #available(macOS 11.0, *) {
            if ortung.authorizationStatus == .notDetermined { ortung.requestWhenInUseAuthorization() }
        }
        ortung.startUpdatingLocation()
        ortTimer = Timer.scheduledTimer(withTimeInterval: 900, repeats: true) { [weak self] _ in self?.ortung.requestLocation() }
    }
    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let l = locations.last, l.horizontalAccuracy >= 0, l.horizontalAccuracy < 20000 else { return }
        var req = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/standort")!)
        req.httpMethod = "POST"; req.timeoutInterval = 30
        req.setValue("application/json", forHTTPHeaderField: "content-type")
        req.setValue(token, forHTTPHeaderField: "x-atlas-token")
        let daten: [String: Any] = ["lat": l.coordinate.latitude, "lon": l.coordinate.longitude,
                                    "genauigkeit": l.horizontalAccuracy, "quelle": "mac"]
        req.httpBody = try? JSONSerialization.data(withJSONObject: daten)
        URLSession.shared.dataTask(with: req).resume()
    }
    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {}

    @objc func neuLaden(_ sender: Any?) { web.reloadFromOrigin() }      // immer frisch vom Kern, nie aus dem Zwischenspeicher

    @objc func startsequenz(_ sender: Any?) {
        web.evaluateJavaScript("window.startsequenz && window.startsequenz()", completionHandler: nil)
    }

    // Tasten überall auf dem Mac (brauchen keine Bedienungshilfen-Freigabe):
    // ⌥⌘N Telefonnotiz · ⌃⌥K Kompaktansicht ein/aus · ⌃⌥J zuhören
    var hotKeyRefs: [EventHotKeyRef?] = []
    func globaleTaste() {
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, ereignis, userData in
            guard let userData = userData, let ereignis = ereignis else { return noErr }
            var hk = EventHotKeyID()
            GetEventParameter(ereignis, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                              nil, MemoryLayout<EventHotKeyID>.size, nil, &hk)
            let app = Unmanaged<JarvisApp>.fromOpaque(userData).takeUnretainedValue()
            DispatchQueue.main.async {
                switch hk.id {
                case 2: app.kompaktUmschalten(nil)
                case 3: app.zuhoeren(nil)
                default: app.telefonnotiz(nil)
                }
            }
            return noErr
        }, 1, &spec, Unmanaged.passUnretained(self).toOpaque(), nil)
        for (nr, taste, mods) in [(UInt32(1), kVK_ANSI_N, cmdKey | optionKey),
                                  (UInt32(2), kVK_ANSI_K, controlKey | optionKey),
                                  (UInt32(3), kVK_ANSI_J, controlKey | optionKey)] {
            var ref: EventHotKeyRef?
            let id = EventHotKeyID(signature: OSType(0x4A52_5653), id: nr)        // 'JRVS'
            RegisterEventHotKey(UInt32(taste), UInt32(mods), id, GetApplicationEventTarget(), 0, &ref)
            hotKeyRefs.append(ref)
        }
    }

    @objc func einstellungen(_ sender: Any?) {
        // Ist die Oberfläche (noch) nicht geladen – z. B. weil der Kern nicht antwortet –, nicht stumm bleiben
        let code = "typeof window.einstellungenOeffnen === 'function' ? (window.einstellungenOeffnen(), 'ok') : 'fehlt'"
        web.evaluateJavaScript(code) { [weak self] erg, _ in
            if (erg as? String) != "ok" { self?.kernHinweis() }
        }
    }

    func kernHinweis() {
        let a = NSAlert()
        a.messageText = "JARVIS-Oberfläche ist nicht geladen"
        a.informativeText = "Der JARVIS-Kern antwortet gerade nicht (Port \(port)). Die Einstellungen sind erst erreichbar, " +
            "wenn die Oberfläche geladen ist.\n\nIm Terminal: jarvis dienst neustart – Details: jarvis dienst log"
        a.addButton(withTitle: "Neu laden")
        a.addButton(withTitle: "OK")
        if a.runModal() == .alertFirstButtonReturn {
            web.load(URLRequest(url: startURL, cachePolicy: .reloadIgnoringLocalCacheData))
        }
    }

    @objc func einfuehrung(_ sender: Any?) {
        web.evaluateJavaScript("window.einfuehrung && window.einfuehrung(true)", completionHandler: nil)
    }

    @objc func funktionsliste(_ sender: Any?) {
        web.evaluateJavaScript("window.funktionslisteZeigen && window.funktionslisteZeigen()", completionHandler: nil)
    }

    @objc func telefonnotiz(_ sender: Any?) {
        web.evaluateJavaScript("window.telefonnotiz && window.telefonnotiz()", completionHandler: nil)
    }

    func buildMenu() {
        let main = NSMenu()

        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "Über JARVIS", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        let prefs = NSMenuItem(title: "Einstellungen …", action: #selector(einstellungen(_:)), keyEquivalent: ",")
        prefs.target = self
        appMenu.addItem(prefs)
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "JARVIS ausblenden", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "JARVIS beenden", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        main.addItem(appItem)

        let ablageItem = NSMenuItem()
        let ablage = NSMenu(title: "Ablage")
        ablage.delegate = self
        for (titel, tag) in [("Kontakt vom iPhone", 1), ("Dokument vom iPhone", 2)] {
            let it = NSMenuItem(title: titel, action: nil, keyEquivalent: "")
            it.identifier = NSMenuItem.importFromDeviceIdentifier       // macOS füllt: Foto aufnehmen, Dokumente scannen …
            it.tag = tag
            ablage.addItem(it)
        }
        ablageItem.submenu = ablage
        main.addItem(ablageItem)

        let editItem = NSMenuItem()
        let edit = NSMenu(title: "Bearbeiten")
        edit.addItem(withTitle: "Widerrufen", action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: "Wiederholen", action: Selector(("redo:")), keyEquivalent: "Z")
        edit.addItem(.separator())
        edit.addItem(withTitle: "Ausschneiden", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Kopieren", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Einsetzen", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Alles auswählen", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = edit
        main.addItem(editItem)

        let viewItem = NSMenuItem()
        let view = NSMenu(title: "Darstellung")
        let reload = NSMenuItem(title: "Neu laden", action: #selector(neuLaden(_:)), keyEquivalent: "r")
        reload.target = self
        view.addItem(reload)
        let boot = NSMenuItem(title: "Startsequenz abspielen", action: #selector(startsequenz(_:)), keyEquivalent: "")
        boot.target = self
        view.addItem(boot)
        let full = NSMenuItem(title: "Vollbild", action: #selector(NSWindow.toggleFullScreen(_:)), keyEquivalent: "f")
        full.keyEquivalentModifierMask = [.command, .control]
        view.addItem(full)
        view.addItem(.separator())
        let klein = NSMenuItem(title: "Kompaktansicht ein/aus (⌃⌥K)", action: #selector(kompaktUmschalten(_:)), keyEquivalent: "")
        klein.target = self
        view.addItem(klein)
        let kern = NSMenuItem(title: "Kompakt: Schwebender Kern", action: #selector(artKern(_:)), keyEquivalent: "")
        kern.target = self
        view.addItem(kern)
        let insel = NSMenuItem(title: "Kompakt: Insel oben", action: #selector(artInsel(_:)), keyEquivalent: "")
        insel.target = self
        view.addItem(insel)
        let hoer = NSMenuItem(title: "Zuhören (⌃⌥J)", action: #selector(zuhoeren(_:)), keyEquivalent: "")
        hoer.target = self
        view.addItem(hoer)
        viewItem.submenu = view
        main.addItem(viewItem)

        let windowItem = NSMenuItem()
        let win = NSMenu(title: "Fenster")
        win.addItem(withTitle: "Im Dock ablegen", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        win.addItem(withTitle: "Zoomen", action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
        win.addItem(.separator())
        let notiz = NSMenuItem(title: "Telefonnotiz starten/beenden (⌥⌘N)", action: #selector(telefonnotiz(_:)), keyEquivalent: "")
        notiz.target = self
        win.addItem(notiz)
        windowItem.submenu = win
        main.addItem(windowItem)

        let hilfeItem = NSMenuItem()
        let hilfe = NSMenu(title: "Hilfe")
        let tour = NSMenuItem(title: "Einführung starten", action: #selector(einfuehrung(_:)), keyEquivalent: "")
        tour.target = self
        hilfe.addItem(tour)
        let liste = NSMenuItem(title: "Was kann JARVIS? (Funktionsliste)", action: #selector(funktionsliste(_:)), keyEquivalent: "")
        liste.target = self
        hilfe.addItem(liste)
        hilfeItem.submenu = hilfe
        main.addItem(hilfeItem)
        NSApp.helpMenu = hilfe

        NSApp.mainMenu = main
    }
}

// Häkchen im Menü: welche Kompaktansicht gewählt ist
extension JarvisApp: NSMenuItemValidation {
    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if menuItem.action == #selector(artKern(_:)) { menuItem.state = kompaktArt == "kern" ? .on : .off }
        if menuItem.action == #selector(artInsel(_:)) { menuItem.state = kompaktArt == "insel" ? .on : .off }
        if menuItem.action == #selector(kompaktUmschalten(_:)) { menuItem.state = kompakt ? .on : .off }
        return true
    }
}

let app = NSApplication.shared
let delegate = JarvisApp()
app.delegate = delegate
app.setActivationPolicy(.regular)
app.run()
