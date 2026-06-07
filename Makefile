.PHONY: test

# Run the dependency-free test suite under headless Neovim.
test:
	nvim --headless --noplugin -u NONE --cmd "set rtp+=$(CURDIR)" -l tests/run.lua
