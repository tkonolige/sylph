NVIM ?= nvim

.PHONY: test test-rust

# Lua integration tests. Requires the rust filter to be built for the
# rust-filter and plugin tests; those are skipped otherwise.
test:
	$(NVIM) --headless --noplugin -u NONE -l tests/run.lua

test-rust:
	cd rust && cargo test
