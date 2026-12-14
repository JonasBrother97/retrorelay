ZIG ?= zig
SYSTEM_LIBS := -lc -lcurl -larchive -lsqlite3 -lmicrohttpd
# Baseline x86-64 keeps the binary off the build machine's AVX-512: the CI
# runner has it, the Zen 3 nodes do not, and the difference is a SIGILL.
CPU ?= baseline

retrorelay: main.zig torrent.zig bindings.zig $(wildcard static/*)
	$(ZIG) build-exe main.zig -O ReleaseSafe -mcpu=$(CPU) $(SYSTEM_LIBS) -femit-bin=$@

clean:
	$(RM) retrorelay retrorelay.o

bindings.zig: bindings.h
	$(ZIG) translate-c -lc $< > $@.tmp
	mv $@.tmp $@
