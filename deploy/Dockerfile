# photocull-serve in a container (docs/HOME-SERVER.md). The build context is the
# repository root: docker build -f deploy/Dockerfile -t photocull-serve .
FROM swift:6.2-noble AS build
WORKDIR /src

# The container's Rust toolchain is pinned by this image tag. The Mac and CI use
# their own stable rustc; the golden check (scripts/check-image-core.sh) is what
# catches output drift between them.
COPY --from=rust:1.99-slim-bookworm /usr/local/rustup /usr/local/rustup
COPY --from=rust:1.99-slim-bookworm /usr/local/cargo /usr/local/cargo
ENV RUSTUP_HOME=/usr/local/rustup \
    CARGO_HOME=/usr/local/cargo \
    PATH=/usr/local/cargo/bin:$PATH

# Dependencies come from the pin file only: a toolchain that would re-resolve
# Package.resolved fails here instead of shipping different versions.
COPY Package.swift Package.resolved ./
RUN swift package --only-use-versions-from-resolved-file resolve

# image-core: cmake builds the vendored libjpeg-turbo, nasm its x86_64 SIMD
# assembly (arm64 needs none), and gcc/make are the toolchain Rust and cmake
# expect (the Swift image ships clang only, with no `cc`). The script is the same
# one the Mac build uses, so the library lands where Package.swift's -L points.
RUN apt-get update \
        && apt-get install -y --no-install-recommends cmake nasm gcc make \
        && rm -rf /var/lib/apt/lists/*
COPY image-core ./image-core
COPY scripts/build-image-core.sh ./scripts/build-image-core.sh
RUN scripts/build-image-core.sh

COPY Sources ./Sources
# --static-swift-stdlib puts the Swift runtime into the binary, so the runtime
# stage needs no Swift toolchain. The image-core staticlib is already linked in.
RUN swift build -c release --product photocull-serve --static-swift-stdlib \
        --only-use-versions-from-resolved-file

FROM ubuntu:noble
# photocull-serve uses FoundationNetworking (sync client, Immich hand-off),
# which loads libcurl at startup; without it the binary cannot start.
RUN apt-get update \
        && apt-get install -y --no-install-recommends libcurl4t64 ca-certificates \
        && rm -rf /var/lib/apt/lists/*
COPY --from=build /src/.build/release/photocull-serve /usr/local/bin/photocull-serve
# The PWA the API serves at /; the data root and token come from the mounts.
COPY pwa /app/pwa

# No data is written inside the image; HOME only keeps Foundation from falling
# back to the image's /root when the container runs as the owner's uid.
ENV HOME=/tmp
# Noble's own uid 1000 user; the compose `user:` overrides it with the owner's.
USER 1000:1000
ENTRYPOINT ["/usr/local/bin/photocull-serve"]
