#!/bin/bash
# Flavien PERIER <perier@flavien.io>
# Test arch.sh in a QEMU virtual machine

set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
REPO_DIR=$(cd "$SCRIPT_DIR/../.." && pwd)

ISO_BASE_URL="https://geo.mirror.pkgbuild.com/iso/latest"
CACHE_DIR="${XDG_CACHE_HOME:-$HOME/.cache}/linux-configuration-tests"
ISO="$CACHE_DIR/archlinux-x86_64.iso"
OVMF_CODE="/usr/share/edk2/x64/OVMF_CODE.4m.fd"
OVMF_VARS="/usr/share/edk2/x64/OVMF_VARS.4m.fd"
INSTALL_TIMEOUT=3600
BOOT_TIMEOUT=900
PASSWORD_DELAY=20
# "password" typed with the "fr" keymap of the installed system, and with a US keymap as fallback
LUKS_PASSWORD_KEYS_FR="p q s s z o r d ret"
LUKS_PASSWORD_KEYS_US="p a s s w o r d ret"

WORK_DIR=""
HTTP_PID=""
QEMU_PID=""
TAIL_PID=""
MONITOR_PORT=""
SUCCESS=0

log() {
    echo -e "\033[1;34m==> $*\033[0m" >&2
}

die() {
    echo -e "\033[1;31mERROR: $*\033[0m" >&2
    exit 1
}

cleanup() {
    [[ -n "$TAIL_PID" ]] && kill "$TAIL_PID" 2>/dev/null || true
    [[ -n "$QEMU_PID" ]] && kill "$QEMU_PID" 2>/dev/null || true
    [[ -n "$HTTP_PID" ]] && kill "$HTTP_PID" 2>/dev/null || true

    if [[ -n "$WORK_DIR" ]]
    then
        if [[ $SUCCESS -eq 1 ]]
        then
            rm -rf "$WORK_DIR"
        else
            log "Working directory kept for debugging: $WORK_DIR"
        fi
    fi
}

check_requirements() {
    local COMMAND

    for COMMAND in qemu-system-x86_64 qemu-img bsdtar curl python3 sha256sum
    do
        command -v "$COMMAND" > /dev/null || die "$COMMAND not found"
    done

    [[ -f "$OVMF_CODE" && -f "$OVMF_VARS" ]] || die "OVMF firmware not found in /usr/share/edk2/x64 (package edk2-ovmf)"
    [[ -n "${DISPLAY:-}" || -n "${WAYLAND_DISPLAY:-}" ]] || die "a graphical session is needed to show the virtual machine"
    [[ -r /dev/kvm && -w /dev/kvm ]] || log "/dev/kvm not available: falling back to TCG emulation (very slow)"
}

prepare_iso() {
    local EXPECTED_SUM

    log "Checking the latest Arch Linux ISO"
    EXPECTED_SUM=$(curl -fsSL "$ISO_BASE_URL/sha256sums.txt" | awk '$2 == "archlinux-x86_64.iso" { print $1 }')
    [[ -n "$EXPECTED_SUM" ]] || die "cannot read the ISO checksum from $ISO_BASE_URL/sha256sums.txt"

    if [[ -f "$ISO" ]]
    then
        if [[ "$(sha256sum "$ISO" | cut -d ' ' -f 1)" == "$EXPECTED_SUM" ]]
        then
            log "Cached ISO is up to date and its checksum is valid"
            return
        fi
        log "A newer ISO is available (or the cached one is corrupted)"
    fi

    log "Downloading the latest Arch Linux ISO"
    curl -fL --progress-bar "$ISO_BASE_URL/archlinux-x86_64.iso" -o "$ISO.part"
    [[ "$(sha256sum "$ISO.part" | cut -d ' ' -f 1)" == "$EXPECTED_SUM" ]] || die "downloaded ISO checksum mismatch"
    mv "$ISO.part" "$ISO"
    log "ISO downloaded and checksum valid"
}

free_port() {
    python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])'
}

extract_boot_files() {
    local ENTRY
    local ENTRY_CONTENT
    local KERNEL_PATH
    local INITRD_PATH

    ENTRY=$(bsdtar -tf "$ISO" | grep -E '^loader/entries/.*linux\.conf$' | grep -v speech | sort | head -n 1) \
        || die "no systemd-boot entry found in the ISO"
    ENTRY_CONTENT=$(bsdtar -xOf "$ISO" "$ENTRY")

    KERNEL_PATH=$(echo "$ENTRY_CONTENT" | awk '$1 == "linux" { sub("^/", "", $2); print $2; exit }')
    INITRD_PATH=$(echo "$ENTRY_CONTENT" | awk '$1 == "initrd" && $2 ~ /initramfs/ { sub("^/", "", $2); print $2; exit }')
    BOOT_OPTIONS=$(echo "$ENTRY_CONTENT" | awk '$1 == "options" { $1 = ""; sub("^ ", ""); print; exit }')

    [[ -n "$KERNEL_PATH" && -n "$INITRD_PATH" && -n "$BOOT_OPTIONS" ]] || die "cannot parse $ENTRY"

    bsdtar -xf "$ISO" -C "$WORK_DIR" "$KERNEL_PATH" "$INITRD_PATH"
    KERNEL="$WORK_DIR/$KERNEL_PATH"
    INITRD="$WORK_DIR/$INITRD_PATH"
}

start_http_server() {
    local HTTP_PORT
    HTTP_PORT=$(free_port)

    python3 -m http.server --bind 127.0.0.1 --directory "$REPO_DIR" "$HTTP_PORT" > "$WORK_DIR/http.log" 2>&1 &
    HTTP_PID=$!

    # 10.0.2.2 is the host in the QEMU user network
    GUEST_BASE_URL="http://10.0.2.2:$HTTP_PORT"
}

monitor_command() {
    local FD

    exec {FD}<>"/dev/tcp/127.0.0.1/$MONITOR_PORT" || return 1
    printf '%s\n' "$1" >&"$FD"
    sleep 0.3
    exec {FD}>&-
}

type_keys() {
    local KEY

    for KEY in $1
    do
        monitor_command "sendkey $KEY" || true
    done
}

power_off_qemu() {
    local START=$SECONDS

    monitor_command "system_powerdown" || true
    while kill -0 "$QEMU_PID" 2>/dev/null && (( SECONDS - START < 90 ))
    do
        sleep 2
    done
    if kill -0 "$QEMU_PID" 2>/dev/null
    then
        monitor_command "quit" || kill "$QEMU_PID" 2>/dev/null || true
    fi
}

start_qemu() {
    local SERIAL_LOG="$1"
    shift

    local ACCEL=(-accel tcg -cpu max)
    if [[ -r /dev/kvm && -w /dev/kvm ]]
    then
        ACCEL=(-accel kvm -cpu host)
    fi

    MONITOR_PORT=$(free_port)
    : > "$SERIAL_LOG"

    qemu-system-x86_64 \
        -name "arch.sh test" \
        -machine q35 \
        "${ACCEL[@]}" \
        -m 4096 \
        -smp 2 \
        -drive if=pflash,format=raw,unit=0,readonly=on,file="$OVMF_CODE" \
        -drive if=pflash,format=raw,unit=1,file="$WORK_DIR/OVMF_VARS.fd" \
        -drive file="$WORK_DIR/disk.qcow2",format=qcow2,if=virtio \
        -nic user,model=virtio-net-pci \
        -device VGA,xres=1280,yres=720 \
        -display gtk,zoom-to-fit=on \
        -no-reboot \
        -monitor "tcp:127.0.0.1:$MONITOR_PORT,server,nowait" \
        -serial "file:$SERIAL_LOG" \
        "$@" &
    QEMU_PID=$!

    tail -n +1 -F "$SERIAL_LOG" --pid="$QEMU_PID" 2>/dev/null &
    TAIL_PID=$!
}

stop_tail() {
    sleep 1
    kill "$TAIL_PID" 2>/dev/null || true
    TAIL_PID=""
}

wait_install() {
    local START=$SECONDS

    while kill -0 "$QEMU_PID" 2>/dev/null
    do
        if (( SECONDS - START > INSTALL_TIMEOUT ))
        then
            power_off_qemu
            die "installation timed out after ${INSTALL_TIMEOUT}s"
        fi
        sleep 2
    done

    wait "$QEMU_PID" 2>/dev/null || true
    QEMU_PID=""
    stop_tail
}

wait_boot_result() {
    local SERIAL_LOG="$1"
    local START=$SECONDS
    local LAST_PASSWORD=0
    local PASSWORD_ATTEMPT=0

    until grep -q "QEMUTEST_BOOT_" "$SERIAL_LOG"
    do
        kill -0 "$QEMU_PID" 2>/dev/null || die "the virtual machine stopped before the end of the boot"
        (( SECONDS - START <= BOOT_TIMEOUT )) || die "boot timed out after ${BOOT_TIMEOUT}s"

        if (( SECONDS - START >= PASSWORD_DELAY && SECONDS - LAST_PASSWORD >= 30 ))
        then
            if (( PASSWORD_ATTEMPT % 2 == 0 ))
            then
                type_keys "$LUKS_PASSWORD_KEYS_FR"
            else
                type_keys "$LUKS_PASSWORD_KEYS_US"
            fi
            PASSWORD_ATTEMPT=$(( PASSWORD_ATTEMPT + 1 ))
            LAST_PASSWORD=$SECONDS
        fi

        sleep 2
    done

    grep -q "QEMUTEST_BOOT_OK" "$SERIAL_LOG" || die "boot failed, see $SERIAL_LOG"
}

install_arch() {
    local RESET_DISK="$1"
    local SERIAL_LOG="$WORK_DIR/install-reset$RESET_DISK.log"

    log "Installing Arch Linux with arch.sh (RESET_DISK=$RESET_DISK), serial log: $SERIAL_LOG"

    start_qemu "$SERIAL_LOG" \
        -cdrom "$ISO" \
        -kernel "$KERNEL" \
        -initrd "$INITRD" \
        -append "$BOOT_OPTIONS console=ttyS0,115200 cow_spacesize=2G script=$GUEST_BASE_URL/tests/qemu/guest-install.sh qemutest.base=$GUEST_BASE_URL qemutest.reset_disk=$RESET_DISK"

    wait_install

    grep -q "QEMUTEST_INSTALL_OK" "$SERIAL_LOG" || {
        grep -a "QEMUTEST_CHECK_FAIL\|QEMUTEST_INSTALL_FAIL" "$SERIAL_LOG" >&2 || true
        die "installation failed (RESET_DISK=$RESET_DISK), see $SERIAL_LOG"
    }
    log "Installation OK (RESET_DISK=$RESET_DISK)"
}

boot_and_create_file() {
    local SERIAL_LOG="$WORK_DIR/boot-format.log"

    log "Booting the installed system, serial log: $SERIAL_LOG"
    start_qemu "$SERIAL_LOG"
    wait_boot_result "$SERIAL_LOG"
    grep -q "QEMUTEST_FILE_CREATED" "$SERIAL_LOG" || die "/home/user/test.txt was not created, see $SERIAL_LOG"
    log "Boot OK, /home/user/test.txt created"

    power_off_qemu
    wait "$QEMU_PID" 2>/dev/null || true
    QEMU_PID=""
    stop_tail
}

boot_and_check_file() {
    local SERIAL_LOG="$WORK_DIR/boot-reset.log"

    log "Booting the reinstalled system, serial log: $SERIAL_LOG"
    start_qemu "$SERIAL_LOG"
    wait_boot_result "$SERIAL_LOG"
    grep -q "QEMUTEST_FILE_OK" "$SERIAL_LOG" || die "/home/user/test.txt is missing after the reinstallation, see $SERIAL_LOG"
    log "Boot OK, /home/user/test.txt survived the reinstallation"

    SUCCESS=1
    log "All tests passed"
    log "The virtual machine stays open for manual testing (user: user, password: password)."
    log "Close the QEMU window to finish."

    wait "$QEMU_PID" 2>/dev/null || true
    QEMU_PID=""
    stop_tail
}

main() {
    check_requirements

    mkdir -p "$CACHE_DIR"
    trap cleanup EXIT

    prepare_iso

    WORK_DIR=$(mktemp -d "$CACHE_DIR/run.XXXXXX")
    log "Working directory: $WORK_DIR"

    cp "$OVMF_VARS" "$WORK_DIR/OVMF_VARS.fd"
    qemu-img create -q -f qcow2 "$WORK_DIR/disk.qcow2" 20G

    extract_boot_files
    start_http_server

    install_arch 1
    boot_and_create_file
    install_arch 0
    boot_and_check_file
}

main
