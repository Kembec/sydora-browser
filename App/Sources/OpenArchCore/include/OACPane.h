#import <AppKit/AppKit.h>

#import "OACPage.h"
#import "OACProfile.h"

NS_ASSUME_NONNULL_BEGIN

/// Exported from Chrome's framework, which builds with hidden visibility
/// (engine/chromium).
#ifndef OAC_EXPORT
#define OAC_EXPORT __attribute__((visibility("default")))
#endif

@class OACPane;

/// Chrome command ids (chrome/app/chrome_command_ids.h) that OpenArch handles
/// itself instead of Chrome.
typedef NS_ENUM(NSInteger, OACChromeCommand) {
  OACChromeCommandBack = 33000,
  OACChromeCommandForward = 33001,
  OACChromeCommandReload = 33002,
  OACChromeCommandStop = 33006,
  OACChromeCommandReloadBypassingCache = 33007,
  OACChromeCommandNewWindow = 34000,
  OACChromeCommandNewIncognitoWindow = 34001,
  OACChromeCommandCloseWindow = 34012,
  OACChromeCommandNewTab = 34014,
  OACChromeCommandCloseTab = 34015,
  OACChromeCommandSelectNextTab = 34016,
  OACChromeCommandSelectPreviousTab = 34017,
  OACChromeCommandSelectTab0 = 34018,
  OACChromeCommandSelectTab7 = 34025,
  OACChromeCommandSelectLastTab = 34026,
  OACChromeCommandDuplicateTab = 34027,
  OACChromeCommandRestoreTab = 34028,
  OACChromeCommandFullscreen = 34030,
  OACChromeCommandExit = 34031,
  OACChromeCommandNewSplitTab = 34057,
  OACChromeCommandCopyURL = 34071,
  OACChromeCommandBookmarkThisTab = 35000,
  OACChromeCommandViewSource = 35002,
  OACChromeCommandPrint = 35003,
  OACChromeCommandSavePage = 35004,
  OACChromeCommandFind = 37000,
  OACChromeCommandFindNext = 37001,
  OACChromeCommandFindPrevious = 37002,
  OACChromeCommandZoomPlus = 38001,
  OACChromeCommandZoomNormal = 38002,
  OACChromeCommandZoomMinus = 38003,
  OACChromeCommandFocusLocation = 39001,
  OACChromeCommandDevTools = 40004,
  OACChromeCommandDevToolsConsole = 40005,
  OACChromeCommandShowBookmarkBar = 40009,
  OACChromeCommandShowHistory = 40010,
  OACChromeCommandShowBookmarkManager = 40011,
  OACChromeCommandShowDownloads = 40012,
  OACChromeCommandClearBrowsingData = 40013,
  OACChromeCommandOptions = 40015,
  OACChromeCommandManageExtensions = 40022,
  OACChromeCommandDevToolsInspect = 40023,
  OACChromeCommandDevToolsToggle = 40237,
  OACChromeCommandTabSearch = 52500,
};

/// A download a page started. Chrome saves it in the Downloads folder and
/// shows it in its toolbar; OpenArch gets its progress.
OAC_EXPORT
@interface OACDownload : NSObject
@property(readonly) uint32_t identifier;
/// The file name, as far as known.
@property(readonly, copy) NSString* fileName;
/// Where the file goes; empty until Chrome has chosen it.
@property(readonly, copy) NSString* path;
/// 0–100, or -1 while the size is unknown.
@property(readonly) NSInteger percentComplete;
@property(readonly) BOOL isComplete;
/// Cancelled or interrupted: it will not complete.
@property(readonly) BOOL isFailed;
/// A download another engine runs (a WebKit page's), reported the same way.
- (instancetype)initWithIdentifier:(uint32_t)identifier
                          fileName:(NSString*)fileName
                              path:(NSString*)path
                   percentComplete:(NSInteger)percentComplete
                        isComplete:(BOOL)isComplete
                          isFailed:(BOOL)isFailed;
/// Hands a download to +[OACPane downloadHandler], as Chrome's are.
+ (void)report:(OACDownload*)download;
@end

/// An extension with a toolbar action, for OpenArch's own extension UI.
OAC_EXPORT
@interface OACExtensionInfo : NSObject
@property(readonly, copy) NSString* identifier;
@property(readonly, copy) NSString* name;
@property(readonly) NSImage* icon;
/// Pinned to the toolbar.
@property(readonly) BOOL pinned;
/// Its badge on this page ("" for none).
@property(readonly, copy) NSString* badge;
/// Whether its action is on for this page.
@property(readonly) BOOL activeOnPage;
@end

NS_SWIFT_UI_ACTOR
@protocol OACPaneDelegate <NSObject>
@optional
- (void)pane:(id<OACPage>)pane titleDidChange:(NSString*)title;
- (void)pane:(id<OACPage>)pane addressDidChange:(NSString*)url;
- (void)pane:(id<OACPage>)pane faviconDidChange:(NSImage*)favicon;
- (void)pane:(id<OACPage>)pane
    loadingStateDidChange:(BOOL)isLoading
                canGoBack:(BOOL)canGoBack
             canGoForward:(BOOL)canGoForward;
/// How far the page has loaded, 0–1 (Chrome's own estimate).
- (void)pane:(id<OACPage>)pane loadingProgressDidChange:(double)progress;
/// A link or script asked for a new tab. |background| is true for
/// middle/cmd-clicks.
- (void)pane:(id<OACPage>)pane
    wantsNewTabWithURL:(NSString*)url
            background:(BOOL)background;
/// Return YES if OpenArch handled the command, NO to let Chrome run it.
- (BOOL)pane:(id<OACPage>)pane handleChromeCommand:(NSInteger)commandID;
/// The pane's window became key (the user clicked or typed into it).
- (void)paneDidBecomeActive:(id<OACPage>)pane;
- (void)pane:(id<OACPage>)pane
    consoleMessage:(NSString*)message
            source:(NSString*)source
              line:(NSInteger)line;
/// The page started or stopped using the camera (video) or the
/// microphone (audio), as Chrome's recording indicator shows it.
- (void)pane:(OACPane*)pane mediaAccessDidChangeVideo:(BOOL)video audio:(BOOL)audio;
/// The browser is gone (closed by the page, a crash or -close).
- (void)paneDidClose:(id<OACPage>)pane;
/// A new document started (YES) or finished (NO) loading in the main frame.
- (void)pane:(id<OACPage>)pane mainFrameLoadStarted:(BOOL)started url:(NSString*)url;
/// A link the user clicked is about to replace the page. Return YES to
/// take it over (the navigation is cancelled), e.g. to show it in Peek.
- (BOOL)pane:(id<OACPage>)pane shouldInterceptNavigationToURL:(NSString*)url;
/// A ⇧-click on a link (Chrome would open a new window). Return YES to
/// show it in Peek; NO opens it in a new tab.
- (BOOL)pane:(OACPane*)pane wantsPeekWithURL:(NSString*)url;
/// The page went to an address another app opens (bambustudioopen:,
/// zoommtg:, mailto: ...). The navigation was cancelled.
- (void)pane:(id<OACPage>)pane wantsToOpenExternalURL:(NSString*)url;
/// "Claude fragen" (askAboutSelectionTitle) was chosen in the context menu
/// of text selected on the page.
- (void)pane:(id<OACPage>)pane askAboutSelection:(NSString*)text;
/// The toolbar's site button was clicked (the Chromium engine's toolbar):
/// show the site's controls below |screenRect|, a rect in screen
/// coordinates. Without it the toolbar shows a menu of the extensions.
- (void)pane:(OACPane*)pane showSiteControlsFromRect:(NSRect)screenRect;
/// A main-frame navigation (a link, a redirect, a script, history) before
/// its request goes out; |method| is its HTTP method. Return YES to cancel
/// it here because OpenArch shows |url| in the other engine. Do not close
/// the page before returning.
- (BOOL)pane:(id<OACPage>)pane
    shouldHandOffNavigationToURL:(NSString*)url
                          method:(NSString*)method;
@end

/// One Chrome tab. It is a tab of its profile's hidden Chrome window, so
/// Chrome treats it as a real tab (extensions with chrome.tabs, action
/// popups and side panels, DevTools, find, downloads, permission prompts),
/// and its view is shown where OpenArch puts it, in OpenArch's window
/// (docs/chromium-engine.md).
NS_SWIFT_UI_ACTOR
OAC_EXPORT
@interface OACPane : NSObject <OACPage>

- (instancetype)initWithProfile:(OACProfile*)profile url:(NSString*)url;
- (instancetype)init NS_UNAVAILABLE;

@property(weak, nullable) id<OACPaneDelegate> delegate;
@property(readonly) OACProfile* profile;
@property(readonly, copy) NSString* url;
@property(readonly, copy) NSString* title;
@property(readonly, nullable) NSImage* favicon;
@property(readonly) BOOL isLoading;
@property(readonly) BOOL canGoBack;
@property(readonly) BOOL canGoForward;
/// Whether Chrome's browser exists yet. Panes are created lazily, on the
/// first -showInWindow:frame:.
@property(readonly) BOOL isLoaded;
@property(readonly) BOOL isVisible;
/// The window the page is shown in (nil while hidden).
@property(readonly, nullable) NSWindow* window;
/// Where the page is on screen (NSZeroRect while not shown).
@property(readonly) NSRect screenFrame;
/// Whether each pane is a window of its own: NO, a pane is a view in the
/// window that shows it. (A WebKit page has a window of its own.)
@property(class, readonly) BOOL panesHaveWindows;
/// Chrome's toolbar (location bar, extension buttons, downloads, menu).
@property(nonatomic) BOOL toolbarVisible;
/// Whether showing or focusing the pane activates OpenArch (Chrome's
/// default). Off for the background self-test.
@property(nonatomic) BOOL activatesOnShow;
/// Corner radius of the pane window's content.
@property(nonatomic) CGFloat cornerRadius;
/// Whether selected text's context menu offers askAboutSelectionTitle
/// (when the delegate handles it). Off in private windows.
@property(nonatomic) BOOL offersAskAboutSelection;
/// Self-test: the browser refuses to close, like one that never finishes
/// closing, so quitting has to get by without it.
@property(nonatomic) BOOL refusesToCloseForTesting;

/// Shows the pane over |frame| (in |window|'s coordinates), creating the
/// browser on first use. The pane follows |window| when it moves.
/// Starts loading the page without showing it: a tab opened in the
/// background. Showing it later needs no load.
- (void)load;
- (void)showInWindow:(NSWindow*)window frame:(NSRect)frame;
/// Updates the frame (in the parent window's coordinates) while visible.
- (void)setFrame:(NSRect)frame;
- (void)hide;
/// Makes the pane's window key and focuses the page.
- (void)focus;
/// Puts the pane's window above its siblings (e.g. below an overlay).
- (void)orderFront;

- (void)loadURL:(NSString*)url;
- (void)goBack;
- (void)goForward;
- (nullable NSString*)historyURLAtOffset:(NSInteger)offset;
- (nullable NSString*)historyTitleAtOffset:(NSInteger)offset;
- (void)goToHistoryOffset:(NSInteger)offset;
- (void)reload;
- (void)stopLoading;
- (void)executeJavaScript:(NSString*)script;
/// Runs |script| in the main frame as if the user had just clicked, so it
/// may start playback or picture-in-picture (via the DevTools protocol).
- (void)executeJavaScript:(NSString*)script userGesture:(BOOL)userGesture;
/// Calls a DevTools protocol method on the page (e.g.
/// "Storage.clearDataForOrigin"). |completion| gets the method's result, or
/// nil when it failed or the page has no browser yet.
- (void)callDevToolsMethod:(NSString*)method
                    params:(NSDictionary<NSString*, id>*)params
                completion:(nullable void (^)(NSDictionary<NSString*, id>* _Nullable result))completion;
/// The page's zoom in percent (100 = normal). Chrome keeps it per site.
@property(readonly) NSInteger zoomPercent;
/// The tab's navigation entries (addresses, titles, scroll positions and
/// form values, as Chrome's own session restore saves them).
@property(readonly, nullable) NSData* sessionState;
- (void)restoreSessionState:(NSData*)state;
- (void)executeChromeCommand:(NSInteger)commandID;
- (void)showDevTools;
- (void)setAudioMuted:(BOOL)muted;
/// The extensions with a toolbar action, for this page.
@property(readonly) NSArray<OACExtensionInfo*>* extensions;
/// Runs an extension's action on this page, as a click on its button;
/// its popup opens below |screenRect| (screen coordinates).
- (void)runExtension:(NSString*)identifier fromRect:(NSRect)screenRect;
/// Pins an extension to the toolbar, or takes it off.
- (void)setExtension:(NSString*)identifier pinned:(BOOL)pinned;
/// Closes the browser and its window. The delegate gets -paneDidClose:.
- (void)close;

/// Where DevTools open: docked beside the page (right, left, below) or in
/// a window of their own.
typedef NS_ENUM(NSInteger, OACDevToolsDock) {
  OACDevToolsDockRight,
  OACDevToolsDockLeft,
  OACDevToolsDockBottom,
  OACDevToolsDockWindow,
};

/// For every tab; open DevTools move (between docked and a window, they
/// close and open again).
@property(class, nonatomic) OACDevToolsDock devToolsDock;
/// Called when the dock side was picked in DevTools' own menu (⋮ › Dock
/// side), after devToolsDock has changed.
@property(class, nonatomic, copy, nullable) void (^devToolsDockHandler)(OACDevToolsDock dock);

/// Closes the tab's DevTools if they are open (docked beside the page).
- (BOOL)closeDevTools;
/// Closes the docked DevTools that |window| shows, if it shows any.
+ (BOOL)closeDevToolsInWindow:(NSWindow*)window;

/// The pane hosting the given NSWindow, if any.
+ (nullable OACPane*)paneForWindow:(NSWindow*)window;

/// Tabs Chrome opens by itself (an extension calling chrome.tabs.create, for
/// example) would get a Chrome window of their own. With a handler set,
/// OpenArch gets the URL instead and Chrome's window is closed. Popup windows
/// and incognito windows are left alone.
@property(class, nonatomic, copy, nullable) void (^externalTabHandler)(NSString* url);

/// Sydora: like externalTabHandler, with the profile the tab was opened in:
/// its directory name (OACProfile.directoryName), or isPrivate for a private
/// profile. When set, it is called instead of externalTabHandler. Engines
/// built before it don't have it: check
/// [OACPane respondsToSelector:@selector(setExternalTabContextHandler:)].
@property(class, nonatomic, copy, nullable) void (^externalTabContextHandler)
    (NSString* url, NSString* profileDirectory, BOOL isPrivate);

/// Chrome's About page (chrome://help) is Chrome's, not OpenArch's. With a
/// handler set, going there from a page that is already open calls it
/// instead, and the navigation is cancelled.
@property(class, nonatomic, copy, nullable) void (^aboutPageHandler)(void);
/// Whether |url| is Chrome's About page (chrome://help, any path).
+ (BOOL)isAboutPageURL:(NSString*)url;

/// With a title set, the context menu of selected text starts with an item
/// of that name, which calls the delegate's -pane:askAboutSelection:.
@property(class, nonatomic, copy, nullable) NSString* askAboutSelectionTitle;

/// Gets every download's progress, from any tab or window, including tabs
/// that closed after starting one.
@property(class, nonatomic, copy, nullable) void (^downloadHandler)(OACDownload* download);

/// An extension's toolbar action changed: one was installed, removed, pinned
/// or unpinned, or its icon, badge or state on a page changed. Called often
/// (each badge update, once per page that lists extensions); -extensions
/// has the new state.
@property(class, nonatomic, copy, nullable) void (^extensionsChangedHandler)(void);

/// A tab's renderer process ended unexpectedly: |status| is "crashed",
/// "oom", "abnormal", "launch-failed" or "integrity", |code| its exit code.
/// Renderers that were killed on purpose (closing, discarding) do not count.
@property(class, nonatomic, copy, nullable) void (^renderProcessGoneHandler)(NSString* status, int code);
/// Cancels a running download. Returns NO when it is not running.
+ (BOOL)cancelDownload:(uint32_t)identifier;

@end

NS_ASSUME_NONNULL_END
