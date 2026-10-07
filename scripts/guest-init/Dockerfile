# Build the upstream guest daemon with DockAir's bounded I/O relay patch.
FROM docker.io/library/swift:6.3-noble@sha256:cd45c27b3abc42310c33cfaf3008b18156cbdc9187834c9617e8f43a26d2675c AS build
RUN apt-get update && apt-get install -y --no-install-recommends \
    libarchive-dev libbz2-dev liblzma-dev libssl-dev \
    && rm -rf /var/lib/apt/lists/*
WORKDIR /src/vminitd
COPY source /src
RUN swift build -c release --product vminitd --scratch-path /tmp/guest-build -j 2
COPY package-root.sh /package-root.sh
RUN sh /package-root.sh /tmp/guest-build/aarch64-unknown-linux-gnu/release/vminitd /guest

FROM ghcr.io/apple/containerization/vminit:0.42.0@sha256:cde8a93f9861c664bf2b74b4e2893cf877680806f12e7e989eb9c51b2f2e93bf
COPY --from=build /guest/ /
