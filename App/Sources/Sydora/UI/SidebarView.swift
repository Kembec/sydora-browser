import AppKit
import SydoraCore
import SydoraLocalization
import SydoraShared
import SwiftUI
import UniformTypeIdentifiers

struct SidebarView: View {
    let browser: BrowserWindowController
    /// Shown over the page while the sidebar is collapsed.
    var floating = false

    var body: some View {
        let _ = RenderProbe.hit("SidebarView")  // Sydora: counted by --ux-bench only
        Group {
            if browser.state.libraryVisible {
                LibraryView(browser: browser)
            } else {
                sidebar
            }
        }
        .ignoresSafeArea()
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: {
            if !floating { browser.state.sidebarFrame = $0 }
        }
        // Follows the fingers during a swipe between spaces. Sydora: read in
        // a modifier of its own, so a frame of the swipe re-evaluates only
        // that, not the sidebar's body.
        .modifier(SwipeFollow(state: browser.state))
        // Clip the swipe to the sidebar, but up into the transparent title
        // bar: plain .clipped() cut off the top row next to the window buttons.
        .mask { Rectangle().ignoresSafeArea() }
    }

    private var sidebar: some View {
        let theme = browser.theme
        let stack = browser.state.downloadStack
        return VStack(alignment: .leading, spacing: 0) {
            content(theme: theme)
                // The newest downloads over the library button, the sidebar
                // blurred away behind them.
                .blur(radius: stack.isShown ? 18 : 0)
                .opacity(stack.isShown ? 0 : 1)
                .allowsHitTesting(!stack.isShown)
                .overlay {
                    if stack.isShown {
                        DownloadStackView(browser: browser, stack: stack, theme: theme)
                            .transition(.opacity)
                    }
                }
            // Sydora: no space bar at the bottom (it got in the way); the
            // space title bar at the top switches spaces and holds its tools.
            Spacer().frame(height: 8)
        }
        .padding(.horizontal, 8)
        .ignoresSafeArea()
        .foregroundStyle(theme.foreground)
        .environment(\.colorScheme, theme.colorScheme)
        .tint(theme.foreground)
    }

    /// Everything above the space bar.
    private func content(theme: SpaceTheme) -> some View {
        let state = browser.state
        let space = state.space
        return VStack(alignment: .leading, spacing: 0) {
            SidebarTopBar(browser: browser, theme: theme, floating: floating)
            if !browser.isPrivate, !browser.isSeparate, !browser.isStandalone {
                SpaceTitleBar(browser: browser, space: space, theme: theme, isDocked: !floating)
                    .padding(.bottom, 6)
            }
            if browser.library.settings.showSidebarAddress {
                AddressPill(browser: browser, theme: theme)
                    .padding(.bottom, 8)
            }
            // The toolbar above the page has them while it shows.
            if state.agentsVisible {
                AgentsList(browser: browser, theme: theme)
                    .frame(maxHeight: .infinity, alignment: .top)
            } else {
                // Sydora: one scroll view per space, which keeps its own
                // position (SpaceScroll).
                SpaceScroll(browser: browser, space: space, theme: theme)
                    .id(space.id)
            }
            if browser.library.settings.meetingBar || Meetings.shared.testMeeting != nil,
               !browser.isStandalone, let meeting = Meetings.shared.current {
                MeetingCard(browser: browser, meeting: meeting, theme: theme)
            }
            if let share = browser.screenShare {
                ScreenShareCard(browser: browser, sharer: share.sharer, shared: share.shared, theme: theme)
            }
            if let player = browser.player {
                MediaCard(browser: browser, source: player, theme: theme)
            }
            if case .ready = Updater.shared.phase {
                UpdateBanner(theme: theme)
            }
        }
    }
}

/// Sydora: the sidebar's offset and fade while a swipe moves it.
private struct SwipeFollow: ViewModifier {
    let state: BrowserState

    func body(content: Content) -> some View {
        let offset = state.swipeOffset
        content
            .offset(x: offset)
            .opacity(1 - min(CGFloat(0.6), abs(CGFloat(offset)) / CGFloat(220)))
    }
}

/// Sydora: a space's favorites, pinned and today tabs. Lazy stacks, so the
/// cost of a render follows the rows on screen, not the library's size; and
/// each space keeps its scroll position (it used to carry over to the next
/// space). sydora/docs/EXPERIENCE.md, PERFORMANCE.md "Experience".
private struct SpaceScroll: View {
    let browser: BrowserWindowController
    let space: Space
    let theme: SpaceTheme
    @State private var position: ScrollPosition

    init(browser: BrowserWindowController, space: Space, theme: SpaceTheme) {
        self.browser = browser
        self.space = space
        self.theme = theme
        _position = State(initialValue: ScrollPosition(y: browser.state.sidebarScroll[space.id] ?? 0))
    }

    var body: some View {
        let browser = browser, id = space.id
        ScrollViewReader { proxy in
            ScrollView(.vertical) {
                LazyVStack(alignment: .leading, spacing: 8) {
                    if browser.isPrivate {
                        PrivateHeader(theme: theme)
                    } else if !browser.isSeparate {
                        // A separate window has only tabs, no bookmarks.
                        FavoritesGrid(browser: browser, theme: theme)
                        PinnedSection(browser: browser, space: space, theme: theme)
                    }
                    TodaySection(browser: browser, space: space, theme: theme)
                }
                .padding(.bottom, 12)
            }
            .scrollPosition($position)
            // Saved only when the user scrolled: a lazy stack's estimated
            // height may clamp a restored offset, which is not saved back.
            .onScrollPhaseChange { _, phase, context in
                if phase == .idle { browser.state.sidebarScroll[id] = context.geometry.contentOffset.y }
            }
            // A row being renamed (a new folder at the top of Pinned) may not
            // exist in a lazy stack: bring it into view, the least distance.
            .onChange(of: browser.state.renamingItemID) { _, renaming in
                guard let renaming else { return }
                withAnimation(Motion.animation(.sidebar)) { proxy.scrollTo(renaming) }
            }
        }
        .scrollIndicators(.never)
        // The free space under the tabs takes drops too: they go last.
        .contentShape(Rectangle())
        // Sydora: a right-click where no row has a menu of its own opens the
        // sidebar's settings.
        .contextMenu {
            Button("Sidebar anpassen …") {
                (NSApp.delegate as? AppDelegate)?.showSettings(page: .general, section: SettingsSection.sidebar)
            }
        }
        .onDrop(of: UTType.sidebarDrops, isTargeted: nil) { providers in
            browser.handleDrop(providers, target: .end(space.today))
        }
    }
}

/// A private window has no spaces, favorites or pinned tabs, only this.
private struct PrivateHeader: View {
    let theme: SpaceTheme

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("Privates Fenster", systemImage: "eyeglasses")
                .font(.system(size: 13, weight: .semibold))
            Text("Kein Verlauf, keine Cookies auf der Festplatte. Alles ist weg, sobald du das Fenster schließt.")
                .font(.system(size: 11.5))
                .foregroundStyle(theme.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10).fill(theme.tile))
    }
}

/// Media playing in another tab or in Spotify, as a small player: the
/// cover, what plays and an equalizer while it plays. Resting the pointer on
/// it opens the controls (position, previous, play, next, sound,
/// picture-in-picture); a click on the cover or the title goes to the tab
/// (or Spotify).
private struct MediaCard: View {
    let browser: BrowserWindowController
    let source: NowPlaying
    let theme: SpaceTheme
    @State private var expanded = false
    @State private var collapsing: Task<Void, Never>?

    private var media: MediaState {
        switch source {
        case .tab(let item): return item.media ?? MediaState()
        case .spotify(let media): return media
        }
    }

    /// The tab it plays in; nil for Spotify.
    private var tab: Item? {
        if case .tab(let item) = source { return item }
        return nil
    }

    var body: some View {
        let media = self.media
        VStack(spacing: 0) {
            header(media)
            if expanded {
                VStack(spacing: 2) {
                    if media.isSeekable {
                        MediaProgress(media: media, theme: theme) { seek(to: $0) }
                    } else if media.live {
                        LiveBadge()
                    }
                    controls(media)
                }
                .padding(.top, 6)
                .transition(.opacity)
            }
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 7)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(expanded ? theme.tileHover : theme.tile))
        .onHover { hover($0) }
        .padding(.top, 6)
    }

    private func header(_ media: MediaState) -> some View {
        HStack(spacing: 4) {
            Button { show() } label: {
                HStack(spacing: 9) {
                    MediaArtwork(source: source, media: media, theme: theme)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(media.title.isEmpty ? (tab?.displayTitle ?? "Spotify") : media.title)
                            .font(.system(size: 12.5, weight: .semibold)).lineLimit(1)
                        Text(subtitle(media))
                            .font(.system(size: 11)).foregroundStyle(theme.secondary).lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(L(showHelp))
            if expanded {
                if let tab, media.video {
                    IconButton(symbol: media.pip ? "pip.exit" : "pip.enter", help: "Bild-in-Bild", size: 12) {
                        browser.mediaCommand(tab, media.pip ? "exitpip" : "pip")
                    }
                }
                IconButton(symbol: "xmark", help: "Schließen (hält die Wiedergabe an)", size: 11) {
                    dismiss()
                }
            } else {
                Equalizer(playing: media.playing)
                    .padding(.trailing, 7)
            }
        }
    }

    private func subtitle(_ media: MediaState) -> String {
        if !media.artist.isEmpty { return media.artist }
        if !media.album.isEmpty { return media.album }
        return tab.map { CommandBarModel.shortURL($0.currentURL) } ?? "Spotify"
    }

    private func controls(_ media: MediaState) -> some View {
        HStack(spacing: 0) {
            IconButton(symbol: "arrow.up.right", help: L(showHelp), size: 11) {
                show()
            }
            Spacer(minLength: 0)
            HStack(spacing: 6) {
                IconButton(symbol: "backward.fill", help: media.previous ? "Vorheriger Titel" : "Zum Anfang", size: 12) {
                    command("previous")
                }
                .disabled(!media.previous && !media.isSeekable)
                PlayPauseButton(playing: media.playing, theme: theme) {
                    command("toggle")
                }
                IconButton(symbol: "forward.fill", help: "Nächster Titel", size: 12) {
                    command("next")
                }
                .disabled(!media.next)
            }
            Spacer(minLength: 0)
            if let tab {
                IconButton(symbol: tab.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill",
                           help: tab.isMuted ? "Ton einschalten" : "Stummschalten", size: 12) {
                    browser.toggleMute(tab)
                }
            } else {
                // Keeps the middle buttons in the middle.
                Color.clear.frame(width: IconButton.width, height: 24)
            }
        }
    }

    private var showHelp: String { tab == nil ? "Spotify öffnen" : "Zum Tab wechseln" }

    private func show() {
        switch source {
        case .tab(let item): browser.select(item)
        case .spotify: SpotifyPlayer.shared.show()
        }
    }

    private func command(_ command: String) {
        switch source {
        case .tab(let item): browser.mediaCommand(item, command)
        case .spotify: SpotifyPlayer.shared.command(command)
        }
    }

    private func seek(to seconds: Double) {
        switch source {
        case .tab(let item): browser.seekMedia(item, to: seconds)
        case .spotify: SpotifyPlayer.shared.seek(to: seconds)
        }
    }

    private func dismiss() {
        switch source {
        case .tab(let item): browser.dismissMedia(item)
        case .spotify: SpotifyPlayer.shared.dismiss()
        }
    }

    private func hover(_ inside: Bool) {
        collapsing?.cancel()
        if inside {
            Motion.perform(.popover) { expanded = true }
        } else {
            // A moment's grace, so the controls stay when the pointer slips off.
            collapsing = Task {
                try? await Task.sleep(for: .milliseconds(350))
                guard !Task.isCancelled else { return }
                Motion.perform(.popover) { expanded = false }
            }
        }
    }
}

/// The cover of what plays, or the site's (or Spotify's) icon on a tile.
private struct MediaArtwork: View {
    let source: NowPlaying
    let media: MediaState
    let theme: SpaceTheme
    private static let size: CGFloat = 32

    var body: some View {
        ZStack {
            if let cover = ArtworkStore.shared.image(for: media.artwork, profile: profile) {
                Image(nsImage: cover)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fill)
                    .frame(width: Self.size, height: Self.size)
                    .transition(.opacity)
            } else {
                Rectangle().fill(theme.tile)
                switch source {
                case .tab(let item):
                    FaviconView(item: item, size: 16, fills: [theme.tileFills[0]])
                case .spotify:
                    if let icon = SpotifyPlayer.shared.icon {
                        Image(nsImage: icon).resizable().frame(width: 22, height: 22)
                    } else {
                        Image(systemName: "music.note").font(.system(size: 13, weight: .semibold))
                    }
                }
            }
        }
        .frame(width: Self.size, height: Self.size)
        .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        .shadow(color: .black.opacity(0.15), radius: 1.5, y: 1)
        .animation(.easeOut(duration: 0.2), value: media.artwork)
    }

    /// Covers load through the tab's profile; Spotify's through the default one.
    private var profile: OACProfile? {
        switch source {
        case .tab(let item): return item.pane?.profile
        case .spotify: return OACProfile.default
        }
    }
}

/// Four bars that dance while something plays and rest when it pauses.
private struct Equalizer: View {
    let playing: Bool
    private static let speeds: [Double] = [2.6, 3.7, 3.1, 4.3]

    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 30, paused: !playing)) { context in
            let time = context.date.timeIntervalSinceReferenceDate
            HStack(spacing: 2) {
                ForEach(0..<4, id: \.self) { index in
                    let level = CGFloat(playing ? 0.3 + 0.7 * abs(sin(time * Self.speeds[index] + Double(index) * 1.3)) : 0.25)
                    Capsule().frame(width: 2.5, height: 12 * level)
                }
            }
            .frame(height: 12)
        }
        .opacity(playing ? 0.85 : 0.45)
        .accessibilityLabel(playing ? "Spielt" : "Pausiert")
    }
}

/// Play and pause, on a round tile like a player's main button.
private struct PlayPauseButton: View {
    let playing: Bool
    let theme: SpaceTheme
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: playing ? "pause.fill" : "play.fill")
                .font(.system(size: 13, weight: .semibold))
                .contentTransition(.symbolEffect(.replace))
        }
        .buttonStyle(ControlButtonStyle(outline: .circle, width: 30, height: 30, rest: theme.tile, hover: theme.selection,
                                        pressed: theme.foreground.opacity(0.22), restOpacity: 1))
        .help(L(playing ? "Pause" : "Abspielen"))
        .accessibilityLabel(Text(verbatim: L(playing ? "Pause" : "Abspielen")))
    }
}

/// The position as a bar that can be clicked and dragged, with the time
/// played and the time left below it.
private struct MediaProgress: View {
    let media: MediaState
    let theme: SpaceTheme
    let seek: (Double) -> Void
    /// Where the bar is held (0–1), while dragging and until the page
    /// reports the new position.
    @State private var scrub: Double?
    @State private var dragging = false
    @State private var hovering = false

    var body: some View {
        TimelineView(.animation(minimumInterval: 0.25, paused: !media.playing || scrub != nil)) { context in
            let duration = media.duration
            let position = scrub.map { $0 * duration } ?? media.position(at: context.date)
            let fraction = duration > 0 ? min(1, position / duration) : 0
            VStack(spacing: 1) {
                GeometryReader { geometry in
                    let width = max(1, geometry.size.width)
                    let thickness: CGFloat = hovering || dragging ? 6 : 4
                    ZStack(alignment: .leading) {
                        Capsule().fill(theme.foreground.opacity(0.18))
                        Capsule().fill(theme.foreground.opacity(0.85))
                            .frame(width: max(thickness, width * CGFloat(fraction)))
                    }
                    .frame(height: thickness)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .contentShape(Rectangle())
                    .gesture(
                        DragGesture(minimumDistance: 0)
                            .onChanged { value in
                                dragging = true
                                scrub = Double(max(0, min(1, value.location.x / width)))
                            }
                            .onEnded { value in
                                let target = Double(max(0, min(1, value.location.x / width)))
                                dragging = false
                                scrub = target
                                seek(target * duration)
                                settle()
                            }
                    )
                }
                .frame(height: 14)
                .onHover { hovering = $0 }
                .animation(Motion.animation(.hover), value: hovering || dragging)
                HStack {
                    Text(Self.format(position))
                    Spacer()
                    Text("−" + Self.format(max(0, duration - position)))
                }
                .font(.system(size: 9.5, weight: .medium).monospacedDigit())
                .opacity(0.6)
            }
        }
        .onChange(of: media.reportedAt) {
            if !dragging { scrub = nil }
        }
    }

    /// Lets go of the held position if the page does not report a new one
    /// (a jump too small to report, or a page that ignores it).
    private func settle() {
        Task {
            try? await Task.sleep(for: .seconds(1.5))
            if !dragging { scrub = nil }
        }
    }

    static func format(_ seconds: Double) -> String {
        let total = Int(max(0, seconds).rounded(.down))
        let hours = total / 3600, minutes = total / 60 % 60, rest = total % 60
        return hours > 0 ? String(format: "%d:%02d:%02d", hours, minutes, rest) : String(format: "%d:%02d", minutes, rest)
    }
}

/// A stream without an end has no position to show.
private struct LiveBadge: View {
    var body: some View {
        HStack(spacing: 5) {
            Circle().fill(Color.red).frame(width: 6, height: 6)
            Text("LIVE").font(.system(size: 9.5, weight: .bold)).opacity(0.75)
            Spacer()
        }
        .padding(.horizontal, 4)
        .frame(height: 16)
    }
}

/// A tab of this window shares the screen (a video call): what it shares,
/// a click goes to the shared tab (or the call), and a button ends it.
private struct ScreenShareCard: View {
    let browser: BrowserWindowController
    let sharer: Item
    let shared: Item?
    let theme: SpaceTheme
    @State private var hovering = false

    private var what: String {
        if let shared { return L("Du teilst „%@“", shared.displayTitle) }
        switch sharer.screenShare?.surface {
        case "browser": return L("Du teilst einen Tab")
        case "window": return L("Du teilst ein Fenster")
        default: return L("Du teilst deinen Bildschirm")
        }
    }

    var body: some View {
        HStack(spacing: 8) {
            Button { browser.select(shared ?? sharer) } label: {
                HStack(spacing: 9) {
                    Image(systemName: "rectangle.inset.filled.and.person.filled")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 24, height: 24)
                        .background(RoundedRectangle(cornerRadius: 6).fill(Color.red))
                    VStack(alignment: .leading, spacing: 1) {
                        Text(what).font(.system(size: 12.5, weight: .semibold)).lineLimit(1)
                        Text("an " + (URL(string: sharer.currentURL)?.host() ?? sharer.displayTitle))
                            .font(.system(size: 11)).foregroundStyle(theme.secondary).lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(L(shared != nil ? "Zum geteilten Tab" : "Zum Tab, der teilt"))
            if shared != nil, browser.state.activeItem !== sharer {
                IconButton(symbol: "video.fill", help: L("Zum Tab, der teilt")) { browser.select(sharer) }
            }
            IconButton(symbol: "stop.fill", help: L("Teilen beenden")) { browser.stopScreenShare(sharer) }
        }
        .padding(.leading, 10)
        .padding(.trailing, 4)
        .frame(height: 46)
        .background(RoundedRectangle(cornerRadius: 10).fill(hovering ? theme.tileHover : theme.tile))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.red.opacity(0.6), lineWidth: 1.5))
        .onHover { hovering = $0 }
        .padding(.top, 6)
    }
}

/// The next meeting from the Mac's calendar: when, and a button to join.
private struct MeetingCard: View {
    let browser: BrowserWindowController
    let meeting: Meetings.Meeting
    let theme: SpaceTheme
    @State private var hovering = false

    var body: some View {
        let meetings = Meetings.shared
        let startsSoon = meeting.start.timeIntervalSince(meetings.now) <= 120
        HStack(spacing: 8) {
            Image(systemName: "calendar")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 24, height: 24)
                .background(RoundedRectangle(cornerRadius: 6).fill(startsSoon ? Color.accentColor : Color.gray))
            VStack(alignment: .leading, spacing: 1) {
                Text(meeting.title).font(.system(size: 12.5, weight: .semibold)).lineLimit(1)
                Text(meetings.countdown(for: meeting)).font(.system(size: 11)).foregroundStyle(theme.secondary).lineLimit(1)
            }
            Spacer(minLength: 0)
            if meeting.joinURL != nil {
                Button("Beitreten") { browser.joinMeeting(meeting) }
                    .buttonStyle(.plain)
                    .font(.system(size: 12, weight: .semibold))
                    .padding(.horizontal, 10)
                    .frame(height: 26)
                    .background(Capsule().fill(startsSoon ? Color.accentColor : theme.tileHover))
                    .foregroundStyle(startsSoon ? Color.white : theme.foreground)
                    .help(meeting.joinURL ?? "")
            }
        }
        .padding(.leading, 10)
        .padding(.trailing, 8)
        .frame(height: 46)
        .background(RoundedRectangle(cornerRadius: 10).fill(hovering ? theme.tileHover : theme.tile))
        .onHover { hovering = $0 }
        .padding(.top, 6)
    }
}

/// A pull request's checks in a live folder: passed, failed or running.
private struct ChecksMark: View {
    let checks: Checks

    var body: some View {
        Group {
            switch checks.state {
            case .success: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
            case .failure: Image(systemName: "xmark.circle.fill").foregroundStyle(.red)
            case .pending: Image(systemName: "circle.dotted.circle").foregroundStyle(.orange)
            }
        }
        .font(.system(size: 11, weight: .semibold))
        .help(checks.label.isEmpty ? L("Checks") : L(checks.label))
    }
}

/// In a tab's row: it shares the screen (red), or it is the tab being shared.
private struct ScreenShareMark: View {
    let browser: BrowserWindowController
    let item: Item

    var body: some View {
        if item.screenShare != nil {
            Image(systemName: "record.circle.fill")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.red)
                .help("Teilt gerade")
        } else if browser.isBeingShared(item) {
            Image(systemName: "rectangle.inset.filled.and.person.filled")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.red)
                .help("Wird gerade geteilt")
        }
    }
}

/// A downloaded update, like Arc's "Restart to update" at the bottom.
private struct UpdateBanner: View {
    let theme: SpaceTheme
    @State private var hovering = false

    var body: some View {
        Button { Updater.shared.installAndRelaunch() } label: {
            HStack(spacing: 8) {
                Image(systemName: "arrow.down.circle.fill").font(.system(size: 14))
                Text("Update bereit").font(.system(size: 12.5, weight: .semibold))
                Spacer()
                Text("Neu starten").font(.system(size: 12, weight: .medium)).opacity(0.75)
            }
            .padding(.horizontal, 10)
            .frame(height: 32)
            .background(RoundedRectangle(cornerRadius: 9).fill(hovering ? theme.tileHover : theme.tile))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help("Installiert die neue Version und startet Sydora neu. Tabs bleiben erhalten.")
        .padding(.top, 6)
    }
}

// MARK: - Top

private struct SidebarTopBar: View {
    let browser: BrowserWindowController
    let theme: SpaceTheme
    var floating = false

    private static let antennaWidth: CGFloat = 20

    var body: some View {
        let _ = RenderProbe.hit("SidebarTopBar")  // Sydora: counted by --ux-bench only
        let active = browser.state.activeItem
        let remote = OACEngine.remoteDebuggingPort > 0
        let remoteHelp = "KI-Steuerung aktiv: Chrome DevTools Protocol auf 127.0.0.1:\(OACEngine.remoteDebuggingPort)"
        let toggleHelp = floating ? "Sidebar anheften (⌘S)" : "Sidebar ausblenden (⌘S)"
        // What is left beside the window buttons, the toggle and back,
        // forward and reload, less the sidebar's padding. The narrowest
        // sidebar has room for nothing more: a wider bar widened the whole
        // sidebar, which SwiftUI centered and so pushed under the window
        // buttons.
        let room = browser.sidebarWidth - 16 - browser.sidebarButtonRoom(floating: floating) - 4 * IconButton.width
        let siteControls = active?.kind == .tab && !floating
        // Room goes to capture, then site controls, then the antenna; without it, capture and antenna are a dot on the toggle.
        let capture = room >= IconButton.width, rest = room - (capture ? IconButton.width : 0)
        let siteButton = siteControls && rest >= IconButton.width
        let antenna = remote && rest - (siteButton ? IconButton.width : 0) >= Self.antennaWidth
        HStack(spacing: 0) {
            // Room for the window buttons, which a floating sidebar sits below.
            Spacer().frame(width: browser.sidebarButtonRoom(floating: floating))
            IconButton(symbol: browser.sidebarSymbol, help: remote && !antenna ? "\(toggleHelp)\n\(remoteHelp)" : toggleHelp) {
                browser.toggleSidebar()
            }
            .overlay(alignment: .topTrailing) {
                let dot = capture ? nil : CaptureControlButton.dot(CaptureController.shared.phase)
                if (remote && !antenna) || dot != nil {
                    Circle().fill(dot ?? Color.orange).frame(width: 6, height: 6).offset(x: -3, y: 3)
                        .allowsHitTesting(false)
                }
            }
            if antenna {
                Image(systemName: "antenna.radiowaves.left.and.right")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.orange)
                    .frame(width: Self.antennaWidth - 4)
                    .padding(.leading, 4)
                    .help(remoteHelp)
            }
            Spacer(minLength: 0)
            if capture { CaptureControlButton(browser: browser) }
            if siteButton, let active {
                IconButton(symbol: "slider.horizontal.3", help: "Website-Einstellungen: Berechtigungen, Zoom, Daten") {
                    browser.state.siteControlsVisible.toggle()
                }
                .popover(isPresented: siteControlsShown, arrowEdge: .bottom) {
                    SiteControls(browser: browser, item: active)
                }
            }
            // The toolbar above the page has them while it shows (as Arc).
            if !browser.toolbarShown(for: browser.state.activeItem) {
                IconButton(symbol: "arrow.left", help: "Zurück (⌘[)") { browser.historyButtonClicked(offset: -1) }
                    .disabled(!(active?.canGoBack ?? false))
                    .secondaryClickMenu { browser.historyMenu(direction: -1) }
                IconButton(symbol: "arrow.right", help: "Vorwärts (⌘])") { browser.historyButtonClicked(offset: 1) }
                    .disabled(!(active?.canGoForward ?? false))
                    .secondaryClickMenu { browser.historyMenu(direction: 1) }
                // Sydora: symbol, tooltip and action change together (ReloadControl).
                let loading = active?.isLoading == true
                IconButton(symbol: ReloadControl.symbol(loading: loading), help: ReloadControl.help(loading: loading)) {
                    if active?.isLoading == true { browser.activePane?.stopLoading() } else { browser.reload() }
                }
                .disabled(active == nil)
            }
        }
        // Without its button, ⌃⌘I shows the site controls under the bar.
        .popover(isPresented: siteControls && !siteButton ? siteControlsShown : .constant(false), arrowEdge: .bottom) {
            if let active {
                SiteControls(browser: browser, item: active)
            }
        }
        .frame(height: 30)
        // A double-click on its free space zooms the window.
        .background(TitleBarArea())
        .padding(.bottom, 6)
    }

    private var siteControlsShown: Binding<Bool> {
        Binding(get: { browser.state.siteControlsVisible }, set: { browser.state.siteControlsVisible = $0 })
    }
}

/// Sydora: hover, pressed and disabled come from `ControlButtonStyle`
/// (sydora/docs/INTERACTION.md); VoiceOver reads the tooltip's action.
struct IconButton: View {
    static let width: CGFloat = Interaction.referenceTarget

    let symbol: String
    var help: String = ""
    var size: CGFloat = 13
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: size, weight: .medium))
        }
        .buttonStyle(ControlButtonStyle(width: Self.width, height: 24))
        .help(L(help))
        .accessibilityLabel(Text(verbatim: Interaction.spokenLabel(L(help))))
    }
}

private struct AddressPill: View {
    let browser: BrowserWindowController
    let theme: SpaceTheme
    @State private var hovering = false

    var body: some View {
        let active = browser.state.activeItem
        let url = active.flatMap { URL(string: $0.currentURL) }
        HStack(spacing: 6) {
            if let url, url.scheme == "https" {
                Image(systemName: "lock.fill").font(.system(size: 9)).opacity(0.5)
            }
            Text(url.map(displayHost) ?? L("Suchen oder URL eingeben"))
                .font(.system(size: 12.5, weight: .medium))
                .lineLimit(1)
                .opacity(url == nil ? 0.55 : 0.9)
            Spacer(minLength: 4)
            if hovering, active != nil {
                Button { browser.copyURL() } label: {
                    Image(systemName: "link").font(.system(size: 11, weight: .semibold))
                }
                .buttonStyle(.plain)
                .opacity(0.7)
                .help("URL kopieren (⌘⇧C)")
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 32)
        .background {
            // Fills up while the page loads, like Arc's.
            LoadingProgressBar(item: active, color: theme.foreground.opacity(theme.isDark ? 0.16 : 0.09))
                .background(theme.tile)
                .clipShape(RoundedRectangle(cornerRadius: 9))
        }
        .contentShape(Rectangle())
        .accessibleActivation(url.map(displayHost) ?? L("Suchen oder URL eingeben"), children: .contain) {
            browser.commandBar.show(mode: .editURL)
        }
        .accessibilityHint(Text(verbatim: Interaction.spokenLabel(L("URL bearbeiten (⌘L)"))))
        .onTapGesture { browser.commandBar.show(mode: .editURL) }
        .onHover { hovering = $0 }
        .help("URL bearbeiten (⌘L)")
    }

    private func displayHost(_ url: URL) -> String {
        if url.scheme == "chrome" { return InternalURL.display(url.absoluteString) }
        let host = url.host() ?? url.absoluteString
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }
}

// MARK: - Favorites

private struct FavoritesGrid: View {
    let browser: BrowserWindowController
    let theme: SpaceTheme
    @State private var dropTargeted = false

    var body: some View {
        let _ = RenderProbe.hit("FavoritesGrid")  // Sydora: counted by --ux-bench only
        let favorites = browser.library.profile(id: browser.state.space.profileID).favorites
                // As Arc: the tiles share the width, up to four a row.
        let columns = Array(repeating: GridItem(.flexible(), spacing: 6), count: max(1, min(4, favorites.items.count)))
        Group {
            if favorites.items.isEmpty {
                Text("Tabs hierher ziehen, um sie als Favoriten oben zu halten")
                    .font(.system(size: 11))
                    .foregroundStyle(theme.secondary)
                    .frame(maxWidth: .infinity, minHeight: 36)
                    .background(RoundedRectangle(cornerRadius: 10).strokeBorder(theme.tile, style: StrokeStyle(lineWidth: 1, dash: [4])))
            } else {
                LazyVGrid(columns: columns, spacing: 6) {
                    ForEach(favorites.items) { item in
                        FavoriteTile(browser: browser, item: item, theme: theme)
                    }
                }
            }
        }
        .background(RoundedRectangle(cornerRadius: 10).fill(dropTargeted ? theme.hover : .clear))
        .onDrop(of: UTType.sidebarDrops, isTargeted: $dropTargeted) { providers in
            browser.handleDrop(providers, target: .end(favorites))
        }
    }
}

private struct FavoriteTile: View {
    let browser: BrowserWindowController
    let item: Item
    let theme: SpaceTheme
    @State private var hovering = false

    var body: some View {
        let isActive = browser.state.rows.state(for: item).isActive  // Sydora: SidebarRowStates
        ZStack(alignment: .bottom) {
            RoundedRectangle(cornerRadius: 10)
                .fill(isActive ? theme.selection : (hovering ? theme.tileHover : theme.tile))
            FaviconView(item: item, size: 20, fills: theme.tileFills)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .overlay(alignment: .topTrailing) {
                    AudioButton(browser: browser, item: item, size: 9)
                        .padding(4)
                }
            if let unread = item.unreadCount, !item.isAudible, !item.isMuted {
                UnreadDot(count: unread, theme: theme)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                    .padding(6)
            }
            if item.pane != nil {
                Capsule().fill(theme.foreground.opacity(0.5)).frame(width: 12, height: 2.5).padding(.bottom, 4)
            }
        }
        .frame(height: 42)
        .contentShape(Rectangle())
        .accessibleActivation(item.displayTitle, selected: isActive, children: .contain) { browser.click(item, modifiers: []) }
        .onTapGesture { browser.click(item) }
        .onMiddleClick { if item.pane != nil { browser.close(item) } }
        .onHover { hovering = $0 }
        .help(item.displayTitle)
        .onDrag {
            browser.beginTabDrag(item)
            return tabDragProvider(item)
        }
        .onDrop(of: UTType.sidebarDrops, isTargeted: nil) { providers in
            browser.handleDrop(providers, target: .before(item))
        }
        .contextMenu {
            Button("Neu laden") { item.pane?.reload() }.disabled(item.pane == nil)
            Button("Schließen") { browser.close(item) }.disabled(item.pane == nil)
            Button("Zur gespeicherten URL") { browser.goToSavedURL(item) }.disabled(!item.hasNavigatedAway)
            Button("Aktuelle URL speichern") { browser.resetSavedURL(item) }.disabled(item.liveURL == nil)
            Divider()
            Button("In Split View öffnen") { browser.dropForSplit(item) }.disabled(browser.state.activeItem == nil || browser.state.activeItem === item)
            Button("URL kopieren") { copy(item.currentURL) }
            Divider()
            Button("Aus Favoriten entfernen") { browser.removeFromFavorites(item) }
        }
    }
}

// MARK: - Space title bar (Sydora)

/// The space's name at the top of the sidebar, with what the space bar at
/// the bottom used to hold: switching spaces (also ⌃1–9 and swiping), the
/// space's colors and settings, the library and the "+" menu.
private struct SpaceTitleBar: View {
    let browser: BrowserWindowController
    let space: Space
    let theme: SpaceTheme
    var isDocked = true
    @State private var hovering = false

    var body: some View {
        let _ = RenderProbe.hit("SpaceTitleBar")  // Sydora: counted by --ux-bench only
        let library = browser.library
        let editing = Binding(
            get: { browser.state.editingSpaceID == space.id },
            set: { browser.state.editingSpaceID = $0 ? space.id : nil })
        HStack(spacing: 2) {
            Menu {
                ForEach(Array(library.spaces.enumerated()), id: \.element.id) { index, other in
                    Button {
                        browser.state.agentsVisible = false
                        browser.switchSpace(to: other)
                    } label: {
                        let mark = other === space && !browser.state.agentsVisible ? "✓  " : "     "
                        Text(mark + other.name + (index < 9 ? "   ⌃\(index + 1)" : ""))
                    }
                }
                if library.settings.agentChatsOn, !browser.isPrivate {
                    Button(L("Agents (⌃0)")) { browser.toggleAgents() }
                }
                Divider()
                Button("Space bearbeiten …") { editing.wrappedValue = true }
                Button("Neuer Ordner") { browser.newFolder() }
                Divider()
                Button("Neuer Space") { browser.addSpace() }
                Button("Spaces verwalten …") { browser.manageSpaces.show() }
                Button("Space löschen …") { browser.deleteSpace(space) }
                    .disabled(library.spaces.count < 2)
            } label: {
                HStack(spacing: 7) {
                    Circle().fill(Color(nsColor: theme.data.colors.first.flatMap(RGB.init(hex:))?.nsColor ?? .gray))
                        .frame(width: 8, height: 8)
                        .overlay(Circle().strokeBorder(theme.foreground.opacity(0.25), lineWidth: 0.5))
                    if space.icon != "circle.fill" {
                        SpaceIcon(icon: space.icon, size: 11)
                    }
                    Text(browser.state.agentsVisible ? "Agents" : space.name)
                        .font(.system(size: 13, weight: .semibold))
                        .lineLimit(1)
                    Image(systemName: "chevron.down")
                        .font(.system(size: 8, weight: .bold))
                        .opacity(hovering ? 0.7 : 0.35)
                }
                .padding(.horizontal, 8)
                .frame(height: 26)
                .background(RoundedRectangle(cornerRadius: 7).fill(hovering ? theme.hover : .clear))
                .contentShape(Rectangle())
                // Sydora: one control named after the space. VoiceOver read
                // each part as a menu button of its own ("Briefcase", the
                // name, "Go Down").
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(Text(verbatim: browser.state.agentsVisible ? "Agents" : space.name))
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .fixedSize()
            .onHover { hovering = $0 }
            .help(library.profiles.count > 1 ? "\(space.name)\nProfil: \(library.profile(id: space.profileID).name)" : space.name)
            .popover(isPresented: editing, arrowEdge: .bottom) {
                SpaceEditor(browser: browser, space: space)
            }
            .secondaryClickMenu { SpaceQuickMenu.menu(browser: browser, space: space) }
            Color.clear
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
                .secondaryClickMenu { SpaceQuickMenu.menu(browser: browser, space: space) }
            // The toolbar above the page has them while it shows.
            if !browser.toolbarShown(for: browser.state.activeItem) {
                SidebarExtensions(browser: browser, theme: theme)
                    .layoutPriority(-1)
            }
            DownloadsButton(browser: browser, theme: theme, isDocked: isDocked, size: 12)
            Menu {
                Button("Neuer Space") { browser.addSpace() }
                Button("Neuer Ordner") { browser.newFolder() }
                if library.settings.agentChatsOn, !browser.isPrivate {
                    Button("Neuer Agent-Chat") { browser.newAgentChat() }
                }
                Menu("GitHub-Live-Ordner") {
                    Button("Meine Pull Requests") { browser.newLiveFolder(.myPullRequests, name: L("Meine Pull Requests")) }
                    Button("Reviews für mich") { browser.newLiveFolder(.reviewRequests, name: L("Reviews für mich")) }
                    Button("Meine Issues") { browser.newLiveFolder(.myIssues, name: L("Meine Issues")) }
                }
                Divider()
                Button("Geteilten Link öffnen …") {
                    if let app = NSApp.delegate as? AppDelegate { ShareWindows.askForLink(app: app) }
                }
                Button("Aus Arc importieren …") { (NSApp.delegate as? AppDelegate)?.importFromArc(nil) }
                Button("Aus anderem Browser importieren …") { (NSApp.delegate as? AppDelegate)?.importFromOtherBrowser(nil) }
            } label: {
                Image(systemName: "plus").font(.system(size: 12, weight: .semibold))
                    .frame(width: IconButton.width, height: 24)
                    .contentShape(Rectangle())
                    .accessibilityLabel(Text(verbatim: L("Neuer Space")))
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .fixedSize()
            .opacity(0.75)
            .help("Neuer Space")
        }
        .foregroundStyle(theme.foreground)
        .frame(height: 28)
    }
}

/// Sydora: right-click on the space's name (or the free part of its row):
/// colour, appearance and profile right there; the rest in the editor. A
/// native menu, because SwiftUI's context menu never reaches a Menu button.
@MainActor
private enum SpaceQuickMenu {
    /// ThemeData.presets with names (same order).
    static let colors: [(String, String)] = [
        ("Creme", "#F0EAE5"), ("Rosa", "#E59EBA"), ("Malve", "#9E749B"),
        ("Rot", "#E1676F"), ("Orange", "#EF8C63"), ("Gelb", "#F2D46C"),
        ("Grün", "#73E49B"), ("Blau", "#7EB6D5"), ("Schiefer", "#656786"),
    ]

    static func menu(browser: BrowserWindowController, space: Space) -> NSMenu {
        let library = browser.library
        let menu = NSMenu()
        menu.autoenablesItems = false
        func item(_ title: String, _ action: @escaping () -> Void) -> NSMenuItem {
            ClosureMenuItem(title: L(title), action: action)
        }
        menu.addItem(item("Space bearbeiten …") { browser.state.editingSpaceID = space.id })

        let colors = NSMenu()
        let neutral = ArcImporter.neutralTheme
        let current = space.theme.colors.count == 1 ? space.theme.colors[0].uppercased() : ""
        let neutralItem = item("Neutral") {
            space.theme = ThemeData(colors: neutral.colors, intensity: neutral.intensity,
                                    grain: space.theme.grain, appearance: space.theme.appearance)
            library.setNeedsSave()
        }
        neutralItem.image = swatch(neutral.colors[0])
        neutralItem.state = current == neutral.colors[0] ? .on : .off
        colors.addItem(neutralItem)
        for (name, hex) in Self.colors {
            let colorItem = item(name) {
                space.theme.colors = [hex]
                if space.theme.intensity < 0.3 { space.theme.intensity = 0.5 }
                library.setNeedsSave()
            }
            colorItem.image = swatch(hex)
            colorItem.state = current == hex ? .on : .off
            colors.addItem(colorItem)
        }
        colors.addItem(.separator())
        colors.addItem(item("Weitere Farben …") { browser.state.editingSpaceID = space.id })
        let colorsItem = NSMenuItem(title: L("Farbe"), action: nil, keyEquivalent: "")
        colorsItem.submenu = colors
        menu.addItem(colorsItem)


        if library.profiles.count > 1 {
            let profiles = NSMenu()
            for profile in library.profiles {
                let id = profile.id
                let profileItem = ClosureMenuItem(title: profile.name) { browser.setProfile(id, for: space) }
                profileItem.state = space.profileID == id ? .on : .off
                profiles.addItem(profileItem)
            }
            let profilesItem = NSMenuItem(title: L("Profil"), action: nil, keyEquivalent: "")
            profilesItem.submenu = profiles
            menu.addItem(profilesItem)
        }

        menu.addItem(.separator())
        menu.addItem(item("Neuer Ordner") { browser.newFolder() })
        menu.addItem(item("Neuer Space") { browser.addSpace() })
        menu.addItem(item("Spaces verwalten …") { browser.manageSpaces.show() })
        menu.addItem(item("Bibliothek öffnen") { browser.showLibrary(browser.state.librarySection) })
        menu.addItem(.separator())
        let delete = item("Space löschen …") { browser.deleteSpace(space) }
        delete.isEnabled = library.spaces.count > 1
        menu.addItem(delete)
        return menu
    }

    /// A colour dot that keeps its colour in a menu (not a template image).
    static func swatch(_ hex: String) -> NSImage {
        let image = NSImage(size: NSSize(width: 12, height: 12), flipped: false) { rect in
            (RGB(hex: hex)?.nsColor ?? .gray).setFill()
            NSBezierPath(ovalIn: rect.insetBy(dx: 1, dy: 1)).fill()
            NSColor.black.withAlphaComponent(0.2).setStroke()
            NSBezierPath(ovalIn: rect.insetBy(dx: 1, dy: 1)).stroke()
            return true
        }
        image.isTemplate = false
        return image
    }
}

// MARK: - Space header

private struct SpaceHeader: View {
    let browser: BrowserWindowController
    let space: Space
    let theme: SpaceTheme
    @State private var hovering = false
    @State private var profileShown = false
    @State private var insideCard = false
    @State private var profileTimer: Task<Void, Never>?

    private func hoverName(_ inside: Bool) {
        profileTimer?.cancel()
        if inside {
            // Local identity only: hovering never asks Google (PRIV-ID-1).
            profileTimer = Task {
                try? await Task.sleep(for: .milliseconds(500))
                guard !Task.isCancelled else { return }
                profileShown = true
            }
        } else {
            profileTimer = Task {
                try? await Task.sleep(for: .milliseconds(300))
                guard !Task.isCancelled, !insideCard else { return }
                profileShown = false
            }
        }
    }

    var body: some View {
        let editing = Binding(
            get: { browser.state.editingSpaceID == space.id },
            set: { browser.state.editingSpaceID = $0 ? space.id : nil })
        HStack(spacing: 10) {
            SpaceIcon(icon: space.icon, size: 12)
                .frame(width: 16)
            Text(space.name)
                .font(.system(size: 13, weight: .semibold))
                .lineLimit(1)
                // The space's profile and its Google account.
                .onHover { hoverName($0) }
                .popover(isPresented: $profileShown, arrowEdge: .bottom) {
                    ProfileCard(browser: browser, space: space)
                        .onHover { inside in
                            insideCard = inside
                            if !inside { hoverName(false) }
                        }
                }
            Spacer()
            Menu {
                Button("Space bearbeiten …") { editing.wrappedValue = true }
                Button("Space teilen …") {
                    if let app = NSApp.delegate as? AppDelegate { ShareWindows.share(.space(space), app: app) }
                }
                if Sharing.shared.subscription(space.id) != nil {
                    Button("Geteilten Space jetzt aktualisieren") { Task { await Sharing.shared.refresh() } }
                    Button("Nicht mehr folgen") { Sharing.shared.unsubscribe(space.id) }
                }
                Button("Neuer Ordner") { browser.newFolder() }
                if browser.library.settings.agentChatsOn {
                    Button("Neuer Agent-Chat") { browser.newAgentChat() }
                }
                Divider()
                Button("Neuer Space") { browser.addSpace() }
                Button("Spaces verwalten …") { browser.manageSpaces.show() }
                Button("Space löschen …") { browser.deleteSpace(space) }
                    .disabled(browser.library.spaces.count < 2)
            } label: {
                Image(systemName: "ellipsis").font(.system(size: 12, weight: .semibold))
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .opacity(hovering ? 0.8 : 0)
        }
        .foregroundStyle(theme.secondary)
        .padding(.leading, 10)
        .padding(.trailing, 6)
        .frame(height: 30)
        .padding(.top, 6)
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .onTapGesture(count: 2) { editing.wrappedValue = true }
        .popover(isPresented: editing, arrowEdge: .trailing) {
            SpaceEditor(browser: browser, space: space)
        }
    }
}

// MARK: - Pinned

private struct PinnedSection: View {
    let browser: BrowserWindowController
    let space: Space
    let theme: SpaceTheme
    @State private var dropTargeted = false

    // Sydora: pinned tabs stay; Today's come and go. So pinned get a
    // header like Today's and sit together on a tile (like the favorites),
    // Today stays flat: favorites › pinned › today.
    var body: some View {
        let _ = RenderProbe.hit("PinnedSection")  // Sydora: counted by --ux-bench only
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Text("Angeheftet")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(theme.secondary)
                Rectangle().fill(theme.foreground.opacity(0.10)).frame(height: 1)
                // Sydora: folders were only in menus; the section shows how
                // to make one, where it goes.
                SmallButton(symbol: "folder.badge.plus", help: "Neuer Ordner") { browser.newFolder() }
                    .foregroundStyle(theme.foreground)
            }
            .frame(height: 24)
            .padding(.leading, 10)
            .padding(.trailing, 4)
            // Sydora: lazy, rows are made as they scroll into view.
            LazyVStack(alignment: .leading, spacing: 2) {
                ForEach(space.pinned.items) { item in
                    SidebarNode(browser: browser, item: item, theme: theme, depth: 0)
                }
            }
            .padding(space.pinned.items.isEmpty ? 0 : 3)
            .background(RoundedRectangle(cornerRadius: 10).fill(space.pinned.items.isEmpty ? .clear : theme.tile.opacity(0.6)))
            Color.clear.frame(height: space.pinned.items.isEmpty ? 30 : 4)
                .overlay {
                    if space.pinned.items.isEmpty {
                        Text("Tabs hierher ziehen zum Anheften").font(.system(size: 11)).foregroundStyle(theme.secondary)
                    }
                }
                .background(RoundedRectangle(cornerRadius: 8).fill(dropTargeted ? theme.hover : .clear))
                .onDrop(of: UTType.sidebarDrops, isTargeted: $dropTargeted) { providers in
                    browser.handleDrop(providers, target: .end(space.pinned))
                }
        }
    }
}

/// A row and, for open folders, its children.
private struct SidebarNode: View {
    let browser: BrowserWindowController
    let item: Item
    let theme: SpaceTheme
    let depth: Int

    var body: some View {
        let _ = RenderProbe.hit("SidebarNode")  // Sydora: counted by --ux-bench only
        switch item.kind {
        case .folder:
            FolderRow(browser: browser, item: item, theme: theme, depth: depth)
            if item.isExpanded {
                ForEach(item.children) { child in
                    SidebarNode(browser: browser, item: child, theme: theme, depth: depth + 1)
                }
                if item.live != nil {
                    LiveFolderStatus(browser: browser, folder: item, theme: theme, depth: depth + 1)
                }
            }
        case .split:
            SplitRow(browser: browser, item: item, theme: theme, depth: depth)
        case .tab:
            TabRow(browser: browser, item: item, theme: theme, depth: depth)
        case .agent:
            AgentRow(browser: browser, item: item, theme: theme, depth: depth)
        }
    }
}

private struct FolderRow: View {
    let browser: BrowserWindowController
    let item: Item
    let theme: SpaceTheme
    let depth: Int
    @State private var hovering = false
    @State private var dropZone: DropZone?

    var body: some View {
        let _ = RenderProbe.hit("FolderRow")  // Sydora: counted by --ux-bench only
        HStack(spacing: 8) {
            FolderIcon(icon: item.icon, isOpen: item.isExpanded)
            RenamableTitle(browser: browser, item: item)
                .font(.system(size: 13, weight: .medium))
            Spacer(minLength: 4)
            if Sharing.shared.isShared(item.id) {
                Image(systemName: "person.2.fill")
                    .font(.system(size: 9, weight: .semibold))
                    .opacity(0.55)
                    .help(L(Sharing.shared.subscription(item.id) != nil ? "Geteilt mit dir" : "Geteilt"))
            }
            if item.liveStatus == .loading {
                ProgressView().controlSize(.mini).opacity(0.6)
            } else if item.live != nil, hovering {
                SmallButton(symbol: "arrow.clockwise", help: "Jetzt aktualisieren") { LiveFolders.shared.refresh(item) }
            } else if item.live != nil {
                // Sydora: a live folder fills itself; it says so at rest, not
                // only on hover.
                Image(systemName: "dot.radiowaves.left.and.right")
                    .font(.system(size: 9, weight: .semibold))
                    .opacity(0.55)
                    .help(L("Live-Ordner: aktualisiert sich von GitHub"))
                    .accessibilityHidden(true)
            }
        }
        .rowStyle(depth: depth, isActive: false, hovering: hovering, theme: theme, dropZone: dropZone,
                  isSelected: browser.state.rows.state(for: item).isSelected)
        // Sydora: VoiceOver opens and closes it like a click (INTERACTION.md).
        .accessibleActivation(item.live != nil ? L("%@, Live-Ordner", item.displayTitle) : item.displayTitle,
                              children: .contain) {
            Motion.perform(.sidebar) { browser.click(item, modifiers: []) }
        }
        .onTapGesture {
            browser.state.folderPreviewID = nil
            // Sydora: the folder opening is the only thing animated (and not
            // with Reduce Motion), not everything a click may change.
            if item.kind == .folder, NSEvent.modifierFlags.intersection([.command, .shift]).isEmpty {
                Motion.perform(.sidebar) { browser.click(item) }
            } else {
                browser.click(item)
            }
        }
        .onHover {
            hovering = $0
            browser.hoverFolder(item, inside: $0)
        }
        // A closed folder's tabs, when the pointer rests on it.
        .popover(isPresented: Binding(
            get: { browser.state.folderPreviewID == item.id && !item.isExpanded },
            set: { if !$0, browser.state.folderPreviewID == item.id { browser.state.folderPreviewID = nil } }),
                 arrowEdge: .trailing) {
            FolderPreviewView(browser: browser, folder: item)
        }
        .onDrag { browser.dragProvider(for: item) }
        .onDrop(of: UTType.sidebarDrops, delegate: RowDropDelegate(browser: browser, item: item, acceptsInto: true, zone: $dropZone))
        .contextMenu {
            if browser.actsOnSelection(item) {
                SelectionContextMenu(browser: browser)
            } else {
                folderMenu
            }
        }
    }

    @ViewBuilder private var folderMenu: some View {
        if item.live != nil {
            Button("Jetzt aktualisieren") { LiveFolders.shared.refresh(item) }
            Divider()
        }
        Button("Umbenennen") { browser.state.renamingItemID = item.id }
        Button("Neuer Unterordner") { browser.newFolder(in: item) }
        Button("Alle öffnen") {
            for tab in item.descendants where tab.kind == .tab { browser.select(tab, focus: false) }
        }
        Divider()
        Button("Teilen …") {
            if let app = NSApp.delegate as? AppDelegate { ShareWindows.share(.folder(item), app: app) }
        }
        if Sharing.shared.subscription(item.id) != nil {
            Button("Geteilten Ordner jetzt aktualisieren") { Task { await Sharing.shared.refresh() } }
            Button("Nicht mehr folgen") { Sharing.shared.unsubscribe(item.id) }
        }
        Divider()
        Button("Ordner löschen …") { browser.deleteFolder(item) }
    }
}

/// Under a live folder's tabs: that GitHub wants a login, could not be
/// reached, or has nothing open.
private struct LiveFolderStatus: View {
    let browser: BrowserWindowController
    let folder: Item
    let theme: SpaceTheme
    let depth: Int
    @State private var hovering = false

    var body: some View {
        switch folder.liveStatus {
        case .signedOut:
            // Sydora: the action the user has to take, so it looks like one
            // (the accent), not like the dimmed hints around it.
            row(symbol: "person.crop.circle.badge.exclamationmark", text: "Bei GitHub anmelden", isAction: true) {
                browser.openInNewTab("https://github.com/login")
            }
        case .failed:
            row(symbol: "exclamationmark.triangle", text: "GitHub nicht erreichbar, erneut versuchen", isAction: true) {
                LiveFolders.shared.refresh(folder)
            }
        case .loading:
            EmptyView()
        case nil:
            if folder.children.isEmpty {
                Text(L(folder.live?.kind == .issues ? "Keine offenen Issues" : "Keine offenen Pull Requests"))
                    .font(.system(size: 12.5))
                    .foregroundStyle(theme.secondary)
                    .padding(.leading, 10 + CGFloat(depth) * 16)
                    .frame(height: 28)
            }
        }
    }

    private func row(symbol: String, text: String, isAction: Bool = false, action: @escaping () -> Void) -> some View {
        HStack(spacing: 10) {
            Image(systemName: symbol).font(.system(size: 13, weight: isAction ? .semibold : .regular)).frame(width: 16)
            Text(L(text)).font(.system(size: 13, weight: isAction ? .semibold : .regular))
            Spacer(minLength: 2)
        }
        .foregroundStyle(isAction ? theme.actionText : theme.secondary)
        .rowStyle(depth: depth, isActive: false, hovering: hovering, theme: theme, dropZone: nil)
        .accessibleActivation(L(text), action: action)
        .onTapGesture(perform: action)
        .onHover { hovering = $0 }
    }
}

private struct TabRow: View {
    let browser: BrowserWindowController
    let item: Item
    let theme: SpaceTheme
    let depth: Int
    @State private var hovering = false
    @State private var dropZone: DropZone?
    /// For the preview beside the sidebar.
    @State private var frame: CGRect = .zero

    var body: some View {
        let _ = RenderProbe.hit("TabRow")  // Sydora: counted by --ux-bench only
        // Sydora: the row's own state, not the window's (SidebarRowStates):
        // a tab switch re-renders the rows that changed, not all of them.
        let row = browser.state.rows.state(for: item)
        let isActive = row.isActive
        HStack(spacing: 8) {
            // Sydora: a tab waking up still looks asleep until its page is
            // there (progressive readiness), with the spinner beside it.
            FaviconView(item: item, size: 16, fills: theme.rowFills)
                .opacity(item.isAsleep || item.isWaking ? 0.5 : 1)
                .help(L(item.isAsleep ? "Schläft: lädt neu, wenn du den Tab öffnest" : item.isWaking ? "Wacht auf …" : ""))
            AudioButton(browser: browser, item: item)
            ScreenShareMark(browser: browser, item: item)
            if item.hasNavigatedAway {
                Text("/").font(.system(size: 13)).opacity(0.5).padding(.horizontal, -4)
            }
            RenamableTitle(browser: browser, item: item, title: ShortTitles.shared.title(of: item, in: browser))
                .font(.system(size: 13))
            Spacer(minLength: 2)
            if hovering {
                if item.hasNavigatedAway {
                    SmallButton(symbol: "arrow.uturn.backward", help: "Zur angehefteten URL") { browser.goToSavedURL(item) }
                }
                if item.role != .today, item.pane != nil || item.isAsleep {
                    SmallButton(symbol: "minus", help: "Entladen") { browser.close(item) }
                }
                if item.role == .today {
                    SmallButton(symbol: "xmark", help: "Schließen (⌘W)") { browser.close(item) }
                } else if item.role == .pinned {
                    SmallButton(symbol: "xmark", help: "Lösen: zu den Tabs unter dem Strich") { browser.togglePin(item) }
                }
            } else if item.isLoading {
                ProgressView().controlSize(.mini).opacity(0.6)
            } else if let unread = item.unreadCount {
                UnreadDot(count: unread, theme: theme).padding(.trailing, 6)
            } else if item.isUnread {
                Circle().fill(theme.foreground).frame(width: 7, height: 7).padding(.trailing, 6)
            } else if let checks = item.checks {
                ChecksMark(checks: checks)
            }
        }
        .rowStyle(depth: depth, isActive: isActive, hovering: hovering, theme: theme, dropZone: dropZone,
                  isSelected: row.isSelected)
        // Sydora: a gesture (drag, ⇧/⌘-selection, menus), exposed as a button.
        .accessibleActivation(item.displayTitle, selected: isActive, children: .contain) {
            browser.tabPreview.hide()
            browser.click(item, modifiers: [])
        }
        .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .global) }) { frame = $0 }
        .onTapGesture {
            browser.tabPreview.hide()
            browser.click(item)
        }
        .onMiddleClick {
            browser.tabPreview.hide()
            browser.close(item)
        }
        .onHover {
            hovering = $0
            browser.tabPreview.hover(item, row: frame, inside: $0)
        }
        .onDrag {
            browser.tabPreview.hide()
            browser.beginTabDrag(item)
            return browser.dragProvider(for: item)
        }
        .onDrop(of: UTType.sidebarDrops, delegate: RowDropDelegate(browser: browser, item: item, acceptsInto: false, splits: true, zone: $dropZone))
        .contextMenu {
            if browser.actsOnSelection(item) {
                SelectionContextMenu(browser: browser)
            } else {
                TabContextMenu(browser: browser, item: item)
            }
        }
        // The preview shows the title and address; the tooltip would cover it.
        .help(ShortTitles.shared.help(for: item, in: browser))
    }
}

/// An agent chat: a turning wheel while the agent works, a dot when it
/// answered while you were elsewhere.
private struct AgentRow: View {
    let browser: BrowserWindowController
    let item: Item
    let theme: SpaceTheme
    let depth: Int
    @State private var hovering = false
    @State private var dropZone: DropZone?

    var body: some View {
        // Sydora: the row's own state, not the window's (SidebarRowStates):
        // a tab switch re-renders the rows that changed, not all of them.
        let row = browser.state.rows.state(for: item)
        let isActive = row.isActive
        let session = item.agentSession
        HStack(spacing: 10) {
            Image(systemName: "sparkles")
                .font(.system(size: 13, weight: .medium))
                .frame(width: 16)
            RenamableTitle(browser: browser, item: item, title: ShortTitles.shared.title(of: item, in: browser))
                .font(.system(size: 14))
            Spacer(minLength: 2)
            if hovering {
                if item.role == .today {
                    SmallButton(symbol: "xmark", help: "Chat schließen (⌘W)") { browser.close(item) }
                } else if item.role == .pinned {
                    SmallButton(symbol: "xmark", help: "Lösen: zu den Tabs unter dem Strich") { browser.togglePin(item) }
                }
            } else if session?.isRunning == true {
                ProgressView().controlSize(.mini).opacity(0.6)
            } else if session?.isUnread == true {
                Circle().fill(theme.foreground).frame(width: 7, height: 7).padding(.trailing, 6)
            }
        }
        .rowStyle(depth: depth, isActive: isActive, hovering: hovering, theme: theme, dropZone: dropZone,
                  isSelected: row.isSelected)
        .accessibleActivation(item.displayTitle, selected: isActive, children: .contain) { browser.click(item, modifiers: []) }
        .onTapGesture { browser.click(item) }
        .onHover { hovering = $0 }
        .onDrag { browser.dragProvider(for: item) }
        .onDrop(of: UTType.sidebarDrops, delegate: RowDropDelegate(browser: browser, item: item, acceptsInto: false, zone: $dropZone))
        .contextMenu {
            Button("Umbenennen") { browser.state.renamingItemID = item.id }
            if item.role == .today {
                Button("Anheften (⌘D)") { browser.togglePin(item) }
            } else if item.role == .pinned {
                Button("Lösen") { browser.togglePin(item) }
            }
            if let folder = item.agent?.folder {
                Button("Ordner im Finder zeigen") {
                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: folder)])
                }
            }
            Divider()
            if session?.isRunning == true {
                Button("Anhalten") { session?.stop() }
            }
            Button("Chat löschen") { browser.deleteAgentChat(item) }
        }
        .help(item.agent.map { "Agent-Chat in \(($0.folder as NSString).abbreviatingWithTildeInPath)" } ?? "")
    }
}

private struct SplitRow: View {
    let browser: BrowserWindowController
    let item: Item
    let theme: SpaceTheme
    let depth: Int
    @State private var hovering = false
    @State private var dropZone: DropZone?

    var body: some View {
        // Sydora: the rows' own states (SidebarRowStates), not the window's.
        let rows = browser.state.rows
        let isShown = item.children.contains { rows.state(for: $0).isActive }
        HStack(spacing: 4) {
            ForEach(item.children) { child in
                let isActive = rows.state(for: child).isActive
                HStack(spacing: 7) {
                    FaviconView(item: child, size: 15, fills: theme.rowFills)
                    AudioButton(browser: browser, item: child, size: 10)
                    Text(child.displayTitle).font(.system(size: 13)).lineLimit(1)
                }
                .padding(.horizontal, 7)
                .frame(maxWidth: .infinity, minHeight: 32, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 7).fill(isActive && isShown ? theme.foreground.opacity(0.14) : .clear))
                .contentShape(Rectangle())
                .accessibleActivation(child.displayTitle, selected: isActive && isShown, children: .contain) {
                    browser.click(child, modifiers: [])
                }
                .onTapGesture { browser.click(child) }
                .onMiddleClick { browser.close(child) }
                .contextMenu {
                    if browser.actsOnSelection(child) {
                        SelectionContextMenu(browser: browser)
                    } else {
                        TabContextMenu(browser: browser, item: child)
                    }
                }
            }
        }
        .rowStyle(depth: depth, isActive: isShown, hovering: hovering, theme: theme, dropZone: dropZone, horizontalPadding: 3,
                  isSelected: rows.state(for: item).isSelected)
        .onHover { hovering = $0 }
        .onDrag { browser.dragProvider(for: item) }
        .onDrop(of: UTType.sidebarDrops, delegate: RowDropDelegate(browser: browser, item: item, acceptsInto: false, splits: true, zone: $dropZone))
        .help("Split View")
    }
}

/// The menu of several selected rows (SidebarSelection).
private struct SelectionContextMenu: View {
    let browser: BrowserWindowController

    var body: some View {
        let items = browser.selectedItems
        let tabs = browser.selectedTabs.count
        Text(Localization.count(items.count, one: "1 Zeile ausgewählt", other: "%lld Zeilen ausgewählt"))
        if !browser.isStandalone {
            Button(Localization.count(tabs, one: "Neuer Ordner mit 1 Tab", other: "Neuer Ordner mit %lld Tabs")) { browser.newFolderWithSelection() }
        }
        Button("URLs kopieren (⇧⌘C)") { browser.copySelectedURLs() }.disabled(tabs == 0)
        if !browser.isStandalone {
            Menu("In Space verschieben") {
                ForEach(browser.library.spaces.filter { $0 !== browser.state.space }) { space in
                    Button(space.name) { browser.moveSelection(toSpace: space) }
                }
            }
        }
        Divider()
        Button("Archivieren") { browser.archiveSelection() }
            .disabled(!items.contains { $0.kind == .tab || $0.kind == .split })
        Button("Auswahl aufheben") { browser.clearSelection() }
    }
}

private struct TabContextMenu: View {
    let browser: BrowserWindowController
    let item: Item

    var body: some View {
        Button("Neu laden") { item.pane?.reload() }.disabled(item.pane == nil)
        if item.isAudible || item.isMuted {
            Button(L(item.isMuted ? "Ton einschalten" : "Stummschalten")) { browser.toggleMute(item) }
        }
        Button("Duplizieren") { browser.duplicate(item) }
        Button("Umbenennen") { browser.state.renamingItemID = item.id }
        Button("URL kopieren") { copy(item.currentURL) }
        Divider()
        // Private and separate windows have no pinned tabs, favorites or folders.
        if !browser.isStandalone {
            if item.role == .today {
                Button("Anheften (⌘D)") { browser.togglePin(item) }
            } else if item.role == .pinned {
                Button("Lösen") { browser.togglePin(item) }
                Button("Zur angehefteten URL") { browser.goToSavedURL(item) }.disabled(!item.hasNavigatedAway)
                Button("Aktuelle URL anheften") { browser.resetSavedURL(item) }.disabled(item.liveURL == nil)
            }
            Button("Zu Favoriten hinzufügen") { browser.addToFavorites(item) }
            Menu("In Ordner verschieben") {
                ForEach(browser.state.space.pinned.allItems.filter { $0.kind == .folder }) { folder in
                    Button(folderPath(folder)) { browser.pin(item, into: folder) }
                }
                Divider()
                Button("Neuer Ordner") { browser.pin(item, into: browser.newFolder()) }
            }
            Divider()
        }
        if let split = item.split {
            Button("Split View aufheben") { browser.unsplit(item) }
            Button("Seiten tauschen (⌃⇧S)") { browser.swapSplit(split) }
            Button(L(split.splitStacked ? "Nebeneinander anzeigen" : "Übereinander anzeigen")) {
                browser.setSplitStacked(split, !split.splitStacked)
            }
        } else {
            Button("Split View mit aktuellem Tab") { browser.dropForSplit(item) }
                .disabled(browser.state.activeItem == nil || browser.state.activeItem === item)
        }
        if browser.isSeparate {
            // Back into the main window, the space it came from first.
            Menu("In Space verschieben") {
                let spaces = browser.library.spaces
                ForEach(spaces.filter { $0 === browser.homeSpace } + spaces.filter { $0 !== browser.homeSpace }) { space in
                    Button(space.name) { browser.moveBack(item, to: space) }
                }
            }
        } else {
            Menu("In Space verschieben") {
                ForEach(browser.library.spaces.filter { $0 !== browser.state.space }) { space in
                    Button(space.name) { browser.moveToSpace(item, space) }
                }
            }
        }
        Divider()
        Button(L(item.role == .today ? "Schließen" : "Entladen")) { browser.close(item) }
            .disabled(item.role != .today && item.pane == nil)
        if item.role == .pinned {
            Button("Löschen") { browser.deletePinned(item) }
        }
    }

    private func folderPath(_ folder: Item) -> String {
        var names = [folder.displayTitle]
        var current = folder.parentFolder
        while let parent = current {
            names.insert(parent.displayTitle, at: 0)
            current = parent.parentFolder
        }
        return names.joined(separator: " › ")
    }
}

// MARK: - Today

private struct TodaySection: View {
    let browser: BrowserWindowController
    let space: Space
    let theme: SpaceTheme
    @State private var hoveringHeader = false
    @State private var dropTargeted = false

    var body: some View {
        let _ = RenderProbe.hit("TodaySection")  // Sydora: counted by --ux-bench only
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Text("Heute")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(theme.secondary)
                Rectangle().fill(theme.foreground.opacity(0.10)).frame(height: 1)
                if hoveringHeader, !space.today.items.isEmpty {
                    Button("Aufräumen") { browser.clearToday() }
                        .buttonStyle(.plain)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(theme.secondary)
                        .help("Alle Tabs unter dem Strich archivieren")
                }
                SmallButton(symbol: "plus", help: "Neuer Tab (⌘T)") { browser.commandBar.show(mode: .newTab) }
                    .foregroundStyle(theme.secondary)
            }
            .frame(height: 24)
            .padding(.leading, 10)
            .padding(.trailing, 4)
            .padding(.top, 4)
            .contentShape(Rectangle())
            .onHover { hoveringHeader = $0 }
            .onDrop(of: UTType.sidebarDrops, isTargeted: $dropTargeted) { providers in
                browser.handleDrop(providers, target: space.today.items.first.map { .before($0) } ?? .end(space.today))
            }
            // Inset like the pinned tile's rows, so the icons line up.
            // Sydora: lazy, rows are made as they scroll into view.
            LazyVStack(alignment: .leading, spacing: 2) {
                ForEach(space.today.items) { item in
                    SidebarNode(browser: browser, item: item, theme: theme, depth: 0)
                }
            }
            .padding(.horizontal, 3)
        }
        .background(RoundedRectangle(cornerRadius: 8).fill(dropTargeted ? theme.hover : .clear))
    }
}

private struct NewTabRow: View {
    let browser: BrowserWindowController
    let theme: SpaceTheme
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "plus").font(.system(size: 13, weight: .medium)).frame(width: 16)
            Text("Neuer Tab").font(.system(size: 14))
            Spacer()
            if hovering {
                Text("⌘T").font(.system(size: 11)).foregroundStyle(theme.secondary)
                if browser.library.settings.agentChatsOn, !browser.isStandalone {
                    SmallButton(symbol: "sparkles", help: "Neuer Agent-Chat") { browser.newAgentChat() }
                }
            }
        }
        .foregroundStyle(theme.secondary)
        .rowStyle(depth: 0, isActive: false, hovering: hovering, theme: theme, dropZone: nil)
        .accessibleActivation(L("Neuer Tab"), children: .contain) { browser.commandBar.show(mode: .newTab) }
        .onTapGesture { browser.commandBar.show(mode: .newTab) }
        .onHover { hovering = $0 }
    }
}

// MARK: - Spaces

private struct SpaceBar: View {
    let browser: BrowserWindowController
    let theme: SpaceTheme
    /// In the window's sidebar, not the one floating over the page.
    var isDocked = true

    var body: some View {
        HStack(spacing: 4) {
            DownloadsButton(browser: browser, theme: theme, isDocked: isDocked)
            ScrollView(.horizontal) {
                HStack(spacing: 2) {
                    if browser.library.settings.agentChatsOn, !browser.isPrivate {
                        AgentsSpaceButton(browser: browser, theme: theme)
                    }
                    ForEach(Array(browser.library.spaces.enumerated()), id: \.element.id) { index, space in
                        SpaceButton(browser: browser, space: space, index: index, theme: theme)
                    }
                }
            }
            .scrollIndicators(.never)
            Spacer(minLength: 0)
            Menu {
                Button("Neuer Space") { browser.addSpace() }
                Button("Neuer Ordner") { browser.newFolder() }
                if browser.library.settings.agentChatsOn, !browser.isPrivate {
                    Button("Neuer Agent-Chat") { browser.newAgentChat() }
                }
                Menu("GitHub-Live-Ordner") {
                    Button("Meine Pull Requests") { browser.newLiveFolder(.myPullRequests, name: L("Meine Pull Requests")) }
                    Button("Reviews für mich") { browser.newLiveFolder(.reviewRequests, name: L("Reviews für mich")) }
                    Button("Meine Issues") { browser.newLiveFolder(.myIssues, name: L("Meine Issues")) }
                }
                Divider()
                Button("Geteilten Link öffnen …") {
                    if let app = NSApp.delegate as? AppDelegate { ShareWindows.askForLink(app: app) }
                }
                Button("Aus Arc importieren …") { (NSApp.delegate as? AppDelegate)?.importFromArc(nil) }
                Button("Aus anderem Browser importieren …") { (NSApp.delegate as? AppDelegate)?.importFromOtherBrowser(nil) }
            } label: {
                Image(systemName: "plus").font(.system(size: 13, weight: .semibold))
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .opacity(0.75)
            .help("Neuer Space")
        }
        .frame(height: 40)
    }
}

/// Around the library button while files download: how far they are, or a
/// turning arc while their size is unknown.
/// Downloads, only once there are some in this session: the progress ring,
/// then the recent files (the download stack) or the library's downloads.
/// The library itself opens with ⌥⌘B, from the menu bar or the Space's menu.
private struct DownloadsButton: View {
    let browser: BrowserWindowController
    let theme: SpaceTheme
    var isDocked = true
    var size: CGFloat = 13

    var body: some View {
        let stack = browser.state.downloadStack
        let downloads = Downloads.shared
        if downloads.overall != nil || downloads.finished > 0 || stack.isShown {
            let useStack = browser.library.settings.downloadStack
            IconButton(symbol: "arrow.down.circle", help: "Downloads", size: size) {
                if useStack { stack.toggle() } else { browser.showLibrary(.downloads) }
            }
            .background(RoundedRectangle(cornerRadius: 6).fill(stack.isShown ? theme.tile : .clear))
            .overlay { DownloadRing(theme: theme) }
            .symbolEffect(.bounce, value: downloads.finished)
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: {
                if isDocked { browser.state.libraryButtonFrame = $0 }
            }
            .onDisappear { if isDocked { browser.state.libraryButtonFrame = .zero } }
            .contextMenu { LibraryButtonMenu(browser: browser) }
        }
    }
}

private struct DownloadRing: View {
    let theme: SpaceTheme

    var body: some View {
        if let overall = Downloads.shared.overall {
            ZStack {
                Circle().stroke(theme.foreground.opacity(0.2), lineWidth: 2)
                if overall >= 0 {
                    Circle().trim(from: 0, to: max(0.04, overall))
                        .stroke(theme.foreground, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                        .animation(.linear(duration: 0.3), value: overall)
                } else {
                    TimelineView(.animation(minimumInterval: 1 / 30)) { context in
                        Circle().trim(from: 0, to: 0.25)
                            .stroke(theme.foreground, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                            .rotationEffect(.degrees(context.date.timeIntervalSinceReferenceDate * 360))
                    }
                }
            }
            .frame(width: 24, height: 24)
            .allowsHitTesting(false)
            .help("Downloads laufen")
        }
    }
}

/// Agents, at the start of the space bar like a space of its own (⌃0); a
/// dot while sessions wait for you.
private struct AgentsSpaceButton: View {
    let browser: BrowserWindowController
    let theme: SpaceTheme
    @State private var hovering = false

    var body: some View {
        let isCurrent = browser.state.agentsVisible
        let waiting = ClaudeSessions.shared.waitingCount
        Image(systemName: "sparkles")
            .font(.system(size: 12, weight: .semibold))
            .frame(width: 28, height: 28)
            .background(Circle().fill(isCurrent ? theme.selection : (hovering ? theme.hover : .clear)))
            .overlay(alignment: .topTrailing) {
                if waiting > 0, !isCurrent {
                    Circle().fill(Color.orange).frame(width: 7, height: 7).offset(x: -3, y: 3)
                }
            }
            .opacity(isCurrent ? 1 : 0.6)
            .contentShape(Circle())
            .onTapGesture { browser.toggleAgents() }
            .onHover { hovering = $0 }
            .help(waiting > 0 ? L("Agents (⌃0): %lld warten auf dich", waiting) : L("Agents (⌃0)"))
    }
}

private struct SpaceButton: View {
    let browser: BrowserWindowController
    let space: Space
    let index: Int
    let theme: SpaceTheme
    @State private var hovering = false

    var body: some View {
        let isCurrent = browser.state.space === space && !browser.state.agentsVisible
        let library = browser.library
        let profile = library.profile(id: space.profileID)
        SpaceIcon(icon: space.icon, size: 12)
            .frame(width: 28, height: 28)
            .background(Circle().fill(isCurrent ? theme.selection : (hovering ? theme.hover : .clear)))
            // A thin ring in the profile's color, once there is more than one.
            .overlay {
                if library.profiles.count > 1 {
                    Circle().strokeBorder(Color(nsColor: library.color(for: profile)), lineWidth: 1.5)
                        .padding(1)
                }
            }
            .opacity(isCurrent ? 1 : 0.6)
            .contentShape(Circle())
            .onTapGesture {
                browser.state.agentsVisible = false
                browser.switchSpace(to: space)
            }
            .onHover { hovering = $0 }
            .help((index < 9 ? "\(space.name) (⌃\(index + 1))" : space.name)
                  + (library.profiles.count > 1 ? "\nProfil: \(profile.name)" : ""))
            .onDrag {
                browser.state.draggingSpaceID = space.id
                let provider = NSItemProvider()
                let id = Data(space.id.uuidString.utf8)
                provider.registerDataRepresentation(forTypeIdentifier: UTType.sydoraSpace.identifier, visibility: .ownProcess) { completion in
                    completion(id, nil)
                    return nil
                }
                return provider
            }
            .onDrop(of: [.sydoraSpace] + UTType.sidebarDrops, delegate: SpaceDropDelegate(browser: browser, space: space))
            .contextMenu {
                Button("Space bearbeiten …") {
                    browser.switchSpace(to: space)
                    browser.state.editingSpaceID = space.id
                }
                Button("Nach links") { browser.library.moveSpace(space, by: -1) }
                Button("Nach rechts") { browser.library.moveSpace(space, by: 1) }
                Divider()
                Button("Spaces verwalten …") { browser.manageSpaces.show() }
                Divider()
                Button("Space löschen …") { browser.deleteSpace(space) }.disabled(browser.library.spaces.count < 2)
            }
    }
}

// MARK: - Building blocks

/// A dot for what a site reports unread in its title (UnreadBadges).
private struct UnreadDot: View {
    let count: Int
    let theme: SpaceTheme

    var body: some View {
        Circle().fill(theme.foreground)
            .frame(width: 7, height: 7)
            .help(Localization.count(count, one: "1 ungelesen", other: "%lld ungelesen"))
            .accessibilityLabel(Localization.count(count, one: "1 ungelesen", other: "%lld ungelesen"))
    }
}

/// Google Calendar's icon with today's date, as its own favicon shows it.
private struct CalendarDateIcon: View {
    let size: CGFloat

    var body: some View {
        // Redrawn at midnight, so a favorite never shows yesterday.
        TimelineView(.everyMinute) { context in
            let day = Calendar.current.component(.day, from: context.date)
            RoundedRectangle(cornerRadius: size * 0.22)
                .fill(Color.white)
                .overlay(alignment: .top) {
                    Rectangle().fill(Color(red: 0.26, green: 0.52, blue: 0.96)).frame(height: size * 0.24)
                }
                .overlay(alignment: .bottom) {
                    Text("\(day)")
                        .font(.system(size: size * 0.56, weight: .bold, design: .rounded))
                        .foregroundStyle(Color(red: 0.26, green: 0.52, blue: 0.96))
                        .minimumScaleFactor(0.5)
                        .padding(.bottom, size * 0.02)
                }
                .clipShape(RoundedRectangle(cornerRadius: size * 0.22))
                .overlay(RoundedRectangle(cornerRadius: size * 0.22).strokeBorder(Color.black.opacity(0.12), lineWidth: 0.5))
        }
    }
}

struct FaviconView: View {
    let item: Item
    var size: CGFloat = 16
    /// The fills this icon is drawn on (FaviconTone): an icon that would not
    /// read on one of them gets a plate behind it.
    var fills: [RGB] = []

    var body: some View {
        Group {
            if UnreadBadges.isCalendar(item.currentURL) {
                CalendarDateIcon(size: size)
            } else if let image = item.favicon ?? FaviconStore.shared.image(forURL: item.currentURL)
                ?? FaviconStore.shared.image(forURL: item.savedURL) {
                if let plate = FaviconTone.plate(for: image, on: fills) {
                    RoundedRectangle(cornerRadius: size * 0.25).fill(plate.color)
                        .overlay(Image(nsImage: image).resizable().interpolation(.high).aspectRatio(contentMode: .fit)
                                    .padding(size * 0.14))
                } else {
                    Image(nsImage: image).resizable().interpolation(.high).aspectRatio(contentMode: .fit)
                }
            } else if item.currentURL.hasPrefix("chrome://") {
                Image(systemName: "gearshape.fill").resizable().aspectRatio(contentMode: .fit).opacity(0.7)
            } else {
                let letter = item.host.replacingOccurrences(of: "www.", with: "").first.map { String($0).uppercased() } ?? "•"
                RoundedRectangle(cornerRadius: size * 0.25)
                    .fill(Color.primary.opacity(0.15))
                    .overlay(Text(letter).font(.system(size: size * 0.6, weight: .bold)))
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: size * 0.2))
    }
}

private struct SmallButton: View {
    let symbol: String
    let help: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 10, weight: .bold))
        }
        .buttonStyle(ControlButtonStyle(outline: .rounded(5), width: Interaction.minimumTarget, height: Interaction.minimumTarget,
                                        hover: Color.primary.opacity(0.15), pressed: Color.primary.opacity(0.24),
                                        restOpacity: 0.7))
        .help(L(help))
        .accessibilityLabel(Text(verbatim: Interaction.spokenLabel(L(help))))
    }
}

/// A title that turns into a text field while the item is being renamed.
private struct RenamableTitle: View {
    let browser: BrowserWindowController
    let item: Item
    /// What shows when not renaming (a tab's short name); its own title when nil.
    var title: String?
    @State private var text = ""
    @FocusState private var focused: Bool

    var body: some View {
        if browser.state.renamingItemID == item.id {
            TextField("Name", text: $text)
                .textFieldStyle(.plain)
                .focused($focused)
                .onAppear {
                    text = item.customTitle ?? item.displayTitle
                    focused = true
                }
                .onSubmit { browser.rename(item, to: text) }
                .onExitCommand { browser.state.renamingItemID = nil }
                // Sydora: a lazy row scrolled away keeps what was typed.
                .onDisappear {
                    if browser.state.renamingItemID == item.id, !text.isEmpty { browser.rename(item, to: text) }
                }
                .onChange(of: focused) { _, isFocused in
                    if !isFocused, browser.state.renamingItemID == item.id { browser.rename(item, to: text) }
                }
        } else {
            Text(title ?? item.displayTitle).lineLimit(1).truncationMode(.tail)
        }
    }
}

/// Arc's folder glyph: an outline, optionally with a symbol inside.
private struct FolderIcon: View {
    let icon: String?
    let isOpen: Bool

    var body: some View {
        ZStack {
            Image(systemName: "folder")
                .font(.system(size: 15, weight: .regular))
            if let icon {
                Image(systemName: icon)
                    .font(.system(size: 6.5, weight: .bold))
                    .offset(y: 1)
            }
        }
        .frame(width: 16, height: 16)
    }
}

/// The speaker shown while a tab plays sound (or is muted); a click toggles
/// mute.
private struct AudioButton: View {
    let browser: BrowserWindowController
    let item: Item
    var size: CGFloat = 11

    var body: some View {
        if item.isAudible || item.isMuted {
            let help = L(item.isMuted ? "Ton einschalten" : "Stummschalten")
            Button { browser.toggleMute(item) } label: {
                Image(systemName: item.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                    .font(.system(size: size, weight: .semibold))
                    // Sydora: the speaker stays small; the area a click hits
                    // is Interaction.minimumTarget, inside the 32-point row.
                    .hitTarget(visual: size)
            }
            .buttonStyle(ControlButtonStyle(outline: .rounded(4), hover: .clear, pressed: .clear,
                                            restOpacity: 0.7, activeOpacity: 1, outlineIsHitArea: false))
            .help(help)
            .accessibilityLabel(Text(verbatim: help))
        }
    }
}

enum DropZone {
    case before, after, into, split

    /// Where a drop at |y| (from a 36-point row's top) lands: the edges go
    /// before or after the row, the middle into a folder or, on a tab, into
    /// a split view with it.
    static func at(y: CGFloat, folder: Bool, tab: Bool) -> DropZone {
        if folder, y > 8, y < 24 { return .into }
        if tab, y > 11, y < 25 { return .split }
        return y < 16 ? .before : .after
    }
}

extension View {
    func rowStyle(depth: Int, isActive: Bool, hovering: Bool, theme: SpaceTheme, dropZone: DropZone?,
                  horizontalPadding: CGFloat = 10, isSelected: Bool = false) -> some View {
        self
            .padding(.leading, horizontalPadding + CGFloat(depth) * 16)
            .padding(.trailing, horizontalPadding - 4)
            .frame(minHeight: 32)
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(isActive ? theme.selection
                          : (isSelected ? theme.tileHover
                             : (hovering || dropZone == .into || dropZone == .split ? theme.hover : .clear)))
                    .shadow(color: .black.opacity(isActive && !theme.isDark ? 0.08 : 0), radius: 1, y: 0.5))
            // Rows selected with ⇧- or ⌘⇧-click.
            .overlay {
                if isSelected {
                    RoundedRectangle(cornerRadius: 8).strokeBorder(theme.foreground.opacity(0.45), lineWidth: 1.5)
                }
            }
            .overlay(alignment: dropZone == .after ? .bottom : .top) {
                if dropZone == .before || dropZone == .after {
                    Capsule().fill(theme.foreground.opacity(0.7)).frame(height: 2).padding(.leading, CGFloat(depth) * 16)
                }
            }
            .overlay(alignment: .trailing) {
                if dropZone == .split {
                    Image(systemName: "rectangle.split.2x1")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(theme.foreground)
                        .padding(.horizontal, 7)
                        .frame(height: 22)
                        .background(Capsule().fill(theme.selection))
                        .padding(.trailing, 6)
                }
            }
            .contentShape(Rectangle())
    }
}

@MainActor
private enum DropHighlights {
    /// Per row: the pending clean-up of its drop highlight.
    static var pending: [UUID: DispatchWorkItem] = [:]
}

/// Drops onto a row: the upper half inserts before, the lower half after,
/// and the middle of a folder drops into it.
private struct RowDropDelegate: DropDelegate {
    let browser: BrowserWindowController
    let item: Item
    let acceptsInto: Bool
    /// A tab: the middle of the row makes a split view with it.
    var splits = false
    @Binding var zone: DropZone?

    private func zone(for info: DropInfo) -> DropZone {
        DropZone.at(y: info.location.y, folder: acceptsInto, tab: splits)
    }

    func dropEntered(info: DropInfo) { show(zone(for: info)) }
    func dropUpdated(info: DropInfo) -> DropProposal? {
        show(zone(for: info))
        // Our own tabs move; a page or another app only lets its links be
        // copied, and a move would be refused.
        return DropProposal(operation: info.hasItemsConforming(to: [.sydoraTab]) ? .move : .copy)
    }
    func dropExited(info: DropInfo) { zone = nil }

    /// SwiftUI does not always say when a drag has left a row, and the
    /// highlight stayed: it goes once the updates (several a second while a
    /// drag is over the row) stop coming.
    private func show(_ newZone: DropZone) {
        zone = newZone
        let binding = $zone
        let id = item.id
        DropHighlights.pending[id]?.cancel()
        let clear = DispatchWorkItem { binding.wrappedValue = nil }
        DropHighlights.pending[id] = clear
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6, execute: clear)
    }

    func performDrop(info: DropInfo) -> Bool {
        let target: BrowserWindowController.DropTarget
        switch zone(for: info) {
        case .before: target = .before(item)
        case .after: target = .after(item)
        case .into: target = .into(item)
        case .split: target = .split(item)
        }
        zone = nil
        return browser.handleDrop(info.itemProviders(for: UTType.sidebarDrops), target: target)
    }
}

/// Space icons: a dragged space takes the place of the one it is over, so
/// the others make room as it moves, like in Arc. Tabs and links dropped on
/// a space move there.
private struct SpaceDropDelegate: DropDelegate {
    let browser: BrowserWindowController
    let space: Space

    private var draggedSpace: Space? {
        browser.state.draggingSpaceID.flatMap { id in browser.library.spaces.first { $0.id == id } }
    }

    func dropEntered(info: DropInfo) {
        guard info.hasItemsConforming(to: [.sydoraSpace]), let dragged = draggedSpace, dragged !== space else { return }
        Motion.perform(.sidebar) { browser.library.moveSpace(dragged, to: space) }
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        DropProposal(operation: info.hasItemsConforming(to: [.sydoraSpace, .sydoraTab]) ? .move : .copy)
    }

    func performDrop(info: DropInfo) -> Bool {
        if info.hasItemsConforming(to: [.sydoraSpace]) {
            browser.state.draggingSpaceID = nil
            return true
        }
        return browser.handleDrop(info.itemProviders(for: UTType.sidebarDrops), toSpace: space)
    }
}

extension UTType {
    /// A sidebar item being dragged: private to Sydora, so Finder and other
    /// apps ignore it (no text clippings with an id in them).
    static let sydoraTab = UTType(exportedAs: Brand.typePrefix + ".tab", conformingTo: .data)
    /// A space icon being dragged within the space bar.
    static let sydoraSpace = UTType(exportedAs: Brand.typePrefix + ".space", conformingTo: .data)

    /// What the sidebar takes: its own tabs, links (files from Finder too)
    /// and text with an address in it.
    static let sidebarDrops: [UTType] = [.sydoraTab, .url, .plainText]
}

extension NSPasteboard.PasteboardType {
    static let sydoraTab = NSPasteboard.PasteboardType(Brand.typePrefix + ".tab")
}

/// What dragging a sidebar item carries: its id, as Sydora's own type.
func tabDragProvider(_ item: Item) -> NSItemProvider {
    tabDragProvider(ids: [item.id])
}

/// Several selected rows: their ids, one per line. Only Sydora sees
/// them: offered to every app, Finder took a tab dropped on the desktop and
/// saved its id there as an "Sydora tab" file.
func tabDragProvider(ids: [UUID]) -> NSItemProvider {
    let provider = NSItemProvider()
    let id = Data(ids.map(\.uuidString).joined(separator: "\n").utf8)
    provider.registerDataRepresentation(forTypeIdentifier: UTType.sydoraTab.identifier, visibility: .ownProcess) { completion in
        completion(id, nil)
        return nil
    }
    return provider
}

@MainActor
func copy(_ string: String) {
    copyPasteboard.clearContents()
    copyPasteboard.setString(string, forType: .string)
}

/// The clipboard; the self-test copies into a pasteboard of its own instead.
@MainActor
var copyPasteboard: NSPasteboard {
    AppPaths.isSelfTest ? NSPasteboard(name: NSPasteboard.Name((Bundle.main.bundleIdentifier ?? "Sydora") + ".selftest")) : .general
}

// MARK: - Middle click

/// A click with the middle button (the wheel) on a row closes it, as in Arc
/// and other browsers: a tab under the line closes, a pinned tab or a
/// favorite unloads. SwiftUI has no gesture for that button, so the row
/// watches for it while the pointer is over it (MiddleClickWatcher), and
/// takes only clicks that land on it. The watcher and its anchor view are
/// made on the first hover, and the anchor exists only while the row is
/// hovered: one at a time, not one per row.
private struct MiddleClick: ViewModifier {
    let action: () -> Void
    @State private var watcher: MiddleClickWatcher?
    @State private var hovering = false

    func body(content: Content) -> some View {
        content
            .background {
                if hovering, let watcher { MiddleClickAnchor(watcher: watcher) }
            }
            .onHover { inside in
                if inside {
                    let watcher = self.watcher ?? MiddleClickWatcher()
                    self.watcher = watcher
                    watcher.action = action
                    watcher.start()
                } else {
                    watcher?.stop()
                }
                hovering = inside
            }
            .onDisappear {
                hovering = false
                watcher?.stop()
            }
    }
}

extension View {
    fileprivate func onMiddleClick(perform action: @escaping () -> Void) -> some View {
        modifier(MiddleClick(action: action))
    }
}
