# The engine: Sydora on Chrome's own framework

Sydora runs on Chrome's own framework (`//chrome:chrome_framework`) with a
layer of Sydora's code compiled in. The Swift app talks to it through the
bridge, `App/Sources/SydoraCore/include` (`OACEngine`, `OACPane`,
`OACProfile`, `OACPage`); the layer implements those headers. The Chrome
version is pinned in `engine/chromium/VERSION`.

The shape follows Cra (github.com/VictorKildahl/cra, MIT,
`docs/chromium-engine.md` there).

## Shape

- **One hidden Chrome `Browser` per profile**, normal type: its tab strip
  holds the profile's pages as background tabs, so `chrome.tabs`, popups,
  extension popups, permission prompts, autofill and passkeys work as in
  Chrome. Chrome's window for it never shows.
- **Sydora shows each page's view** (the `WebContents`' NSView) in its own
  window, where `OACPane` puts it, and tells Chromium which pages are on
  screen (the active tab, split panes, Peek, Little Sydora). All tabs in
  one window: 20 light tabs take ~630 MB (browser 101, GPU 75, renderers
  430, other 22; `scripts/memory-bench.sh`).
- **The layer** (`engine/chromium/sydora`, copied into the tree as
  `//sydora`): `SydoraEngineMain` (sets the hooks, runs `ChromeMain`) and
  the bridge's Objective-C classes, exported from the framework.
- **Hooks** (`engine/chromium/apply.sh`, `engine/chromium/hooks`), small
  edits to Chrome's code:
  - start-up: `ChromeBrowserMainParts::Create` adds Sydora's part;
    `ChromeBrowserMainPartsMac` leaves Sydora's app delegate and menus
    alone; the process singleton passes a second launch's command line to
    `OACEngine.relaunchHandler`;
  - pages: new tabs and ⌘-clicks (`BrowserWebContentsDelegate::OpenURLFromTab`,
    `AddNewContents`), keys to Sydora's menus (`Pre`/`HandleKeyboardEvent`),
    a navigation throttle for Peek, links to other apps and WebKit's sites
    (`CreateThrottlesForNavigation`), "the tab in front" for JavaScript
    dialogs (`IsWebContentsForemost`), permission prompts
    (`CreatePermissionPrompt`), the context menu (`RenderViewContextMenu`,
    command ids 71001–71099; `RenderViewContextMenuMacCocoa::Show` shows
    it without a Views widget, in Sydora's window), Chrome's WebView never
    taking Sydora's pages;
  - the keychain item's name configurable at run time ("Sydora Safe
    Storage");
  - Browsers without a BrowserView (`browser_view_guards.py`): DevTools
    docks, reading mode and toasts don't CHECK for Chrome's window, and a
    renderer that ends doesn't look for a sad tab view that isn't there;
  - the framework exports `SydoraEngineMain` and the bridge's classes;
    `chrome_dll` links `//sydora:core`.

## What the layer does

- Console messages (media, audio, boosts, the self-test's answers),
  favicons, theme colors, loading state.
- The DevTools protocol on the page target (`GetOrCreateFor`, not
  `GetOrCreateForTab`: that one has no Runtime or Page). Chrome closes a
  page's session often (~40 times a self-test run); the client attaches
  again and sends waiting calls once more.
- Downloads (`DownloadManager` observers), find in page (`findbar.mm`,
  Chrome's `FindTabHelper`; Chrome's find bar belongs to its window).
- Web-modal dialogs (alert, confirm, prompt, "Leave site?", HTTP sign-in,
  print): the pane is the page's `WebContentsModalDialogManager` delegate
  and host (`dialogs.mm`); with a host that is not a Views widget Chrome
  shows them over Sydora's window.
- Permission prompts: a sheet on the pane's window in the words and
  language of Chrome's permission bubble: "<site> wants to", a line per
  permission, Allow or Block.
- DevTools docked beside the page (the frontend `GetInTabWebContents`
  returns, shown in Sydora's window) or in a window of their own
  (Chrome's dock preference `devtools.preferences.currentDockState`, set
  before they open; DevTools' own dock menu is followed).
- Private windows: an own incognito profile each; Chrome refuses those a
  window, so their pages live without one, owned by the pane, and their
  popups get a plain window of their own.
- Sydora's toolbar above the page (`toolbar.mm`, `OACPane.toolbarVisible`):
  back, forward, reload, the site, the pinned extensions (Chrome's
  `ToolbarActionsModel`: icon, badge, greyed when off for the page) and the
  site controls. A click runs the action as Chrome's button does
  (`ExtensionActionRunner::RunAction`); popups open below the button
  (`CreatePopupHost`, an `ExtensionView` of Sydora's, 25×25 to 800×600);
  side panels (`openPanelOnActionClick`) right of the page, 360 pt.
- Tabs Chrome opens by itself (View Source, `chrome.tabs.create`) go to
  `OACPane.externalTabHandler` and close in Chrome. Sydora: with
  `externalTabContextHandler` set, they go there instead, with the profile
  they were opened in (directory name, or private), so the app keeps them in
  that profile's space (`ExternalOpenPolicy`). Engines built before it lack
  the selector; the app checks `respondsToSelector:` first.
- Pictures of hidden tabs for the tab switcher: a capturer count, the view
  lent to the window underneath for the moment.
- A tab's history for the page that takes its place (`sessionState`,
  `restoreSessionState:`): its navigation entries as Chrome's session files
  hold them (`SerializedNavigationEntry`), given back with
  `NavigationController::Restore`. A closed tab that comes back and a
  sleeping one that wakes up have Back and Forward again.
- Camera and microphone (Chrome's `MediaStreamCaptureIndicator`), renderer
  crashes, Peek on ⇧-click, the hand-off of navigations to WebKit pages.
- Chrome's language: the app bundle gets Chromium's (empty) `.lproj`
  folders, so Chrome picks the user's language, not English.

## Learned

- Chrome's sad tab finds the tab's view through the BrowserView
  (`sad_tab_controller.cc`, the same in 158 and 159): a page Browser has
  none, so after `CHECK(browser_view, NotFatalUntil::M162)` the null
  pointer ended the whole app on any renderer crash, kill or OOM in a tab.
  `browser_view_guards.py` returns no view for Sydora's Browsers; the pane
  still reports the crash (`renderProcessGoneHandler`). `--release-test`
  ends the same tab's renderer three times and checks the others keep
  running; before that, two launches of its own check that a tab whose
  renderer crashed comes back after a relaunch with its identity, loads,
  and survives crashing again (`SelfTestCrashRelaunch.swift`).
- The bridge's classes need `visibility("default")` on their `@interface`
  (`OAC_EXPORT`); `#pragma GCC visibility` doesn't reach Objective-C classes.
- `BrowserCrApplication`'s `terminate:` asks Chrome's AppController, so
  `OACApplication` overrides it; quitting releases Sydora's keep-alive
  before `chrome::CloseAllBrowsersAndQuit()`, or Chrome never quits.
- `Browser::Create` is private in 158: windows come from
  `CreateBrowserWindow` and are handled as `BrowserWindowInterface`.
- `WasHidden()` inside `WebContentsDestroyed` crashes;
  `DevToolsWindow::AsDevToolsWindow` CHECKs the window type.
- Chrome focuses the active tab of its hidden window by itself, so focus
  counts only for a page on screen in the key window; a page never shown has
  no size until it is given one.
- `LOG(WARNING)` doesn't reach stderr without `--enable-logging`;
  `SYDORA_DEBUG_PAGES=1` logs page calls at ERROR.
- Xcode 26 and later need the Metal Toolchain component for ANGLE
  (`xcodebuild -downloadComponent MetalToolchain`).
- A new tag fetches only itself (`git fetch --depth=1` of the tag, then
  `gclient sync -r src@<rev>`); gclient's `--with_tags` never finishes, and
  googlesource answers 429 above ~4 parallel fetches.
- 159: `FindBar` has two new pure virtuals, `IsMatchCase()` and
  `SetMatchCase(bool)`; `SilentFindBar` keeps the flag. Every hook in
  `apply.sh` applies unchanged. `BrowserWindow::LinkOpeningFromGesture`
  now spells its parameter `ui::mojom::WindowOpenDisposition` (the same
  type). No virtual the layer overrides was removed.
- Before a major's day-long CI build, check the layer cheaply: fetch the
  files `apply.sh` hooks from gitiles at the new tag
  (`/+/refs/tags/<tag>/<path>?format=TEXT`, base64) into an empty tree and
  run `apply.sh` on it, and diff the virtuals of the Chrome classes the
  layer subclasses (`FindBar`, `BrowserWindow`, `LocationBar`, observers,
  delegates) between the two tags. A new `= 0`, or a removed virtual the
  layer overrides, fails the build hours in.

## Building it

- **Locally**: `scripts/build-chromium.sh` checks out the tag in
  `engine/chromium/VERSION` (~1 h and ~35 GB the first time), applies the
  layer, writes `out/Sydora/args.gn` and builds `chrome` (~2.5 h on an M2
  Max the first time, minutes after a change to the layer). `App/build.sh`
  then uses `~/chromium/src/out/Sydora/Chromium.app`.
- **CI**: `.github/workflows/chromium-engine.yml` builds the engine on
  GitHub's Macs (`scripts/chromium-engine-ci.sh`): an official build
  (ThinLTO, PGO, H.264/AAC; ninja instead of siso, so a job can stop and the
  next one carry on), a chain of up to 20 jobs of five hours with the tree
  passed on as an artifact, ~15–17 hours in all. It publishes
  `Chromium.app`, zipped, as the pre-release `engine-<version>-<key>`,
  with the dSYMs of its binaries (`scripts/chromium-engine-symbols.sh`,
  made from the unstripped copies the official build keeps; function names,
  no line numbers). Reading a crash report with them: "Symbols and crash
  reports" in `sydora/docs/ENGINE.md`.
- The key (`scripts/fetch-chromium-engine.sh --key`) is a hash of what the
  engine is built from here: `engine/chromium` (the layer, hooks,
  `apply.sh`), the bridge's headers and the build scripts. A push to main or
  a pull request that changes them starts a build; one already published is
  not built again. `build.yml` needs the release for its key, so a pull
  request that changes the layer is mergeable once its engine is built.
- `App/build.sh` takes `SYDORA_ENGINE_APP`, else a local build in
  `~/chromium`, else downloads the release for its version and key into
  `Vendor/engine`.
- Updating Chrome: the Chromium update protocol in `sydora/docs/ENGINE.md`
  (`sydora/scripts/check-chromium-security.sh`, `sydora-security-watch.yml`). The
  inherited `update-chromium-engine.yml` and `security-release.yml` are
  disabled.
- Signing: `App/build.sh` signs Chrome's helpers with Sydora's
  entitlements by name (Renderer and GPU: JIT; Plugin and the plain
  helper: also other signers' code; Alerts: none).

## Open

- `chrome.sidePanel.open()` from an extension (only the action's click opens
  a panel).
- Incremental CI builds (keeping the finished tree, so a layer change
  rebuilds only its files).
- Line numbers in the engine's dSYMs (`symbol_level = 1`,
  `enable_dsyms = true`): cost in tree size, link time and the six-hour job
  not measured yet.
- Branding: Chrome's helpers are still called "Chromium Helper".
- Flaky self-test checks: ⌘⇧C, Escape on the downloads and the switcher's
  pictures fail together in some runs (key events and focus while the Mac
  is in use, parallel steps).
