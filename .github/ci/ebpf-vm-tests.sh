#!/usr/bin/env bash
set -euo pipefail

repo=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd -P)
source "${CARGO_TARGET_DIR:?}/kernel-test-bins.env"
test -x "$HONK_CORE_TEST_BIN"
test -x "$HONK_DATAPATH_TEST_BIN"
test -x "$HONK_NFQUEUE_TEST_BIN"
test -x "$HONK_OUTBOUND_TEST_BIN"
test -x "$HONK_XSK_TEST_BIN"
test -x "$HONK_XDP_DAEMON"

cd "$repo"
test "$(id -u)" -eq 0
read -r cmdline </proc/cmdline
[[ " $cmdline " == *' virtme.'* ]]
kernel=$(uname -r)
printf 'Guest uname -r: %s\n' "$kernel" >> "${GITHUB_STEP_SUMMARY:?}"
test "$kernel" = "${HONK_CI_EXPECTED_KERNEL:?}"
test -d "/lib/modules/$kernel"
modprobe -a tun veth bonding bridge sch_ingress cls_bpf nf_tables nfnetlink_queue nft_queue 8021q macsec
test -e /sys/fs/cgroup/cgroup.controllers
test -r "${HONK_ROUTING_TEST_OBJECT:?}"
if ! mountpoint -q /sys/fs/bpf; then
  mount -t bpf bpf /sys/fs/bpf
fi
test "$(stat -f -c %T /sys/fs/bpf)" = bpf_fs

log_dir="${GITHUB_WORKSPACE:?}/target/vm-tests/${HONK_CI_VM_LANE:?}"
mkdir -p "$log_dir"
# Start this run's logs fresh: gates append with tee -a and the unrun report reads every log.
find "$log_dir" -type f \( -name '*.log' -o -name 'hang-*.txt' \) -delete
rm -rf "$log_dir/complete"
log_owners="$log_dir/log-owners.tsv"
: > "$log_owners"
# A hung gate prints nothing before the step timeout; record every task's
# state and kernel stack first so the uploaded guest output shows where.
# Each gate gets its own timer, so a long keep-going run is not mistaken for a hang.
watchdog=
start_watchdog() {
  local name=$1
  # Its own session, so stopping the group takes the sleep with it.
  setsid bash -c '
    sleep 2100
    echo 1 > /proc/sys/kernel/sysrq
    echo t > /proc/sysrq-trigger
    dmesg > "$1/hang-dmesg-$2.txt"
    ps -eo pid,ppid,stat,wchan:32,etime,args > "$1/hang-ps-$2.txt"
  ' _ "$log_dir" "$name" </dev/null >/dev/null 2>&1 &
  watchdog=$!
}
# vng waits for the console to close, so the watchdog and its sleep must not
# hold it or outlive the gate.
stop_watchdog() {
  test -n "$watchdog" || return 0
  kill -- "-$watchdog" 2>/dev/null || true
  wait "$watchdog" 2>/dev/null || true
  watchdog=
}
trap stop_watchdog EXIT

# Run one gate to completion whatever it prints or returns, and record it. The body runs
# in a subshell with errexit and pipefail so it stops at its own first failing command
# but never ends the run; leftover state is why gates after a failure are marked.
gates_tsv="$log_dir/gates.tsv"
printf 'name\tstatus\tseconds\tafter_failure\n' > "$gates_tsv"
failed_gates=0
gate() {
  local name=$1 status after=no started=$SECONDS
  shift
  if test "$failed_gates" -gt 0; then after=yes; fi
  printf '::group::gate %s\n' "$name"
  start_watchdog "$name"
  set +e
  ( set -euo pipefail; "$@" )
  status=$?
  set -e
  stop_watchdog
  printf '::endgroup::\n'
  printf '%s\t%s\t%s\t%s\n' "$name" "$status" "$((SECONDS - started))" "$after" >> "$gates_tsv"
  if test "$status" -ne 0; then
    failed_gates=$((failed_gates + 1))
    printf 'GATE FAILED: %s (exit %s)\n' "$name" "$status"
  fi
  return 0
}

gate_summary() {
  local name status seconds after
  printf '\nGate summary\n'
  tail -n +2 "$gates_tsv" | while IFS=$'\t' read -r name status seconds after; do
    printf '%-6s %-60s %5ss%s\n' "$(test "$status" -eq 0 && echo PASS || echo FAIL)" "$name" "$seconds" \
      "$(test "$after" = yes && echo '  (after an earlier failure)')"
  done
  printf '%s gate(s) failed\n' "$failed_gates"
}

host_smoke() {
  HONK_XDP_DAEMON="$HONK_XDP_DAEMON" \
  bash "$repo/.github/ci/host-daemon-smoke.sh" \
    "${HONK_CI_HOST_INPUTS:?}" "${HONK_CI_HOST_INPUTS_SHA256:?}" \
    2>&1 | tee "$log_dir/honk-host-daemon.log"
}
test -x "$HONK_IO_LIB_TEST_BIN"
test -x "$HONK_IO_ALLOC_TEST_BIN"

# check_listed <bin> <name> [libtest args...]: the exact name lists as one test. The list
# command's own status counts, not only what it prints.
check_listed() {
  local bin=$1 name=$2 listed
  shift 2
  listed=$("$bin" "$name" --exact "$@" --list --format terse) || {
    printf 'listing %s failed\n' "$name" >&2
    return 1
  }
  test "$listed" = "$name: test"
}
marked_test() {
  local bin=$1 name=$2 marker=$3 log="$log_dir/$3.log"
  check_listed "$bin" "$name"
  shift 3
  printf '%s\t%s\n' "$bin" "$log" >> "$log_owners"
  "$@" "$bin" "$name" --exact --nocapture --test-threads=1 2>&1 | tee "$log"
  if grep -Fq SKIPPED_HOST_UNAVAILABLE "$log"; then return 1; fi
  grep -Fwq "$marker" "$log"
  grep -Fq 'test result: ok. 1 passed; 0 failed; 0 ignored;' "$log"
}
# Exact checks keep the substring-selected runs from silently omitting a case.
list_exact() {
  local bin=$1 name
  shift
  for name in "$@"; do
    check_listed "$bin" "$name" --ignored
  done
}
# run_ignored <log> <bin> <libtest args...>: one ignored-test run, output to the log and console.
run_ignored() {
  local log=$1 bin=$2
  shift 2
  printf '%s\t%s\n' "$bin" "$log" >> "$log_owners"
  "$bin" "$@" --ignored --test-threads=1 2>&1 | tee -a "$log"
}
# Report the ignored tests of every gate binary that no gate output shows as run. It never
# fails the run: some of them are ignored for reasons other than needing a kernel. A log a gate
# wrote through run_ignored or marked_test is tied to its binary (log-owners.tsv); every other
# log, including the per-case logs under complete/, can only be matched by test name against
# all binaries, so a same-named test in two binaries counts as run in both.
unrun_report() {
  local var bin name count listed log owner ran unrun="$log_dir/unrun-ignored.txt" table=
  local names="$log_dir/ran-names.txt" binary_only="$log_dir/ran-by-binary.txt"
  : > "$unrun"
  printf '\nIgnored tests that no gate ran (results of untied logs are matched by name only)\n'
  # Names run per log, found anywhere under the run's log tree.
  : > "$names"
  : > "$binary_only"
  while IFS= read -r -d '' log; do
    owner=$(awk -F'\t' -v l="$log" '$2 == l { print $1; exit }' "$log_owners")
    { grep -hE '^test [^ ]+ \.\.\. ' "$log" || true; } | { grep -v ' \.\.\. ignored' || true; } | awk '{print $2}' |
      if test -n "$owner"; then awk -v o="$owner" '{ print o "\t" $0 }' >> "$binary_only"; else cat >> "$names"; fi
  done < <(find "$log_dir" -type f -name '*.log' -print0)
  for var in HONK_CORE_TEST_BIN HONK_DATAPATH_TEST_BIN HONK_NFQUEUE_TEST_BIN HONK_OUTBOUND_TEST_BIN \
      HONK_XSK_TEST_BIN HONK_IO_LIB_TEST_BIN HONK_IO_ALLOC_TEST_BIN; do
    bin=${!var}
    if ! listed=$("$bin" --ignored --list --format terse 2>/dev/null); then
      printf '%-28s unknown (listing failed)\n' "$var"
      table+="| $var | unknown |"$'\n'
      continue
    fi
    ran="$log_dir/ran-$var.txt"
    { awk -F'\t' -v b="$bin" '$1 == b { print $2 }' "$binary_only"; cat "$names"; } | sort -u > "$ran"
    count=0
    while IFS= read -r name; do
      name=${name%: test}
      if ! grep -Fxq -- "$name" "$ran"; then
        printf '%s\t%s\n' "$var" "$name" >> "$unrun"
        count=$((count + 1))
      fi
    done < <(grep -E ': test$' <<<"$listed" || true)
    printf '%-28s %s\n' "$var" "$count"
    table+="| $var | $count |"$'\n'
  done
  printf '\n### Ignored tests that no gate ran\n\nResults in logs not tied to a binary are matched by test name only.\n\n| binary | count |\n| --- | ---: |\n%s' "$table" >> "$GITHUB_STEP_SUMMARY"
  printf 'List: %s\n' "$unrun"
}
# The verdict comes from gates.tsv alone. The report is extra output: any error in it only warns.
finish() {
  local failed
  gate_summary
  if test "${1:-}" = report; then
    set +e
    ( set -euo pipefail; unrun_report )
    test $? -eq 0 || printf 'WARNING: the unrun-ignored-tests report failed; the gate result is unchanged\n'
    set -e
  fi
  failed=$(awk -F'\t' 'NR > 1 && $2 != 0 { n++ } END { print n + 0 }' "$gates_tsv") || failed=1
  test "$failed" -eq 0
}

case ${HONK_CI_HOST_SELECTION:?} in
  all) ;;
  host-ct-reply|host-pname|rawip-host-egress|tunnel-host-egress) gate host-smoke host_smoke; finish; exit ;;
  *) exit 2 ;;
esac

ack=control::tests::tcp_binding::netns_tcp_final_ack_after_retirement
gate list-final-ack list_exact "$HONK_CORE_TEST_BIN" "$ack"
gate final-ack run_ignored "$log_dir/final-ack.log" "$HONK_CORE_TEST_BIN" "$ack" --exact
finish
