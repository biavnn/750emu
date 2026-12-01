# g3core development environment: the same toolchain as tools/setup.sh
# (Ubuntu 24.04: Verilator 5.020, GCC 13 powerpc cross-compiler, QEMU 8.2).
# Used by tools/dev.sh on machines that are not Ubuntu (e.g. macOS + OrbStack/Docker).
FROM ubuntu:24.04
ENV DEBIAN_FRONTEND=noninteractive
RUN apt-get update -qq && apt-get install -y -qq --no-install-recommends \
        verilator make g++ python3 ca-certificates \
        gcc-powerpc-linux-gnu binutils-powerpc-linux-gnu libc6-dev-powerpc-cross \
        qemu-user qemu-system-ppc seabios ipxe-qemu \
    && rm -rf /var/lib/apt/lists/*
WORKDIR /work/g3core
