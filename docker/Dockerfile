FROM ubuntu:22.04
ARG DEBIAN_FRONTEND=noninteractive

RUN apt-get update && apt-get install -y \
      gawk wget git diffstat unzip texinfo gcc build-essential chrpath socat cpio \
      python3 python3-pip python3-pexpect xz-utils debianutils iputils-ping \
      python3-git python3-jinja2 libegl1-mesa libsdl1.2-dev python3-subunit \
      mesa-common-dev zstd liblz4-tool file locales libacl1 \
      tmux vim wpasupplicant openssl ca-certificates \
 && rm -rf /var/lib/apt/lists/*

RUN locale-gen en_US.UTF-8
ENV LANG=en_US.UTF-8 LC_ALL=en_US.UTF-8

# The latest stable kas version is 5.5 as of 2026/11/29
ARG KAS_VERSION=5.5
RUN pip3 install --no-cache-dir "kas==${KAS_VERSION}"

RUN useradd -m -u 1000 -s /bin/bash builder
USER builder
RUN git config --global --add safe.directory /repo \
 && git config --global url."https://git.openembedded.org/".insteadOf "git://git.openembedded.org/" \
 && git config --global url."https://git.yoctoproject.org/".insteadOf "git://git.yoctoproject.org/"

ENV KAS_WORK_DIR=/work \
    KAS_BUILD_DIR=/work/build \
    GITCONFIG_FILE=/home/builder/.gitconfig
