import AppKit
import ApplicationServices
import SydoraCore
import SydoraLocalization

/// Sydora: the interaction contract (sydora/docs/INTERACTION.md), checked
/// through what users and assistive clients actually get: the accessibility
/// tree as the system's Accessibility API serves it to VoiceOver (read and
/// pressed through AXUIElement, like any assistive app), real mouse and key
/// events sent through the window, and the alert the app really shows.
/// Calling a controller method proves nothing about the button in front of
/// it, so the checks here go through the controls.
///
/// `--selftest --interaction-test` runs these (in CI). The accessibility
/// checks need the Accessibility permission for the process that starts the
/// app; without it they print SKIP with the reason, never ok. Hover, the
/// focus ring with keyboard navigation and VoiceOver's speech need a person
/// on a reference Mac (INTERACTION.md, Coverage).
extension SelfTest {
    func interactionChecks(then done: @escaping () -> Void) {
        spokenLabelChecks()
        faviconContrastChecks()
        siteDataClearingChecks {
            guard AXIsProcessTrusted() else {
                for check in ["control names and roles", "Reload ↔ Stop for VoiceOver", "space switcher for VoiceOver",
                              "tab rows for VoiceOver", "mute button for VoiceOver"] {
                    Swift.print("[selftest] SKIP interaction: \(check): no Accessibility permission for this process "
                                + "(System Settings › Privacy & Security › Accessibility); run on a reference Mac")
                }
                return self.deleteSpaceAlertChecks { done() }
            }
            let toolbar = self.library.settings.showChromeToolbar
            self.library.settings.showChromeToolbar = false
            // The window must be on the current desktop for the system to
            // serve its tree; it joins every desktop for the checks, without
            // taking focus.
            let behavior = self.browser.window?.collectionBehavior
            self.browser.window?.collectionBehavior.insert(.canJoinAllSpaces)
            self.browser.window?.orderFrontRegardless()
            @MainActor func finish() {
                self.library.settings.showChromeToolbar = toolbar
                if let behavior { self.browser.window?.collectionBehavior = behavior }
                self.deleteSpaceAlertChecks { done() }
            }
            // The first request makes SwiftUI build its tree; read it after.
            AXProbe.snapshot(pid: getpid()) { _ in
                after(1) {
                  self.windowInTree { found in
                    guard found else { return finish() }
                    self.controlLabelSweep {
                        self.reloadStopChecks {
                            self.spaceSwitcherChecks {
                                self.tabRowChecks {
                                    self.muteTargetChecks {
                                        self.peekBarChecks { finish() }
                                    }
                                }
                            }
                        }
                    }
                  }
                }
            }
        }
    }

    // MARK: Accessibility (what VoiceOver gets)

    /// The nodes inside the browser window's accessibility window (matched
    /// by frame), not the menu bar, other windows or popovers of other
    /// windows. Empty when the system does not serve that window.
    private func window(_ nodes: [AXProbe.Node]) -> [AXProbe.Node] {
        guard let frame = browser.window?.frame else { return [] }
        return self.nodes(nodes, in: frame)
    }

    /// The nodes inside the accessibility window whose frame is |frame|.
    private func nodes(_ nodes: [AXProbe.Node], in frame: NSRect) -> [AXProbe.Node] {
        nodes.filter { node in
            guard let window = node.window else { return false }
            let cocoa = AXProbe.cocoaFrame(window)
            return abs(cocoa.minX - frame.minX) < 2 && abs(cocoa.minY - frame.minY) < 2
                && abs(cocoa.width - frame.width) < 2 && abs(cocoa.height - frame.height) < 2
        }
    }

    /// The browser window is in the tree the system serves. If not, one
    /// failure with what the tree has instead, and the accessibility checks
    /// do not run (they would only fail on an empty list).
    private func windowInTree(then next: @escaping (Bool) -> Void) {
        settled { nodes in
            let inside = self.window(nodes)
            let window = self.browser.window
            let windows = nodes.filter { $0.role == kAXWindowRole as String }
                .map { "'\($0.name)' \(AXProbe.cocoaFrame($0.frame))" }
            var ours = "none"
            if let window {
                ours = "\(window.frame), visible \(window.isVisible), on this desktop \(window.isOnActiveSpace), "
                    + "occluded \(!window.occlusionState.contains(.visible)), screen locked \(AXProbe.screenIsLocked)"
            }
            self.expect(!inside.isEmpty, "interaction: the browser window is in the accessibility tree "
                        + "(\(nodes.count) elements, \(inside.count) in the window; AX windows \(windows); browser window \(ours))")
            if inside.isEmpty {
                let roles = Dictionary(grouping: nodes, by: \.role).mapValues(\.count)
                    .sorted { $0.value > $1.value }.prefix(10).map { "\($0.key)=\($0.value)" }
                let first = nodes.prefix(20).map { "\($0.role)@\(Int($0.frame.minX)),\(Int($0.frame.minY))" }
                Swift.print("[selftest] interaction: tree roles \(roles), first nodes \(first.joined(separator: " "))")
            }
            next(!inside.isEmpty)
        }
    }

    /// The window's controls VoiceOver presents as buttons ("button", "menu
    /// button"), without the title bar's close, minimize, zoom and full-screen
    /// buttons, which the system draws and names by their subrole.
    private func buttons(_ nodes: [AXProbe.Node]) -> [AXProbe.Node] {
        window(nodes).filter {
            [kAXButtonRole as String, kAXMenuButtonRole as String].contains($0.role)
                && !AXProbe.windowButtons.contains($0.subrole)
        }
    }

    private func button(_ name: String, in nodes: [AXProbe.Node]) -> AXProbe.Node? {
        buttons(nodes).first { $0.name == name }
    }

    private func look(_ check: @escaping @MainActor ([AXProbe.Node]) -> Void) {
        AXProbe.snapshot(pid: getpid(), then: check)
    }

    /// |frame| (accessibility coordinates: top left of the main screen) lies
    /// inside the browser window and on a screen: a real click there lands
    /// where it is aimed.
    private func visible(_ frame: CGRect) -> Bool {
        guard let window = browser.window?.frame else { return false }
        let cocoa = AXProbe.cocoaFrame(frame)
        let point = NSPoint(x: cocoa.midX, y: cocoa.midY)
        return window.insetBy(dx: 1, dy: 1).contains(point) && NSScreen.screens.contains { $0.frame.contains(point) }
    }

    /// Looks until a button named |name| is in the window (at most 5 s): the
    /// tree is rebuilt in parts after the window changes. The check decides
    /// what its absence means.
    private func lookFor(_ name: String, tries: Int = 10, _ check: @escaping @MainActor ([AXProbe.Node]) -> Void) {
        look { nodes in
            if self.button(name, in: nodes) != nil || tries <= 1 { return check(nodes) }
            after(0.5) { self.lookFor(name, tries: tries - 1, check) }
        }
    }

    /// SwiftUI builds its accessibility tree on demand and in parts: look
    /// until two looks half a second apart see the same buttons, at least
    /// one (at most 5 s).
    private func settled(tries: Int = 10, previous: Int = -1, _ check: @escaping @MainActor ([AXProbe.Node]) -> Void) {
        look { nodes in
            let count = self.buttons(nodes).count
            if (count > 0 && count == previous) || tries <= 1 { return check(nodes) }
            after(0.5) { self.settled(tries: tries - 1, previous: count, check) }
        }
    }

    // MARK: Checks

    private func spokenLabelChecks() {
        expect(Interaction.spokenLabel("Neu laden (⌘R)") == "Neu laden"
               && Interaction.spokenLabel("Agents (⌃0)") == "Agents"
               && Interaction.spokenLabel("Sidebar anheften (⌘S)\nKI-Steuerung aktiv") == "Sidebar anheften"
               && Interaction.spokenLabel("Split View") == "Split View"
               && Interaction.spokenLabel("Matrix (Film)") == "Matrix (Film)",
               "interaction: VoiceOver names drop the shortcut, keep other parentheses")
        expect(ReloadControl.help(loading: true) != ReloadControl.help(loading: false)
               && ReloadControl.symbol(loading: true) == "xmark",
               "interaction: Reload and Stop have their own symbol and tooltip")
    }

    /// A white favicon and a black one, on the light and the dark theme's
    /// favorite tiles (rest, hover, selected): each either reaches 3:1 on
    /// every fill or gets a plate it reaches 3:1 on.
    private func faviconContrastChecks() {
        func icon(_ color: NSColor) -> NSImage {
            NSImage(size: NSSize(width: 16, height: 16), flipped: false) { rect in
                color.setFill()
                NSBezierPath(ovalIn: rect.insetBy(dx: 2, dy: 2)).fill()
                return true
            }
        }
        let white = icon(.white), black = icon(.black)
        for (name, dark) in [("light", false), ("dark", true)] {
            let fills = SpaceTheme(ArcImporter.neutralTheme, systemDark: dark).tileFills
            for (iconName, image) in [("white", white), ("black", black)] {
                guard let tone = FaviconTone.color(of: image) else {
                    expect(false, "interaction: a \(iconName) favicon has a measurable color")
                    continue
                }
                let plate = FaviconTone.plate(for: image, on: fills)
                let worst = fills.map { tone.contrast(with: $0) }.min() ?? 0
                let readable = plate.map { tone.contrast(with: $0) >= FaviconTone.minimumContrast }
                    ?? (worst >= FaviconTone.minimumContrast)
                expect(readable, "interaction: a \(iconName) favicon reads on the \(name) theme's tiles "
                       + "(worst fill \(String(format: "%.1f", worst)):1, plate \(plate?.hex ?? "none"))")
            }
        }
        // An action row ("Bei GitHub anmelden") reads as an action: full
        // contrast, not the secondary text's.
        for dark in [false, true] {
            let theme = SpaceTheme(ArcImporter.neutralTheme, systemDark: dark)
            let contrast = theme.actionTextRGB.contrast(with: theme.average)
            expect(contrast >= 4.5 && theme.secondaryOpacity < 1,
                   "interaction: an action row's text reaches 4.5:1 on the \(dark ? "dark" : "light") sidebar "
                   + "(\(String(format: "%.1f", contrast)):1), more than the hints around it")
        }
        // The case the plate exists for: white on the light theme's selected tile.
        let light = SpaceTheme(ArcImporter.neutralTheme, systemDark: false).tileFills
        expect(FaviconTone.plate(for: white, on: light) != nil,
               "interaction: a white favicon on the light theme's selected tile gets a plate")
        expect(FaviconTone.plate(for: black, on: light) == nil,
               "interaction: a black favicon on the light theme needs no plate")
    }

    /// Every button in the window has a name, and not an SF Symbol's
    /// ("arrow.clockwise") or an empty one.
    private func controlLabelSweep(then done: @escaping () -> Void) {
        settled { nodes in
            let all = self.buttons(nodes)
            let roles = Dictionary(grouping: self.window(nodes), by: \.role).mapValues(\.count)
            Swift.print("[selftest] interaction: accessibility tree \(nodes.count) elements, "
                        + "roles \(roles.sorted { $0.value > $1.value }.prefix(8).map { "\($0.key)=\($0.value)" })")
            Swift.print("[selftest] interaction: controls " + all.map {
                "\($0.kind.isEmpty ? $0.role : $0.kind):'\($0.name)'\($0.selected ? "[selected]" : "")"
            }.joined(separator: ", "))
            let symbolLike = try? NSRegularExpression(pattern: "^[a-z0-9]+(\\.[a-z0-9]+)+$")
            let unnamed = all.filter { node in
                let range = NSRange(node.name.startIndex..., in: node.name)
                return node.name.trimmingCharacters(in: .whitespaces).isEmpty
                    || symbolLike?.firstMatch(in: node.name, range: range) != nil
            }
            self.expect(all.count >= 10, "interaction: the window exposes its buttons to VoiceOver (\(all.count))")
            self.expect(!all.isEmpty && unnamed.isEmpty, "interaction: every button has a name (\(unnamed.count) of \(all.count) without: "
                        + unnamed.prefix(6).map { "'\($0.name)'/\($0.help)@\(Int($0.frame.minX)),\(Int($0.frame.minY))" }
                        .joined(separator: " ") + ")")
            // A folder can be made where folders go, not only from menus.
            let newFolder = all.first { $0.name == Interaction.spokenLabel(L("Neuer Ordner")) }
            self.expect(newFolder.map { $0.frame.width >= Interaction.minimumTarget && $0.frame.height >= Interaction.minimumTarget } ?? false,
                        "interaction: the pinned section shows a New Folder button (\(newFolder.map { "\(Int($0.frame.width))×\(Int($0.frame.height))" } ?? "none"))")
            done()
        }
    }

    /// Reload turns into Stop while the page loads: the name VoiceOver reads
    /// and the tooltip follow the symbol; Back is disabled without history.
    private func reloadStopChecks(then done: @escaping () -> Void) {
        guard let tab = browser.state.activeItem else {
            expect(false, "interaction: a tab is shown for the Reload check")
            return done()
        }
        let reload = Interaction.spokenLabel(L(ReloadControl.help(loading: false)))
        let stop = Interaction.spokenLabel(L(ReloadControl.help(loading: true)))
        let wasLoading = tab.isLoading
        tab.isLoading = false
        after(0.3) {
            self.look { nodes in
                let idle = self.button(reload, in: nodes)
                self.expect(idle != nil && self.button(stop, in: nodes) == nil
                            && idle?.help == L(ReloadControl.help(loading: false)),
                            "interaction: an idle page offers \"\(reload)\" (name and tooltip)")
                let back = self.button(Interaction.spokenLabel(L("Zurück (⌘[)")), in: nodes)
                self.expect(back != nil && back?.enabled == tab.canGoBack,
                            "interaction: Back is disabled for VoiceOver exactly when there is no history")
                tab.isLoading = true
                after(0.3) {
                    self.look { nodes in
                        let loading = self.button(stop, in: nodes)
                        self.expect(loading != nil && self.button(reload, in: nodes) == nil
                                    && loading?.help == L(ReloadControl.help(loading: true)),
                                    "interaction: a loading page offers \"\(stop)\" (name and tooltip), not Reload")
                        tab.isLoading = wasLoading
                        after(0.2) { done() }
                    }
                }
            }
        }
    }

    /// The space switcher at the top of the sidebar is a menu: one control
    /// named after the current space (not one per icon, name and chevron),
    /// that opens its menu, and whose name follows a switch.
    private func spaceSwitcherChecks(then done: @escaping () -> Void) {
        let start = browser.state.space
        guard let other = library.spaces.first(where: { $0 !== start }) else {
            expect(false, "interaction: two spaces for the space switcher check")
            return done()
        }
        lookFor(start.name) { nodes in
            let all = self.buttons(nodes)
            guard let switcher = all.first(where: { $0.name == start.name }) else {
                self.expect(false, "interaction: the space switcher is a control named after the space ('\(start.name)')")
                return done()
            }
            let parts = all.filter { $0.element != switcher.element && switcher.frame.insetBy(dx: -1, dy: -1).contains($0.frame) }
            self.expect(switcher.role == kAXMenuButtonRole as String && parts.isEmpty,
                        "interaction: the space switcher is one menu button named after the space "
                        + "(\(switcher.role), parts \(parts.map(\.name)))")
            self.expect(switcher.actions.contains(kAXShowMenuAction as String) || switcher.actions.contains(kAXPressAction as String),
                        "interaction: VoiceOver can open the space switcher's menu (\(switcher.actions))")
            self.expect(switcher.frame.height >= Interaction.minimumTarget,
                        "interaction: the space switcher is at least \(Int(Interaction.minimumTarget)) pt tall (\(switcher.frame.size))")
            self.browser.switchSpace(to: other)
            after(0.5) {
                self.lookFor(other.name) { nodes in
                    self.expect(self.button(other.name, in: nodes) != nil && self.button(start.name, in: nodes) == nil,
                                "interaction: the space switcher's name follows a switch")
                    self.browser.switchSpace(to: start)
                    after(0.5) { done() }
                }
            }
        }
    }

    /// Tab rows are gestures too (drag, ⇧/⌘-selection): VoiceOver finds them
    /// by title, sees which is selected, and pressing one shows that tab.
    private func tabRowChecks(then done: @escaping () -> Void) {
        let shown = browser.state.activeItem
        let space = browser.state.space
        let visible = space.pinned.items.filter { $0.kind == .tab } + space.today.items.filter { $0.kind == .tab }
        guard let other = visible.first(where: { $0 !== shown }) else {
            expect(false, "interaction: a second visible tab for the tab row check")
            return done()
        }
        look { nodes in
            guard let row = self.button(other.displayTitle, in: nodes) else {
                self.expect(false, "interaction: a tab row is a button named after its tab ('\(other.displayTitle)')")
                return done()
            }
            self.expect(row.selected == false, "interaction: an inactive tab row is not selected")
            AXProbe.press(row) { pressed in
                after(0.5) {
                    self.expect(pressed && self.browser.state.activeItem === other,
                                "interaction: VoiceOver's press on a tab row shows the tab")
                    self.look { nodes in
                        self.expect(self.button(other.displayTitle, in: nodes)?.selected == true,
                                    "interaction: the shown tab's row is selected for VoiceOver")
                        if let shown { self.browser.select(shown) }
                        after(0.5) { done() }
                    }
                }
            }
        }
    }

    /// The speaker on a playing tab: its accessible frame is at least the
    /// minimum target, VoiceOver's press mutes and unmutes, and its name
    /// follows the state. The pointer part (a click 9 pt from the symbol's
    /// center hits it; dragging out of a press cancels) needs real pointer
    /// events, because clicks synthesized inside the process do not reach
    /// SwiftUI's controls: it runs with --real-pointer (it moves the pointer
    /// and clicks, so only on a Mac set aside for it), and prints SKIP
    /// otherwise.
    /// Peek's header: every button named and at least 20 × 20 pt, the site
    /// first, "Als Tab öffnen" with its words, Close apart from the other
    /// actions, the bar flush with the card, a double-click hint, and Esc
    /// (a key event through the app's queue, as typed) closing the card.
    private func peekBarChecks(then done: @escaping () -> Void) {
        let peek = browser.peek
        peek.open("https://example.com/?peek-interaction", from: browser.state.activeItem)
        func backdropButtons(_ nodes: [AXProbe.Node]) -> [AXProbe.Node] {
            guard let frame = peek.backdropWindow?.frame else { return [] }
            return self.nodes(nodes, in: frame).filter { $0.role == kAXButtonRole as String }
        }
        func finish() {
            if peek.isOpen { peek.close() }
            after(0.3) { done() }
        }
        func settle(_ tries: Int, _ previous: Int, _ check: @escaping @MainActor ([AXProbe.Node]) -> Void) {
            look { nodes in
                let count = backdropButtons(nodes).count
                if (count > 0 && count == previous) || tries <= 1 { return check(nodes) }
                after(0.5) { settle(tries - 1, count, check) }
            }
        }
        after(1) {
            settle(10, -1) { nodes in
                let buttons = backdropButtons(nodes)
                let unnamed = buttons.filter { $0.name.isEmpty }
                self.expect(!buttons.isEmpty && unnamed.isEmpty,
                            "interaction: Peek's header buttons have names (\(buttons.count - unnamed.count) of \(buttons.count): "
                            + "\(buttons.map(\.name).joined(separator: ", ")))")
                let small = buttons.filter { $0.frame.width < Interaction.minimumTarget || $0.frame.height < Interaction.minimumTarget }
                self.expect(!buttons.isEmpty && small.isEmpty,
                            "interaction: Peek's header buttons are at least 20 × 20 pt (\(small.map { "\($0.name) \(Int($0.frame.width))×\(Int($0.frame.height))" }))")
                let closeName = Interaction.spokenLabel(L("Schließen (Esc)"))
                let tabName = Interaction.spokenLabel(L("Als Tab öffnen"))
                guard let close = buttons.first(where: { $0.name == closeName }) else {
                    self.expect(false, "interaction: Peek's header has Close (\(closeName))")
                    return finish()
                }
                let others = buttons.filter { $0.name != closeName }
                let nearest = others.map { other -> CGFloat in
                    max(other.frame.minX - close.frame.maxX, close.frame.minX - other.frame.maxX)
                }.min() ?? 0
                self.expect(!others.isEmpty && nearest >= 24,
                            "interaction: Peek's Close is at least 24 pt from any other action (\(Int(nearest)) pt)")
                let tab = buttons.first { $0.name == tabName }
                self.expect((tab?.frame.width ?? 0) >= 60,
                            "interaction: \"\(tabName)\" shows its words, not only a symbol (\(Int(tab?.frame.width ?? 0)) pt wide)")
                let heading = self.nodes(nodes, in: peek.backdropWindow?.frame ?? .zero)
                    .first { $0.name.hasPrefix("example.com") }
                let hint = L("Doppelklick zum Füllen des Fensters")
                self.expect(heading != nil, "interaction: Peek's header names the site first (example.com)")
                self.expect(heading.map { $0.help.contains(hint) } ?? false,
                            "interaction: Peek's header says what a double-click does (\(heading?.help ?? "no heading"))")
                if let window = self.browser.window {
                    let card = window.convertToScreen(peek.cardFrame)
                    let header = buttons.map { AXProbe.cocoaFrame($0.frame) }
                    let flush = header.allSatisfy { $0.minY >= card.maxY - 1 && $0.maxY <= card.maxY + PeekBar.height + 1 }
                    self.expect(!header.isEmpty && flush,
                                "interaction: Peek's header sits on the card, within \(Int(PeekBar.height)) pt of it")
                }
                // Esc, as typed: through the event queue and Peek's key monitor.
                guard let backdrop = peek.backdropWindow else { return finish() }
                NSApp.activate(ignoringOtherApps: true)
                backdrop.makeKey()
                after(0.3) {
                    // Esc goes to the key window, and an app macOS keeps in
                    // the background has none: not a pass, not a failure.
                    guard NSApp.isActive else {
                        Swift.print("[selftest] SKIP interaction: Esc closes Peek: Sydora is not in front (macOS refused "
                                    + "the activation while another app is in use); --real-pointer brings it forward with a click")
                        return finish()
                    }
                    guard let esc = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                                     windowNumber: backdrop.windowNumber, context: nil, characters: "\u{1b}",
                                                     charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53)
                    else { return finish() }
                    NSApp.postEvent(esc, atStart: false)
                    after(0.5) {
                        self.expect(!peek.isOpen, "interaction: Esc closes Peek (key window: "
                                    + "\(NSApp.keyWindow === backdrop ? "the card" : String(describing: NSApp.keyWindow.map { type(of: $0) })))")
                        finish()
                    }
                }
            }
        }
    }

    private func muteTargetChecks(then done: @escaping () -> Void) {
        guard let tab = browser.state.activeItem, tab.pane != nil else {
            expect(false, "interaction: a loaded tab for the mute check")
            return done()
        }
        let wasAudible = tab.isAudible
        tab.isAudible = true
        tab.isMuted = false
        let mute = Interaction.spokenLabel(L("Stummschalten")), unmute = Interaction.spokenLabel(L("Ton einschalten"))
        func finish() {
            if tab.isMuted { browser.toggleMute(tab) }
            tab.isAudible = wasAudible
            after(0.2) { done() }
        }
        func pointer() {
            guard CommandLine.arguments.contains("--real-pointer") else {
                Swift.print("[selftest] SKIP interaction: pointer hit area beside the speaker and drag-out cancel: "
                            + "needs real pointer events; run --interaction-test --real-pointer on a Mac set aside for it")
                return finish()
            }
            self.realPointerMuteChecks(tab, mute: mute) { finish() }
        }
        after(0.4) {
            self.look { nodes in
                guard let speaker = self.button(mute, in: nodes) else {
                    self.expect(false, "interaction: a playing tab has a mute button named \"\(mute)\"")
                    return finish()
                }
                self.expect(speaker.frame.width >= Interaction.minimumTarget && speaker.frame.height >= Interaction.minimumTarget,
                            "interaction: the speaker's target is at least \(Int(Interaction.minimumTarget)) pt "
                            + "(\(Int(speaker.frame.width))×\(Int(speaker.frame.height)))")
                AXProbe.press(speaker) { pressed in
                    after(0.3) {
                        self.look { nodes in
                            self.expect(pressed && tab.isMuted && self.browser.state.activeItem === tab
                                        && self.button(unmute, in: nodes) != nil && self.button(mute, in: nodes) == nil,
                                        "interaction: VoiceOver's press on the speaker mutes, and it then offers \"\(unmute)\"")
                            guard let again = self.button(unmute, in: nodes) else { return finish() }
                            AXProbe.press(again) { _ in
                                after(0.3) {
                                    self.expect(!tab.isMuted, "interaction: a second press turns the sound back on")
                                    pointer()
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    /// With --real-pointer: real clicks from the window server on the
    /// speaker. Sydora comes to the front; nothing is clicked unless the
    /// topmost window at the point is Sydora's; the pointer goes back where
    /// it was.
    private func realPointerMuteChecks(_ tab: Item, mute: String, then done: @escaping () -> Void) {
        guard !AXProbe.screenIsLocked else {
            expect(false, "interaction: real pointer: the screen is locked; nothing clicked")
            return done()
        }
        NSApp.activate(ignoringOtherApps: true)
        browser.window?.makeKeyAndOrderFront(nil)
        let home = CGEvent(source: nil)?.location ?? .zero
        // A frame saved on another display can leave the window mostly off
        // the screens there are: put it on the main screen for the clicks,
        // back where it was after.
        let saved = browser.window?.frame
        if let window = browser.window, let screen = NSScreen.main?.visibleFrame,
           !screen.insetBy(dx: -1, dy: -1).contains(window.frame) {
            let size = NSSize(width: min(window.frame.width, screen.width), height: min(window.frame.height, screen.height))
            window.setFrame(NSRect(x: screen.midX - size.width / 2, y: screen.midY - size.height / 2,
                                   width: size.width, height: size.height), display: true)
            Swift.print("[selftest] interaction: real pointer: window moved onto the screen for the clicks "
                        + "(\(saved.map { "\($0)" } ?? "?") → \(window.frame))")
        }
        func finish() {
            CGWarpMouseCursorPosition(home)
            if let saved, browser.window?.frame != saved { browser.window?.setFrame(saved, display: true) }
            done()
        }
        // The tree is rebuilt after the window comes forward: look until
        // the speaker is there (at most 5 s).
        // The tab plays nothing: the engine reports it silent after the
        // mute toggles, and the speaker goes. Playing again, for the check.
        func playing() { if !tab.isAudible { tab.isAudible = true } }
        func speaker(_ tries: Int, then next: @escaping @MainActor (AXProbe.Node?) -> Void) {
            playing()
            look { nodes in
                if let node = self.button(mute, in: nodes) {
                    if self.visible(node.frame) { return next(node) }
                    // A row scrolled out of the sidebar has a frame outside
                    // the window, even off the screen: scroll it in first.
                    if tries > 1 {
                        AXUIElementPerformAction(node.element, "AXScrollToVisible" as CFString)
                        return after(0.5) { speaker(tries - 1, then: next) }
                    }
                    Swift.print("[selftest] interaction: real pointer: the speaker stays outside the window or the screen "
                                + "(\(node.frame), actions \(node.actions)); nothing clicked")
                    return next(nil)
                }
                if tries <= 1 {
                    Swift.print("[selftest] interaction: real pointer: buttons now "
                                + self.buttons(nodes).map { "'\($0.name)'" }.joined(separator: ", "))
                    return next(nil)
                }
                after(0.5) { speaker(tries - 1, then: next) }
            }
        }
        // macOS may refuse an app that activates itself while the user works
        // in another one; a real click on its window brings it forward.
        // That click lands on the speaker: an inactive window's first click
        // only activates, and if it does toggle, the state is put back
        // before anything is checked.
        func front(then next: @escaping @MainActor () -> Void) {
            guard !NSApp.isActive else { return next() }
            browser.window?.orderFrontRegardless()
            speaker(10) { node in
                guard let node else {
                    self.expect(false, "interaction: real pointer: the speaker is in the tree and on screen")
                    return finish()
                }
                let center = CGPoint(x: node.frame.midX, y: node.frame.midY)
                guard self.visible(node.frame), AXProbe.frontmostWindowIsOurs(at: center) else {
                    self.expect(false, "interaction: real pointer: another window covers the speaker "
                                + "(\(AXProbe.frontmostWindowOwner(at: center) ?? "?")); nothing clicked")
                    return finish()
                }
                let before = tab.isMuted
                playing()
                AXProbe.click([(.leftMouseDown, center), (.leftMouseUp, center)])
                after(0.8) {
                    if tab.isMuted != before { self.browser.toggleMute(tab) }
                    self.expect(NSApp.isActive, "interaction: real pointer: a real click brings Sydora to the front")
                    NSApp.isActive ? after(0.5) { next() } : finish()
                }
            }
        }
        front {
            speaker(10) { node in
                guard let node else {
                    self.expect(false, "interaction: real pointer: the speaker is in the tree and on screen")
                    return finish()
                }
                let center = CGPoint(x: node.frame.midX, y: node.frame.midY)
                // Above the center, outside the symbol (y grows downward).
                let above = CGPoint(x: center.x, y: center.y - (Interaction.minimumTarget / 2 - 1))
                let away = CGPoint(x: center.x + 60, y: center.y)
                guard self.visible(node.frame), self.visible(CGRect(origin: above, size: .zero)),
                      AXProbe.frontmostWindowIsOurs(at: above), AXProbe.frontmostWindowIsOurs(at: center) else {
                    self.expect(false, "interaction: real pointer: another window covers the speaker "
                                + "(\(AXProbe.frontmostWindowOwner(at: center) ?? "?")); nothing clicked")
                    return finish()
                }
                @MainActor func state() -> String {
                    "muted \(tab.isMuted), active \(NSApp.isActive), key \(NSApp.keyWindow === self.browser.window)"
                }
                Swift.print("[selftest] interaction: real pointer: speaker \(node.frame), center \(center), above \(above); \(state())")
                // Control: a click on the center itself. Without it, "a
                // dragged press does nothing" would also pass if no click
                // reached the app.
                var before = tab.isMuted
                playing()
                AXProbe.click([(.leftMouseDown, center), (.leftMouseUp, center)])
                after(0.4) {
                    let landed = tab.isMuted != before
                    Swift.print("[selftest] interaction: real pointer: after the center click \(state())")
                    self.expect(landed, "interaction: a real click on the speaker's center toggles it")
                    guard landed else { return finish() }
                    before = tab.isMuted
                    playing()
                    AXProbe.click([(.leftMouseDown, above), (.leftMouseUp, above)])
                    after(0.4) {
                        Swift.print("[selftest] interaction: real pointer: after the click above \(state())")
                        self.expect(tab.isMuted != before,
                                    "interaction: a real click \(Int(Interaction.minimumTarget / 2 - 1)) pt above the speaker's center toggles it")
                        let pressed = tab.isMuted
                        playing()
                        AXProbe.click([(.leftMouseDown, center), (.leftMouseDragged, away), (.leftMouseUp, away)])
                        after(0.4) {
                            self.expect(tab.isMuted == pressed, "interaction: a real press dragged out of the speaker does nothing")
                            finish()
                        }
                    }
                }
            }
        }
    }

    /// Deleting a space asks first, and the keys a hand may hit by reflex do
    /// not delete: Return does nothing, Escape cancels. The alert the app
    /// shows, with real key events.
    private func deleteSpaceAlertChecks(then done: @escaping () -> Void) {
        guard let window = browser.window, let space = library.spaces.last, library.spaces.count > 1 else {
            expect(false, "interaction: two spaces for the delete check")
            return done()
        }
        let count = library.spaces.count
        let alert = browser.deleteSpaceAlert(space)
        alert.layout()
        expect(alert.buttons.first?.hasDestructiveAction == true && alert.buttons.first?.keyEquivalent == ""
               && alert.buttons.last?.keyEquivalent == "\u{1b}",
               "interaction: \"Löschen\" has no Return key; Escape is \"Abbrechen\"")
        var answer: NSApplication.ModalResponse?
        alert.beginSheetModal(for: window) { answer = $0 }
        after(0.5) {
            self.key("\r", 36, alert.window)
            after(0.5) {
                self.expect(answer == nil, "interaction: Return in the delete-space alert deletes nothing")
                self.key("\u{1b}", 53, alert.window)
                after(0.5) {
                    self.expect(answer == .alertSecondButtonReturn && self.library.spaces.count == count,
                                "interaction: Escape cancels deleting a space (\(String(describing: answer?.rawValue)))")
                    if answer == nil { window.endSheet(alert.window) }
                    done()
                }
            }
        }
    }

    private func key(_ characters: String, _ code: UInt16, _ window: NSWindow) {
        guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                           windowNumber: window.windowNumber, context: nil, characters: characters,
                                           charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code)
        else { return }
        if !window.performKeyEquivalent(with: event) { window.sendEvent(event) }
    }

    /// Clearing site data: one request per profile and origin at a time,
    /// "cleared" only after confirmation, failures and timeouts reported,
    /// results kept apart by identity and bounded.
    private func siteDataClearingChecks(then done: @escaping () -> Void) {
        let clearing = SiteDataClearing()
        let a = SiteDataClearing.key(origin: "https://example.com", profile: "Default")
        let b = SiteDataClearing.key(origin: "https://example.com", profile: "Profile 2")
        var pending: [@MainActor (Bool) -> Void] = []
        var outcomes: [SiteDataClearing.Phase] = []
        let first = clearing.clear(a, perform: { pending.append($0) }, done: { outcomes.append($0) })
        let second = clearing.clear(a, perform: { pending.append($0) }, done: { outcomes.append($0) })
        expect(first && !second && clearing.sent == 1 && clearing.phase(a) == .clearing,
               "interaction: a second clear of the same site joins the first (1 request, not 2)")
        clearing.clear(b, perform: { pending.append($0) })
        expect(clearing.sent == 2 && clearing.phase(b) == .clearing,
               "interaction: the same site in another profile is cleared on its own")
        expect(clearing.phase(a) != .cleared, "interaction: nothing says \"cleared\" before the engine answers")
        pending[0](true)
        pending[0](false)  // a late second answer changes nothing
        expect(clearing.phase(a) == .cleared && outcomes == [.cleared] && clearing.phase(b) == .clearing,
               "interaction: the answer marks only its own site and profile as cleared, once")
        pending[1](false)
        expect(clearing.phase(b) == .failed, "interaction: a failed clear is reported as failed")
        let retry = clearing.clear(b, perform: { pending.append($0) })
        expect(retry && clearing.sent == 3, "interaction: a failed clear can be retried")
        for index in 0..<40 {
            let key = SiteDataClearing.key(origin: "https://site\(index).example", profile: "Default")
            clearing.clear(key, perform: { $0(true) })
        }
        expect(clearing.phases.count <= SiteDataClearing.keep + 1,
               "interaction: kept results are bounded (\(clearing.phases.count))")
        let timeout = SiteDataClearing.timeout
        SiteDataClearing.timeout = 0.3
        let silent = SiteDataClearing.key(origin: "https://silent.example", profile: "Default")
        clearing.clear(silent, perform: { _ in })
        SiteDataClearing.timeout = timeout
        after(0.6) {
            self.expect(clearing.phase(silent) == .failed, "interaction: no answer in time is a failure, not a spinner forever")
            done()
        }
    }
}

/// Reads this app's accessibility tree through the system's Accessibility
/// API, as VoiceOver does. Requests to the app's own process are answered
/// in process on the calling thread, and the engine allows its accessibility
/// objects only on the main thread, so the probe runs there. Self-test only.
enum AXProbe {
    static let windowButtons: Set<String> = [kAXCloseButtonSubrole as String, kAXMinimizeButtonSubrole as String,
                                             kAXZoomButtonSubrole as String, kAXFullScreenButtonSubrole as String]

    struct Node: @unchecked Sendable {
        let element: AXUIElement
        let role: String
        let subrole: String
        /// What VoiceOver says the element is ("button", "menu button").
        let kind: String
        /// What VoiceOver reads: the description (SwiftUI's label), else the title.
        let name: String
        let help: String
        /// Global coordinates, origin at the top left of the main screen.
        let frame: CGRect
        let enabled: Bool
        let selected: Bool
        /// The actions an assistive client can perform (AXPress, AXShowMenu).
        let actions: [String]
        /// The frame of the AXWindow this node is in (nil: menu bar, app).
        let window: CGRect?
    }

    @MainActor static func snapshot(pid: pid_t, limit: Int = 8000, then done: @escaping @MainActor ([Node]) -> Void) {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 5)
        var nodes: [Node] = []
        // The tree is not a tree: the menu bar can lead back to the
        // application. Each element is visited once, the windows come first
        // (AXWindows, not only AXChildren), and menus are not walked into:
        // they are thousands of items no check reads, and they used up the
        // limit before the windows were reached.
        var seen: [CFHashCode: [AXUIElement]] = [:]
        func firstVisit(_ element: AXUIElement) -> Bool {
            let hash = CFHash(element)
            if seen[hash, default: []].contains(where: { CFEqual($0, element) }) { return false }
            seen[hash, default: []].append(element)
            return true
        }
        let windows = (value(app, kAXWindowsAttribute) as? [AXUIElement]) ?? []
        var queue: [(AXUIElement, CGRect?)] = [(app, nil)] + windows.map { ($0, nil) }
        let menus: Set<String> = [kAXMenuBarRole as String, kAXMenuRole as String, kAXMenuBarItemRole as String,
                                  kAXMenuItemRole as String]
        var index = 0
        while index < queue.count, nodes.count < limit {
            let (element, window) = queue[index]
            index += 1
            guard firstVisit(element) else { continue }
            let item = node(element, window: window)
            nodes.append(item)
            guard !menus.contains(item.role) else { continue }
            let inside = item.role == kAXWindowRole as String ? item.frame : window
            queue.append(contentsOf: ((value(element, kAXChildrenAttribute) as? [AXUIElement]) ?? []).map { ($0, inside) })
        }
        DispatchQueue.main.async { done(nodes) }
    }

    @MainActor static func press(_ node: Node, then done: @escaping @MainActor (Bool) -> Void) {
        let result = AXUIElementPerformAction(node.element, kAXPressAction as CFString)
        DispatchQueue.main.async { done(result == .success) }
    }

    /// Real pointer events through the window server (they move the
    /// pointer), in global coordinates with the origin at the top left.
    static func click(_ events: [(CGEventType, CGPoint)]) {
        let source = CGEventSource(stateID: .hidSystemState)
        for (type, point) in events {
            if type == .leftMouseDown {
                CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: .left)?
                    .post(tap: .cghidEventTap)
            }
            let event = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: point, mouseButton: .left)
            event?.setIntegerValueField(.mouseEventClickState, value: 1)
            event?.post(tap: .cghidEventTap)
            usleep(30_000)
        }
    }

    /// The topmost normal window at |point| (global, top left origin)
    /// belongs to this process.
    /// The session's screen is locked: macOS then serves no windows to
    /// accessibility clients, and a real click would go to the lock screen.
    static var screenIsLocked: Bool {
        let session = CGSessionCopyCurrentDictionary() as? [String: Any]
        return (session?["CGSSessionScreenIsLocked"] as? Bool) ?? false
    }

    static func frontmostWindowIsOurs(at point: CGPoint) -> Bool {
        frontmostWindowOwner(at: point) == nil
    }

    /// The app whose window is frontmost at |point| when it is not this one
    /// ("nothing" when no window is there); nil when it is ours.
    static func frontmostWindowOwner(at point: CGPoint) -> String? {
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]] ?? []
        for info in list {
            guard (info[kCGWindowLayer as String] as? Int) == 0,
                  let bounds = info[kCGWindowBounds as String] as? [String: CGFloat] else { continue }
            let frame = CGRect(x: bounds["X"] ?? 0, y: bounds["Y"] ?? 0, width: bounds["Width"] ?? 0, height: bounds["Height"] ?? 0)
            guard frame.contains(point) else { continue }
            if (info[kCGWindowOwnerPID as String] as? Int32) == getpid() { return nil }
            return info[kCGWindowOwnerName as String] as? String ?? "another app"
        }
        return "nothing"
    }

    /// |frame| in AppKit's screen coordinates (origin at the bottom left).
    @MainActor static func cocoaFrame(_ frame: CGRect) -> NSRect {
        let height = NSScreen.screens.first?.frame.height ?? 0
        return NSRect(x: frame.minX, y: height - frame.maxY, width: frame.width, height: frame.height)
    }

    private static func node(_ element: AXUIElement, window: CGRect?) -> Node {
        let description = value(element, kAXDescriptionAttribute) as? String ?? ""
        let title = value(element, kAXTitleAttribute) as? String ?? ""
        var origin = CGPoint.zero, size = CGSize.zero
        if let position = value(element, kAXPositionAttribute) { AXValueGetValue(position as! AXValue, .cgPoint, &origin) }
        if let extent = value(element, kAXSizeAttribute) { AXValueGetValue(extent as! AXValue, .cgSize, &size) }
        return Node(element: element,
                    role: value(element, kAXRoleAttribute) as? String ?? "",
                    subrole: value(element, kAXSubroleAttribute) as? String ?? "",
                    kind: value(element, kAXRoleDescriptionAttribute) as? String ?? "",
                    name: description.isEmpty ? title : description,
                    help: value(element, kAXHelpAttribute) as? String ?? "",
                    frame: CGRect(origin: origin, size: size),
                    enabled: value(element, kAXEnabledAttribute) as? Bool ?? true,
                    selected: value(element, kAXSelectedAttribute) as? Bool ?? false,
                    actions: actionNames(element),
                    window: window)
    }

    private static func actionNames(_ element: AXUIElement) -> [String] {
        var names: CFArray?
        return AXUIElementCopyActionNames(element, &names) == .success ? (names as? [String] ?? []) : []
    }

    private static func value(_ element: AXUIElement, _ attribute: String) -> CFTypeRef? {
        var result: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, attribute as CFString, &result) == .success ? result : nil
    }
}
