# Top-level Makefile forwarding to the native macOS build in macos/Makefile.macos.
.DEFAULT_GOAL := all

all test verify clean:
	$(MAKE) -f macos/Makefile.macos $@

.PHONY: all test verify clean
