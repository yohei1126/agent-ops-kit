#!/usr/bin/env bash
set -u

repo_root="$(cd "$(dirname "$0")/../.." && pwd)"
checker="$repo_root/scripts/license-check.sh"
gate="$repo_root/scripts/dev-loop-gate.sh"
bash_bin="${BASH:-bash}"
work_tmp="$(cd "$(mktemp -d "${TMPDIR:-/tmp}/license-check.XXXXXX")" && pwd -P)"
trap 'rm -rf "$work_tmp"' EXIT

pass=0
fail=0
out=""
err=""
status=0

ok() {
  pass=$((pass + 1))
  printf 'PASS %s\n' "$1"
}

bad() {
  fail=$((fail + 1))
  printf 'FAIL %s: %s\n' "$1" "$2"
}

expect_status() {
  if [ "$status" -eq "$2" ]; then
    ok "$1"
  else
    bad "$1" "expected exit $2, got $status; stdout: $out; stderr: $err"
  fi
}

expect_out() {
  case "$out" in
    *"$2"*) ok "$1" ;;
    *) bad "$1" "stdout missing: $2; got: $out" ;;
  esac
}

expect_err() {
  case "$err" in
    *"$2"*) ok "$1" ;;
    *) bad "$1" "stderr missing: $2; got: $err" ;;
  esac
}

run_check() {
  local dir="$1"
  shift
  case "$#" in
    0)
      out="$(CARGO_HOME="$dir/cargo" LICENSE_CHECK_PYTHON_PATH="$dir/site-packages" \
        "$bash_bin" "$checker" --root "$dir" 2>"$work_tmp/stderr")"
      ;;
    1)
      out="$(CARGO_HOME="$dir/cargo" LICENSE_CHECK_PYTHON_PATH="$dir/site-packages" \
        "$bash_bin" "$checker" --root "$dir" "$1" 2>"$work_tmp/stderr")"
      ;;
    2)
      out="$(CARGO_HOME="$dir/cargo" LICENSE_CHECK_PYTHON_PATH="$dir/site-packages" \
        "$bash_bin" "$checker" --root "$dir" "$1" "$2" 2>"$work_tmp/stderr")"
      ;;
    *)
      printf 'test helper accepts at most two options\n' >&2
      exit 2
      ;;
  esac
  status=$?
  err="$(cat "$work_tmp/stderr")"
}

run_gate() {
  local dir="$1"
  out="$(CARGO_HOME="$dir/cargo" LICENSE_CHECK_PYTHON_PATH="$dir/site-packages" \
    "$bash_bin" "$gate" --repo "$dir" --check license-allowlist 2>"$work_tmp/stderr")"
  status=$?
  err="$(cat "$work_tmp/stderr")"
}

make_rust() {
  local dir="$1"
  local license="$2"
  local manifest

  mkdir -p "$dir/cargo/registry/src/index/demo-rust-1.0.0"
  cat > "$dir/Cargo.toml" <<'EOF'
[package]
name = "fixture-app"
version = "0.1.0"
EOF
  cat > "$dir/Cargo.lock" <<'EOF'
[[package]]
name = "fixture-app"
version = "0.1.0"

[[package]]
name = "demo-rust"
version = "1.0.0"
source = "registry+fixture"
EOF
  manifest="$dir/cargo/registry/src/index/demo-rust-1.0.0/Cargo.toml"
  if [ "$license" = NONE ]; then
    cat > "$manifest" <<'EOF'
[package]
name = "demo-rust"
version = "1.0.0"
EOF
  else
    printf '[package]\nname = "demo-rust"\nversion = "1.0.0"\nlicense = "%s"\n' \
      "$license" > "$manifest"
  fi
}

set_rust_license() {
  printf '[package]\nname = "demo-rust"\nversion = "1.0.0"\nlicense = "%s"\n' \
    "$2" > "$1/cargo/registry/src/index/demo-rust-1.0.0/Cargo.toml"
}

make_python_metadata() {
  local dir="$1"
  local folder="$2"
  local name="$3"
  local version="$4"
  local kind="$5"
  local value="$6"
  local metadata="$dir/site-packages/$folder.dist-info/METADATA"

  mkdir -p "$(dirname "$metadata")"
  printf 'Metadata-Version: 2.1\nName: %s\nVersion: %s\n' \
    "$name" "$version" > "$metadata"
  case "$kind" in
    expression) printf 'License-Expression: %s\n' "$value" >> "$metadata" ;;
    legacy) printf 'License: %s\n' "$value" >> "$metadata" ;;
    classifier) printf 'Classifier: %s\n' "$value" >> "$metadata" ;;
    none) ;;
  esac
}

make_typescript() {
  local dir="$1"
  local mode="$2"

  mkdir -p "$dir"
  printf '{"name":"fixture-app","version":"1.0.0"}\n' > "$dir/package.json"
  case "$mode" in
    allowed)
      cat > "$dir/package-lock.json" <<'EOF'
{
  "lockfileVersion": 3,
  "packages": {
    "": {"name":"fixture-app","version":"1.0.0","license":"GPL-3.0-only"},
    "node_modules/demo-ts": {"version":"2.0.0","license":"MIT"},
    "node_modules/skipped-link": {"version":"3.0.0","link":true}
  }
}
EOF
      ;;
    disallowed)
      cat > "$dir/package-lock.json" <<'EOF'
{
  "lockfileVersion": 3,
  "packages": {
    "": {"name":"fixture-app","version":"1.0.0"},
    "node_modules/demo-ts": {
      "version":"2.0.0",
      "licenses":[{"type":"GPL-3.0-only"}]
    }
  }
}
EOF
      ;;
    unknown)
      cat > "$dir/package-lock.json" <<'EOF'
{
  "lockfileVersion": 2,
  "packages": {
    "": {"name":"fixture-app","version":"1.0.0"},
    "node_modules/demo-ts": {"version":"2.0.0"}
  }
}
EOF
      ;;
  esac
}

mkdir -p "$work_tmp/empty"
run_check "$work_tmp/empty" --help
expect_status "help exits zero" 0
expect_out "help names detection order" "Rust, Python, TypeScript"
expect_out "help names default allowlist" "MIT Apache-2.0 BSD-2-Clause BSD-3-Clause ISC"
expect_out "help requires allowlisted WITH exceptions" "WITH exception must itself be in the"
expect_out "help documents offline fixtures" "Offline fixtures:"

run_check "$work_tmp/empty"
expect_status "no manifest exits two" 2
expect_err "no manifest explains the error" "no supported manifest found"

run_check "$work_tmp/empty" --not-an-option
expect_status "unknown option exits two" 2
expect_err "unknown option is named" "unknown option: --not-an-option"

rust_allowed="$work_tmp/rust-allowed"
make_rust "$rust_allowed" MIT
run_check "$rust_allowed"
expect_status "Rust allowed license passes" 0
expect_out "Rust summary counts dependencies only" "license-check: rust: 1 packages checked"

rust_disallowed="$work_tmp/rust-disallowed"
make_rust "$rust_disallowed" GPL-3.0-only
run_check "$rust_disallowed"
expect_status "Rust disallowed license fails" 1
expect_err "Rust violation names package and license" \
  "license-check: rust demo-rust 1.0.0: license GPL-3.0-only is not in the allowlist"

run_check "$rust_disallowed" --allow "GPL-3.0-only"
expect_status "custom allow option permits listed license" 0

allow_file="$work_tmp/custom.allowlist"
cat > "$allow_file" <<'EOF'
# Fixture-specific exception
GPL-3.0-only
EOF
run_check "$rust_disallowed" --allow-file "$allow_file"
expect_status "custom allow file permits listed license" 0

set_rust_license "$rust_disallowed" '(GPL-3.0-only OR MIT) AND Apache-2.0'
run_check "$rust_disallowed"
expect_status "SPDX parentheses OR and AND pass when allowed" 0

set_rust_license "$rust_disallowed" 'MIT AND GPL-3.0-only'
run_check "$rust_disallowed"
expect_status "SPDX AND fails when one side is disallowed" 1
expect_err "SPDX AND violation names full expression" "license MIT AND GPL-3.0-only is not in the allowlist"

set_rust_license "$rust_disallowed" 'GPL-3.0-only/MIT'
run_check "$rust_disallowed"
expect_status "old-style slash acts as OR" 0

set_rust_license "$rust_disallowed" 'Apache-2.0 WITH LLVM-exception'
run_check "$rust_disallowed"
expect_status "WITH rejects an exception missing from the allowlist" 1

run_check "$rust_disallowed" --allow "Apache-2.0 LLVM-exception"
expect_status "WITH passes when its base and exception are allowed" 0

with_allow_file="$work_tmp/with.allowlist"
cat > "$with_allow_file" <<'EOF'
Apache-2.0
LLVM-exception
EOF
run_check "$rust_disallowed" --allow-file "$with_allow_file"
expect_status "WITH exception can be allowed by an allow file" 0

set_rust_license "$rust_disallowed" 'MIT WITH any-exception'
run_check "$rust_disallowed"
expect_status "WITH rejects an unknown exception with an allowed base" 1

set_rust_license "$rust_disallowed" 'GPL-3.0-only WITH LLVM-exception'
run_check "$rust_disallowed" --allow "MIT LLVM-exception"
expect_status "WITH rejects a disallowed base with an allowed exception" 1

set_rust_license "$rust_disallowed" '(MIT OR GPL-3.0-only) WITH LLVM-exception'
run_check "$rust_disallowed"
expect_status "WITH applies to a parenthesized expression and rejects an unlisted exception" 1

run_check "$rust_disallowed" --allow "MIT LLVM-exception"
expect_status "WITH applies to a parenthesized expression and accepts a listed exception" 0

set_rust_license "$rust_disallowed" '(GPL-3.0-only) WITH LLVM-exception'
run_check "$rust_disallowed" --allow "MIT LLVM-exception"
expect_status "WITH does not make a disallowed parenthesized base allowed" 1

set_rust_license "$rust_disallowed" 'GPL-3.0-only OR MIT WITH LLVM-exception'
run_check "$rust_disallowed" --allow "MIT LLVM-exception"
expect_status "WITH binds tighter than OR when its exception is listed" 0

run_check "$rust_disallowed" --allow "MIT"
expect_status "WITH binds tighter than OR when its exception is unlisted" 1

set_rust_license "$rust_disallowed" 'apache-2.0 WITH llvm-EXCEPTION'
run_check "$rust_disallowed" --allow "APACHE-2.0 LlVm-ExCePtIoN"
expect_status "WITH exception comparison ignores case" 0

for malformed_with in \
  'MIT WITH' \
  'MIT WITH LLVM-exception extra' \
  'WITH MIT' \
  'MIT WITH WITH LLVM-exception' \
  'MIT WITH (LLVM-exception)' \
  'MIT WITH OR Apache-2.0' \
  'MIT WITH AND Apache-2.0' \
  'MIT OR Apache-2.0 WITH' \
  'MIT WITH LLVM-exception)' \
  '(MIT WITH LLVM-exception'
do
  set_rust_license "$rust_disallowed" "$malformed_with"
  run_check "$rust_disallowed" --allow "MIT Apache-2.0 LLVM-exception"
  expect_status "malformed WITH fails: $malformed_with" 1
done

set_rust_license "$rust_disallowed" 'mit'
run_check "$rust_disallowed"
expect_status "SPDX comparison ignores case" 0

rust_unknown="$work_tmp/rust-unknown"
make_rust "$rust_unknown" NONE
run_check "$rust_unknown"
expect_status "Rust missing license fails" 1
expect_err "Rust unknown license is named" \
  "license-check: rust demo-rust 1.0.0: license UNKNOWN"

python_allowed="$work_tmp/python-allowed"
mkdir -p "$python_allowed"
cat > "$python_allowed/pyproject.toml" <<'EOF'
[project]
name = "fixture-app"
version = "1.0.0"
dependencies = ["Demo_Python"]
EOF
cat > "$python_allowed/requirements.txt" <<'EOF'
-r requirements-extra.txt
EOF
printf 'extra-python==3.0.0\n' > "$python_allowed/requirements-extra.txt"
make_python_metadata "$python_allowed" demo_python-2.0.0 demo-python 2.0.0 expression Apache-2.0
make_python_metadata "$python_allowed" extra_python-3.0.0 extra-python 3.0.0 classifier \
  'License :: OSI Approved :: MIT License'
run_check "$python_allowed"
expect_status "Python allowed metadata and includes pass" 0
expect_out "Python summary counts both dependency sources" "license-check: python: 2 packages checked"

python_disallowed="$work_tmp/python-disallowed"
mkdir -p "$python_disallowed"
printf 'demo-python==2.0.0\n' > "$python_disallowed/requirements.txt"
make_python_metadata "$python_disallowed" demo_python-2.0.0 demo-python 2.0.0 legacy GPL-3.0-only
run_check "$python_disallowed"
expect_status "Python disallowed license fails" 1
expect_err "Python violation names package and license" \
  "license-check: python demo-python 2.0.0: license GPL-3.0-only is not in the allowlist"

python_unknown="$work_tmp/python-unknown"
mkdir -p "$python_unknown"
printf 'demo-python\n' > "$python_unknown/requirements.txt"
make_python_metadata "$python_unknown" demo_python-2.0.0 demo-python 2.0.0 none ''
run_check "$python_unknown"
expect_status "Python missing license fails" 1
expect_err "Python unknown license is named" \
  "license-check: python demo-python 2.0.0: license UNKNOWN"

ts_allowed="$work_tmp/ts-allowed"
make_typescript "$ts_allowed" allowed
run_check "$ts_allowed"
expect_status "TypeScript allowed license passes" 0
expect_out "TypeScript skips root and linked entries" "license-check: typescript: 1 packages checked"

ts_disallowed="$work_tmp/ts-disallowed"
make_typescript "$ts_disallowed" disallowed
run_check "$ts_disallowed"
expect_status "TypeScript legacy disallowed license fails" 1
expect_err "TypeScript violation names package and license" \
  "license-check: typescript demo-ts 2.0.0: license GPL-3.0-only is not in the allowlist"

ts_unknown="$work_tmp/ts-unknown"
make_typescript "$ts_unknown" unknown
run_check "$ts_unknown"
expect_status "TypeScript missing license fails" 1
expect_err "TypeScript unknown license is named" \
  "license-check: typescript demo-ts 2.0.0: license UNKNOWN"

ts_no_lock="$work_tmp/ts-no-lock"
mkdir -p "$ts_no_lock"
printf '{"name":"fixture-app"}\n' > "$ts_no_lock/package.json"
run_check "$ts_no_lock"
expect_status "TypeScript missing lockfile exits two" 2
expect_err "TypeScript missing lockfile is explained" "requires package-lock.json"

multi="$work_tmp/multi"
make_rust "$multi" MIT
cat > "$multi/pyproject.toml" <<'EOF'
[project]
dependencies = [
  "demo-python>=2.0",
]
EOF
make_python_metadata "$multi" demo_python-2.0.0 demo-python 2.0.0 expression BSD-3-Clause
make_typescript "$multi" allowed
run_check "$multi"
expect_status "all ecosystems pass together" 0
summary="$(printf '%s\n' "$out" | grep 'packages checked')"
expected_summary='license-check: rust: 1 packages checked
license-check: python: 1 packages checked
license-check: typescript: 1 packages checked'
if [ "$summary" = "$expected_summary" ]; then
  ok "ecosystems are checked in deterministic order"
else
  bad "ecosystems are checked in deterministic order" "got: $summary"
fi

git -C "$ts_allowed" init -q
run_gate "$ts_allowed"
expect_status "gate license check passes clean fixture" 0
expect_out "gate returns checker success summary" "license-check: typescript: 1 packages checked"

git -C "$ts_disallowed" init -q
run_gate "$ts_disallowed"
expect_status "gate license check returns violation" 1
expect_err "gate preserves violation details" \
  "license-check: typescript demo-ts 2.0.0: license GPL-3.0-only is not in the allowlist"

out="$("$bash_bin" "$gate" --help 2>"$work_tmp/stderr")"
status=$?
err="$(cat "$work_tmp/stderr")"
expect_status "gate help still exits zero" 0
expect_out "gate help lists license check id" "license-allowlist"

printf '\n%s passed, %s failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
