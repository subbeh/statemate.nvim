.PHONY: test lint

test:
	nvim --clean -l tests/run.lua

lint:
	stylua --check .
	luacheck --globals vim --no-max-line-length .
