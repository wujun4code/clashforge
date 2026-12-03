#!/usr/bin/env bash
# Runner side: no host networking changes. Never boot or write the base directly.
set -euo pipefail
umask 077
base=/home/jun/vms/openwrt/openwrt-new.qcow2
d=${RUNNER_TEMP:?}/cf-qemu-${GITHUB_RUN_ID:?}-${GITHUB_RUN_ATTEMPT:?}
name=cf-e2e-$GITHUB_RUN_ID-$GITHUB_RUN_ATTEMPT
owned() {
    [[ -f $d/pid && ! -L $d && -O $d ]] || return 1
    read -r pid < "$d/pid"; [[ $pid =~ ^[1-9][0-9]*$ && -r /proc/$pid/cmdline ]] || return 1
    grep -Fzxq -- "$name" /proc/"$pid"/cmdline && grep -Fzxq -- "file=$d/disk,if=virtio,format=qcow2" /proc/"$pid"/cmdline
}
case ${1:-} in
 start)
    mkdir -m 700 "$d"
    qemu-img create -q -f qcow2 -F qcow2 -b "$base" "$d/disk"
    qemu-system-x86_64 -name "$name" -machine type=q35,accel=kvm -cpu host -smp 2 -m 512M \
        -drive "file=$d/disk,if=virtio,format=qcow2" -netdev user,id=n,hostfwd=tcp:127.0.0.1:2222-:22 \
        -device virtio-net-pci,netdev=n -serial "file:$d/console" -display none -daemonize -pidfile "$d/pid"
    for ((i=0;i<40;i++)); do
        owned || { echo 'Lost owned QEMU guest'; exit 1; }
        if ssh -n -o BatchMode=yes -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile="$d/hosts" -o ConnectTimeout=2 -p 2222 root@127.0.0.1 'test -f /etc/openwrt_release && grep -Eq "QEMU|Standard PC" /sys/class/dmi/id/product_name /sys/class/dmi/id/sys_vendor && touch /tmp/e2e-owned-overlay' 2>/dev/null; then
            echo 'verified=true' >> "$GITHUB_OUTPUT"; exit 0
        fi
        sleep 1
    done
    echo 'Owned OpenWrt overlay did not become ready'; exit 1 ;;
 stop)
    [[ -e $d ]] || exit 0
    [[ -O $d && ! -L $d && -d $d ]] || exit 1
    if [[ -e $d/pid ]]; then
        owned || { echo 'Unknown QEMU ownership; refusing signaling or disk removal'; exit 1; }
        kill -TERM "$pid"
        for ((i=0;i<50;i++)); do owned || break; sleep 0.2; done
        if owned; then echo 'Owned QEMU has not exited'; exit 1; fi
    fi
    # A live drive still held by QEMU must not be unlinked on ambiguous PID state.
    if [[ -f $d/disk ]]; then qemu-img check -q "$d/disk"; fi
    rm -f -- "$d/disk" "$d/console" "$d/hosts" "$d/pid"; rmdir "$d"
    echo 'PASS disposed owned OpenWrt overlay' ;;
 *) exit 2 ;;
esac
