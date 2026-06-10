"""
build_x86.py — Download, configure, and launch an Ubuntu 24.04 x86_64 QEMU VM.

Usage:
    python3 build_x86.py                  # uses x86_config.yaml in the same directory
    python3 build_x86.py --config path/to/x86_config.yaml
    python3 build_x86.py --dry-run        # print the qemu command without running it
"""

from argparse import ArgumentParser, ArgumentDefaultsHelpFormatter
import os
import platform
import shutil
import subprocess
import sys
import urllib.request
from pathlib import Path
import yaml
import tempfile

# ---------------------------------------------------------------------------
# Constants
# ---------------------------------------------------------------------------

UBUNTU_BASE_URL = "https://cloud-images.ubuntu.com/releases/24.04/release"
IMAGE_FILENAME = "ubuntu-24.04-server-cloudimg-amd64.img"
SEED_FILENAME = "seed.img"
QEMU_GITHUB_REPO = "https://github.com/qemu/qemu.git"
DEFAULT_CONFIG = Path(__file__).parent / "x86_config.yaml"

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

def log(msg: str):
    print(f"[build_x86] {msg}")

def error(msg: str):
    print(f"[build_x86] ERROR: {msg}", file=sys.stderr)
    sys.exit(1)

def run_subprocess(cmd: list[str]):
    try:
        log(f"Executing command: {' '.join(cmd)}")
        return subprocess.run(cmd, check=True, text=True)
    except subprocess.CalledProcessError as ex:
        error(ex.stderr)
        return None


# Progress bar for downloading files from web
def _download_with_progress(url: str, dest: Path):
    def _reporthook(count, block_size, total_size):
        if total_size > 0:
            pct = min(count * block_size * 100 // total_size, 100)
            prog_bar = "#" * (pct // 2)  # One # char = 2%
            print(f"\r  [{prog_bar:<50}] {pct:1d}%", end="", flush=True)
    urllib.request.urlretrieve(url, dest, reporthook=_reporthook)
    print()  # trailing newline

# ---------------------------------------------------------------------------
# Step 1 — Check prerequisites
# ---------------------------------------------------------------------------

def build_qemu_from_src(qemu_src_dir: Path, prefix_dir: Path, export_compile_commands: bool):
    # Clone QEMU repository, if not already present in qemu_src_dir
    os.chdir(qemu_src_dir)
    qemu_path = os.path.join(qemu_src_dir, 'qemu')
    if not os.path.exists(qemu_path):
        log(f'Cloning QEMU from repository: {QEMU_GITHUB_REPO}')
        run_subprocess(['git', 'clone', QEMU_GITHUB_REPO])
    else:
        log(f'Found QEMU repository in directory: {qemu_src_dir}')

    build_path = os.path.join(qemu_path, 'build')
    if not os.path.exists(build_path):
        os.mkdir(build_path)
    os.chdir(build_path)
    log(f'Entered build directory {build_path}')

    # Meson expects an absolute path for prefix directory, so resolve here
    prefix_dir = prefix_dir.resolve()
    max_cores = os.cpu_count() // 2 # decrease if too strenuous
    build_cmds = [
        ['../configure', '--disable-docs', f'--prefix={prefix_dir}'],
        ['make', '-j', str(max_cores)],
        ['make', 'install']
    ]

    # Modify build commands to include bear, if we want compile_commands.json
    if export_compile_commands:
        bear_path = shutil.which('bear')
        if bear_path is None:
            log('Warning: bear not found. compile_commands.json will not be generated')
        else:
            log(f'bear found at {bear_path}')
            build_cmds[0] = ['bear', '--'] + build_cmds[0]
            build_cmds[1] = ['bear', '--'] + build_cmds[1]

    for cmd in build_cmds:
        run_subprocess(cmd)

    log(f'Installed QEMU to {prefix_dir}. Consider adding this to your PATH with:\n\texport PATH={prefix_dir}/bin:$PATH')

    # Temporarily add to system path, so rest of script can find QEMU executables
    # Add it to the front of PATH, as to override a system install of QEMU
    sys.path.insert(0, str(os.path.join(prefix_dir, 'bin')))
    log(f"Temporarily modified $PATH to {':'.join(sys.path)}")


def check_prerequisites():
    REQUIRED_BINS = ["qemu-system-x86_64", "qemu-img"]
    log("Checking prerequisites…")
    missing = [b for b in REQUIRED_BINS if shutil.which(b) is None]
    if missing:
        error(
            f"Missing required binaries: {', '.join(missing)}\n"
            "  macOS:  brew install qemu\n"
            "  Ubuntu: sudo apt install qemu-system-x86 qemu-utils\n"
            "If QEMU is already installed, make sure the bin directory is in your $PATH"
        )
    # All binaries found, check which version we have
    version_out = subprocess.check_output(
        ["qemu-system-x86_64", "--version"], text=True
    ).splitlines()[0]
    log(f"Found: {version_out}")


# ---------------------------------------------------------------------------
# Step 2 — Download Ubuntu image and resize disk
# ---------------------------------------------------------------------------
def download_image(workdir: Path, disk_size: int):
    dest = workdir / IMAGE_FILENAME
    if dest.exists():
        log(f"Image already exists: {dest} — skipping download.")
        return dest

    url = f"{UBUNTU_BASE_URL}/{IMAGE_FILENAME}"
    log(f"Downloading {IMAGE_FILENAME}…")
    log(f"  Source: {url}")
    _download_with_progress(url, dest)

    # We want to make sure our OS image is in QCOW2 format
    # This is the default format for images downloaded off of UBUNTU_BASE_URL
    # If this changes (e.g. to raw .img), this will likely break the disk drivers
    res = subprocess.run(['file', str(dest)], capture_output=True, text=True, check=True)
    if 'qcow' not in res.stdout.lower():
        # Can't convert in place, create a tmp file and overwrite original img
        log('Downloaded images is not in QCOW2 format, converting')
        converted_img = dest.with_suffix('.qcow2')
        run_subprocess(['qemu-img', 'convert', '-O', 'qcow2', str(dest), str(converted_img)])
        dest.unlink(missing_ok=True)
        converted_img.replace(dest)
        converted_img.unlink(missing_ok=True)

    # Resize disk to prescribed size using qemu-img
    run_subprocess(['qemu-img', 'resize', str(dest), f'{disk_size}G'])
    log(f'Image resized to {disk_size} GB')
    return dest


# ---------------------------------------------------------------------------
# Step 3 — Create cloud-init seed image
# ---------------------------------------------------------------------------
def create_seed_image(cfg: dict, workdir: Path):
    seed = workdir / SEED_FILENAME
    if seed.exists():
        log(f"Seed image already exists: {seed} — skipping.")
        return seed

    log("Creating cloud-init seed image…")
    login_info = cfg.get('login', {})
    user, pwd = login_info.get(
        'user', 'ubuntu'), login_info.get('password', 'password')

    CLOUD_USER_DATA = f"""#cloud-config
users:
  - name: {user}
    sudo: ALL=(ALL) NOPASSWD:ALL
    groups: sudo
    shell: /bin/bash
    lock_passwd: false
chpasswd:
  list: |
    {user}:{pwd}
  expire: False
ssh_pwauth: True
"""
    CLOUD_META_DATA = """instance-id: qemu-x86-01
local-hostname: ubuntu-x86
"""

    # Write user-data and meta-data to temp files
    with tempfile.TemporaryDirectory() as tmp:
        user_data = Path(tmp) / "user-data"
        meta_data = Path(tmp) / "meta-data"
        user_data.write_text(CLOUD_USER_DATA)
        meta_data.write_text(CLOUD_META_DATA)

        os_name = platform.system()

        if os_name == "Darwin":
            _create_seed_macos(seed, user_data, meta_data)
        elif os_name == "Linux":
            _create_seed_linux(seed, user_data, meta_data)
        else:
            error(f"Unsupported host OS for seed creation: {os_name}")

    log(f"  Written: {seed}")
    return seed


def _create_seed_macos(seed: Path, user_data: Path, meta_data: Path):
    """Use hdiutil (built-in on macOS) to create a FAT12 CIDATA volume."""
    # hdiutil appends ".dmg" automatically, so temporarily swap out .img for .dmg
    # We'll change it back at the end
    tmp_dmg = seed.with_suffix('.dmg')

    try:
        # Create disk image, add in cloud-config files, detach
        run_subprocess([
            "hdiutil", "create",
            "-size",    "10m",
            "-fs",      "MS-DOS",
            "-volname", "CIDATA",
            "-o",       str(tmp_dmg),
        ])

        result = subprocess.run([
            "hdiutil", "attach",
            "-mountrandom", "/tmp",   # avoid collisions with other CIDATA volumes
            str(tmp_dmg)
        ], check=True, text=True, capture_output=True)

        # parse mount point from hdiutil output (last whitespace-delimited field of the FAT line)
        mount_point = None
        for line in result.stdout.splitlines():
            if "FAT" in line or "MS-DOS" in line or "/tmp/" in line:
                mount_point = line.strip().split()[-1]
                log(f'Temporarily mounted drive to location: {mount_point}')
                break
        if mount_point is None:
            error("Could not determine hdiutil mount point.")

        shutil.copy(user_data, Path(mount_point) / "user-data")
        shutil.copy(meta_data, Path(mount_point) / "meta-data")

        run_subprocess(["hdiutil", "detach", mount_point])

        # We can't convert in-place, so create a tmp file
        converted_dmg = seed.parent / 'seed-converted.dmg'
        run_subprocess([
            "hdiutil", "convert", str(tmp_dmg),
            "-format", "UDRO",        # UDRO = read-only raw
            "-o",      str(converted_dmg),
        ])

        # Rewrite final file to initial seed path
        converted_dmg.replace(seed)

    finally:
        tmp_dmg.unlink(missing_ok=True)
        converted_dmg.unlink(missing_ok=True)


def _create_seed_linux(seed: Path, user_data: Path, meta_data: Path):
    """
    Use cloud-localds (cloud-utils package) on Linux.
    
    Probably the same procedure as _create_seed_macos, but uses whatever the host OS's
    disk creation utility instead.
    """
    if shutil.which("cloud-localds") is None:
        error(
            "cloud-localds not found.\n"
            "  Install it with: sudo apt install cloud-utils"
        )
    run_subprocess(["cloud-localds", str(seed), str(user_data), str(meta_data)])

# ---------------------------------------------------------------------------
# Step 4 — Load machine config and build QEMU command
# ---------------------------------------------------------------------------


def load_config(config_path: Path):
    if not config_path.exists():
        error(f"Config file not found: {config_path}")
    with config_path.open() as f:
        cfg = yaml.safe_load(f)
    log(f"Loaded config: {config_path}")
    return cfg


def build_qemu_command(cfg: dict, image: Path, seed: Path):
    m = cfg.get("machine", {})
    cpu = cfg.get("cpu", {})
    mem = cfg.get("memory", {})
    smp = cfg.get("smp", {})
    net = cfg.get("network", {})
    dsk = cfg.get("disk", {})
    dsp = cfg.get("display", {})

    accel = m.get("accel", "tcg")
    tb_size = m.get("tb_size", 512)
    machine_val = m.get("type", "q35")
    if accel == "tcg":
        accel_args = [f"-accel tcg,tb-size={tb_size}"]
    else:
        if accel == 'kvm' and platform.system() != 'Linux':
            error('KVM accelerator can only be used on Linux hosts')
        accel_args = [f'-accel {accel}']

    host_port = net.get("host_port", 2222)
    net_id = "net0"

    cmd = [
        "qemu-system-x86_64",
        f"-machine {machine_val}",
        f"-cpu {cpu.get('model', 'qemu64')}",
        f"-m {mem.get('ram', '2G')}",
        f"-smp {smp.get('cpus', 2)}",
        *accel_args,
        f"-device {net.get('device', 'virtio-net-pci')},netdev={net_id}",
        f"-netdev user,id={net_id},hostfwd=tcp::{host_port}-:22",
        f"-drive if={dsk.get('if', 'virtio')},format={dsk.get('format', 'qcow2')},file={image}",
        f"-drive if=virtio,format=raw,file={seed}",
    ]

    if dsp.get("nographic", True):
        cmd.append("-nographic")

    return cmd


def main():
    parser = ArgumentParser(
        description="Build and launch a QEMU x86_64 Ubuntu VM.",
        formatter_class=ArgumentDefaultsHelpFormatter)
    parser.add_argument(
        "--config", type=Path, default=DEFAULT_CONFIG,
        help="Path to x86_config.yaml",
    )
    parser.add_argument(
        "--workdir", type=Path, default=Path.cwd(),
        help="Directory for downloaded image and seed",
    )
    parser.add_argument(
        "--dry-run", action="store_true",
        help="Print the QEMU command without executing it",
    )
    parser.add_argument(
        "--qemu-src-dir", type=Path, default=Path.cwd(),
        help="Directory to install QEMU from source into",
    )
    parser.add_argument(
        '--export-compile-commands', action="store_true",
        help='Export compile_commands.json using Bear'

    )
    parser.add_argument(
        '--disk-size', type=int,
        help='Disk size (in GB) for Ubuntu image',
        default=10
    )
    parser.add_argument(
        '--prefix-dir', type=Path,
        help='Prefix directory for QEMU install',
        default=os.path.join(str(Path.home()), '.local')
    )
    args = parser.parse_args()

    # Create necessary dirs, so we don't run into DNE errors later
    args.workdir.mkdir(parents=True, exist_ok=True)
    args.prefix_dir.mkdir(parents=True, exist_ok=True)

    log(f"Host OS   : {platform.system()} {platform.machine()}")
    log(f"Work dir  : {args.workdir}")
    log(f"Prefix dir: {args.prefix_dir}")

    build_qemu_from_src(args.qemu_src_dir, args.prefix_dir, args.export_compile_commands)
    check_prerequisites()
    image = download_image(args.workdir, args.disk_size)
    cfg = load_config(args.config)
    seed = create_seed_image(cfg, args.workdir)
    cmd = build_qemu_command(cfg, image, seed)

    log("QEMU command:")
    print("  " + " \\\n    ".join(cmd))

    if args.dry_run:
        log("Dry run — exiting without launching VM.")
        return

    log("Launching VM… (Ctrl-A X to quit when using -nographic)")
    os.execvp(cmd[0], cmd)   # replace current process


if __name__ == "__main__":
    main()
