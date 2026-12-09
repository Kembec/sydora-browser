#!/usr/bin/env bash
# apply.sh <chromium src>: puts Sydora's engine layer into a Chromium
# checkout (docs/chromium-engine.md). Running it again changes nothing.
#
#   - copies engine/chromium/sydora to <src>/sydora (//sydora:core)
#     and the bridge's headers from App/Sources/SydoraCore/include
#   - Chrome's hooks: chrome/browser/sydora_engine_hooks.h and
#     ui/views/controls/webview/sydora_hosted_page.h;
#     ChromeBrowserMainParts::Create adds Sydora's start-up part;
#     ChromeBrowserMainPartsMac leaves Sydora's app delegate and menus
#     alone; Chrome's WebView leaves Sydora's pages in Sydora's windows;
#     the framework exports SydoraEngineMain and the bridge's classes;
#     chrome_dll depends on //sydora:core
#
# Each hook fails with a message when the text it hooks into has moved, so
# a new Chrome version shows at once what to update.
set -euo pipefail

SRC="$1"
HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$HERE/../.." && pwd)"
[[ -f "$SRC/chrome/app/chrome_main.cc" ]] || { echo "not a Chromium src: $SRC" >&2; exit 1; }

# Copied, not linked: a link out of the tree confuses gn's and clang's paths.
# --checksum keeps unchanged files' times, so a rerun rebuilds nothing.
rsync -a --checksum --delete --exclude include "$HERE/sydora/" "$SRC/sydora/"
rsync -a --checksum --delete "$REPO/App/Sources/SydoraCore/include/" "$SRC/sydora/include/"
cmp -s "$HERE/hooks/sydora_engine_hooks.h" "$SRC/chrome/browser/sydora_engine_hooks.h" ||
  cp "$HERE/hooks/sydora_engine_hooks.h" "$SRC/chrome/browser/sydora_engine_hooks.h"
cmp -s "$HERE/hooks/sydora_permission_hook.h" "$SRC/chrome/browser/sydora_permission_hook.h" ||
  cp "$HERE/hooks/sydora_permission_hook.h" "$SRC/chrome/browser/sydora_permission_hook.h"
cmp -s "$HERE/hooks/sydora_hosted_page.h" "$SRC/ui/views/controls/webview/sydora_hosted_page.h" ||
  cp "$HERE/hooks/sydora_hosted_page.h" "$SRC/ui/views/controls/webview/sydora_hosted_page.h"

python3 -I - "$SRC" <<'EOF'
import sys
src = sys.argv[1]

def edit(path, old, new, done):
    p = f"{src}/{path}"
    s = open(p).read()
    if done in s:
        return
    if s.count(old) != 1:
        sys.exit(f"apply.sh: {path} doesn't have the expected text once; update the hook:\n{old}")
    open(p, "w").write(s.replace(old, new))
    print(f"hooked {path}")

hooks = '#include "chrome/browser/sydora_engine_hooks.h"\n'

# 1. Sydora's start-up part, after Chrome's.
main = "chrome/browser/chrome_browser_main.cc"
notifier = '''  main_parts->AddParts(
      std::make_unique<ChromeBrowserMainExtraPartsThreadNotifier>(
          std::move(threads_ready_closure)));
'''
edit(main, notifier, notifier + '''  if (sydora::g_extra_parts_factory) {  // Sydora
    main_parts->AddParts(sydora::g_extra_parts_factory());
  }
''', "sydora::g_extra_parts_factory")
edit(main, '#include "chrome/browser/chrome_browser_main.h"\n',
     '#include "chrome/browser/chrome_browser_main.h"\n' + hooks, hooks)

# 2. Sydora's app keeps its own delegate and main menu.
mac = "chrome/browser/chrome_browser_main_mac.mm"
edit(mac, '#include "chrome/browser/chrome_browser_main_mac.h"\n',
     '#include "chrome/browser/chrome_browser_main_mac.h"\n' + hooks, hooks)
edit(mac, '''  // Create the app delegate by requesting the shared AppController.
  CHECK_EQ(nil, NSApp.delegate);''', '''  // Sydora's app keeps its own delegate and main menu.
  if (sydora::g_embedder_owns_app) {
    return content::RESULT_CODE_NORMAL_EXIT;
  }

  // Create the app delegate by requesting the shared AppController.
  CHECK_EQ(nil, NSApp.delegate);''', "Sydora's app keeps its own delegate")
edit(mac, '''void ChromeBrowserMainPartsMac::DidEndMainMessageLoop() {
  [AppController.sharedController didEndMainMessageLoop];''', '''void ChromeBrowserMainPartsMac::DidEndMainMessageLoop() {
  if (sydora::g_embedder_owns_app) {
    return;
  }
  [AppController.sharedController didEndMainMessageLoop];''',
     "if (sydora::g_embedder_owns_app) {\n    return;\n  }\n  [AppController")

# Chrome's windows (DevTools) ask AppController about modal windows, which
# would make it and replace Sydora's delegate.
widget = "chrome/browser/ui/views/frame/browser_native_widget_mac.mm"
edit(widget, "      result->enable &= ![AppController.sharedController keyWindowIsModal];",
     "      result->enable &= sydora::g_embedder_owns_app ||  // Sydora\n"
     "                        ![AppController.sharedController keyWindowIsModal];",
     "sydora::g_embedder_owns_app ||")
edit(widget, '#import "chrome/browser/ui/views/frame/browser_native_widget_mac.h"\n',
     '#import "chrome/browser/ui/views/frame/browser_native_widget_mac.h"\n' + hooks, hooks)

# New tabs and keys from Sydora's pages go to Sydora, not to the hidden
# Chrome window holding them.
wcd = "chrome/browser/ui/browser_web_contents_delegate/browser_web_contents_delegate.cc"
edit(wcd, '#include "chrome/browser/ui/browser_web_contents_delegate/browser_web_contents_delegate.h"\n',
     '#include "chrome/browser/ui/browser_web_contents_delegate/browser_web_contents_delegate.h"\n' + hooks, hooks)
edit(wcd, '''#if DCHECK_IS_ON()
  CHECK(params.Valid(), base::NotFatalUntil::M162);
#endif
''', '''#if DCHECK_IS_ON()
  CHECK(params.Valid(), base::NotFatalUntil::M162);
#endif
  if (sydora::g_new_tab_hook &&  // Sydora
      sydora::g_new_tab_hook(source, params.url, params.disposition)) {
    return nullptr;
  }
''', "sydora::g_new_tab_hook(source, params.url")
edit(wcd, '''    const blink::mojom::WindowFeatures& window_features,
    bool user_gesture,
    bool* was_blocked) {
''', '''    const blink::mojom::WindowFeatures& window_features,
    bool user_gesture,
    bool* was_blocked) {
  if (sydora::g_new_tab_hook &&  // Sydora
      sydora::g_new_tab_hook(source, target_url, disposition)) {
    return nullptr;
  }
''', "sydora::g_new_tab_hook(source, target_url")
edit(wcd, '''    const input::NativeWebKeyboardEvent& event) {
  // Forward keyboard events to the manager for fullscreen / mouse lock. This
''', '''    const input::NativeWebKeyboardEvent& event) {
  if (sydora::g_key_hook) {  // Sydora
    int handled = sydora::g_key_hook(source, event, /*unhandled=*/false);
    if (handled >= 0) {
      return handled ? content::KeyboardEventProcessingResult::HANDLED
                     : content::KeyboardEventProcessingResult::NOT_HANDLED;
    }
  }
  // Forward keyboard events to the manager for fullscreen / mouse lock. This
''', "sydora::g_key_hook(source, event, /*unhandled=*/false)")
edit(wcd, '''    const input::NativeWebKeyboardEvent& event) {
  DevToolsWindow* devtools_window =
''', '''    const input::NativeWebKeyboardEvent& event) {
  if (sydora::g_key_hook) {  // Sydora
    int handled = sydora::g_key_hook(source, event, /*unhandled=*/true);
    if (handled >= 0) {
      return handled == 1;
    }
  }
  DevToolsWindow* devtools_window =
''', "sydora::g_key_hook(source, event, /*unhandled=*/true)")

ccbc = "chrome/browser/chrome_content_browser_client.cc"
edit(ccbc, '''    content::NavigationThrottleRegistry& registry) {
  CreateAndAddChromeThrottlesForNavigation(registry);
}''', '''    content::NavigationThrottleRegistry& registry) {
  CreateAndAddChromeThrottlesForNavigation(registry);
  if (sydora::g_navigation_throttle_hook) {  // Sydora
    sydora::g_navigation_throttle_hook(registry);
  }
}''', "sydora::g_navigation_throttle_hook(registry)")
# Sydora's request filter (request_filter.mm), after Chrome's own proxies
# (extensions included), before the factory gets its target network.
edit(ccbc, '''  MaybeSetTargetNetwork(GetBoundNetworkFromRenderFrameHost(frame),
                        factory_builder, is_for_network_service);
''', '''  if (sydora::g_url_loader_factory_hook) {  // Sydora
    sydora::g_url_loader_factory_hook(browser_context, frame, type,
                                      request_initiator, isolation_info,
                                      factory_builder);
  }
  MaybeSetTargetNetwork(GetBoundNetworkFromRenderFrameHost(frame),
                        factory_builder, is_for_network_service);
''', "sydora::g_url_loader_factory_hook(browser_context")
edit(ccbc, '#include "chrome/browser/chrome_content_browser_client.h"\n',
     '#include "chrome/browser/chrome_content_browser_client.h"\n' + hooks, hooks)

# JavaScript dialogs of Sydora's pages: shown when the page is on screen.
jsd = "chrome/browser/ui/javascript_dialogs/javascript_tab_modal_dialog_manager_delegate_desktop.cc"
edit(jsd, '''bool JavaScriptTabModalDialogManagerDelegateDesktop::IsWebContentsForemost() {
''', '''bool JavaScriptTabModalDialogManagerDelegateDesktop::IsWebContentsForemost() {
  if (sydora::g_page_foremost_hook) {  // Sydora
    int foremost = sydora::g_page_foremost_hook(web_contents_);
    if (foremost >= 0) {
      return foremost == 1;
    }
  }
''', "sydora::g_page_foremost_hook(web_contents_)")
edit(jsd, '#include "chrome/browser/ui/javascript_dialogs/javascript_tab_modal_dialog_manager_delegate_desktop.h"\n',
     '#include "chrome/browser/ui/javascript_dialogs/javascript_tab_modal_dialog_manager_delegate_desktop.h"\n' + hooks, hooks)

# File choosers (<input type=file>, showOpenFilePicker): Chrome shows one
# only for its window's active tab, and Sydora's pages on screen aren't
# the active tab of the hidden window holding them (any pane on screen can
# ask). For Sydora's pages, being on screen is what counts.
fsh = "chrome/browser/file_select_helper.cc"
edit(fsh, '''  if (tab && !tab->IsActivated()) {
    RunFileChooserEnd();
    return;
  }''', '''  int sydora_foremost = sydora::g_page_foremost_hook  // Sydora
                              ? sydora::g_page_foremost_hook(web_contents_)
                              : -1;
  if (sydora_foremost == 0 ||
      (sydora_foremost < 0 && tab && !tab->IsActivated())) {
    RunFileChooserEnd();
    return;
  }''', "int sydora_foremost")
edit(fsh, '#include "chrome/browser/file_select_helper.h"\n',
     '#include "chrome/browser/file_select_helper.h"\n' + hooks, hooks)

# Permission prompts of Sydora's pages are Sydora's.
ppf = "chrome/browser/ui/views/permissions/permission_prompt_factory.cc"
edit(ppf, '''    permissions::PermissionPrompt::Delegate* delegate) {
  if (delegate->ShouldDropCurrentRequestIfCannotShowQuietly() &&''', '''    permissions::PermissionPrompt::Delegate* delegate) {
  if (sydora::g_permission_prompt_hook) {  // Sydora
    if (auto prompt = sydora::g_permission_prompt_hook(web_contents, delegate)) {
      return prompt;
    }
  }
  if (delegate->ShouldDropCurrentRequestIfCannotShowQuietly() &&''', "sydora::g_permission_prompt_hook(web_contents, delegate)")
permission_hook = '#include "chrome/browser/sydora_permission_hook.h"\n'
edit(ppf, '#include "chrome/browser/ui/permission_bubble/permission_prompt.h"\n',
     '#include "chrome/browser/ui/permission_bubble/permission_prompt.h"\n' + permission_hook, permission_hook)

# Sydora's items in the page's context menu.
rvcm = "chrome/browser/renderer_context_menu/render_view_context_menu.cc"
edit(rvcm, '''void RenderViewContextMenu::InitMenu() {
  RenderViewContextMenuBase::InitMenu();
''', '''void RenderViewContextMenu::InitMenu() {
  RenderViewContextMenuBase::InitMenu();
  if (sydora::g_context_menu_hook) {  // Sydora
    sydora::g_context_menu_hook(source_web_contents_, params_, &menu_model_);
  }
''', "sydora::g_context_menu_hook(source_web_contents_")
edit(rvcm, '''bool RenderViewContextMenu::IsCommandIdEnabled(int id) const {
''', '''bool RenderViewContextMenu::IsCommandIdEnabled(int id) const {
  if (id >= sydora::kFirstMenuCommand && id <= sydora::kLastMenuCommand) {  // Sydora
    return true;
  }
''', "id >= sydora::kFirstMenuCommand && id <= sydora::kLastMenuCommand) {  // Sydora\n    return true;")
edit(rvcm, '''void RenderViewContextMenu::ExecuteCommand(int id, int event_flags) {
''', '''void RenderViewContextMenu::ExecuteCommand(int id, int event_flags) {
  if (id >= sydora::kFirstMenuCommand && id <= sydora::kLastMenuCommand) {  // Sydora
    if (sydora::g_context_menu_command_hook) {
      sydora::g_context_menu_command_hook(source_web_contents_, params_, id);
    }
    return;
  }
''', "sydora::g_context_menu_command_hook(source_web_contents_")
edit(rvcm, '#include "chrome/browser/renderer_context_menu/render_view_context_menu.h"\n',
     '#include "chrome/browser/renderer_context_menu/render_view_context_menu.h"\n' + hooks, hooks)

# A second launch's command line goes to Sydora.
edit(main, '''  if (!g_browser_process || g_browser_process->IsShuttingDown() ||
      browser_shutdown::HasShutdownStarted()) {
    return;
  }
''', '''  if (!g_browser_process || g_browser_process->IsShuttingDown() ||
      browser_shutdown::HasShutdownStarted()) {
    return;
  }
  if (sydora::g_relaunch_hook) {  // Sydora
    sydora::g_relaunch_hook(command_line);
    return;
  }
''', "sydora::g_relaunch_hook(command_line)")

# 3. Chrome's WebView never takes a page Sydora shows.
webview = "ui/views/controls/webview/webview.cc"
edit(webview, '''  gfx::NativeView view_to_attach = web_contents()->GetNativeView();
  OnBoundsChanged(bounds());''', '''  // Sydora shows this page in its own window (sydora_hosted_page.h).
  if (web_contents()->GetUserData(SydoraHostedPageKey())) {
    return;
  }

  gfx::NativeView view_to_attach = web_contents()->GetNativeView();
  OnBoundsChanged(bounds());''', "SydoraHostedPageKey()")
edit(webview, '#include "ui/views/controls/webview/webview.h"\n',
     '#include "ui/views/controls/webview/webview.h"\n\n'
     '#include "ui/views/controls/webview/sydora_hosted_page.h"\n',
     '#include "ui/views/controls/webview/sydora_hosted_page.h"')
edit("ui/views/controls/webview/BUILD.gn", '''component("webview") {
  sources = [
''', '''component("webview") {
  sources = [
    "sydora_hosted_page.h",
''', '"sydora_hosted_page.h"')

# 3a. No "<extension> was added" bubble after an install: Chrome anchors it
# to its own (hidden) window's toolbar, or opens a window for it.
install_ui = "chrome/browser/ui/extensions/extension_install_ui_desktop.cc"
edit(install_ui, '''  if (IsUiDisabled() || skip_post_install_ui() || extension->is_theme()) {
    return;
  }
''', '''  if (IsUiDisabled() || skip_post_install_ui() || extension->is_theme()) {
    return;
  }
  if (sydora::g_embedder_owns_app) {  // Sydora
    return;
  }
''', "sydora::g_embedder_owns_app")
edit(install_ui, '#include "chrome/browser/ui/extensions/extension_install_ui_desktop.h"\n',
     '#include "chrome/browser/ui/extensions/extension_install_ui_desktop.h"\n' + hooks, hooks)

# 3c. Dialogs extension APIs open (chrome://extensions' "Remove" confirmation,
# chrome.management.uninstall, ...) go over the window the page is shown in,
# not over the hidden Chrome window holding its tab.
details = "chrome/browser/extensions/chrome_extension_function_details.cc"
edit(details, '''gfx::NativeWindow ChromeExtensionFunctionDetails::GetNativeWindowForUI() {
''', '''gfx::NativeWindow ChromeExtensionFunctionDetails::GetNativeWindowForUI() {
  if (sydora::g_embedder_owns_app) {  // Sydora
    content::WebContents* sender = function_->GetSenderWebContents();
    if (sender && sender->GetTopLevelNativeWindow()) {
      return sender->GetTopLevelNativeWindow();
    }
  }
''', "sydora::g_embedder_owns_app")
edit(details, '#include "chrome/browser/extensions/chrome_extension_function_details.h"\n',
     '#include "chrome/browser/extensions/chrome_extension_function_details.h"\n' + hooks, hooks)

# 3d. Data an engine with KeychainKeyProviderUserDataDirProtection on wrote
# (nightly 181: "v11", the keychain password with the salt "pepper") stays
# readable now that it is off: that key decrypts, "v10" still encrypts.
bpi = "chrome/browser/browser_process_impl.cc"
edit(bpi, '''      providers.emplace_back(
          /*precedence=*/10u,
          std::make_unique<os_crypt_async::KeychainKeyProvider>());
    } else {
''', '''      providers.emplace_back(
          /*precedence=*/10u,
          std::make_unique<os_crypt_async::KeychainKeyProvider>());
      // Sydora: read "v11" (written with the protection on), never write it.
      providers.emplace_back(
          /*precedence=*/1u,
          std::make_unique<os_crypt_async::KeychainKeyProvider>(
              "v11", std::to_array<uint8_t>({'p', 'e', 'p', 'p', 'e', 'r'})));
    } else {
''', "Sydora: read \"v11\"")

# 3e. A page asking to be activated (window.focus(), the extension install
# prompt, ...) never brings the hidden Chrome window holding its tab to the
# front: closing that window would close all of the profile's pages.
edit(wcd, '''void BrowserWebContentsDelegate::ActivateContents(
    content::WebContents* contents) {
''', '''void BrowserWebContentsDelegate::ActivateContents(
    content::WebContents* contents) {
  if (sydora::g_embedder_owns_app) {  // Sydora
    return;
  }
''', "sydora::g_embedder_owns_app) {  // Sydora\n    return;\n  }\n  // A WebContents can ask")

# 3f. Chrome's dialogs over a window of Sydora's (install, remove, ...):
# Views can't attach them as sheets to a window that isn't its own, and
# without a host they'd sit at the screen's top; Sydora places them.
cwv = "components/constrained_window/constrained_window_views.cc"
edit(cwv, '''  views::Widget* widget = views::DialogDelegate::CreateDialogWidget(
      dialog, gfx::NativeWindow(), parent_view);
''', '''  views::Widget* widget = views::DialogDelegate::CreateDialogWidget(
      dialog, gfx::NativeWindow(), parent_view);
  if (parent && sydora_dialog_place_hook) {  // Sydora
    // Once shown (both callers show it right away), at its real size.
    base::SequencedTaskRunner::GetCurrentDefault()->PostTask(
        FROM_HERE, base::BindOnce(
                       [](base::WeakPtr<views::Widget> widget, gfx::NativeWindow parent) {
                         gfx::Rect bounds;
                         if (widget && widget->IsVisible() &&
                             sydora_dialog_place_hook(
                                 parent, widget->GetWindowBoundsInScreen().size(), &bounds)) {
                           widget->SetBounds(bounds);
                         }
                       },
                       widget->GetWeakPtr(), parent));
  }
''', "sydora_dialog_place_hook(\n")
edit(cwv, '''#include "components/constrained_window/constrained_window_views.h"
''', '''#include "components/constrained_window/constrained_window_views.h"

#include "base/functional/bind.h"  // Sydora
#include "base/task/sequenced_task_runner.h"  // Sydora
''', "#include \"base/task/sequenced_task_runner.h\"  // Sydora")
edit(cwv, '''namespace constrained_window {
''', '''// Sydora: places a dialog over a window that isn't Chrome's (set by
// Sydora's layer); false leaves it where Views put it.
bool (*sydora_dialog_place_hook)(gfx::NativeWindow parent,
                                   const gfx::Size& size,
                                   gfx::Rect* bounds) = nullptr;

namespace constrained_window {
''', "bool (*sydora_dialog_place_hook)")

# 3g. The Browsers that hold Sydora's pages get Sydora's window, which
# has no native window (sydora/page_window.h): nothing of Chrome's own
# window can show, take the focus or be closed.
factory = "chrome/browser/ui/views/frame/browser_window_factory.cc"
edit(factory, '''                                   bool in_tab_dragging) {
''', '''                                   bool in_tab_dragging) {
  if (sydora::g_browser_window_hook) {  // Sydora
    if (BrowserWindow* window = sydora::g_browser_window_hook(browser)) {
      return std::unique_ptr<BrowserWindow, BrowserWindowDeleter>(window);
    }
  }
''', "sydora::g_browser_window_hook(browser)")
edit(factory, '#include "build/build_config.h"\n',
     '#include "build/build_config.h"\n' + hooks, hooks)

# 3h. What Chrome only lets a Browser without a BrowserView have in tests
# (or for its own WebUI browser), Sydora's page Browsers have too: DevTools
# may dock (Sydora shows the frontend beside the page), and reading mode
# and toasts don't CHECK for a side panel or toolbar that isn't there.
features = "chrome/browser/ui/browser_window/internal/browser_window_features.cc"
edit(features, '''  if (browser_view) {
    devtools_ui_controller_ =
        GetUserDataFactory().CreateInstance<DevtoolsUIController>(
            *browser, browser_, browser_view->GetContentsContainerViews());
  }
''', '''  if (browser_view) {
    devtools_ui_controller_ =
        GetUserDataFactory().CreateInstance<DevtoolsUIController>(
            *browser, browser_, browser_view->GetContentsContainerViews());
  } else if (sydora::g_embedder_owns_app) {  // Sydora
    devtools_ui_controller_ =
        GetUserDataFactory().CreateInstance<DevtoolsUIController>(
            *browser, browser_,
            std::vector<raw_ptr<ContentsContainerView, DanglingUntriaged>>());
  }
''', "} else if (sydora::g_embedder_owns_app) {  // Sydora\n    devtools_ui_controller_")
edit(features, '#include "chrome/browser/ui/browser_window/public/browser_window_features.h"\n',
     '#include "chrome/browser/ui/browser_window/public/browser_window_features.h"\n' + hooks, hooks)
for path in ["chrome/browser/ui/read_anything/read_anything_side_panel_controller.cc",
             "chrome/browser/ui/toasts/toast_controller.cc"]:
    edit(path, "    if (!webui_browser::IsWebUIBrowserEnabled()) {\n      CHECK_IS_TEST();",
         "    if (!webui_browser::IsWebUIBrowserEnabled() &&\n"
         "        !sydora::g_embedder_owns_app) {  // Sydora\n      CHECK_IS_TEST();",
         "!sydora::g_embedder_owns_app) {  // Sydora")
    header = path.replace(".cc", ".h").split("/")[-1]
    s_inc = '#include "' + path.replace(".cc", ".h") + '"\n'
    edit(path, s_inc, s_inc + hooks, hooks)

# 3i. A page's context menu shows in Sydora's window too: Chrome's looks
# for the Views Widget around the page, which Sydora's window doesn't
# have, and shows nothing without one. The menu's colors come from the page.
cocoa_menu = "chrome/browser/ui/cocoa/renderer_context_menu/render_view_context_menu_mac_cocoa.mm"
edit(cocoa_menu, '''  if (!widget || headless::IsHeadlessMode()) {
    return;
  }

  menu_controller_delegate_ = [[MenuControllerCocoaDelegateImpl alloc]
      initWithParams:MenuControllerParamsForWidget(widget)];
''', '''  if ((!widget && !sydora::g_embedder_owns_app) ||  // Sydora
      headless::IsHeadlessMode()) {
    return;
  }

  menu_controller_delegate_ = [[MenuControllerCocoaDelegateImpl alloc]
      initWithParams:widget ? MenuControllerParamsForWidget(widget)
                            : SydoraMenuParams(source_web_contents_)];
''', "SydoraMenuParams(source_web_contents_)")
edit(cocoa_menu, '''                      views::ElementTrackerViews::GetContextForWidget(widget));
''', '''                      widget ? views::ElementTrackerViews::GetContextForWidget(widget)
                             : ui::ElementContext());  // Sydora
''', ": ui::ElementContext());  // Sydora")
edit(cocoa_menu, '''namespace {

// Retrieves an NSMenuItem''', '''namespace {

// Sydora: MenuControllerParamsForWidget, with the page's colors.
remote_cocoa::mojom::MenuControllerParamsPtr SydoraMenuParams(
    content::WebContents* contents) {
  const ui::ColorProvider& colors = contents->GetColorProvider();
  auto params = remote_cocoa::mojom::MenuControllerParams::New();
  params->badge_font =
      views::BadgePainter::GetBadgeFont(views::MenuConfig::instance().font_list)
          .GetPrimaryFont();
  params->badge_color = colors.GetColor(ui::kColorBadgeInCocoaMenuBackground);
  params->badge_text_color =
      colors.GetColor(ui::kColorBadgeInCocoaMenuForeground);
  params->badge_horizontal_margin = views::BadgePainter::kBadgeHorizontalMargin;
  params->badge_internal_padding = views::BadgePainter::kBadgeInternalPadding;
  params->badge_min_height = views::BadgePainter::kBadgeMinHeightCocoa;
  params->badge_radius = base::checked_cast<uint32_t>(
      views::LayoutProvider::Get()->GetCornerRadiusMetric(
          views::ShapeContextTokens::kBadgeRadius));
  params->iph_dot_color = colors.GetColor(ui::kColorButtonBackgroundProminent);
  return params;
}

// Retrieves an NSMenuItem''', "SydoraMenuParams(\n    content::WebContents* contents)")
cocoa_includes = ('#include "base/numerics/safe_conversions.h"  // Sydora\n'
                  '#include "components/remote_cocoa/common/menu.mojom.h"  // Sydora\n'
                  '#include "ui/views/badge_painter.h"  // Sydora\n'
                  '#include "ui/views/controls/menu/menu_config.h"  // Sydora\n'
                  '#include "ui/views/layout/layout_provider.h"  // Sydora\n' + hooks)
edit(cocoa_menu, '#include "ui/views/widget/widget.h"\n',
     '#include "ui/views/widget/widget.h"\n' + cocoa_includes, cocoa_includes)

# 3j. Docked DevTools' layout (the frontend's own splitter, its dock side)
# reaches Sydora, which places the page and the frontend: Chrome only
# tells its window's DevtoolsUIController, which Sydora's window has empty.
dtviews = "chrome/browser/devtools/devtools_window_views.cc"
edit(dtviews, '''  content::WebContents* inspected_web_contents = GetInspectedWebContents();
  if (!inspected_web_contents) {
    return;
  }
  BrowserWindowInterface* inspected_browser =''', '''  content::WebContents* inspected_web_contents = GetInspectedWebContents();
  if (!inspected_web_contents) {
    return;
  }
  if (sydora::g_devtools_layout_hook &&  // Sydora
      sydora::g_devtools_layout_hook(inspected_web_contents)) {
    return;
  }
  BrowserWindowInterface* inspected_browser =''', "sydora::g_devtools_layout_hook(inspected_web_contents)")
dt_hooks = '#include "chrome/browser/sydora_engine_hooks.h"  // nogncheck\n'
edit(dtviews, '#include "chrome/browser/devtools/devtools_window.h"\n',
     '#include "chrome/browser/devtools/devtools_window.h"\n' + dt_hooks, dt_hooks)

# 3b. Chrome's keychain item can be named at run time, so the engine uses
# Sydora's ("Sydora Safe Storage").
edit("components/os_crypt/common/BUILD.gn", '''if (is_apple) {
  source_set("keychain_password_mac") {
''', '''if (is_apple) {
  config("sydora_keychain_names") {  # Sydora
    defines = [ "ALLOW_RUNTIME_CONFIGURABLE_KEY_STORAGE" ]
  }

  source_set("keychain_password_mac") {
    public_configs = [ ":sydora_keychain_names" ]
''', "sydora_keychain_names")

# 4. The framework exports Sydora's entry and the bridge's classes.
classes = ["OACApplication", "OACEngineSettings", "OACEngine", "OACProfile", "OACPane", "OACDownload",
           "OACExtensionInfo"]
for path in ["chrome/app/framework.exports", "chrome/app/framework.order"]:
    if path.endswith(".exports"):
        edit(path, "_ChromeMain\n", "_ChromeMain\n_SydoraEngineMain\n", "_SydoraEngineMain")
    else:
        # framework.order wants _ChromeMain last among the functions.
        edit(path, "\n_ChromeMain\n", "\n_SydoraEngineMain\n_ChromeMain\n", "_SydoraEngineMain")
    # Each class once (a class added later is added then): data, after the
    # functions.
    f = f"{src}/{path}"
    s = open(f).read()
    missing = "".join(f"_OBJC_CLASS_$_{c}\n_OBJC_METACLASS_$_{c}\n" for c in classes
                      if f"_OBJC_CLASS_$_{c}\n" not in s)
    if missing:
        s = s.rstrip("\n") + "\n" + missing
        open(f, "w").write(s)
        print(f"hooked {path}")

# 5. chrome_dll (the library in Chrome's framework) links //sydora:core.
p = f"{src}/chrome/BUILD.gn"
s = open(p).read()
if '"//sydora:core"' not in s:
    i = s.index('target(_dll_target_type, "chrome_dll")')
    anchor = '      "//chrome/common/profiler",\n'
    j = s.index(anchor, i)
    s = s[:j + len(anchor)] + '      "//sydora:core",\n' + s[j + len(anchor):]
    open(p, "w").write(s)
    print("hooked chrome/BUILD.gn")
EOF
