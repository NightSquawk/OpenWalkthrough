FROM node:24-bookworm-slim@sha256:873f586f3794f52281bd039bf02c048a0be08fde619338f9941bad1eb6b34530 AS viewer
WORKDIR /build/viewer
COPY viewer/package*.json ./
RUN npm ci --no-audit --no-fund
COPY viewer/ ./
RUN npm run build

FROM golang:1.26-alpine@sha256:ecb67f987aa1a57794c91d19ade7ae0209f2f0f5496aaef9e6ae85ddf92d02ab AS backend
WORKDIR /src
COPY go.mod go.sum ./
RUN go mod download
COPY server/ ./server/
RUN CGO_ENABLED=0 go build -trimpath -o /out/openwalkthrough ./server

RUN go list -m -f '{{if not .Main}}{{.Path}} {{.Dir}}{{end}}' all | while read -r module dir; do \
      if [ -n "$dir" ]; then mkdir -p "/out/licenses/$module"; \
        for item in LICENSE LICENSE.txt LICENSE.md COPYING NOTICE PATENTS; do \
          if [ -f "$dir/$item" ]; then cp "$dir/$item" "/out/licenses/$module/"; fi; \
        done; fi; done

FROM alpine:3.23@sha256:469c9ea410b9215eaee7976ba6c0639039b444be8e5d638f7abbada189971eb2
COPY --from=backend /etc/ssl/certs/ca-certificates.crt /etc/ssl/certs/ca-certificates.crt
COPY --from=backend /out/licenses/ /usr/share/licenses/openwalkthrough/
COPY LICENSE /usr/share/licenses/openwalkthrough/LICENSE
RUN addgroup -S -g 10001 walkthrough && adduser -S -u 10001 -G walkthrough walkthrough && mkdir /data && chown walkthrough:walkthrough /data
COPY --from=backend /out/openwalkthrough /usr/local/bin/openwalkthrough
COPY --from=viewer /build/viewer/dist/ /opt/openwalkthrough/viewer/
ENV WALKTHROUGH_LISTEN=0.0.0.0:8787 WALKTHROUGH_DATA=/data WALKTHROUGH_WEB=/opt/openwalkthrough/viewer
USER 10001:10001
EXPOSE 8787
ENTRYPOINT ["/usr/local/bin/openwalkthrough"]
CMD ["serve"]
