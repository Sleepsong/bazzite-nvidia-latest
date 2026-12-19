# Base image. CI passes a digest-pinned reference (BASE_IMAGE=...@sha256:...)
# so both stages below are built from exactly the same Bazzite build.
ARG BASE_IMAGE="ghcr.io/ublue-os/bazzite-nvidia-open:stable"

# Allow build scripts and patches to be referenced without being copied into the final image
FROM scratch AS ctx
COPY build_files /
COPY system_files /system_files
COPY patches /patches

### BUILDER
## Rebuild the NVIDIA open kernel modules for the base image's own kernel and
## driver version, with the fix applied. Compilers, kernel headers and sources
## stay in this stage; only the finished modules (/out) are used below.
FROM ${BASE_IMAGE} AS builder

RUN --mount=type=bind,from=ctx,source=/,target=/ctx \
    --mount=type=cache,dst=/var/cache/libdnf5 \
    --mount=type=tmpfs,dst=/tmp \
    /ctx/build-modules.sh

### FINAL IMAGE
## Stock Bazzite NVIDIA (open) with the stock NVIDIA modules swapped for the
## rebuilt ones, module dependencies refreshed and the initramfs regenerated.
FROM ${BASE_IMAGE}

RUN --mount=type=bind,from=ctx,source=/,target=/ctx \
    --mount=type=bind,from=builder,source=/out,target=/run/nvidia-build \
    --mount=type=cache,dst=/var/cache \
    --mount=type=cache,dst=/var/log \
    --mount=type=tmpfs,dst=/tmp \
    --mount=type=tmpfs,dst=/var/tmp \
    /ctx/build.sh

### LINTING
## Verify final image and contents are correct.
RUN bootc container lint
