.PHONY: test

test:
	cargo test --manifest-path dfrn/Cargo.toml
	cargo build --manifest-path dfrn/Cargo.toml
	nvim --headless -u NONE -l tests/test_core.lua
	nvim --headless -u NONE -l tests/test_ui.lua
