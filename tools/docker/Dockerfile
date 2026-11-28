# Build environment for iBox without a Linux machine or WSL distribution:
#   docker build -t ibox-tc -f tools/docker/Dockerfile .
#   docker run --rm -v "$PWD:/src" -v ibox-build:/build ibox-tc
# The "ibox-build" volume keeps compiled objects and the HTTPS key between builds.
FROM ubuntu:24.04
RUN apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
        ca-certificates curl git xz-utils openssl make python3 zlib1g libtinfo6 libxml2 \
    && rm -rf /var/lib/apt/lists/* \
    && curl -fsSL -o /usr/bin/ldid https://github.com/ProcursusTeam/ldid/releases/download/v2.1.5-procursus8/ldid_linux_x86_64 \
    && chmod 755 /usr/bin/ldid
COPY tools/setup-toolchain.sh /tmp/setup-toolchain.sh
RUN IBOX_TC_ROOT=/opt/ibox-tc bash /tmp/setup-toolchain.sh
ENV IBOX_TC=/opt/ibox-tc/toolchain/linux/iphone/bin \
    IBOX_SDK=/opt/ibox-tc/sdks/iPhoneOS10.3.sdk \
    IBOX_BUILD=/build \
    LDID=/usr/bin/ldid
WORKDIR /src
CMD ["bash", "/src/build.sh"]
