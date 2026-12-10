# The builder runs on the build host's own platform and cross-compiles for the
# target, so an arm64 Mac builds a linux/amd64 image without emulating Go.
# When a vendor/ tree is present (staged by the lab build), modules come from
# it and nothing is downloaded.
FROM --platform=$BUILDPLATFORM golang:1.27-alpine AS builder
ARG TARGETOS
ARG TARGETARCH

WORKDIR /app
COPY . .
RUN [ -f vendor/modules.txt ] || go mod download
RUN GOOS=$TARGETOS GOARCH=$TARGETARCH CGO_ENABLED=0 go build -o /zeus ./cmd/zeus \
 && GOOS=$TARGETOS GOARCH=$TARGETARCH CGO_ENABLED=0 go build -o /gen-dataset ./cmd/gen-dataset

# grafana/k6 ships a static binary; copy it rather than building from source.
# 0.55 or newer is required: the engine assets under k6/scripts/lib use optional
# chaining and nullish coalescing, which 0.49's Babel transpiler rejects with
# "SyntaxError: Unexpected token" at load time -- every run dies on exit 107
# before a single request. 0.52 replaced Babel/goja with Sobek, which parses
# them natively.
FROM grafana/k6:0.55.2 AS k6

FROM alpine:3.21
# curl and jq serve the bootstrap container (kubernetes-manifests/bootstrap.sh),
# which runs from this same image.
RUN apk --no-cache add ca-certificates curl jq
COPY --from=builder /zeus /zeus
COPY --from=builder /gen-dataset /usr/local/bin/gen-dataset
COPY --from=k6 /usr/bin/k6 /usr/bin/k6
# The k6 engine assets (runner.js, scripts/, personas/, flows/). The launcher
# stages each run's workflow document under k6/flows/zeus-runs/, so this must
# be a writable copy inside the image, not a read-only mount.
COPY k6 /k6
ENV ZEUS_K6_DIR=/k6
EXPOSE 8080
ENTRYPOINT ["/zeus"]
