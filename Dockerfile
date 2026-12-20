ARG ZIG_VERSION=0.17.1
FROM debian:trixie-slim AS builder
ARG ZIG_VERSION
ARG TARGETARCH
ARG PRODUCTION_MODE=fast
ARG ZIGVEIL_CPU=baseline

RUN set -eu; \
    test "$ZIG_VERSION" = 0.17.1; \
    apt-get update; \
    apt-get install -y --no-install-recommends binutils ca-certificates curl xz-utils; \
    rm -rf /var/lib/apt/lists/*; \
    arch="${TARGETARCH:-$(dpkg --print-architecture)}"; \
    case "$arch" in \
      amd64) zig_arch=x86_64; sha=3581863e3cbcfd0fce0efc682ce7e9e93da96668a977791d356a26d2a7e9b17a ;; \
      arm64) zig_arch=aarch64; sha=a1546d5646eb184437918d6635ca6b762a0e889eac09cef720ee7a1ed3fe7795 ;; \
      *) echo "Unsupported architecture: $arch" >&2; exit 1 ;; \
    esac; \
    curl -fsSL --retry 5 --retry-delay 2 --retry-connrefused \
      "https://ziglang.org/download/$ZIG_VERSION/zig-$zig_arch-linux-$ZIG_VERSION.tar.xz" -o /tmp/zig.tar.xz; \
    echo "$sha  /tmp/zig.tar.xz" | sha256sum -c -; \
    mkdir /opt/zig; \
    tar -xJf /tmp/zig.tar.xz -C /opt/zig --strip-components=1; \
    test "$(/opt/zig/zig version)" = "$ZIG_VERSION"; \
    /opt/zig/zig version; \
    rm /tmp/zig.tar.xz

WORKDIR /build
COPY build.zig ./
COPY src ./src
ARG ZIGVEIL_REVISION
RUN set -eu; \
    case "$PRODUCTION_MODE" in fast|safe) ;; *) exit 1 ;; esac; \
    case "${TARGETARCH:-$(dpkg --print-architecture)}" in \
      amd64) target=x86_64-linux ;; \
      arm64) target=aarch64-linux ;; \
      *) exit 1 ;; \
    esac; \
    /opt/zig/zig build -Dtarget="$target" -Dcpu="$ZIGVEIL_CPU" -Doptimize="$PRODUCTION_MODE" \
      ${ZIGVEIL_REVISION:+"-Drevision=$ZIGVEIL_REVISION"}; \
    readelf -h zig-out/bin/zigveil > /tmp/elf-header; \
    readelf -lW zig-out/bin/zigveil > /tmp/elf-program; \
    readelf -dW zig-out/bin/zigveil > /tmp/elf-dynamic; \
    grep -Eq 'Type:.*DYN' /tmp/elf-header; \
    if grep -Eq '(^|[[:space:]])INTERP([[:space:]]|$)' /tmp/elf-program || \
       grep -Fq '(NEEDED)' /tmp/elf-dynamic; then \
      echo 'zigveil: scratch requires a PIE without an ELF interpreter or shared libraries' >&2; \
      exit 1; \
    fi

FROM scratch
LABEL org.opencontainers.image.source="https://github.com/XXcipherX/zigveil" \
      org.opencontainers.image.description="Bounded ClientHello routing and opaque TCP passthrough" \
      org.opencontainers.image.licenses="MIT"
COPY --from=builder /build/zig-out/bin/zigveil /usr/local/bin/zigveil
COPY examples/zigveil.json /usr/share/doc/zigveil/config.example.json
WORKDIR /etc/zigveil
STOPSIGNAL SIGTERM
ENTRYPOINT ["/usr/local/bin/zigveil"]
CMD ["/etc/zigveil/config.json"]
