// Sydora's permission prompts (engine/chromium in the Sydora repository,
// docs/chromium-engine.md). Chrome anchors its prompts to its window's
// location bar; Sydora's pages are shown in Sydora's windows, so the
// prompt is Sydora's. //sydora sets the hook; Chrome never does.
#ifndef CHROME_BROWSER_SYDORA_PERMISSION_HOOK_H_
#define CHROME_BROWSER_SYDORA_PERMISSION_HOOK_H_

#include <memory>

#include "components/permissions/permission_prompt.h"

namespace content {
class WebContents;
}

namespace sydora {

// Returns Sydora's prompt for a page Sydora shows, nullptr for any other
// page (which keeps Chrome's).
using PermissionPromptHook = std::unique_ptr<permissions::PermissionPrompt> (*)(
    content::WebContents* web_contents,
    permissions::PermissionPrompt::Delegate* delegate);
inline PermissionPromptHook g_permission_prompt_hook = nullptr;

}  // namespace sydora

#endif  // CHROME_BROWSER_SYDORA_PERMISSION_HOOK_H_
