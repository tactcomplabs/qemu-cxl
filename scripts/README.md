# Overview
This folder contains build scripts for downloading and configuring QEMU virtual machines. At present, these have been tested on MacOS and Linux
hosts.

## Build Instructions
Install the necessary packages using your system's package manager:
```bash
sudo apt install
pkg-config \
libffi-dev \ 
zliblg-dev \
bison \ 
libslirp-dev \ 
cmake \ 
liblglib-2.0-dev \ 
ninja-build
```
Create a Python virtual environment. You may need to install `python3.XX-venv` if your system's version of `python` does not have
this preinstalled.
```bash
python3 -m venv ".venv"
source .venv/bin/activate
pip install pyyaml
```
Create a `build_config.yaml` file or use one of the presets in the `configs` directory. This configures the settings for the guest 
machine (e.g. system resources, login credentials, and machine information). Run the build with:
```bash
python3 build_x86.py --config /path/to/config.yaml --prefix-dir /path/to/install-prefix
```
Run `python3 build_x86.py --help` for the full list of CLI options. The script should output the full command for launching 
the virtual machine.
