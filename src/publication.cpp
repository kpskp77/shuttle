// ABI entry points and handle methods of Publication.
//
// Ownership rule: this TU implements the "publish-side" symbols declared in
// include/shuttle/publication.hpp and abi.hpp — pub_now / pub_serial /
// pub_ordered / pub_unordered produce Publications and topic_* are the same batch of
// publish preliminaries, so they live together with Publication's member
// methods. The subscribe-side sub_typed / sub_raw live with Subscription in
// subscription.cpp (they must see Subscription::Impl, which is defined only
// in that TU).
//
// State is defined in broker/model.hpp; the private Impl is in
// detail/publication.hpp.

#include "detail/publication.hpp"

#include <cstddef>
#include <cstdint>
#include <exception>
#include <memory>
#include <shuttle/detail/abi.hpp>
#include <shuttle/detail/trace.hpp>
#include <shuttle/exception.hpp>
#include <shuttle/publication.hpp>
#include <shuttle/trigger.hpp>
#include <stdexcept>
#include <string>
#include <string_view>
#include <utility>
#include <vector>
#include <weave/time.hpp>

#include "broker/broker.hpp"

namespace shuttle::detail {

void topic_declare(const std::string& topic, const TypeOps* ops) {
  Broker::check_topic_name(topic);
  Broker& b = Broker::get();
  Topic& t = b.topic_for(topic);
  if (!t.binding) {
    t.binding = Binding{ops->tag, ops};
    return;
  }
  // A raw binding formed by an earlier SV publication may be upgraded to a
  // typed binding when the tag matches.
  if (t.binding->tag == ops->tag && t.binding->ops == &raw_ops) {
    t.binding->ops = ops;
    return;
  }
  if (t.binding->tag != ops->tag)
    throw TypeMismatchError(std::string("shuttle: topic ") + topic + " is already bound to type " +
                            t.binding->tag + ", conflicting with " + ops->tag);
  // Re-declaration with the same tag is allowed: type_ops<T> instances from
  // different DSOs have different addresses but identical semantics.
}

Publication pub_now(const std::string& topic, std::shared_ptr<const void> msg, const TypeOps* ops,
                    NowPolicy policy, std::uint32_t corr_id) {
  Broker& b = Broker::get();
  b.now_preflight(topic, ops->tag, policy);
  auto env = b.make_envelope(topic, std::move(msg), ops, corr_id);
  trace_pub()->trace("publish_now '{}' type={} seq={} corr={}", topic, env->meta.type_tag,
                     env->meta.topic_seq, corr_id);
  return detail_pub_access::make(dispatch_now(b, std::move(env), policy));
}

Publication pub_serial(const std::string& topic, std::shared_ptr<const void> msg,
                       const TypeOps* ops, Trigger trig, std::uint32_t corr_id) {
  Broker& b = Broker::get();
  auto env = b.make_envelope(topic, std::move(msg), ops, corr_id);
  trace_pub()->trace("publish_serial '{}' type={} seq={} corr={}", topic, env->meta.type_tag,
                     env->meta.topic_seq, corr_id);
  auto targets = b.match_subs(topic, env->meta.type_tag);
  return detail_pub_access::make(
      b.start_serial(topic, std::move(env), std::move(trig), std::move(targets)));
}

Publication pub_ordered(const std::string& topic, std::shared_ptr<const void> msg,
                        const TypeOps* ops, Trigger trig, std::uint32_t corr_id) {
  Broker& b = Broker::get();
  auto env = b.make_envelope(topic, std::move(msg), ops, corr_id);
  trace_pub()->trace("publish_ordered '{}' type={} seq={} corr={}", topic, env->meta.type_tag,
                     env->meta.topic_seq, corr_id);
  auto targets = b.match_subs(topic, env->meta.type_tag);
  return detail_pub_access::make(
      b.start_ordered(topic, std::move(env), std::move(trig), std::move(targets)));
}

Publication pub_unordered(const std::string& topic, std::shared_ptr<const void> msg,
                          const TypeOps* ops, Trigger trig, std::uint32_t corr_id) {
  Broker& b = Broker::get();
  auto env = b.make_envelope(topic, std::move(msg), ops, corr_id);
  trace_pub()->trace("publish_unordered '{}' type={} seq={} corr={}", topic, env->meta.type_tag,
                     env->meta.topic_seq, corr_id);
  auto targets = b.match_subs(topic, env->meta.type_tag);
  return detail_pub_access::make(
      b.start_unordered(topic, std::move(env), std::move(trig), std::move(targets)));
}

void topic_set_retained(const std::string& topic, bool on) {
  Broker::check_topic_name(topic);
  Topic& t = Broker::get().topic_for(topic);
  t.retained_on = on;
  if (!on) t.retained_env.reset();
  trace_pub()->debug("retained {} for topic '{}'", on ? "enabled" : "cleared", topic);
}

bool topic_retained(const std::string& topic) {
  const Broker& b = Broker::get();
  const auto it = b.topics.find(topic);
  return it != b.topics.end() && it->second.retained_on;
}

}  // namespace shuttle::detail

namespace shuttle {

bool Publication::done() const {
  return valid() && impl_->pub->done_flag;
}

void Publication::wait() {
  if (!valid()) throw std::logic_error("shuttle: empty Publication handle");
  // A frame queued behind a chain held by the waiting task can never start;
  // waiting would hang instead of failing (see detail::check_self_blocked).
  detail::check_self_blocked(impl_->pub);
  detail::trace_pub()->trace("pub {} on '{}': waiting for completion", impl_->pub->id,
                             impl_->pub->topic_view);
  impl_->pub->done_ev.wait();
}

bool Publication::wait(weave::duration timeout) {
  if (!valid()) throw std::logic_error("shuttle: empty Publication handle");
  return detail::wait_pub_timed(impl_->pub, timeout);
}

void Publication::result() {
  if (!valid()) throw std::logic_error("shuttle: empty Publication handle");
  wait();
  if (!impl_->pub->failures.empty()) std::rethrow_exception(impl_->pub->failures.front().error);
}

std::size_t Publication::subscriber_count() const {
  return valid() ? impl_->pub->target_count : 0;
}

std::size_t Publication::finished() const {
  return valid() ? impl_->pub->finished : 0;
}
std::size_t Publication::skipped() const {
  return valid() ? impl_->pub->skipped : 0;
}
std::size_t Publication::deferred() const {
  return valid() ? impl_->pub->deferred : 0;
}
std::size_t Publication::retired() const {
  return valid() ? impl_->pub->retired : 0;
}
std::size_t Publication::revoked() const {
  return valid() ? impl_->pub->revoked : 0;
}

bool Publication::revoke() {
  if (!valid()) return false;
  return detail::Broker::get().revoke_pub(impl_->pub);
}

bool Publication::revoke_requested() const {
  return valid() && impl_->pub->revoke_requested;
}

std::vector<Publication::Failure> Publication::failures() const {
  if (!valid()) return {};
  return impl_->pub->failures;
}

std::size_t revoke_topic(std::string_view pattern) {
  return detail::Broker::get().revoke_matching(pattern, /*all=*/false);
}

std::size_t revoke_all() {
  return detail::Broker::get().revoke_matching({}, /*all=*/true);
}

std::size_t wait_topic(std::string_view pattern) {
  return detail::Broker::get().wait_matching(pattern, /*all=*/false);
}

std::size_t wait_all() {
  return detail::Broker::get().wait_matching({}, /*all=*/true);
}

bool wait_topic(std::string_view pattern, weave::duration timeout) {
  return detail::Broker::get().wait_matching(pattern, /*all=*/false, timeout);
}

bool wait_all(weave::duration timeout) {
  return detail::Broker::get().wait_matching({}, /*all=*/true, timeout);
}

void quiesce_topic(std::string_view pattern) {
  detail::Broker::get().quiesce_matching(pattern, /*all=*/false);
}

void quiesce_all() {
  detail::Broker::get().quiesce_matching({}, /*all=*/true);
}

bool quiesce_topic(std::string_view pattern, weave::duration timeout) {
  return detail::Broker::get().quiesce_matching(pattern, /*all=*/false, timeout);
}

bool quiesce_all(weave::duration timeout) {
  return detail::Broker::get().quiesce_matching({}, /*all=*/true, timeout);
}

}  // namespace shuttle
