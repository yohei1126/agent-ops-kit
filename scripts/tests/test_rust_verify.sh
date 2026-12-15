#!/usr/bin/env bash
# Tests for scripts/rust-verify.sh and scripts/lib/rust-unsafe-scan.sh.
# Most cases use a fake cargo and a fake rustup on PATH, so they need no Rust
# toolchain. Cases that run the real cargo against the fixture crates under
# scripts/tests/fixtures/rust-verify run only when cargo, rustfmt, and clippy
# are installed and RUST_VERIFY_REAL_CARGO is not 0. Bash 3.2 compatible.
set -u

repo_root="$(cd "$(dirname "$0")/../.." && pwd)"
tool="$repo_root/scripts/rust-verify.sh"
fixtures="$repo_root/scripts/tests/fixtures/rust-verify"

pass=0
fail=0
work_tmp="$(cd "$(mktemp -d "${TMPDIR:-/tmp}/test_rust_verify.XXXXXX")" && pwd -P)"
fake_bin="$work_tmp/bin"
argv_file="$work_tmp/argv"
env_file="$work_tmp/env"
summary="$work_tmp/summary.md"
err_file="$work_tmp/stderr"
mkdir -p "$fake_bin"
trap 'rm -rf "$work_tmp"' EXIT

ok() { pass=$((pass + 1)); printf 'ok   %s\n' "$1"; }
bad() { fail=$((fail + 1)); printf 'FAIL %s: %s\n' "$1" "$2"; }

# The fakes log their arguments and the env the stages set, then exit with
# FAKE_RC (default 0).
cat > "$fake_bin/cargo" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${FAKE_ARGV:-/dev/null}"
printf 'PROPTEST_CASES=%s RUSTFLAGS=%s\n' "${PROPTEST_CASES:-}" "${RUSTFLAGS:-}" >> "${FAKE_ENV:-/dev/null}"
exit "${FAKE_RC:-0}"
EOF
cp "$fake_bin/cargo" "$fake_bin/rustup"
chmod +x "$fake_bin/cargo" "$fake_bin/rustup"

# run_fake ARGS...: runs the tool with fakes first on PATH; sets rc.
run_fake() {
  : > "$argv_file"
  : > "$env_file"
  : > "$summary"
  rc=0
  PATH="$fake_bin:$PATH" FAKE_ARGV="$argv_file" FAKE_ENV="$env_file" \
    bash "$tool" --summary "$summary" "$@" > /dev/null 2> "$err_file" || rc=$?
}

# expect NAME WANT_RC WANT_ARGV: checks the exit code and the single logged cargo line.
expect() {
  local name="$1" want_rc="$2" want_argv="$3" got
  got="$(cat "$argv_file")"
  if [ "$rc" -eq "$want_rc" ] && [ "$got" = "$want_argv" ]; then
    ok "$name"
  else
    bad "$name" "rc=$rc argv=[$got] want rc=$want_rc argv=[$want_argv]"
  fi
}

# rc_is NAME WANT_RC: checks only the exit code.
rc_is() {
  if [ "$rc" -eq "$2" ]; then ok "$1"; else bad "$1" "rc=$rc want $2: $(cat "$err_file")"; fi
}

summary_has() {
  if grep -q -- "$2" "$summary"; then ok "$1"; else bad "$1" "summary lacks [$2]: $(cat "$summary")"; fi
}

work="$work_tmp/crate"
mkdir -p "$work"

run_fake --stage fmt --dir "$work"
expect "1: fmt checks formatting" 0 "fmt --all -- --check"

run_fake --stage clippy --dir "$work"
expect "2: clippy denies warnings on all targets" 0 "clippy --all-targets -- -D warnings"

run_fake --stage clippy --dir "$work" --features "a b" --all-features --locked
expect "3: clippy passes features, all-features, and locked" 0 \
  "clippy --all-targets --all-features --features a,b --locked -- -D warnings"

run_fake --stage check --dir "$work"
expect "4: check runs on all targets" 0 "check --all-targets"
if grep -q -- '-D warnings' "$env_file"; then ok "4: check denies warnings through RUSTFLAGS"; else bad "4: RUSTFLAGS" "$(cat "$env_file")"; fi

run_fake --stage test --dir "$work" --features x
expect "5: test passes features" 0 "test --features x"

rc=0
: > "$argv_file"
PATH="$fake_bin:$PATH" FAKE_ARGV="$argv_file" FAKE_RC=101 bash "$tool" --stage test --dir "$work" --summary "$summary" > /dev/null 2> "$err_file" || rc=$?
rc_is "6: a failing cargo command fails the stage" 1
summary_has "6: failure is recorded in the summary" 'FAIL\*\* test'

# proptest needs a proptest dependency, and sets PROPTEST_CASES.
mkdir -p "$work_tmp/with-pt" "$work_tmp/without-pt"
printf '[dev-dependencies]\nproptest = "1"\n' > "$work_tmp/with-pt/Cargo.toml"
printf '[package]\nname = "x"\n' > "$work_tmp/without-pt/Cargo.toml"
run_fake --stage proptest --dir "$work_tmp/with-pt" --proptest-cases 64
expect "7: proptest runs cargo test" 0 "test"
if grep -q 'PROPTEST_CASES=64' "$env_file"; then ok "7: proptest sets PROPTEST_CASES"; else bad "7: PROPTEST_CASES" "$(cat "$env_file")"; fi
run_fake --stage proptest --dir "$work_tmp/without-pt"
expect "8: proptest without the dependency fails closed and runs nothing" 1 ""
printf '[dev-dependencies.proptest]\nversion = "1"\n' > "$work_tmp/without-pt/Cargo.toml"
run_fake --stage proptest --dir "$work_tmp/without-pt"
rc_is "8: a [dev-dependencies.proptest] table counts as a dependency" 0

run_fake --stage miri --dir "$work"
expect "9: miri defaults to the nightly toolchain" 0 "+nightly miri test"
run_fake --stage miri --dir "$work" --toolchain nightly-2026-12-01 --features f
expect "10: miri accepts a dated toolchain and features" 0 "+nightly-2026-12-01 miri test --features f"

run_fake --stage mutants --dir "$work"
expect "11: mutants defaults" 0 "mutants --jobs 2"
printf 'diff\n' > "$work_tmp/m.diff"
run_fake --stage mutants --dir "$work" --mutants-jobs 4 --mutants-timeout 90 \
  --mutants-file 'src/**/*.rs' --mutants-file 'lib/*.rs' --mutants-in-diff "$work_tmp/m.diff" --features f
expect "12: mutants passes jobs, timeout, files, diff, features" 0 \
  "mutants --jobs 4 --timeout 90 --in-diff $work_tmp/m.diff --file src/**/*.rs --file lib/*.rs --features f"
run_fake --stage mutants --dir "$work" --mutants-in-diff "$work_tmp/missing.diff"
rc_is "13: mutants with a missing diff file is a usage error" 2
rc=0
PATH="$fake_bin:$PATH" FAKE_ARGV="$argv_file" FAKE_RC=2 bash "$tool" --stage mutants --dir "$work" --summary "$summary" > /dev/null 2> "$err_file" || rc=$?
rc_is "14: missed mutants (cargo-mutants exit 2) fail the stage" 1

run_fake --stage install-mutants --dir "$work" --mutants-version 27.1.0
expect "15: install-mutants pins the version" 0 "install cargo-mutants --locked --version 27.1.0"
run_fake --stage install-mutants --dir "$work"
rc_is "15: install-mutants without a version is a usage error" 2

run_fake --stage setup --dir "$work" --toolchain nightly --components miri,rust-src
expect "16: setup installs the toolchain and makes it default" 0 \
  "toolchain install nightly --profile minimal --component miri,rust-src
default nightly"

# Invalid options fail with exit 2 before any command runs.
for case_args in \
  "--stage fmt --toolchain stable;rm" \
  "--stage clippy --features \$(id)" \
  "--stage clippy --features a;b" \
  "--stage proptest --proptest-cases 0" \
  "--stage mutants --mutants-jobs x" \
  "--stage mutants --mutants-timeout 1s" \
  "--stage unsafe --unsafe-policy loose" \
  "--stage bogus" \
  "--stage fmt --nope" \
  "--stage" \
  ""; do
  # shellcheck disable=SC2086
  run_fake --dir "$work" $case_args
  if [ "$rc" -eq 2 ] && [ ! -s "$argv_file" ]; then ok "17: rejects [$case_args]"; else bad "17: [$case_args]" "rc=$rc argv=$(cat "$argv_file")"; fi
done
run_fake --stage fmt --dir "$work_tmp/no-such-dir"
rc_is "17: a missing directory is a usage error" 2

# Unsafe scan.
run_fake --stage unsafe --dir "$fixtures/plain"
rc_is "18: forbid policy fails on a documented unsafe block" 1
run_fake --stage unsafe --dir "$fixtures/plain" --unsafe-policy document
rc_is "19: document policy accepts a SAFETY comment" 0
run_fake --stage unsafe --dir "$fixtures/good"
rc_is "20: forbid policy passes a crate with no unsafe" 0
run_fake --stage unsafe --dir "$fixtures/plain" --unsafe-policy off
rc_is "21: off skips the scan" 0
summary_has "21: skip is recorded" 'SKIP\*\* unsafe'

mkdir -p "$work_tmp/uns/src" "$work_tmp/uns/target"
cat > "$work_tmp/uns/src/lib.rs" <<'EOF'
#![deny(unsafe_op_in_unsafe_fn)]
// the word unsafe in a comment is fine
pub fn a() {
    let _ = 1; // unsafe in a trailing comment is fine
}
EOF
printf 'pub fn t() { unsafe { } }\n' > "$work_tmp/uns/target/skip.rs"
mkdir -p "$work_tmp/uns/.agent-ops-kit"
printf 'pub fn t() { unsafe { } }\n' > "$work_tmp/uns/.agent-ops-kit/skip.rs"
run_fake --stage unsafe --dir "$work_tmp/uns"
rc_is "22: comments, lint names, target/, and the kit checkout are ignored" 0
cat > "$work_tmp/uns/src/lib.rs" <<'EOF'
pub fn a() {
    let x = 1;
    let y = 2;
    let z = 3;
    // SAFETY: too far away
    let w = 4;
    let v = 5;
    let _ = (x, y, z, w, v);
    unsafe { }
}
EOF
run_fake --stage unsafe --dir "$work_tmp/uns" --unsafe-policy document
rc_is "23: a SAFETY comment more than three lines above does not count" 1
cat > "$work_tmp/uns/src/lib.rs" <<'EOF'
/// # Safety
/// The caller upholds the contract.
pub unsafe fn a() {}



unsafe impl Send for A {}
EOF
run_fake --stage unsafe --dir "$work_tmp/uns" --unsafe-policy document
rc_is "24: unsafe impl without SAFETY fails even when an unsafe fn is documented" 1

# Verdict: every enabled stage must report success; disabled stages must be skipped.
verdict() {
  : > "$summary"
  rc=0
  env -i PATH="$PATH" "$@" bash "$tool" --stage verdict --summary "$summary" > /dev/null 2> "$err_file" || rc=$?
}
verdict RESULT_STATIC=success RESULT_TEST=success RESULT_PROPTEST=skipped
rc_is "25: verdict passes when required jobs pass and optional jobs are skipped" 0
verdict RESULT_STATIC=success RESULT_TEST=failure
rc_is "26: a failed required job fails the verdict" 1
verdict RESULT_STATIC=success
rc_is "27: a missing required result fails closed" 1
verdict RESULT_STATIC=success RESULT_TEST=success ENABLE_MIRI=true RESULT_MIRI=skipped
rc_is "28: an enabled job that was skipped fails the verdict" 1
verdict RESULT_STATIC=success RESULT_TEST=success ENABLE_MUTANTS=true RESULT_MUTANTS=success
rc_is "29: an enabled job that passed is accepted" 0
verdict RESULT_STATIC=success RESULT_TEST=success RESULT_MUTANTS=cancelled
rc_is "30: a job that ran although disabled fails the verdict" 1
summary_has "30: the verdict summary names the problem" 'not enabled but job result is cancelled'

# Real cargo against the fixtures.
have_real=0
if [ "${RUST_VERIFY_REAL_CARGO:-1}" != 0 ] && command -v cargo > /dev/null 2>&1 \
  && cargo fmt --version > /dev/null 2>&1 && cargo clippy --version > /dev/null 2>&1; then
  have_real=1
fi
if [ "$have_real" -eq 1 ]; then
  export CARGO_TARGET_DIR="$work_tmp/target"
  real() {
    rc=0
    : > "$summary"
    bash "$tool" --summary "$summary" "$@" > /dev/null 2> "$err_file" || rc=$?
  }
  real --stage fmt --dir "$fixtures/plain"; rc_is "31: real fmt passes the plain fixture" 0
  real --stage clippy --dir "$fixtures/plain"; rc_is "32: real clippy passes the plain fixture" 0
  real --stage check --dir "$fixtures/plain"; rc_is "33: real check passes the plain fixture" 0
  real --stage test --dir "$fixtures/plain"; rc_is "34: real test passes the plain fixture" 0
  real --stage fmt --dir "$fixtures/bad-fmt"; rc_is "35: real fmt fails the bad-fmt fixture" 1
  real --stage clippy --dir "$fixtures/bad-clippy"; rc_is "36: real clippy fails the bad-clippy fixture" 1
  real --stage test --dir "$fixtures/bad-test"; rc_is "37: real test fails the bad-test fixture" 1
else
  printf 'skip real cargo cases (cargo, rustfmt, or clippy missing, or RUST_VERIFY_REAL_CARGO=0)\n'
fi

printf '\n%d passed, %d failed\n' "$pass" "$fail"
if [ "$fail" -ne 0 ]; then
  exit 1
fi
exit 0
