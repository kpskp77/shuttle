set_project("shuttle")
set_version("0.1.0")

add_rules("mode.debug", "mode.release")
set_languages("c++17")

option("backend", function()
  set_showmenu(true)
  set_default("svdpi")
  set_values("svdpi", "systemc")
  set_description("weave simulation backend")
end)

option("xlang", function()
  set_showmenu(true)
  set_default("auto")
  set_description("external language interfaces: auto, none, or a comma-separated list (sv)")
end)

-- Resolve which external language interfaces are compiled into shuttle. The
-- systemc backend has no simulator, so it never compiles an external interface;
-- with the svdpi backend, `auto` enables the SV interface.
local function xlang_languages()
  if (get_config("backend") or "svdpi") == "systemc" then return {} end
  local value = get_config("xlang") or "auto"
  if value == "auto" then return { sv = true } end
  if value == "none" or value == "" then return {} end
  local enabled = {}
  for name in tostring(value):gmatch("[^,]+") do
    name = name:match("^%s*(.-)%s*$")
    if name ~= "" then enabled[name] = true end
  end
  return enabled
end

local xlang = xlang_languages()

local function xlang_enabled(name)
  return xlang[name] == true
end

-- Add dependencies: weave selects the simulation backend; svdpi is required only
-- when the SV interface is enabled.
add_requires("weave", { configs = { shared = true, backend = get_config("backend") } })
add_requires("simlog", { configs = { shared = true, backend = get_config("backend") } })
if xlang_enabled("sv") then add_requires("svdpi") end

-- ── Library ──────────────────────────────────────────────────────────────────────────────
target("shuttle", function()
  set_kind("shared")
  set_warnings("all", "extra", "error")
  add_headerfiles("include/(shuttle/**.hpp)")
  add_includedirs("include", { public = true })
  -- private: src/ is the include root for internal headers; broker/ and detail/ are not
  -- installed; the external language port stays in xlang/. Core sources are independent of
  -- both the simulation backend and the external language.
  add_includedirs("src", { public = false })
  -- public API/handles + broker core + the shared external port; each enabled
  -- external language interface under src/xlang/<lang>/ is added below
  add_files("src/*.cpp")
  add_files("src/broker/*.cpp")
  add_files("src/xlang/*.cpp")
  if xlang_enabled("sv") then
    add_files("src/xlang/sv/*.cpp")
    add_packages("svdpi")
  end
  add_rpathdirs("$ORIGIN")
  add_packages("weave", "simlog", { public = true })
end)

-- ── Examples ───────────────────────────────────────────────────────────────────────────────
target("shuttle_examples_sc", function()
  set_kind("binary")
  set_default(false)
  set_warnings("all", "extra", "error")
  add_deps("shuttle")
  add_rpathdirs("$ORIGIN")
  add_files("examples/*.cpp", "tests/shuttle_tests_main.cpp")
end)

if xlang_enabled("sv") then
  target("shuttle_examples_svdpi", function()
    set_kind("shared")
    set_default(false)
    set_warnings("all", "extra", "error")
    add_deps("shuttle")
    add_rpathdirs("$ORIGIN")
    add_files("examples/*.cpp")
  end)

  -- VCS run (phony): compile weave_pkg + shuttle_pkg + the SV demo modules in order,
  -- run simv with shuttle_examples_svdpi as the payload, judge by the output marker.
  target("shuttle_examples_svdpi_vcs", function()
    set_kind("phony")
    set_default(false)
    add_deps("shuttle_examples_svdpi")
    on_run(function(target)
      local root = os.projectdir()
      -- compile order: shared message package, one file per subject, the ordered top last
      local sv = {
        "examples/shuttle_demo_msgs.sv",
        "examples/shuttle_demo_publish.sv",
        "examples/shuttle_demo_anytype.sv",
        "examples/shuttle_demo_nested.sv",
        "examples/shuttle_demo_inherit.sv",
        "examples/shuttle_demo_namespace.sv",
        "examples/shuttle_demo_ref.sv",
        "examples/shuttle_demo_mailbox.sv",
        "examples/shuttle_demo_requester.sv",
        "examples/shuttle_demo_trigger.sv",
        "examples/shuttle_demo_revoke.sv",
        "examples/shuttle_demo_waits.sv",
        "examples/shuttle_demo_codec.sv",
        "examples/shuttle_demo_failures.sv",
        "examples/shuttle_demo.sv",
      }
      os.setenv("SHUTTLE_PASS_MARKER", "SHUTTLE DEMO PASSED")
      local argv =
        { path.join(root, "tests/run-eda.sh"), target:dep("shuttle_examples_svdpi"):targetfile() }
      for _, f in ipairs(sv) do
        table.insert(argv, path.join(root, f))
      end
      os.execv("bash", argv)
    end)
  end)
end

-- ── Tests ───────────────────────────────────────────────────────────────────────────────
if get_config("backend") == "systemc" then
  target("shuttle_tests_sc", function()
    set_kind("binary")
    set_default(false)
    set_warnings("all", "extra", "error")
    add_deps("shuttle")
    add_rpathdirs("$ORIGIN")
    -- includes shuttle_tests_main.cpp (the systemc entry) and the top shuttle_tests.cpp;
    -- excludes the cross-language suite, which needs the SV peer and is compiled only in the
    -- svdpi backend target (the top leaves it out without SHUTTLE_TESTS_XLANG)
    add_files("tests/*.cpp")
    remove_files("tests/shuttle_tests_ref.cpp", "tests/shuttle_tests_xlang.cpp")
    -- the fatal payload dies on purpose and has its own target (judged with inverted expectation)
    remove_files("tests/shuttle_tests_fatal.cpp")
    add_packages("weave")
  end)

  -- Fatal-path payload: a self-blocked wait ends the run through weave::fatal, so this body cannot
  -- share a run with the suites (one process, one death). tests/expect_fatal.sh asserts the death
  -- instead of passing it to `just` as a failed run: the log must carry the "weave: fatal:"
  -- headline and never the pass marker.
  --
  -- Each run below starts the payload from build/core/ so the SIGABRT dump stays out of the source
  -- tree: the kernel's core_pattern is a host-wide setting whose common value is the relative
  -- "core", resolved against the crashing process's working directory, which for a payload is the
  -- project root. The directory sits under build/ (ignored by git) and the dump stays available for
  -- a debugger. (A custom script body cannot call a helper defined here — xmake runs it in a sandbox
  -- without the file's upvalues — so the directory is computed in every on_run.)
  target("shuttle_tests_fatal_sc", function()
    set_kind("binary")
    set_default(false)
    set_warnings("all", "extra", "error")
    add_deps("shuttle")
    add_rpathdirs("$ORIGIN")
    add_files("tests/shuttle_tests_fatal.cpp", "tests/shuttle_tests_main.cpp")
  end)

  -- This run takes the per-topic chain (publish_serial); the VCS run below takes the
  -- per-subscriber one, so both flavors of the chain link the diagnosis compares are exercised.
  target("shuttle_tests_fatal_sc_run", function()
    set_kind("phony")
    set_default(false)
    add_deps("shuttle_tests_fatal_sc")
    on_run(function(target)
      local dumpdir = path.join(os.projectdir(), "build", "core")
      os.mkdir(dumpdir)
      os.execv("bash", {
        path.join(os.projectdir(), "tests/expect_fatal.sh"),
        "--cwd",
        dumpdir,
        "--expect",
        "on topic 'fatal.selfwait' can never start",
        target:dep("shuttle_tests_fatal_sc"):targetfile(),
      })
    end)
  end)

  -- Batch self-wait: wait_all() inside a background delivery unit and inside a
  -- synchronous publish_now callback are the two delivery-stack sources the
  -- diagnosis has to cover.
  target("shuttle_tests_fatal_sc_batch_serial_run", function()
    set_kind("phony")
    set_default(false)
    add_deps("shuttle_tests_fatal_sc")
    on_run(function(target)
      os.setenv("SHUTTLE_FATAL_CASE", "batch")
      os.setenv("SHUTTLE_FATAL_WAIT", "serial")
      local dumpdir = path.join(os.projectdir(), "build", "core")
      os.mkdir(dumpdir)
      os.execv("bash", {
        path.join(os.projectdir(), "tests/expect_fatal.sh"),
        "--cwd",
        dumpdir,
        "--expect",
        "batch wait includes the caller's own frame",
        "--expect",
        "publish_serial",
        target:dep("shuttle_tests_fatal_sc"):targetfile(),
      })
    end)
  end)

  target("shuttle_tests_fatal_sc_batch_now_run", function()
    set_kind("phony")
    set_default(false)
    add_deps("shuttle_tests_fatal_sc")
    on_run(function(target)
      os.setenv("SHUTTLE_FATAL_CASE", "batch")
      os.setenv("SHUTTLE_FATAL_WAIT", "now")
      local dumpdir = path.join(os.projectdir(), "build", "core")
      os.mkdir(dumpdir)
      os.execv("bash", {
        path.join(os.projectdir(), "tests/expect_fatal.sh"),
        "--cwd",
        dumpdir,
        "--expect",
        "batch wait includes the caller's own frame",
        "--expect",
        "publish_now",
        target:dep("shuttle_tests_fatal_sc"):targetfile(),
      })
    end)
  end)

  target("shuttle_tests_fatal_sc_batch_topic_run", function()
    set_kind("phony")
    set_default(false)
    add_deps("shuttle_tests_fatal_sc")
    on_run(function(target)
      os.setenv("SHUTTLE_FATAL_CASE", "batch")
      os.setenv("SHUTTLE_FATAL_WAIT", "topic")
      local dumpdir = path.join(os.projectdir(), "build", "core")
      os.mkdir(dumpdir)
      os.execv("bash", {
        path.join(os.projectdir(), "tests/expect_fatal.sh"),
        "--cwd",
        dumpdir,
        "--expect",
        "batch wait includes the caller's own frame",
        "--expect",
        "fatal.batch.topic",
        target:dep("shuttle_tests_fatal_sc"):targetfile(),
      })
    end)
  end)

  target("shuttle_tests_fatal_sc_batch_quiesce_run", function()
    set_kind("phony")
    set_default(false)
    add_deps("shuttle_tests_fatal_sc")
    on_run(function(target)
      os.setenv("SHUTTLE_FATAL_CASE", "batch")
      os.setenv("SHUTTLE_FATAL_WAIT", "quiesce")
      local dumpdir = path.join(os.projectdir(), "build", "core")
      os.mkdir(dumpdir)
      os.execv("bash", {
        path.join(os.projectdir(), "tests/expect_fatal.sh"),
        "--cwd",
        dumpdir,
        "--expect",
        "batch wait includes the caller's own frame",
        "--expect",
        "fatal.batch.quiesce",
        target:dep("shuttle_tests_fatal_sc"):targetfile(),
      })
    end)
  end)
elseif xlang_enabled("sv") then
  target("shuttle_tests_svdpi", function()
    set_kind("shared")
    set_default(false)
    set_warnings("all", "extra", "error")
    add_deps("shuttle")
    add_rpathdirs("$ORIGIN")
    -- no shuttle_tests_main.cpp: the svdpi entry lives on the simulator side; the top
    -- shuttle_tests.cpp compiles the cross-language suite when SHUTTLE_TESTS_XLANG is set
    add_files("tests/*.cpp")
    remove_files("tests/shuttle_tests_main.cpp")
    -- the fatal payload dies on purpose and has its own targets (inverted expectation)
    remove_files("tests/shuttle_tests_fatal.cpp")
    add_defines("SHUTTLE_TESTS_XLANG")
    add_packages("weave")
  end)

  -- Fatal-path payloads: the payload library carries the C++ body, the two tops below drive the two
  -- halves of the path (weave_run for the C++ wait, a plain SV process for shuttle_c_wait_pub_). A
  -- self-blocked wait ends the run, so both are judged with inverted expectation by run-eda.sh:
  -- the log must carry the "weave: fatal:" headline and never the pass marker.
  target("shuttle_tests_fatal_svdpi", function()
    set_kind("shared")
    set_default(false)
    set_warnings("all", "extra", "error")
    add_deps("shuttle")
    add_rpathdirs("$ORIGIN")
    add_files("tests/shuttle_tests_fatal.cpp")
  end)

  -- VCS run (phony): must use xmake run so the library search path is prepared;
  target("shuttle_tests_svdpi_vcs", function()
    set_kind("phony")
    set_default(false)
    add_deps("shuttle_tests_svdpi")
    on_run(function(target)
      local root = os.projectdir()
      -- compile order: shared fixtures, the case runner, one file per suite, the top last
      local sv = {
        "tests/shuttle_tests_fixtures.sv",
        "tests/shuttle_tests_runner.sv",
        "tests/shuttle_tests_codec.sv",
        "tests/shuttle_tests_publish.sv",
        "tests/shuttle_tests_broker.sv",
        "tests/shuttle_tests_trigger.sv",
        "tests/shuttle_tests_mailbox.sv",
        "tests/shuttle_tests_ref.sv",
        "tests/shuttle_tests_xlang.sv",
        "tests/shuttle_tests_requester.sv",
        "tests/shuttle_tests.sv",
      }
      os.setenv("SHUTTLE_PASS_MARKER", "SHUTTLE TESTS PASSED")
      local argv =
        { path.join(root, "tests/run-eda.sh"), target:dep("shuttle_tests_svdpi"):targetfile() }
      for _, f in ipairs(sv) do
        table.insert(argv, path.join(root, f))
      end
      os.execv("bash", argv)
    end)
  end)

  -- Fatal path, C++ half: weave_run starts the payload's WEAVE_TEST, whose self-blocked wait ends
  -- simv. This run takes the per-subscriber chain (publish_ordered); the SystemC run takes the
  -- per-topic one.
  target("shuttle_tests_fatal_cpp_vcs", function()
    set_kind("phony")
    set_default(false)
    add_deps("shuttle_tests_fatal_svdpi")
    on_run(function(target)
      local root = os.projectdir()
      os.setenv("SHUTTLE_FATAL_CHAIN", "ordered")
      os.execv("bash", {
        path.join(root, "tests/run-eda.sh"),
        "--expect-fatal",
        "--expect",
        "on topic 'fatal.selfwait' can never start",
        "--expect",
        "chain=ordered",
        target:dep("shuttle_tests_fatal_svdpi"):targetfile(),
        path.join(root, "tests/shuttle_tests_fatal_cpp.sv"),
      })
    end)
  end)

  -- Batch self-wait, C++ half: publish_serial's delivery unit and publish_now's
  -- synchronous section are the two sources checked by check_batch_self_wait.
  target("shuttle_tests_fatal_cpp_batch_serial_vcs", function()
    set_kind("phony")
    set_default(false)
    add_deps("shuttle_tests_fatal_svdpi")
    on_run(function(target)
      local root = os.projectdir()
      os.setenv("SHUTTLE_FATAL_CASE", "batch")
      os.setenv("SHUTTLE_FATAL_WAIT", "serial")
      os.execv("bash", {
        path.join(root, "tests/run-eda.sh"),
        "--expect-fatal",
        "--expect",
        "batch wait includes the caller's own frame",
        "--expect",
        "publish_serial",
        target:dep("shuttle_tests_fatal_svdpi"):targetfile(),
        path.join(root, "tests/shuttle_tests_fatal_cpp.sv"),
      })
    end)
  end)

  target("shuttle_tests_fatal_cpp_batch_now_vcs", function()
    set_kind("phony")
    set_default(false)
    add_deps("shuttle_tests_fatal_svdpi")
    on_run(function(target)
      local root = os.projectdir()
      os.setenv("SHUTTLE_FATAL_CASE", "batch")
      os.setenv("SHUTTLE_FATAL_WAIT", "now")
      os.execv("bash", {
        path.join(root, "tests/run-eda.sh"),
        "--expect-fatal",
        "--expect",
        "batch wait includes the caller's own frame",
        "--expect",
        "publish_now",
        target:dep("shuttle_tests_fatal_svdpi"):targetfile(),
        path.join(root, "tests/shuttle_tests_fatal_cpp.sv"),
      })
    end)
  end)

  target("shuttle_tests_fatal_cpp_batch_topic_vcs", function()
    set_kind("phony")
    set_default(false)
    add_deps("shuttle_tests_fatal_svdpi")
    on_run(function(target)
      local root = os.projectdir()
      os.setenv("SHUTTLE_FATAL_CASE", "batch")
      os.setenv("SHUTTLE_FATAL_WAIT", "topic")
      os.execv("bash", {
        path.join(root, "tests/run-eda.sh"),
        "--expect-fatal",
        "--expect",
        "batch wait includes the caller's own frame",
        "--expect",
        "fatal.batch.topic",
        target:dep("shuttle_tests_fatal_svdpi"):targetfile(),
        path.join(root, "tests/shuttle_tests_fatal_cpp.sv"),
      })
    end)
  end)

  target("shuttle_tests_fatal_cpp_batch_quiesce_vcs", function()
    set_kind("phony")
    set_default(false)
    add_deps("shuttle_tests_fatal_svdpi")
    on_run(function(target)
      local root = os.projectdir()
      os.setenv("SHUTTLE_FATAL_CASE", "batch")
      os.setenv("SHUTTLE_FATAL_WAIT", "quiesce")
      os.execv("bash", {
        path.join(root, "tests/run-eda.sh"),
        "--expect-fatal",
        "--expect",
        "batch wait includes the caller's own frame",
        "--expect",
        "fatal.batch.quiesce",
        target:dep("shuttle_tests_fatal_svdpi"):targetfile(),
        path.join(root, "tests/shuttle_tests_fatal_cpp.sv"),
      })
    end)
  end)

  -- Fatal path, SV half: the SV process itself waits on a frame its own callback published.
  target("shuttle_tests_fatal_sv_vcs", function()
    set_kind("phony")
    set_default(false)
    add_deps("shuttle_tests_fatal_svdpi")
    on_run(function(target)
      local root = os.projectdir()
      os.execv("bash", {
        path.join(root, "tests/run-eda.sh"),
        "--expect-fatal",
        "--expect",
        "on topic 'fatal.sv.selfwait' can never start",
        target:dep("shuttle_tests_fatal_svdpi"):targetfile(),
        path.join(root, "tests/shuttle_tests_fixtures.sv"),
        path.join(root, "tests/shuttle_tests_fatal_sv.sv"),
      })
    end)
  end)

  -- Batch self-wait, SV half: shuttle_wait_all() inside the callback includes
  -- the frame being delivered to that callback.
  target("shuttle_tests_fatal_sv_batch_vcs", function()
    set_kind("phony")
    set_default(false)
    add_deps("shuttle_tests_fatal_svdpi")
    on_run(function(target)
      local root = os.projectdir()
      os.execv("bash", {
        path.join(root, "tests/run-eda.sh"),
        "--expect-fatal",
        "--expect",
        "batch wait includes the caller's own frame",
        "--expect",
        "fatal.sv.batch",
        target:dep("shuttle_tests_fatal_svdpi"):targetfile(),
        path.join(root, "tests/shuttle_tests_fixtures.sv"),
        path.join(root, "tests/shuttle_tests_fatal_sv_batch.sv"),
      })
    end)
  end)
end
