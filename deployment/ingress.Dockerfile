# Hive ingress. Caddy 2.11.9 is built from its published module with the dependency and Go
# toolchain fixes it was released without (deployment/caddy/go.mod and go.sum pin every
# module by version and checksum), then copied onto the Wolfi runtime.
# Smallstep certificates is pinned to its merged go-jose v4 compatibility commit until a tagged
# release includes it; crypto 0.92.0 and go-jose 4.1.9 remove the unsupported v3 dependency.
FROM --platform=$BUILDPLATFORM golang:1.27.5-alpine@sha256:373193bcdbf03ded14f4fce730caddd5fd877bebf719d7829c50a75589e45c8d AS caddy
ARG TARGETOS
ARG TARGETARCH
ENV CGO_ENABLED=0 GOTOOLCHAIN=local GOFLAGS=-trimpath GOPROXY=https://proxy.golang.org GOSUMDB=sum.golang.org
WORKDIR /src
COPY caddy/go.mod caddy/go.sum caddy/main.go ./
RUN go mod download && go mod verify
RUN GOOS=$TARGETOS GOARCH=$TARGETARCH go build -ldflags='-s -w' -o /out/caddy .

FROM cgr.dev/chainguard/wolfi-base@sha256:bfabb3bc945076de490603cd5bd0592c5cc1ae32b5f98450816754a08bd0ab3b
# Caddy uses Go's TLS implementation. wget serves the loopback HTTP healthcheck.
RUN apk upgrade --no-cache && apk add --no-cache ca-certificates wget \
  && mkdir -p /data /config /srv && chown 1000:1000 /data /config
COPY --from=caddy /out/caddy /usr/bin/caddy
COPY --from=caddy /go/pkg/mod/github.com/caddyserver/caddy/v2@v2.11.9/LICENSE /usr/share/licenses/hive-ingress/LICENSE
USER 1000:1000
ENV XDG_CONFIG_HOME=/data/config XDG_DATA_HOME=/data
WORKDIR /srv
EXPOSE 8443
ENTRYPOINT []
HEALTHCHECK --interval=15s --timeout=3s CMD wget -q -O /dev/null http://127.0.0.1:8081/ready
CMD ["caddy", "run", "--config", "/config/Caddyfile", "--adapter", "caddyfile"]
