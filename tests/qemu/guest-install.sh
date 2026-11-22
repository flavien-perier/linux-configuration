#!/bin/bash
# Flavien PERIER <perier@flavien.io>
# Install Arch Linux with arch.sh inside the QEMU live ISO (started by the archiso "script=" boot parameter)

set -Eeuo pipefail

exec > >(tee /dev/ttyS0) 2>&1

DISK="/dev/vda"
TEST_HOSTNAME="qemutest"
TEST_USERNAME="user"
TEST_PASSWORD="password"
ESP_PARTTYPE="c12a7328-f81f-11d2-ba4b-00a0c93ec93b"

FAILED=0

cmdline_param() {
    local NAME="$1"
    local PARAM

    for PARAM in $(cat /proc/cmdline)
    do
        case "$PARAM" in
            "$NAME="*)
                echo "${PARAM#*=}"
                return 0
                ;;
        esac
    done

    return 1
}

fail() {
    trap - ERR
    echo "QEMUTEST_INSTALL_FAIL: $1"
    sync
    sleep 2
    poweroff
    exit 1
}

trap 'fail "command failed at line $LINENO: $BASH_COMMAND"' ERR

check() {
    local DESCRIPTION="$1"
    shift

    if "$@"
    then
        echo "QEMUTEST_CHECK_OK: $DESCRIPTION"
    else
        echo "QEMUTEST_CHECK_FAIL: $DESCRIPTION"
        FAILED=1
    fi
}

fstab_has_type() {
    awk -v TYPE="$2" '$1 !~ /^#/ && $3 == TYPE { found = 1 } END { exit !found }' "$1"
}

install_boot_marker() {
    local ROOT="$1"
    local MODE="$2"

    cat << EOL > "$ROOT/etc/qemutest.conf"
MODE="$MODE"
TEST_FILE="/home/$TEST_USERNAME/test.txt"
TEST_OWNER="$TEST_USERNAME"
EOL

    cat << 'EOL' > "$ROOT/usr/local/bin/qemutest-boot-marker"
#!/bin/sh
. /etc/qemutest.conf

for i in $(seq 300)
do
    if pgrep -f lightdm-gtk-greeter > /dev/null
    then
        if [ "$MODE" = "create" ]
        then
            printf 'test123\n' > "$TEST_FILE"
            chown "$TEST_OWNER:$TEST_OWNER" "$TEST_FILE"
            sync
            echo "QEMUTEST_FILE_CREATED" > /dev/ttyS0
        elif [ "$(cat "$TEST_FILE" 2> /dev/null)" = "test123" ]
        then
            echo "QEMUTEST_FILE_OK" > /dev/ttyS0
        else
            echo "QEMUTEST_FILE_FAIL" > /dev/ttyS0
        fi

        echo "QEMUTEST_BOOT_OK" > /dev/ttyS0
        exit 0
    fi
    sleep 1
done

echo "QEMUTEST_BOOT_FAIL: LightDM greeter not running" > /dev/ttyS0
systemctl --no-pager status lightdm > /dev/ttyS0 2>&1
systemctl --no-pager --failed > /dev/ttyS0 2>&1
EOL
    chmod 755 "$ROOT/usr/local/bin/qemutest-boot-marker"

    cat << 'EOL' > "$ROOT/etc/systemd/system/qemutest-boot-marker.service"
[Unit]
Description=QEMU test boot marker
After=display-manager.service

[Service]
Type=oneshot
ExecStart=/usr/local/bin/qemutest-boot-marker
TimeoutStartSec=infinity

[Install]
WantedBy=multi-user.target
EOL
    arch-chroot "$ROOT" systemctl enable qemutest-boot-marker.service
}

main() {
    local BASE
    local RESET_DISK
    local ROOT

    BASE=$(cmdline_param qemutest.base) || fail "missing qemutest.base kernel parameter"
    RESET_DISK=$(cmdline_param qemutest.reset_disk) || RESET_DISK=1

    echo "QEMUTEST_STEP: download arch.sh from $BASE"
    curl -fsSL "$BASE/arch.sh" -o /root/arch.sh

    echo "QEMUTEST_STEP: run arch.sh (RESET_DISK=$RESET_DISK)"
    BASE_URL="$BASE" DESKTOP_FILES_URL="$BASE/desktop" \
        sh /root/arch.sh "$DISK" "$RESET_DISK" "$TEST_HOSTNAME" "$TEST_USERNAME" "$TEST_PASSWORD" "$TEST_PASSWORD"

    echo "QEMUTEST_STEP: check installation"
    ROOT=$(findmnt -rn -o TARGET,FSROOT -S /dev/mapper/system | awk '$2 == "/@" { print $1; exit }')
    [[ -n "$ROOT" ]] || fail "installed root filesystem is not mounted"

    check "EFI partition has the ESP type" test "$(lsblk -dno PARTTYPE "${DISK}1")" = "$ESP_PARTTYPE"
    check "swap is in fstab" fstab_has_type "$ROOT/etc/fstab" swap
    check "/tmp tmpfs is in fstab" fstab_has_type "$ROOT/etc/fstab" tmpfs
    check "btrfs subvolumes are in fstab" fstab_has_type "$ROOT/etc/fstab" btrfs
    check "grub.cfg exists" test -s "$ROOT/boot/grub/grub.cfg"
    check "GRUB EFI binary exists" test -f "$ROOT/boot/efi/EFI/arch-linux/grubx64.efi"
    check "UEFI boot entry exists" sh -c 'efibootmgr | grep -q arch-linux'
    check "user exists" grep -q "^$TEST_USERNAME:" "$ROOT/etc/passwd"
    check "user is in the sudo group" grep -qE "^sudo:.*[:,]$TEST_USERNAME(,|$)" "$ROOT/etc/group"
    check "hostname is set" grep -qx "$TEST_HOSTNAME" "$ROOT/etc/hostname"
    check "LightDM is enabled" test -L "$ROOT/etc/systemd/system/display-manager.service"
    check "XFCE configuration is in /etc/skel" test -f "$ROOT/etc/skel/.config/xfce4/xfconf/xfce-perchannel-xml/xfce4-panel.xml"
    check "XFCE configuration is in the user home" test -f "$ROOT/home/$TEST_USERNAME/.config/xfce4/xfconf/xfce-perchannel-xml/xfce4-panel.xml"

    [[ $FAILED -eq 0 ]] || fail "some checks failed"

    if [[ $RESET_DISK -eq 1 ]]
    then
        install_boot_marker "$ROOT" create
    else
        install_boot_marker "$ROOT" check
    fi

    echo "QEMUTEST_INSTALL_OK"
    sync
    sleep 2
    poweroff
}

main
