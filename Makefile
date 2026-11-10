NVIM ?= nvim

.PHONY: test test-e2e test-rust

# Lua integration tests. Requires the rust filter to be built for the
# rust-filter and plugin tests; those are skipped otherwise.
test:
	$(NVIM) --headless --noplugin -u NONE -l tests/run.lua

# Only the out-of-process tests (spawns a child nvim, so it is slower).
test-e2e:
	SYLPH_SPEC=e2e_spec.lua $(NVIM) --headless --noplugin -u NONE -l tests/run.lua

test-rust:
	cd rust && cargo test
