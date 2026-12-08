ZIG ?= zig
SYSTEM_LIBS := -lc -lcurl -larchive -lsqlite3 -lmicrohttpd

retrorelay: main.zig torrent.zig bindings.zig $(wildcard static/*)
	$(ZIG) build-exe main.zig -O ReleaseSafe $(SYSTEM_LIBS) -femit-bin=$@

clean:
	$(RM) retrorelay retrorelay.o

bindings.zig: bindings.h
	$(ZIG) translate-c -lc $< > $@.tmp
	mv $@.tmp $@
