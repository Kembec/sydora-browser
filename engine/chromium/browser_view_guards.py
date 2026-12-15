#!/usr/bin/env python3
# browser_view_guards.py <chromium src>: run by apply.sh after its own hooks.
# Sydora's page Browsers have Sydora's window (sydora/page_window.h) and no
# BrowserView. Chrome code that meets such a Browser only in tests, or that
# looks its BrowserView up and uses it, is hooked here to leave them alone.
# Running it again changes nothing; a hook whose text has moved fails with a
# message, as apply.sh's do.
import sys

src = sys.argv[1]
hooks = '#include "chrome/browser/sydora_engine_hooks.h"\n'


def edit(path, old, new, done):
    p = f"{src}/{path}"
    s = open(p).read()
    if done in s:
        return
    if s.count(old) != 1:
        sys.exit(f"browser_view_guards.py: {path} doesn't have the expected text once; update the hook:\n{old}")
    open(p, "w").write(s.replace(old, new))
    print(f"hooked {path}")


# What Chrome only lets a Browser without a BrowserView have in tests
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

# A renderer that ends in a page Browser: Chrome's sad tab looks for the
# tab's view in the BrowserView, CHECKs it (not fatal before M162) and then
# uses the null pointer, which ends the whole app. Without a view the sad
# tab stays uninstalled, as for a tab with no window; the pane reports the
# crash through OACPane.renderProcessGoneHandler and loads again.
sad = "chrome/browser/ui/sad_tab_controller.cc"
edit(sad, '''  BrowserView* browser_view = BrowserView::GetBrowserViewForBrowser(browser);
  CHECK(browser_view, base::NotFatalUntil::M162);
''', '''  BrowserView* browser_view = BrowserView::GetBrowserViewForBrowser(browser);
  if (!browser_view && sydora::g_embedder_owns_app) {  // Sydora
    return nullptr;
  }
  CHECK(browser_view, base::NotFatalUntil::M162);
''', "if (!browser_view && sydora::g_embedder_owns_app) {  // Sydora")
edit(sad, '#include "chrome/browser/ui/sad_tab_controller.h"\n',
     '#include "chrome/browser/ui/sad_tab_controller.h"\n' + hooks, hooks)
