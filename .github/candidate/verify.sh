#!/usr/bin/env bash
set -euo pipefail
export CARGO_PROFILE_TEST_DEBUG=0 CARGO_PROFILE_DEV_DEBUG=0
features=ebpf,rprx,clash-api,native-api
args=(--locked -p honk-core --no-default-features --features "$features" --message-format=json)
mkdir -p target
executable() {
  jq -ser --arg name "$1" '[.[]|select(.reason=="compiler-artifact" and .target.name==$name and .executable!=null)|.executable]|unique|if length==1 then .[0] else error("missing binary") end'
}
daemon=$(cargo build "${args[@]}" --bin honk-core | executable honk-core)
core=$(cargo test "${args[@]}" --lib --no-run | executable honk_core)
printf 'HONK_CORE_TEST_BIN=%q\nHONK_XDP_DAEMON=%q\n' "$core" "$daemon" >target/kernel-test-bins.env
for suite in dns::transport:: native_api::store:: native_api::config::tests::database; do
  "$core" "$suite" --test-threads=2 | tee target/suite.log
  grep -E 'test result: ok\. [1-9]' target/suite.log >>"$GITHUB_STEP_SUMMARY"
done
cp "$RUNNER_TEMP/candidate/guest.sh" .github/ci/ebpf-vm-tests.sh
HONK_KERNEL_TEST_BINS_PREBUILT=1 .github/ci/run-vm-gate.sh floor
grep -F 'netns_tcp_final_ack_after_retirement ... ok' target/ack.log
