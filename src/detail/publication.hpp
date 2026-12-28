#pragma once

// Private access to Publication's state (not installed).
//
// publication.hpp holds the shared_ptr<detail::PubState> directly; the broker
// API and the shared external facade need to wrap a PubState into a handle or
// look up the state behind a handle, so this friend accessor grants both without
// exposing the full Broker implementation.

#include <memory>
#include <shuttle/publication.hpp>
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

}  // namespace shuttle::detail
