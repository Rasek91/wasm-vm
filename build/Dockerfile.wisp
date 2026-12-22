# The Wisp server (`wasm-vm wisp`) as a container: the static binary on an empty image.
#
#   docker build -f build/Dockerfile.wisp -t wasm-vm-wisp .
#   openssl rand -hex 32 > token
#   docker run --rm -p 8080:8080 -e WISP_TOKEN="$(cat token)" wasm-vm-wisp
#   # the page: #wisp=ws://127.0.0.1:8080/, the token on its start page (never in a URL)
#
# The token comes from the WISP_TOKEN environment variable (a platform's secret). Arguments after
# the image name replace that default, e.g. a token file mounted as a secret:
#   docker run ... -v $PWD/token:/run/secrets/wisp-token:ro wasm-vm-wisp --token-file /run/secrets/wisp-token
# or add options (`wasm-vm wisp` lists them) next to the token:
#   docker run ... wasm-vm-wisp --token-env WISP_TOKEN --origin https://user.github.io --rate 2M
#
# It listens on 0.0.0.0:8080 with plain ws://; the platform in front terminates TLS (wss://).
# Ping for the guests (the ICMP extension) uses ping sockets, which Docker allows every group in a
# container (net.ipv4.ping_group_range); where a runtime doesn't, the log warns at the start, and
#   docker run --sysctl net.ipv4.ping_group_range="0 2147483647" ...
# allows them (`nobody` has no CAP_NET_RAW for raw sockets).
# ICMP errors and traceroute for the guests (the ICMP errors extension) need nothing more: they come from
# the sockets' error queues (IP_RECVERR), no capability needed.
# GET /healthz answers 200 without a token: point the platform's HTTP health check at it (there is
# no HEALTHCHECK here, as the image has no program to run one with).
#
# Multi-platform: the builder runs on the build machine and cross-compiles for the target, e.g.
#   docker buildx build --platform linux/amd64,linux/arm64 -f build/Dockerfile.wisp .
# Built for both by .github/workflows/wisp.yml: docker pull ghcr.io/rasek91/wasm-vm/wisp:main

FROM --platform=$BUILDPLATFORM docker.io/library/alpine:3.24@sha256:f59abe656b692d901e184be3445e084786602108599d2a51d229c0f5a48c71bf AS build
ARG BUILDARCH
ARG TARGETARCH
ARG ZIG_VERSION=0.16.0
RUN apk add --no-cache xz
# Zig from ziglang.org, checked against the sha256 of its download index.
RUN case "$BUILDARCH" in \
      amd64) arch=x86_64 sum=70e49664a74374b48b51e6f3fdfbf437f6395d42509050588bd49abe52ba3d00 ;; \
      arm64) arch=aarch64 sum=ea4b09bfb22ec6f6c6ceac57ab63efb6b46e17ab08d21f69f3a48b38e1534f17 ;; \
      *) echo "no Zig download for $BUILDARCH" >&2; exit 1 ;; \
    esac \
 && wget -q -O /tmp/zig.tar.xz "https://ziglang.org/download/$ZIG_VERSION/zig-$arch-linux-$ZIG_VERSION.tar.xz" \
 && echo "$sum  /tmp/zig.tar.xz" | sha256sum -c - \
 && mkdir /opt/zig && tar -xJf /tmp/zig.tar.xz -C /opt/zig --strip-components=1 && rm /tmp/zig.tar.xz
WORKDIR /src
COPY build.zig build.zig.zon ./
COPY src src
RUN case "$TARGETARCH" in \
      amd64) arch=x86_64 ;; \
      arm64) arch=aarch64 ;; \
      *) echo "no build for $TARGETARCH" >&2; exit 1 ;; \
    esac \
 && /opt/zig/zig build cli -Dtarget=$arch-linux-musl -Doptimize=ReleaseSafe \
 && install -D zig-out/bin/wasm-vm /out/wasm-vm

FROM scratch
# (ghcr.io links the package to the repository by this label; .github/workflows/wisp.yml adds more.)
LABEL org.opencontainers.image.source=https://github.com/Rasek91/wasm-vm \
      org.opencontainers.image.licenses=Apache-2.0
COPY --from=build /out/wasm-vm /wasm-vm
# nobody: the server needs no privileges (8080 isn't a privileged port).
USER 65534:65534
EXPOSE 8080
ENTRYPOINT ["/wasm-vm", "wisp", "--addr", "0.0.0.0", "--port", "8080"]
CMD ["--token-env", "WISP_TOKEN"]
