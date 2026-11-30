NVIM ?= nvim
# SYLPH_SPEC selects spec files, SYLPH_TEST filters test names, e.g.
#   make test SYLPH_SPEC=matcher_spec.lua
#   make test SYLPH_TEST=cancel
SYLPH_SPEC ?= *_spec.lua
SYLPH_TEST ?=

.PHONY: test test-e2e test-perf test-rust

# Lua integration and performance tests. Requires the rust filter to be built
# for the rust-filter and plugin tests; those are skipped otherwise.
test:
	SYLPH_SPEC='$(SYLPH_SPEC)' SYLPH_TEST='$(SYLPH_TEST)' \
		$(NVIM) --headless --noplugin -u NONE -l tests/run.lua

# Only the out-of-process tests (spawns a child nvim, so it is slower).
test-e2e:
	$(MAKE) test SYLPH_SPEC=e2e_spec.lua

# Only the large-output performance regression tests.
test-perf:
	$(MAKE) test SYLPH_SPEC=perf_spec.lua

test-rust:
	cd rust && cargo test
