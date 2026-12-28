# The host service image. The worker runs /vxmeta from the image's files as a process,
# not as a machine, so the image needs nothing but the static binary.
FROM golang:1.26 AS build
WORKDIR /src
COPY go.mod go.sum ./
RUN go mod download
COPY . .
RUN CGO_ENABLED=0 go build -trimpath -ldflags="-s -w" -o /out/vxmeta ./cmd/vxmeta

FROM scratch
COPY --from=build /out/vxmeta /vxmeta
ENTRYPOINT ["/vxmeta"]
