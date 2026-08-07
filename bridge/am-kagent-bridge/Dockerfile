# ── Build stage ───────────────────────────────────────────────────────────────
FROM golang:1.23-alpine AS build

WORKDIR /src
COPY go.mod go.sum ./
RUN go mod download
COPY main.go ./

ARG TARGETARCH=amd64
RUN CGO_ENABLED=0 GOOS=linux GOARCH=${TARGETARCH} \
    go build -trimpath -ldflags="-s -w" -o /am-kagent-bridge .

# ── Runtime stage ─────────────────────────────────────────────────────────────
# distroless/static has no shell, no package manager, no CVE surface.
FROM gcr.io/distroless/static-debian12:nonroot

COPY --from=build /am-kagent-bridge /am-kagent-bridge

EXPOSE 8080

ENTRYPOINT ["/am-kagent-bridge"]
