#!/usr/bin/env bash
set -euo pipefail

usage() {
    echo "Usage: $0 --arch <rv|x86> --os <openEuler|ubuntu> [--dry-run]"
    echo 'ORIGINSIGN_STORE selects the artifact directory. BOOT_DISK, BOOT_CODE and BOOT_VARS override individual inputs.'
    echo 'SSH_PORT defaults to 12055 on 127.0.0.1. Use SSH_PORT=0 to disable forwarding.'
    echo 'X86_ACCEL selects kvm or tcg (default: kvm when available).'
    echo 'RISCV_CPU overrides the RISC-V QEMU CPU model and extensions.'
    echo 'Each run uses a temporary VARS copy and disk snapshot.'
}

die() { echo "[ERROR] $*" >&2; exit 1; }

arch= os= dry_run=false
while (( $# )); do
    case "$1" in
        -a|--arch) [[ $# -ge 2 ]] || die "$1 requires a value"; arch=$2; shift 2 ;;
        -o|--os) [[ $# -ge 2 ]] || die "$1 requires a value"; os=$2; shift 2 ;;
        --dry-run) dry_run=true; shift ;;
        -h|--help) usage; exit 0 ;;
        *) die "Unknown option: $1" ;;
    esac
done

case "$arch:$os" in
    rv:openEuler) image=openeuler-riscv; qemu=qemu-system-riscv64 ;;
    x86:openEuler) image=openeuler-x86; qemu=qemu-system-x86_64 ;;
    x86:ubuntu) image=ubuntu-x86; qemu=qemu-system-x86_64 ;;
    *) usage >&2; die "Unsupported architecture and OS: $arch:$os" ;;
esac

lab_dir=$(cd "$(dirname "$0")" && pwd -P)
store=${ORIGINSIGN_STORE:-$lab_dir/_store}
code=${BOOT_CODE:-$store/ovmf/${arch}code.fd}
vars=${BOOT_VARS:-$store/ovmf/${arch}vars.fd}
disk=${BOOT_DISK:-$store/images/$image.img}
for file in "$code" "$vars" "$disk"; do
    [[ -f "$file" && -r "$file" && -s "$file" ]] || die "Missing or unreadable artifact: $file"
done

ssh_port=${SSH_PORT:-12055}
[[ "$ssh_port" =~ ^(0|[1-9][0-9]{0,4})$ ]] && (( ssh_port <= 65535 )) || die 'Invalid SSH_PORT'
netdev=user,id=net0
if (( ssh_port )); then
    netdev+=",hostfwd=tcp:127.0.0.1:$ssh_port-:22"
fi

if ! "$dry_run"; then
    command -v "$qemu" >/dev/null || die "Missing command: $qemu"
    run_dir=$(mktemp -d)
    trap 'rm -rf -- "$run_dir"' EXIT
    cp --reflink=auto --sparse=always -- "$vars" "$run_dir/vars.fd"
    vars=$run_dir/vars.fd
fi

# QEMU uses doubled commas for literal commas in option values.
code=${code//,/,,}
vars=${vars//,/,,}
disk=${disk//,/,,}
cmd=("$qemu" -nographic -no-reboot -m 4G -netdev "$netdev" -device virtio-net-pci,netdev=net0)
if [[ "$arch" == x86 ]]; then
    accel=${X86_ACCEL:-}
    if [[ -z "$accel" ]]; then
        accel=tcg
        if [[ -r /dev/kvm && -w /dev/kvm ]]; then accel=kvm; fi
    fi
    case "$accel" in
        kvm) cpu=host ;;
        tcg) cpu=max ;;
        *) die 'X86_ACCEL must be kvm or tcg' ;;
    esac
    cmd+=(-machine q35,smm=on -accel "$accel" -cpu "$cpu" -smp 4
          -vga std -device virtio-rng-pci -nodefaults -serial mon:stdio
          -boot menu=on,splash-time=0
          -drive "if=pflash,format=raw,readonly=on,file=$code"
          -drive "if=pflash,format=raw,file=$vars"
          -drive "if=ide,format=raw,snapshot=on,file=$disk")
else
    cmd+=(-machine virt,pflash0=pflash0,pflash1=pflash1,acpi=off
          -cpu "${RISCV_CPU:-rva23s64,sv39=on,zkr=true,zbb=on,zknh=on}" -smp 1
          -object rng-random,filename=/dev/urandom,id=rng0
          -device virtio-vga -device virtio-rng-device,rng=rng0
          -device virtio-blk-device,drive=disk0
          -device qemu-xhci -usb -device usb-kbd
          -blockdev "node-name=pflash0,driver=file,read-only=on,filename=$code"
          -blockdev "node-name=pflash1,driver=file,filename=$vars"
          -drive "id=disk0,format=raw,snapshot=on,file=$disk,if=none"
          -fw_cfg "name=opt/org.originsign/utc-epoch,string=$(date -u +%s)")
fi

if "$dry_run"; then
    printf '%q ' "${cmd[@]}"
    printf '\n'
    exit 0
fi
"${cmd[@]}"
