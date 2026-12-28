# The host service image. The worker runs /vxmeta from the image's files as a process,
# not as a machine, so the image needs nothing but the static binary.
# Go cross-compiles, so the build stage runs on the builder's own platform for every target.
FROM --platform=$BUILDPLATFORM golang:1.26 AS build
ARG TARGETOS TARGETARCH
WORKDIR /src
COPY go.mod go.sum ./
RUN go mod download
COPY . .
RUN CGO_ENABLED=0 GOOS=$TARGETOS GOARCH=$TARGETARCH \
    go build -trimpath -ldflags="-s -w" -o /out/vxmeta ./cmd/vxmeta

FROM scratch
COPY --from=build /out/vxmeta /vxmeta
ENTRYPOINT ["/vxmeta"]
