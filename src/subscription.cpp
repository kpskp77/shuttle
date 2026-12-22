// Subscription handle and detail::sub_typed/sub_raw.
// The handle Impl is defined only in this TU; the last destructor and the
// explicit unsubscribe both go through Broker::remove_sub.

#include <cstdint>
#include <memory>
#include <shuttle/detail/abi.hpp>
#include <shuttle/subscription.hpp>
#include <string>
#include <utility>

#include "broker/broker.hpp"

namespace shuttle {

using detail::Broker;
using detail::SubKind;
using detail::Subscriber;

struct Subscription::Impl {
  ~Impl() {
    if (active) Broker::get().remove_sub(sub);
  }

  std::shared_ptr<Subscriber> sub;
  bool active = true;
};

namespace detail {

namespace {

// Subscription callbacks and cleanup hooks cross into the broker as envelope
// callbacks; these adapters supply the payload view the public entry promised.
EnvelopeCallback typed_message(ErasedCallback cb) {
  if (!cb) return {};
  return [fn = std::move(cb)](const Envelope& env) {
    // A pure byte-stream frame must never be reinterpreted as T*.
    if (env.ops == &raw_ops)
      throw PublishError("shuttle: frame of topic " + std::string(env.meta.topic_name) +
                         " was not materialized as a C++ object (type unbound)");
    fn(env.payload.get(), env.meta);
  };
}

EnvelopeCallback bytes_message(ByteCallback cb) {
  if (!cb) return {};
  return [fn = std::move(cb)](const Envelope& env) { fn(envelope_bytes(env), env.meta); };
}

EnvelopeCallback typed_cleanup(ErasedCallback cleanup) {
  if (!cleanup) return {};
  return [fn = std::move(cleanup)](const Envelope& env) { fn(env.payload.get(), env.meta); };
}

EnvelopeCallback bytes_cleanup(ByteCallback cleanup) {
  if (!cleanup) return {};
  return [fn = std::move(cleanup)](const Envelope& env) { fn(envelope_bytes(env), env.meta); };
}

}  // namespace

Subscription sub_typed(std::string pattern, const TypeOps* ops, ErasedCallback cb, Capability cap,
                       ErasedCallback on_cleanup) {
  Broker& b = Broker::get();
  // A typed subscription to a concrete topic also declares the type; wildcard
  // binding is deferred until a byte frame is published.
  if (ops && !Broker::has_wildcard(pattern)) topic_declare(pattern, ops);
  const auto sub =
      b.register_sub(std::move(pattern), SubKind::typed, cap, ops ? ops->tag : "", ops,
                     typed_message(std::move(cb)), 0, typed_cleanup(std::move(on_cleanup)));
  auto impl = std::make_shared<Subscription::Impl>();
  impl->sub = sub;
  return Subscription(std::move(impl));
}

Subscription sub_raw(std::string pattern, ByteCallback cb, Capability cap,
                     ByteCallback on_cleanup) {
  Broker& b = Broker::get();
  const auto sub =
      b.register_sub(std::move(pattern), SubKind::bytes, cap, "", nullptr,
                     bytes_message(std::move(cb)), 0, bytes_cleanup(std::move(on_cleanup)));
  auto impl = std::make_shared<Subscription::Impl>();
  impl->sub = sub;
  return Subscription(std::move(impl));
}

}  // namespace detail

Subscription::~Subscription() = default;

void Subscription::unsubscribe() {
  if (impl_ && impl_->active) {
    impl_->active = false;
    Broker::get().remove_sub(impl_->sub);
  }
}

const std::string& Subscription::topic() const {
  return impl_->sub->pattern;
}
std::uint64_t Subscription::received() const {
  return impl_->sub->received;
}
std::uint64_t Subscription::revoked() const {
  return impl_->sub->revoked;
}
std::uint64_t Subscription::dropped() const {
  return impl_->sub->dropped();
}

}  // namespace shuttle
