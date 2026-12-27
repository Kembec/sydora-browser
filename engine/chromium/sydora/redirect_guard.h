// Checks the redirects of a request the filter let through
// (request_filter.mm): an allowed address often answers with a redirect to
// a blocked one.
#ifndef SYDORA_REDIRECT_GUARD_H_
#define SYDORA_REDIRECT_GUARD_H_

#include <optional>
#include <string>

#include "base/functional/callback.h"
#include "base/memory/self_deleting.h"
#include "mojo/public/cpp/base/big_buffer.h"
#include "mojo/public/cpp/bindings/pending_receiver.h"
#include "mojo/public/cpp/bindings/pending_remote.h"
#include "mojo/public/cpp/bindings/receiver.h"
#include "mojo/public/cpp/bindings/remote.h"
#include "mojo/public/cpp/system/data_pipe.h"
#include "net/base/request_priority.h"
#include "net/url_request/redirect_info.h"
#include "services/network/public/cpp/http_request_headers_update_params.h"
#include "services/network/public/cpp/url_loader_completion_status.h"
#include "services/network/public/mojom/early_hints.mojom.h"
#include "services/network/public/mojom/url_loader.mojom.h"
#include "services/network/public/mojom/url_response_head.mojom.h"
#include "url/gurl.h"

namespace sydora {

// Sits between the page and the network service for one request and passes
// everything on unchanged (the body goes through its own data pipe, never
// through here), except a redirect to a blocked address, which ends the
// request. Deletes itself when the request ends or either side goes.
class RedirectGuard : public network::mojom::URLLoader,
                      public network::mojom::URLLoaderClient,
                      public base::SelfDeleting {
 public:
  using BlockedCallback = base::RepeatingCallback<bool(const GURL&)>;

  RedirectGuard(mojo::PendingReceiver<network::mojom::URLLoader> loader,
                mojo::PendingRemote<network::mojom::URLLoaderClient> client,
                BlockedCallback blocked,
                network::URLLoaderCompletionStatus blocked_status,
                base::SelfDeletingPassKey pass_key);
  RedirectGuard(const RedirectGuard&) = delete;
  RedirectGuard& operator=(const RedirectGuard&) = delete;

  // The ends for the network side; call each once, right after the guard is
  // made.
  mojo::PendingReceiver<network::mojom::URLLoader> TargetLoaderReceiver();
  mojo::PendingRemote<network::mojom::URLLoaderClient> TargetClientRemote();

  // network::mojom::URLLoader:
  void FollowRedirect(network::HttpRequestHeadersUpdateParams headers_update_params,
                      const std::optional<GURL>& new_url) override;
  void SetPriority(net::RequestPriority priority, int32_t intra_priority_value) override;

  // network::mojom::URLLoaderClient:
  void OnReceiveEarlyHints(network::mojom::EarlyHintsPtr early_hints) override;
  void OnReceiveResponse(network::mojom::URLResponseHeadPtr head,
                         mojo::ScopedDataPipeConsumerHandle body,
                         std::optional<mojo_base::BigBuffer> cached_metadata) override;
  void OnReceiveRedirect(const net::RedirectInfo& redirect_info,
                         network::mojom::URLResponseHeadPtr head) override;
  void OnUploadProgress(int64_t current_position,
                        int64_t total_size,
                        OnUploadProgressCallback callback) override;
  void OnTransferSizeUpdated(int32_t transfer_size_diff) override;
  void OnComplete(const network::URLLoaderCompletionStatus& status) override;

 private:
  ~RedirectGuard() override;

  void OnPageGone(uint32_t custom_reason, const std::string& description);
  void Finish();

  const BlockedCallback blocked_;
  const network::URLLoaderCompletionStatus blocked_status_;
  // The page's side.
  mojo::Receiver<network::mojom::URLLoader> loader_receiver_;
  mojo::Remote<network::mojom::URLLoaderClient> client_;
  // The network's side.
  mojo::Remote<network::mojom::URLLoader> target_loader_;
  mojo::Receiver<network::mojom::URLLoaderClient> target_client_receiver_{this};
};

}  // namespace sydora

#endif  // SYDORA_REDIRECT_GUARD_H_
