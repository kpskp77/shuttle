`ifndef SHUTTLE_TYPE_TAG_SVH
`define SHUTTLE_TYPE_TAG_SVH

// ── Type tag registry: one canonical tag per value type ────────────────
// The C++ side resolves a type tag from T through TypeTag<T>; SV has no static
// specialization mechanism, so the same role is a registry keyed by
// $typename(T). A registered type gets one canonical tag: reflected classes
// register themselves in `shuttle_reflect_begin`, native types are in the
// builtin table below, and an enum or hand-written type is registered with
// `shuttle_register_type(T, "Tag"). Repeating the same registration is harmless;
// a different tag for the same type is fatal, so every handle and helper that
// asks for the tag of T gets the same string. An unregistered type resolves to
// `$typename(T)`: enough for SV-internal delivery, while a portable tag to
// match the C++ side needs reflection or `shuttle_register_type`.
class shuttle_type_tag_registry_;
  static local bit    initialized_ = 0;
  static local string tags_[string];

  static function automatic void init_();
    initialized_ = 1;
    // Canonical names match C++ TypeTag / codec width names.
    tags_[$typename(byte)]              = "i8";
    tags_[$typename(byte unsigned)]     = "u8";
    tags_[$typename(shortint)]          = "i16";
    tags_[$typename(shortint unsigned)] = "u16";
    tags_[$typename(int)]               = "i32";
    tags_[$typename(integer)]           = "i32";
    tags_[$typename(int unsigned)]      = "u32";
    tags_[$typename(longint)]           = "i64";
    tags_[$typename(longint unsigned)]  = "u64";
    tags_[$typename(shortreal)]         = "f32";
    tags_[$typename(real)]              = "f64";
    tags_[$typename(bit)]               = "bool";
    tags_[$typename(string)]            = "string";
  endfunction

  static function automatic int register_(string type_token, string tag);
    if (!initialized_) init_();
    if (tag.len() == 0)
      $fatal(1, "shuttle: type tag for %s must not be empty", type_token);
    if (tags_.exists(type_token)) begin
      if (tags_[type_token] == tag) return 1;
      $fatal(1, "shuttle: type tag conflict for %s: '%s' vs '%s'",
             type_token, tags_[type_token], tag);
    end
    tags_[type_token] = tag;
    return 1;
  endfunction

  static function automatic string lookup_(string type_token);
    if (!initialized_) init_();
    if (!tags_.exists(type_token))
      return "";
    return tags_[type_token];
  endfunction
endclass

// Public lookup: shuttle_type_tag #(T)::get() is the SV counterpart of
// type_tag_of<T>() / TypeTag<T>::get() on the C++ side.
class shuttle_type_tag #(type T = int);
  static function automatic string get();
    string tag = shuttle_type_tag_registry_::lookup_($typename(T));
    if (tag.len() == 0)
      return $typename(T);
    return tag;
  endfunction
endclass

// Helper whose static initializer registers T at time 0. A module/package-scope
// declaration of shuttle_type_tag_register_ #(T, TAG) is enough to run it; the
// macro below creates that declaration and names its typedef/variable after T
// (so T must be a simple identifier, not a scoped name).
class shuttle_type_tag_register_ #(type T = int, parameter string TAG = "");
  static local bit registered_ = shuttle_type_tag_registry_::register_($typename(T), TAG);
endclass

`define shuttle_register_type(T, TAG) \
  typedef shuttle_pkg::shuttle_type_tag_register_ #(T, TAG) T``_shuttle_type_tag_reg_t; \
  T``_shuttle_type_tag_reg_t T``_shuttle_type_tag_reg_;

`endif  // SHUTTLE_TYPE_TAG_SVH
