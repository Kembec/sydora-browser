#include "sydora/redirect_guard.h"

#include <utility>

#include "base/functional/bind.h"

namespace sydora {

RedirectGuard::RedirectGuard(mojo::PendingReceiver<network::mojom::URLLoader> loader,
                             mojo::PendingRemote<network::mojom::URLLoaderClient> client,
                             BlockedCallback blocked,
                             network::URLLoaderCompletionStatus blocked_status,
                             base::SelfDeletingPassKey pass_key)
    : base::SelfDeleting(pass_key),
      blocked_(std::move(blocked)),
      blocked_status_(std::move(blocked_status)),
      loader_receiver_(this, std::move(loader)),
      client_(std::move(client)) {
  // Unretained: the pipes are members, so no handler runs after |this|.
  client_.set_disconnect_handler(
      base::BindOnce(&RedirectGuard::Finish, base::Unretained(this)));
  loader_receiver_.set_disconnect_with_reason_handler(
      base::BindOnce(&RedirectGuard::OnPageGone, base::Unretained(this)));
}

RedirectGuard::~RedirectGuard() = default;

mojo::PendingReceiver<network::mojom::URLLoader> RedirectGuard::TargetLoaderReceiver() {
  // No handler for this pipe's end: the client's pipe says how it ended.
  return target_loader_.BindNewPipeAndPassReceiver();
}

mojo::PendingRemote<network::mojom::URLLoaderClient> RedirectGuard::TargetClientRemote() {
  mojo::PendingRemote<network::mojom::URLLoaderClient> remote =
      target_client_receiver_.BindNewPipeAndPassRemote();
  target_client_receiver_.set_disconnect_handler(
      base::BindOnce(&RedirectGuard::Finish, base::Unretained(this)));
  return remote;
}

void RedirectGuard::FollowRedirect(
    network::HttpRequestHeadersUpdateParams headers_update_params,
    const std::optional<GURL>& new_url) {
  target_loader_->FollowRedirect(std::move(headers_update_params), new_url);
}

void RedirectGuard::SetPriority(net::RequestPriority priority, int32_t intra_priority_value) {
  target_loader_->SetPriority(priority, intra_priority_value);
}

void RedirectGuard::OnReceiveEarlyHints(network::mojom::EarlyHintsPtr early_hints) {
  client_->OnReceiveEarlyHints(std::move(early_hints));
}

void RedirectGuard::OnReceiveResponse(network::mojom::URLResponseHeadPtr head,
                                      mojo::ScopedDataPipeConsumerHandle body,
                                      std::optional<mojo_base::BigBuffer> cached_metadata) {
  client_->OnReceiveResponse(std::move(head), std::move(body), std::move(cached_metadata));
}

void RedirectGuard::OnReceiveRedirect(const net::RedirectInfo& redirect_info,
                                      network::mojom::URLResponseHeadPtr head) {
  if (blocked_.Run(redirect_info.new_url)) {
    client_->OnComplete(blocked_status_);
    Finish();
    return;
  }
  client_->OnReceiveRedirect(redirect_info, std::move(head));
}

void RedirectGuard::OnUploadProgress(int64_t current_position,
                                     int64_t total_size,
                                     OnUploadProgressCallback callback) {
  client_->OnUploadProgress(current_position, total_size, std::move(callback));
}

void RedirectGuard::OnTransferSizeUpdated(int32_t transfer_size_diff) {
  client_->OnTransferSizeUpdated(transfer_size_diff);
}

void RedirectGuard::OnComplete(const network::URLLoaderCompletionStatus& status) {
  client_->OnComplete(status);
  Finish();
}

void RedirectGuard::OnPageGone(uint32_t custom_reason, const std::string& description) {
  // The network side tells a cancelled request from a restarted one by it.
  target_loader_.ResetWithReason(custom_reason, description);
  Finish();
}

void RedirectGuard::Finish() {
  delete this;
}

}  // namespace sydora
