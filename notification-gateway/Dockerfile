FROM golang:1.25-alpine AS build
WORKDIR /src
COPY go.mod go.sum ./
RUN go mod download
COPY *.go ./
COPY web ./web
RUN CGO_ENABLED=0 go build -trimpath -ldflags="-s -w" -o /out/notification-gateway .
FROM alpine:3.22 AS production
RUN apk add --no-cache ca-certificates && addgroup -S -g 10001 gateway && adduser -S -D -H -u 10001 -G gateway gateway && mkdir -p /data && chown gateway:gateway /data
COPY --from=build /out/notification-gateway /usr/local/bin/notification-gateway
USER 10001:10001
ENV LISTEN_ADDR=:8080 STATE_FILE=/data/state.json
VOLUME ["/data"]
EXPOSE 8080
HEALTHCHECK --interval=30s --timeout=5s CMD wget -qO- http://127.0.0.1:8080/healthz >/dev/null || exit 1
ENTRYPOINT ["/usr/local/bin/notification-gateway"]
