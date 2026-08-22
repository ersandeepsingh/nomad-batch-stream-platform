# fraud-scorer: consumer and producer in one image.
#
# The consumer runs the stream loop and the synchronous /score endpoint from a
# single shared model instance. The producer is a separate binary that only
# replays data, but it ships alongside so that the version replaying events and
# the version scoring them are always the same build.
#
# The model artifact is baked in (ADR-008), same as batch-scorer: a new model
# means a new image and a rolling deploy, and model_info exposes the artifact
# hash so which-model-scored-this is answerable from the dashboard.

ARG GO_VERSION=1.26.7

FROM golang:${GO_VERSION}-alpine AS build

WORKDIR /src

COPY go.mod go.sum ./
RUN go mod download

COPY services/ ./services/

ARG TARGETARCH
RUN CGO_ENABLED=0 GOOS=linux GOARCH=${TARGETARCH:-arm64} \
    go build -trimpath -ldflags="-s -w" \
    -o /out/fraud-consumer ./services/fraud-scorer/cmd/consumer && \
    CGO_ENABLED=0 GOOS=linux GOARCH=${TARGETARCH:-arm64} \
    go build -trimpath -ldflags="-s -w" \
    -o /out/fraud-producer ./services/fraud-scorer/cmd/producer

FROM alpine:3.21

RUN apk add --no-cache ca-certificates wget && \
    adduser -D -u 10001 app

COPY --from=build /out/fraud-consumer /usr/local/bin/fraud-consumer
COPY --from=build /out/fraud-producer /usr/local/bin/fraud-producer

COPY ml/artifacts/fraud.json /app/models/fraud.json

USER app
WORKDIR /app

ENV FRAUD_MODEL_PATH=/app/models/fraud.json \
    LISTEN_ADDR=:8080

EXPOSE 8080

# No default CMD: the jobspec picks the binary, so a container started without
# one fails loudly rather than silently choosing a role.
