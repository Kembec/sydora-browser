// Runs the app's cosmetic filter (SydoraCosmeticFilter.h) in the pages
// Sydora shows: one CosmeticObserver per WebContents, normal and private
// alike. When a frame's document commits, the filter's script hides the
// known leftovers of blocked ads; later the report script says which
// elements appeared, and the filter answers with what else to hide.
//
// Chromium has no way for an isolated world to call the browser, so the
// report script is asked: while the page loads, after the user did
// something in it, and with growing pauses while it keeps changing. A page
// that is hidden or stopped changing is not asked, so it wakes nothing up.

#include <algorithm>
#include <atomic>
#include <memory>
#include <optional>
#include <string>
#include <utility>

#include "base/functional/bind.h"
#include "base/json/json_writer.h"
#include "base/memory/weak_ptr.h"
#include "base/strings/utf_string_conversions.h"
#include "base/task/task_traits.h"
#include "base/task/thread_pool.h"
#include "base/time/time.h"
#include "base/timer/timer.h"
#include "base/values.h"
#include "chrome/common/chrome_isolated_world_ids.h"
#include "content/public/browser/browser_context.h"
#include "content/public/browser/navigation_handle.h"
#include "content/public/browser/render_frame_host.h"
#include "content/public/browser/visibility.h"
#include "content/public/browser/weak_document_ptr.h"
#include "content/public/browser/web_contents.h"
#include "content/public/browser/web_contents_observer.h"
#include "content/public/browser/web_contents_user_data.h"
#include "sydora/include/SydoraCosmeticFilter.h"
#include "sydora/internal.h"
#include "url/gurl.h"
#include "url/origin.h"

namespace sydora {
namespace {

std::atomic<const SydoraCosmeticFilter*> g_filter{nullptr};

constexpr base::TimeDelta kFirstPause = base::Milliseconds(250);
constexpr base::TimeDelta kLongestPause = base::Seconds(4);
// A frame reporting more than this at once is not a page worth serving.
constexpr size_t kMaxReportBytes = 512 * 1024;

// What the filter is told about a document.
struct Document {
  std::string url;
  std::string top_frame_origin;
  bool off_the_record = false;
};

// Nothing for documents that aren't web content (Chrome's pages, extensions,
// error pages, sandboxed frames without an address).
std::optional<Document> DescribeDocument(content::RenderFrameHost* frame) {
  if (frame->IsErrorDocument()) {
    return std::nullopt;
  }
  const url::Origin& top =
      frame->GetOutermostMainFrame()->GetLastCommittedOrigin();
  if (top.scheme() != "http" && top.scheme() != "https") {
    return std::nullopt;
  }
  Document document;
  document.top_frame_origin = top.Serialize();
  document.off_the_record = frame->GetBrowserContext()->IsOffTheRecord();
  const GURL& url = frame->GetLastCommittedURL();
  if (url.SchemeIsHTTPOrHTTPS()) {
    document.url = url.spec();
    return document;
  }
  const url::Origin& origin = frame->GetLastCommittedOrigin();
  if (origin.scheme() != "http" && origin.scheme() != "https") {
    return std::nullopt;
  }
  document.url = origin.GetURL().spec();
  return document;
}

SydoraDocument ToC(const Document& document) {
  SydoraDocument c = {};
  c.struct_size = sizeof(c);
  c.url = document.url.c_str();
  c.top_frame_origin = document.top_frame_origin.c_str();
  c.off_the_record = document.off_the_record ? 1 : 0;
  return c;
}

void TakeScript(void* context, const char* script, size_t length) {
  static_cast<std::string*>(context)->assign(script, length);
}

std::string AnswerReport(const Document& document, const std::string& report) {
  std::string script;
  const SydoraCosmeticFilter* filter = g_filter.load(std::memory_order_acquire);
  if (filter) {
    SydoraDocument c = ToC(document);
    filter->report(&c, report.c_str(), &TakeScript, &script);
  }
  return script;
}

void RunScript(content::RenderFrameHost* frame,
               const std::string& script,
               content::RenderFrameHost::JavaScriptResultCallback callback =
                   content::RenderFrameHost::JavaScriptResultCallback()) {
  frame->ExecuteJavaScriptInIsolatedWorld(base::UTF8ToUTF16(script),
                                          std::move(callback),
                                          ISOLATED_WORLD_ID_CHROME_INTERNAL);
}

void RunAnswer(content::WeakDocumentPtr document, std::string script) {
  content::RenderFrameHost* frame = document.AsRenderFrameHostIfValid();
  if (frame && frame->IsRenderFrameLive() && !script.empty()) {
    RunScript(frame, script);
  }
}

class CosmeticObserver
    : public content::WebContentsObserver,
      public content::WebContentsUserData<CosmeticObserver> {
 public:
  ~CosmeticObserver() override = default;

  // content::WebContentsObserver:
  void DidFinishNavigation(content::NavigationHandle* handle) override {
    if (handle->HasCommitted() && !handle->IsSameDocument()) {
      StartDocument(handle->GetRenderFrameHost());
    }
  }
  void DOMContentLoaded(content::RenderFrameHost*) override { AskSoon(); }
  void DidStopLoading() override { AskSoon(); }
  void DidGetUserInteraction(const blink::WebInputEvent&) override { AskSoon(); }
  void OnVisibilityChanged(content::Visibility) override { AskSoon(); }
  void WebContentsDestroyed() override { timer_.Stop(); }

 private:
  friend content::WebContentsUserData<CosmeticObserver>;

  explicit CosmeticObserver(content::WebContents* contents)
      : content::WebContentsObserver(contents),
        content::WebContentsUserData<CosmeticObserver>(*contents) {}

  void StartDocument(content::RenderFrameHost* frame) {
    const SydoraCosmeticFilter* filter = g_filter.load(std::memory_order_acquire);
    if (!filter || !frame || !frame->IsRenderFrameLive()) {
      return;
    }
    std::optional<Document> document = DescribeDocument(frame);
    if (!document) {
      return;
    }
    std::string script;
    SydoraDocument c = ToC(*document);
    filter->document_script(&c, &TakeScript, &script);
    if (!script.empty()) {
      RunScript(frame, script);
      AskSoon();
    }
  }

  bool Shown() {
    return web_contents() &&
           web_contents()->GetVisibility() == content::Visibility::VISIBLE;
  }

  // The page may have new elements: ask within kFirstPause.
  void AskSoon() {
    pause_ = kFirstPause;
    if (!g_filter.load(std::memory_order_acquire) || !Shown() ||
        (timer_.IsRunning() && timer_.GetCurrentDelay() <= kFirstPause)) {
      return;
    }
    Schedule();
  }

  // Unretained: |timer_| is a member and stops with it.
  void Schedule() {
    timer_.Start(FROM_HERE, pause_,
                 base::BindOnce(&CosmeticObserver::Ask, base::Unretained(this)));
  }

  void Ask() {
    const SydoraCosmeticFilter* filter = g_filter.load(std::memory_order_acquire);
    if (!filter || !Shown()) {
      return;
    }
    const std::string script(filter->report_script);
    web_contents()->GetPrimaryMainFrame()->ForEachRenderFrameHost(
        [&](content::RenderFrameHost* frame) {
          if (frame->IsRenderFrameLive() && frame->IsActive() &&
              DescribeDocument(frame)) {
            RunScript(frame, script,
                      base::BindOnce(&CosmeticObserver::OnReport,
                                     weak_factory_.GetWeakPtr(),
                                     frame->GetWeakDocumentPtr()));
          }
        });
    // Until something is reported, the next pause is twice as long, and
    // after the longest one the page has to give a reason first.
    if (pause_ < kLongestPause) {
      pause_ = std::min(pause_ * 2, kLongestPause);
      Schedule();
    }
  }

  void OnReport(content::WeakDocumentPtr weak_document, base::Value report) {
    content::RenderFrameHost* frame = weak_document.AsRenderFrameHostIfValid();
    if (!frame || !report.is_dict()) {
      return;  // null: nothing new
    }
    std::optional<Document> document = DescribeDocument(frame);
    std::optional<std::string> json = base::WriteJson(report);
    if (!document || !json || json->size() > kMaxReportBytes) {
      return;
    }
    base::ThreadPool::PostTaskAndReplyWithResult(
        FROM_HERE,
        {base::TaskPriority::USER_VISIBLE,
         base::TaskShutdownBehavior::SKIP_ON_SHUTDOWN},
        base::BindOnce(&AnswerReport, *std::move(document), *std::move(json)),
        base::BindOnce(&RunAnswer, std::move(weak_document)));
    AskSoon();
  }

  base::TimeDelta pause_ = kFirstPause;
  base::OneShotTimer timer_;
  base::WeakPtrFactory<CosmeticObserver> weak_factory_{this};

  WEB_CONTENTS_USER_DATA_KEY_DECL();
};

WEB_CONTENTS_USER_DATA_KEY_IMPL(CosmeticObserver);

}  // namespace

void SetCosmeticFilter(const SydoraCosmeticFilter* filter) {
  const bool usable = filter && filter->struct_size >= sizeof(SydoraCosmeticFilter) &&
                      filter->document_script && filter->report_script && filter->report;
  g_filter.store(usable ? filter : nullptr, std::memory_order_release);
}

void ObserveForCosmeticFilter(content::WebContents* contents) {
  CosmeticObserver::CreateForWebContents(contents);
}

}  // namespace sydora
