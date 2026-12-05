FROM ubuntu:24.04

ENV DEBIAN_FRONTEND=noninteractive
ENV OPENWRT_REF=v24.10.8

RUN apt-get update && apt-get install -y --no-install-recommends \
      build-essential clang flex bison g++ gawk gcc-multilib g++-multilib \
      gettext git libncurses-dev libssl-dev python3 python3-setuptools \
      rsync swig unzip zlib1g-dev file wget ccache libelf-dev ca-certificates \
    && rm -rf /var/lib/apt/lists/*

WORKDIR /build
COPY . /build
RUN chmod +x scripts/*.sh

VOLUME ["/build/openwrt"]

CMD ["./scripts/build.sh"]
