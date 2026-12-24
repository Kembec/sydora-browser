// Sydora's request filter in the engine (SydoraRequestFilter.h): a
// URLLoaderFactory proxy appended to the factories Chrome makes for pages,
// frames and workers (ChromeContentBrowserClient::WillCreateURLLoaderFactory,
// g_url_loader_factory_hook), in every profile, private windows included.
// For each request it asks the filter the app registered with
// +[OACEngine setRequestFilter:]; a blocked request fails with
// net::ERR_BLOCKED_BY_CLIENT before it reaches the network service, and an
// allowed one goes on unchanged, its redirects checked by a RedirectGuard.
// Nothing is decrypted or rewritten. A blocked image or frame also gives up
// its place in the page (should_collapse_initiator).
//
// WebSockets don't come through a URLLoaderFactory: g_web_socket_hook asks
// the filter when a page opens one.
//
// The proxies live on one background thread (a thread, not just a sequence:
// SelfDeletingURLLoaderFactory checks it is used on one thread), never the
// UI thread; the filter runs there (thread-safe, non-blocking by contract).
//
// Not covered (sydora/docs/PRIVACY-ENGINE.md, "Engine integration"):
// WebSockets of shared and service workers, which Chrome opens without
// saying for which page.

#include <atomic>
#include <string>
#include <utility>

#include "base/functional/bind.h"
#include "base/memory/self_deleting.h"
#include "base/no_destructor.h"
#include "base/task/single_thread_task_runner.h"
#include "base/task/single_thread_task_runner_thread_mode.h"
#include "base/task/thread_pool.h"
#include "chrome/browser/sydora_engine_hooks.h"
#include "content/public/browser/browser_context.h"
#include "content/public/browser/render_frame_host.h"
#include "mojo/public/cpp/bindings/pending_receiver.h"
#include "mojo/public/cpp/bindings/pending_remote.h"
#include "mojo/public/cpp/bindings/remote.h"
#include "net/base/isolation_info.h"
#include "net/base/net_errors.h"
#include "services/network/public/cpp/resource_request.h"
#include "services/network/public/cpp/self_deleting_url_loader_factory.h"
#include "services/network/public/cpp/url_loader_completion_status.h"
#include "services/network/public/cpp/url_loader_factory_builder.h"
#include "services/network/public/mojom/fetch_api.mojom-shared.h"
#include "services/network/public/mojom/url_loader.mojom.h"
#include "services/network/public/mojom/url_loader_factory.mojom.h"
#include "services/network/public/mojom/websocket.mojom.h"
#include "sydora/include/SydoraRequestFilter.h"
#include "sydora/internal.h"
#include "sydora/redirect_guard.h"
#include "url/gurl.h"
#include "url/origin.h"
#include "url/url_constants.h"

namespace sydora {
namespace {

using Destination = network::mojom::RequestDestination;
using FactoryType = content::ContentBrowserClient::URLLoaderFactoryType;

std::atomic<SydoraRequestFilter> g_filter{nullptr};

scoped_refptr<base::SingleThreadTaskRunner> FilterThread() {
  static base::NoDestructor<scoped_refptr<base::SingleThreadTaskRunner>> runner(
      base::ThreadPool::CreateSingleThreadTaskRunner(
          {base::TaskPriority::USER_BLOCKING,
           base::TaskShutdownBehavior::SKIP_ON_SHUTDOWN},
          base::SingleThreadTaskRunnerThreadMode::SHARED));
  return *runner;
}

int32_t ToSydora(const network::ResourceRequest& request) {
  switch (request.destination) {
    case Destination::kDocument:
      return kSydoraDestinationDocument;
    case Destination::kFrame:
    case Destination::kIframe:
    case Destination::kFencedframe:
      return kSydoraDestinationSubdocument;
    case Destination::kScript:
    case Destination::kWorker:
    case Destination::kSharedWorker:
    case Destination::kServiceWorker:
    case Destination::kAudioWorklet:
    case Destination::kPaintWorklet:
      return kSydoraDestinationScript;
    case Destination::kStyle:
    case Destination::kXslt:
      return kSydoraDestinationStylesheet;
    case Destination::kImage:
      return kSydoraDestinationImage;
    case Destination::kFont:
      return kSydoraDestinationFont;
    case Destination::kAudio:
    case Destination::kVideo:
    case Destination::kTrack:
      return kSydoraDestinationMedia;
    case Destination::kReport:
      return kSydoraDestinationPing;
    case Destination::kEmpty:
    case Destination::kJson:
    case Destination::kText:
      // fetch() and XHR; sendBeacon and <a ping> are keepalive requests.
      return request.keepalive ? kSydoraDestinationPing
                               : kSydoraDestinationXhr;
    default:
      return kSydoraDestinationOther;
  }
}

bool Filterable(const GURL& url) {
  return url.SchemeIsHTTPOrHTTPS() || url.SchemeIsWSOrWSS();
}

// Requests of Chrome's own pages, DevTools and extensions are never
// filtered: only web content and what it loads.
bool WebInitiator(const url::Origin& origin) {
  return origin.opaque() || origin.scheme() == url::kHttpScheme ||
         origin.scheme() == url::kHttpsScheme;
}

bool Blocks(const GURL& url,
            int32_t destination,
            const std::string& top_frame_origin,
            const std::string& initiator,
            bool off_the_record) {
  SydoraRequestFilter filter = g_filter.load(std::memory_order_acquire);
  if (!filter || !Filterable(url)) {
    return false;
  }
  SydoraFilterRequest query = {};
  query.struct_size = sizeof(query);
  query.destination = destination;
  query.url = url.possibly_invalid_spec().c_str();
  query.top_frame_origin = top_frame_origin.c_str();
  query.initiator_origin = initiator.c_str();
  query.off_the_record = off_the_record ? 1 : 0;
  return filter(&query) == kSydoraFilterBlock;
}

std::string SerializeOrEmpty(const url::Origin& origin) {
  return origin.opaque() ? std::string() : origin.Serialize();
}

network::URLLoaderCompletionStatus BlockedStatus(int32_t destination) {
  network::URLLoaderCompletionStatus status(net::ERR_BLOCKED_BY_CLIENT);
  status.should_collapse_initiator =
      destination == kSydoraDestinationImage ||
      destination == kSydoraDestinationSubdocument;
  return status;
}

class RequestFilterFactory : public network::SelfDeletingURLLoaderFactory {
 public:
  RequestFilterFactory(
      mojo::PendingReceiver<network::mojom::URLLoaderFactory> receiver,
      mojo::PendingRemote<network::mojom::URLLoaderFactory> target,
      std::string top_frame_origin,
      bool off_the_record,
      base::SelfDeletingPassKey pass_key)
      : network::SelfDeletingURLLoaderFactory(std::move(receiver), pass_key),
        top_frame_origin_(std::move(top_frame_origin)),
        off_the_record_(off_the_record) {
    target_.Bind(std::move(target));
    target_.set_disconnect_handler(
        base::BindOnce(&RequestFilterFactory::DisconnectReceiversAndDestroy,
                       base::Unretained(this)));
  }

  void CreateLoaderAndStart(
      mojo::PendingReceiver<network::mojom::URLLoader> loader,
      int32_t request_id,
      uint32_t options,
      const network::ResourceRequest& request,
      mojo::PendingRemote<network::mojom::URLLoaderClient> client,
      const net::MutableNetworkTrafficAnnotationTag& traffic_annotation)
      override {
    if (!Filterable(request.url)) {
      target_->CreateLoaderAndStart(std::move(loader), request_id, options,
                                    request, std::move(client),
                                    traffic_annotation);
      return;
    }
    const int32_t destination = ToSydora(request);
    std::string initiator = request.request_initiator
                                ? SerializeOrEmpty(*request.request_initiator)
                                : std::string();
    if (Blocks(request.url, destination, top_frame_origin_, initiator,
               off_the_record_)) {
      mojo::Remote<network::mojom::URLLoaderClient>(std::move(client))
          ->OnComplete(BlockedStatus(destination));
      return;
    }
    RedirectGuard* guard = base::MakeSelfDeleting<RedirectGuard>(
        std::move(loader), std::move(client),
        base::BindRepeating(
            [](int32_t destination, const std::string& top_frame_origin,
               const std::string& initiator, bool off_the_record,
               const GURL& url) {
              return Blocks(url, destination, top_frame_origin, initiator,
                            off_the_record);
            },
            destination, top_frame_origin_, std::move(initiator),
            off_the_record_),
        BlockedStatus(destination));
    target_->CreateLoaderAndStart(guard->TargetLoaderReceiver(), request_id,
                                  options, request, guard->TargetClientRemote(),
                                  traffic_annotation);
  }

 private:
  ~RequestFilterFactory() override = default;

  mojo::Remote<network::mojom::URLLoaderFactory> target_;
  const std::string top_frame_origin_;
  const bool off_the_record_;
};

void MaybeFilter(content::BrowserContext* context,
                 content::RenderFrameHost* frame,
                 FactoryType type,
                 const url::Origin& request_initiator,
                 const net::IsolationInfo& isolation_info,
                 network::URLLoaderFactoryBuilder& builder) {
  if (!g_filter.load(std::memory_order_acquire) || !context) {
    return;
  }
  switch (type) {
    case FactoryType::kNavigation:
      // A page the user opens is never blocked; only frames inside one.
      if (!frame || !frame->GetParentOrOuterDocument()) {
        return;
      }
      break;
    case FactoryType::kDocumentSubResource:
    case FactoryType::kWorkerMainResource:
    case FactoryType::kWorkerSubResource:
    case FactoryType::kServiceWorkerSubResource:
    case FactoryType::kServiceWorkerScript:
      break;
    default:  // downloads, prefetch, Chrome's own fetches
      return;
  }
  // Navigations always come with an opaque initiator: the page around the
  // frame decides (an iframe in an extension's or Chrome's page is theirs).
  if (!WebInitiator(request_initiator) ||
      (frame &&
       !WebInitiator(frame->GetOutermostMainFrame()->GetLastCommittedOrigin()))) {
    return;
  }
  std::string top;
  if (const auto& origin = isolation_info.top_frame_origin();
      origin && !origin->opaque()) {
    top = origin->Serialize();
  } else if (frame && !frame->GetOutermostMainFrame()
                           ->GetLastCommittedOrigin()
                           .opaque()) {
    top = frame->GetOutermostMainFrame()->GetLastCommittedOrigin().Serialize();
  }
  auto [receiver, remote] = builder.Append();
  FilterThread()->PostTask(
      FROM_HERE,
      base::BindOnce(
          [](mojo::PendingReceiver<network::mojom::URLLoaderFactory> receiver,
             mojo::PendingRemote<network::mojom::URLLoaderFactory> remote,
             std::string top, bool off_the_record) {
            base::MakeSelfDeleting<RequestFilterFactory>(
                std::move(receiver), std::move(remote), std::move(top),
                off_the_record);
          },
          std::move(receiver), std::move(remote), std::move(top),
          context->IsOffTheRecord()));
}

// A page or dedicated worker opens a WebSocket: true when it is blocked, and
// then the page has been told. On the UI thread, like every WebSocket.
bool BlockWebSocket(
    content::RenderFrameHost* frame,
    const GURL& url,
    mojo::PendingRemote<network::mojom::WebSocketHandshakeClient>& client) {
  const url::Origin& top =
      frame->GetOutermostMainFrame()->GetLastCommittedOrigin();
  if (!WebInitiator(top) || !WebInitiator(frame->GetLastCommittedOrigin()) ||
      !Blocks(url, kSydoraDestinationWebSocket, SerializeOrEmpty(top),
              SerializeOrEmpty(frame->GetLastCommittedOrigin()),
              frame->GetBrowserContext()->IsOffTheRecord())) {
    return false;
  }
  mojo::Remote<network::mojom::WebSocketHandshakeClient>(std::move(client))
      ->OnFailure("", net::ERR_BLOCKED_BY_CLIENT, /*response_code=*/-1);
  return true;
}

}  // namespace

void SetRequestFilter(SydoraRequestFilter filter) {
  g_filter.store(filter, std::memory_order_release);
}

void InstallRequestFilterHook() {
  g_url_loader_factory_hook = &MaybeFilter;
  g_web_socket_hook = &BlockWebSocket;
}

}  // namespace sydora
