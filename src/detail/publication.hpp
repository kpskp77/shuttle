#pragma once

// Private access to Publication's state (not installed).
//
// publication.hpp holds the shared_ptr<detail::PubState> directly; the broker
// API and the shared external facade need to wrap a PubState into a handle or
// look up the state behind a handle, so this friend accessor grants both without
// exposing the full Broker implementation.

#include <memory>
#include <shuttle/publication.hpp>
#include <shuttle/trigger.hpp>
#include <utility>

#include "broker/model.hpp"

namespace shuttle::detail {

// The friend declared in publication.hpp: unified construction / state lookup.
struct PublicationAccess {
  static Publication make(std::shared_ptr<PubState> pub) { return Publication(std::move(pub)); }

  static std::shared_ptr<PubState> state(const Publication& publication) {
    return publication.pub_;
  }
};

// Complete one publication once its envelope exists: snapshot the target set
// (name ∩ type) and start the requested delivery flavor. Shared by the typed
// entry points in publication.cpp and the external byte-frame entries in
// src/xlang/broker_facade.cpp so target selection and start dispatch live in
// exactly one place.
Publication start_envelope_now(std::shared_ptr<const Envelope> env, NowPolicy policy);
Publication start_envelope_serial(std::shared_ptr<const Envelope> env, Trigger trig);
Publication start_envelope_ordered(std::shared_ptr<const Envelope> env, Trigger trig);
Publication start_envelope_unordered(std::shared_ptr<const Envelope> env, Trigger trig);

}  // namespace shuttle::detail
