PREFIX ?= /usr/local
BIN    ?= $(PREFIX)/bin
CFLAGS  = -fobjc-arc -arch arm64 -mmacosx-version-min=13.0 -Wall -O2
FRAMEWORKS = -framework Foundation -framework AppKit -framework CoreGraphics -framework IOKit \
             -F/System/Library/PrivateFrameworks -framework CoreDisplay

vedid: vedid.m
	clang $(CFLAGS) $(FRAMEWORKS) -o $@ $<

install: vedid
	install -d $(BIN)
	install -m 0755 vedid $(BIN)/vedid
	@echo "installed -> $(BIN)/vedid"

uninstall:
	rm -f $(BIN)/vedid

clean:
	rm -f vedid

.PHONY: install uninstall clean
