// Sydora's hooks into Chrome's start-up (engine/chromium in the Sydora
// repository, docs/chromium-engine.md). //sydora sets them before
// ChromeMain runs; Chrome itself never does, so nothing here changes
// Chrome's behaviour.
#ifndef CHROME_BROWSER_SYDORA_ENGINE_HOOKS_H_
#define CHROME_BROWSER_SYDORA_ENGINE_HOOKS_H_

#include <memory>

#include "content/public/browser/content_browser_client.h"
#include "mojo/public/cpp/bindings/pending_remote.h"
#include "services/network/public/mojom/websocket.mojom-forward.h"
#include "ui/base/window_open_disposition.h"

class BrowserWindow;
class BrowserWindowInterface;
class ChromeBrowserMainExtraParts;
class GURL;

namespace net {
class IsolationInfo;
}
namespace network {
class URLLoaderFactoryBuilder;
}
namespace url {
class Origin;
}

namespace base {
class CommandLine;
}

namespace content {
class BrowserContext;
class NavigationThrottleRegistry;
class RenderFrameHost;
class WebContents;
}
namespace input {
struct NativeWebKeyboardEvent;
}
namespace content {
struct ContextMenuParams;
}
namespace ui {
class SimpleMenuModel;
}

namespace sydora {

// Sydora's part of the browser process's start-up, added after Chrome's
// own parts.
using ExtraPartsFactory = std::unique_ptr<ChromeBrowserMainExtraParts> (*)();
inline ExtraPartsFactory g_extra_parts_factory = nullptr;

// Sydora's app made NSApp, its delegate and its main menu before
// ChromeMain: Chrome's AppController (NSApp's delegate in Chrome) and
// Chrome's main menu are never made (chrome_browser_main_mac.mm).
inline bool g_embedder_owns_app = false;

// A page asks for a URL in another tab or window: a ⌘-click or middle click
// (OpenURLFromTab) or a link with target=_blank or window.open as a tab
// (AddNewContents, before the new WebContents is added). Returns true when
// Sydora takes it: its sidebar opens the tab, Chrome's (hidden) window
// gets nothing. Real popups (window.open with features) stay Chrome's.
using NewTabHook = bool (*)(content::WebContents* source,
                            const GURL& url,
                            WindowOpenDisposition disposition);
inline NewTabHook g_new_tab_hook = nullptr;

// A key in a page Sydora shows: before the page sees it (`unhandled`
// false) or after the page left it (true). Returns -1 for a page that isn't
// Sydora's, which keeps Chrome's handling; else 1 handled, 0 not handled.
// Sydora's menus get the shortcuts, not the hidden Chrome window's.
using KeyHook = int (*)(content::WebContents* source,
                        const input::NativeWebKeyboardEvent& event,
                        bool unhandled);
inline KeyHook g_key_hook = nullptr;

// Adds Sydora's navigation throttle (links Sydora shows in Peek, links
// to other apps) to every navigation.
using NavigationThrottleHook = void (*)(content::NavigationThrottleRegistry& registry);
inline NavigationThrottleHook g_navigation_throttle_hook = nullptr;

// Whether a page counts as the one in front, for JavaScript dialogs
// (alert, confirm, beforeunload) and file choosers, which Chrome shows only
// for its window's active tab: -1 for a page that isn't Sydora's, else 1
// (on screen) or 0.
using PageForemostHook = int (*)(content::WebContents* contents);
inline PageForemostHook g_page_foremost_hook = nullptr;

// The page's context menu (Chrome's RenderViewContextMenu): Sydora adds
// its own items (Ask about selection) with ids from kFirstMenuCommand up,
// and runs them.
inline constexpr int kFirstMenuCommand = 71001;
inline constexpr int kLastMenuCommand = 71099;
using ContextMenuHook = void (*)(content::WebContents* contents,
                                 const content::ContextMenuParams& params,
                                 ui::SimpleMenuModel* menu);
inline ContextMenuHook g_context_menu_hook = nullptr;
using ContextMenuCommandHook = void (*)(content::WebContents* contents,
                                        const content::ContextMenuParams& params,
                                        int command);
inline ContextMenuCommandHook g_context_menu_command_hook = nullptr;

// Sydora was launched again while running: the new launch's command line
// (Chrome's process singleton hands it over) goes to Sydora instead of
// opening a Chrome window.
using RelaunchHook = void (*)(const base::CommandLine& command_line);
inline RelaunchHook g_relaunch_hook = nullptr;

// The window of a Browser Chrome makes (BrowserWindow::CreateBrowserWindow):
// Sydora's own, without a native window, for the Browsers that hold
// Sydora's pages; nullptr leaves Chrome's window for every other.
using BrowserWindowHook = BrowserWindow* (*)(BrowserWindowInterface* browser);
inline BrowserWindowHook g_browser_window_hook = nullptr;

// Docked DevTools changed their layout (the frontend's splitter was dragged,
// the dock side changed): DevTools fill the area beside and under the page,
// and the page sits at the bounds the frontend asks for. Returns true for a
// page Sydora shows, which Sydora then lays out; false leaves it Chrome's.
using DevToolsLayoutHook = bool (*)(content::WebContents* inspected);
inline DevToolsLayoutHook g_devtools_layout_hook = nullptr;

// Chrome made a URLLoaderFactory (ChromeContentBrowserClient::
// WillCreateURLLoaderFactory, after Chrome's own proxies): Sydora may append
// its request filter to |builder| (engine/chromium/sydora/request_filter.mm).
using URLLoaderFactoryHook =
    void (*)(content::BrowserContext* context,
             content::RenderFrameHost* frame,
             content::ContentBrowserClient::URLLoaderFactoryType type,
             const url::Origin& request_initiator,
             const net::IsolationInfo& isolation_info,
             network::URLLoaderFactoryBuilder& builder);
inline URLLoaderFactoryHook g_url_loader_factory_hook = nullptr;

// A frame (or its dedicated worker) opens a WebSocket (ChromeContentBrowser-
// Client::CreateWebSocket). Returns true when Sydora blocked it, having taken
// |client| and told the page; false leaves |client| alone and Chrome goes on.
using WebSocketHook =
    bool (*)(content::RenderFrameHost* frame,
             const GURL& url,
             mojo::PendingRemote<network::mojom::WebSocketHandshakeClient>& client);
inline WebSocketHook g_web_socket_hook = nullptr;

}  // namespace sydora

#endif  // CHROME_BROWSER_SYDORA_ENGINE_HOOKS_H_
