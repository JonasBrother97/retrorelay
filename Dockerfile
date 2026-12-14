# The runtime image carries no package manager: the build stage pins the Debian
# snapshot by digest, collects exactly the shared libraries the binary needs and
# the runtime copies them onto a distroless base pinned by its own digest.
FROM debian:trixie-slim@sha256:8aa5a7bf5a1955bddbe7d74fcdd0b91ab30e74362a8b73af672b0481b35b44a0 AS build
ARG ZIG_VERSION=0.17.1
ARG ZIG_SHA256=3581863e3cbcfd0fce0efc682ce7e9e93da96668a977791d356a26d2a7e9b17a
RUN apt-get update && apt-get install -y --no-install-recommends \
      ca-certificates curl xz-utils make libc6-dev libcurl4-openssl-dev \
      libarchive-dev libsqlite3-dev libmicrohttpd-dev \
    && rm -rf /var/lib/apt/lists/*
RUN curl --proto '=https' --proto-redir '=https' -fsSL \
      "https://ziglang.org/download/${ZIG_VERSION}/zig-x86_64-linux-${ZIG_VERSION}.tar.xz" -o /tmp/zig.tar.xz \
    && echo "${ZIG_SHA256}  /tmp/zig.tar.xz" | sha256sum -c - \
    && mkdir /opt/zig && tar -xJf /tmp/zig.tar.xz -C /opt/zig --strip-components=1
WORKDIR /src
COPY Makefile bindings.h main.zig torrent.zig ./
COPY static/ static/
RUN make ZIG=/opt/zig/zig

FROM build AS unit
RUN /opt/zig/zig test torrent.zig

FROM debian:trixie-slim@sha256:8aa5a7bf5a1955bddbe7d74fcdd0b91ab30e74362a8b73af672b0481b35b44a0 AS libraries
RUN apt-get update && apt-get install -y --no-install-recommends \
      libcurl4t64 libarchive13t64 libsqlite3-0 libmicrohttpd12t64 \
    && rm -rf /var/lib/apt/lists/*
COPY --from=build /src/retrorelay /tmp/retrorelay
RUN mkdir -p /rootfs/data \
    && chown 1000:1000 /rootfs/data \
    && for library in $(ldd /tmp/retrorelay | awk '/=> \//{print $3} /^\//{print $1}' | sort -u); do target=$(readlink -f "$library"); dir=$(dirname "$target"); install -D -m 0644 "$target" "/rootfs$target"; ln -sfn "$(basename "$target")" "/rootfs$dir/$(basename "$library")"; done
# Keep the package database so scanners read Debian advisories instead of
# matching library versions against upstream, where fixes do not apply here.
RUN install -D -m 0644 /var/lib/dpkg/status /rootfs/var/lib/dpkg/status
COPY --from=build /etc/ssl/certs/ca-certificates.crt /rootfs/etc/ssl/certs/ca-certificates.crt

FROM gcr.io/distroless/base-debian13:nonroot@sha256:90ec1ffea069bc956aefca8e868eaf22db7126950e25fc63913c07a5c518ec75 AS runtime
LABEL org.opencontainers.image.source="https://github.com/JonasBrother97/retrorelay"
COPY --from=libraries /rootfs/ /
COPY --from=build /src/retrorelay /usr/local/bin/retrorelay
ENV BIND_ADDRESS=0.0.0.0 PORT=8686 DOWNLOADS_DIR=/downloads BATOCERA_ROMS_DIR=/roms RELAY_DB=/data/retrorelay.db
USER 1000:1000
EXPOSE 8686
ENTRYPOINT ["/usr/local/bin/retrorelay"]
