#!/usr/bin/env bash
set -euo pipefail
cd "${GITHUB_WORKSPACE:?}"
source target/kernel-test-bins.env
test "$(id -u)" = 0
grep -q ' virtme\.' /proc/cmdline
test "$(uname -r)" = "${HONK_CI_EXPECTED_KERNEL:?}"
modprobe -a tun veth bridge sch_ingress cls_bpf nf_tables
mountpoint -q /sys/fs/bpf || mount -t bpf bpf /sys/fs/bpf
ack=control::tests::tcp_binding::netns_tcp_final_ack_after_retirement
"$HONK_CORE_TEST_BIN" "$ack" --exact --ignored --list --format terse | grep -Fx "$ack: test"
"$HONK_CORE_TEST_BIN" "$ack" --exact --ignored --test-threads=1 | tee target/ack.log
grep -F "test $ack ... ok" target/ack.log
