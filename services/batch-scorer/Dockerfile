# batch-scorer: one image, two binaries.
#
# The API and the worker share a model, a store package and a schema, and they
# are always deployed together at the same version. One image means they cannot
# drift apart in production — a worker scoring with an older model than the API
# reports would be a genuinely confusing bug to chase.
#
# The model artifact is COPIED IN at build time (ADR-008). Shipping a new model
# therefore requires a new image and a rolling deploy. That is deliberate: the
# image and the model it was tested against are one immutable unit, and
# model_info exposes the artifact hash so which-model-scored-this is answerable
# from the dashboard.

ARG GO_VERSION=1.26.7

# --- build ------------------------------------------------------------------
FROM golang:${GO_VERSION}-alpine AS build

WORKDIR /src

# Dependencies first: this layer is cached unless go.mod/go.sum change, so
# ordinary source edits do not re-download the module graph.
COPY go.mod go.sum ./
RUN go mod download

COPY services/ ./services/

# CGO_ENABLED=0 produces a static binary that runs on a distroless-style base
# with no libc. -trimpath keeps build paths out of the binary so the output is
# reproducible across machines.
ARG TARGETARCH
RUN CGO_ENABLED=0 GOOS=linux GOARCH=${TARGETARCH:-arm64} \
    go build -trimpath -ldflags="-s -w" \
    -o /out/batch-api ./services/batch-scorer/cmd/api && \
    CGO_ENABLED=0 GOOS=linux GOARCH=${TARGETARCH:-arm64} \
    go build -trimpath -ldflags="-s -w" \
    -o /out/batch-worker ./services/batch-scorer/cmd/worker

# --- runtime ----------------------------------------------------------------
#
# alpine rather than scratch: the readiness and demo paths benefit from having
# a shell and wget available inside the container, and it costs ~8 MB. scratch
# would be smaller but makes every debugging session a rebuild.
FROM alpine:3.21

RUN apk add --no-cache ca-certificates wget && \
    adduser -D -u 10001 app

COPY --from=build /out/batch-api /usr/local/bin/batch-api
COPY --from=build /out/batch-worker /usr/local/bin/batch-worker

# The model artifact. Committed to git, so a clean checkout builds a working
# image with no object store and no network fetch.
COPY ml/artifacts/agnews.json /app/models/agnews.json

USER app
WORKDIR /app

ENV MODEL_PATH=/app/models/agnews.json \
    LISTEN_ADDR=:8080

EXPOSE 8080

# No default CMD. The jobspec chooses which binary runs, so an image started
# without one fails loudly instead of silently picking the wrong role.
