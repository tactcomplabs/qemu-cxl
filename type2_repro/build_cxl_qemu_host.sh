#!/bin/bash

git clone -b zhi/vfio-cxl-qemu-host https://github.com/zhiwang-nvidia/qemu.git cxl-qemu-host
cd cxl-qemu-host && mkdir build && cd build
mkdir -p $HOME/.local/cxl-qemu-host
bear -- ../configure --disable-docs --prefix=$HOME/.local/cxl-qemu-host
bear -- make -j 16
make install
