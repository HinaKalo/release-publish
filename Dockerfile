# syntax=docker/dockerfile:1
# relhub: a static Zig binary on distroless. Built by the moon deploy pipeline
# on a GitHub runner; moon only pulls the image.
FROM alpine:3.22 AS build
ARG ZIG_VERSION=0.17.1
ARG ZIG_SHA256=3581863e3cbcfd0fce0efc682ce7e9e93da96668a977791d356a26d2a7e9b17a
RUN apk add --no-cache curl xz \
 && curl -fsSL "https://ziglang.org/download/${ZIG_VERSION}/zig-x86_64-linux-${ZIG_VERSION}.tar.xz" -o /tmp/zig.tar.xz \
 && echo "${ZIG_SHA256}  /tmp/zig.tar.xz" | sha256sum -c - \
 && mkdir /opt/zig && tar -xJf /tmp/zig.tar.xz -C /opt/zig --strip-components=1 && rm /tmp/zig.tar.xz
WORKDIR /src
COPY build.zig build.zig.zon LICENSE ./
COPY src ./src
COPY web ./web
COPY wiki ./wiki
RUN --mount=type=cache,target=/root/.cache/zig \
    /opt/zig/zig build -Doptimize=ReleaseSafe -Dtarget=x86_64-linux-musl \
 && /src/zig-out/bin/relhub version

FROM gcr.io/distroless/static-debian12:nonroot
COPY --from=build /src/zig-out/bin/relhub /relhub
# Inside the container the server listens on all interfaces; compose publishes
# the port on the host's loopback only and Caddy terminates TLS.
ENV RELHUB_DATA=/data \
    RELHUB_ADDR=0.0.0.0:8080 \
    RELHUB_LISTEN_ANY=1
USER nonroot:nonroot
EXPOSE 8080
VOLUME /data
ENTRYPOINT ["/relhub"]
CMD ["serve"]
