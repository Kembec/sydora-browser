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
            // The first request makes SwiftUI build its tree; read it after.
            AXProbe.snapshot(pid: getpid()) { _ in
                after(1) {
                    self.controlLabelSweep {
                        self.reloadStopChecks {
                            self.spaceSwitcherChecks {
                                self.tabRowChecks {
                                    self.muteTargetChecks {
                                        self.library.settings.showChromeToolbar = toolbar
                                        self.deleteSpaceAlertChecks { done() }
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

    private func window(_ nodes: [AXProbe.Node]) -> [AXProbe.Node] {
        guard let frame = browser.window?.frame else { return nodes }
        return nodes.filter { frame.insetBy(dx: -1, dy: -1).contains(AXProbe.cocoaFrame($0.frame)) }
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

    /// SwiftUI builds its accessibility tree on demand and in parts: look
    /// until two looks half a second apart see the same buttons (at most 5 s).
    private func settled(tries: Int = 10, previous: Int = -1, _ check: @escaping @MainActor ([AXProbe.Node]) -> Void) {
        look { nodes in
            let count = self.buttons(nodes).count
            if count == previous || tries <= 1 { return check(nodes) }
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
            self.expect(unnamed.isEmpty, "interaction: every button has a name (\(unnamed.count) of \(all.count) without: "
                        + unnamed.prefix(6).map { "'\($0.name)'/\($0.help)@\(Int($0.frame.minX)),\(Int($0.frame.minY))" }
                        .joined(separator: " ") + ")")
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
        look { nodes in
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
                self.look { nodes in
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
    /// follows the state. Whether a pointer click 9 pt beside the symbol
    /// hits it, and that dragging out of a press cancels, needs real pointer
    /// events: clicks synthesized inside the process do not reach SwiftUI's
    /// controls, so a check with them would prove nothing (SKIP, reference
    /// Mac).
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
            Swift.print("[selftest] SKIP interaction: pointer hit area beside the speaker and drag-out cancel: "
                        + "needs real pointer events; run on a reference Mac")
            after(0.2) { done() }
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
                                    finish()
                                }
                            }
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
    }

    @MainActor static func snapshot(pid: pid_t, limit: Int = 8000, then done: @escaping @MainActor ([Node]) -> Void) {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 5)
        var nodes: [Node] = []
        var queue: [AXUIElement] = [app]
        while !queue.isEmpty, nodes.count < limit {
            let element = queue.removeFirst()
            nodes.append(node(element))
            queue.append(contentsOf: (value(element, kAXChildrenAttribute) as? [AXUIElement]) ?? [])
        }
        DispatchQueue.main.async { done(nodes) }
    }

    @MainActor static func press(_ node: Node, then done: @escaping @MainActor (Bool) -> Void) {
        let result = AXUIElementPerformAction(node.element, kAXPressAction as CFString)
        DispatchQueue.main.async { done(result == .success) }
    }

    /// |frame| in AppKit's screen coordinates (origin at the bottom left).
    @MainActor static func cocoaFrame(_ frame: CGRect) -> NSRect {
        let height = NSScreen.screens.first?.frame.height ?? 0
        return NSRect(x: frame.minX, y: height - frame.maxY, width: frame.width, height: frame.height)
    }

    private static func node(_ element: AXUIElement) -> Node {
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
                    actions: actionNames(element))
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
