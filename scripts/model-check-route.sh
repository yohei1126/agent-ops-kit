#!/usr/bin/env bash
# model-check-route.sh: tiered model-check routing, diff filtering and chunking,
# lane fallback without retrying finish_reason=length, added-lines-only secret
# scanning, and advisory vs blocking result classification.
#
# Reuses policy/rules skip-model-check and gemini-batch.input-scan via
# scripts/policy-eval.sh rather than maintaining a second policy table.
# Bash 3.2 compatible.
set -u

script="model-check-route"
self_dir="$(cd "$(dirname "$0")" && pwd)"
repo_root="$(cd "$self_dir/.." && pwd)"
policy_eval="$self_dir/policy-eval.sh"
default_policy="$repo_root/policy/rules"
active_tmpd=""
cleanup_tmpd() { if [ -n "${active_tmpd:-}" ]; then rm -rf "$active_tmpd"; fi; }
trap cleanup_tmpd EXIT

usage() {
  cat <<'EOF'
Usage: scripts/model-check-route.sh <command> [options]

Commands:
  tier             Decide skip|light|full from changed paths, diff size, and CI state.
  prepare          Strip lockfiles/generated/renames, choose kimi vs gemini-batch-flash,
                   and split >60 KB diffs by file into <=40 KB chunks.
  run-lanes        Run ordered model-check lanes; never retry on finish_reason=length.
  scan-diff        Run pre-submit secret scan on added (+) lines only of a unified diff.
  classify-result  Classify a model check result as advisory or blocking.

Run "scripts/model-check-route.sh <command> --help" for command options.
EOF
}

die() {
  printf '%s: %s\n' "$script" "$1" >&2
  exit "${2:-1}"
}

is_uint() {
  case "${1:-}" in
    '' | *[!0-9]*) return 1 ;;
  esac
  return 0
}

to_lower() {
  printf '%s' "$1" | LC_ALL=C tr '[:upper:]' '[:lower:]'
}

file_bytes() {
  wc -c < "$1" | tr -d '[:space:]'
}

# ---- path classifiers -----------------------------------------------------

is_lockfile() {
  local base
  base="$(basename "$1")"
  case "$base" in
    package-lock.json | yarn.lock | pnpm-lock.yaml | Cargo.lock | go.sum | poetry.lock | uv.lock | Gemfile.lock | composer.lock | flake.lock)
      return 0
      ;;
  esac
  return 1
}

manifest_expected_lockfile() {
  local base
  base="$(basename "$1")"
  case "$base" in
    package.json) printf '%s\n' "package-lock.json yarn.lock pnpm-lock.yaml" ;;
    Cargo.toml) printf '%s\n' "Cargo.lock" ;;
    go.mod) printf '%s\n' "go.sum" ;;
    pyproject.toml) printf '%s\n' "poetry.lock uv.lock" ;;
    Gemfile) printf '%s\n' "Gemfile.lock" ;;
    composer.json) printf '%s\n' "composer.lock" ;;
    flake.nix) printf '%s\n' "flake.lock" ;;
    *) return 1 ;;
  esac
  return 0
}

is_generated_path() {
  local lp
  lp="$(to_lower "$1")"
  case "$lp" in
    *.pb.go | *.generated.* | *_generated.* | *.gen.go | *.gen.ts | *.min.js | *.min.css | *.snap | dist/* | */dist/* | build/* | */build/*)
      return 0
      ;;
  esac
  return 1
}

is_test_path() {
  local lp base
  lp="$(to_lower "$1")"
  base="$(basename "$lp")"
  case "$lp" in
    tests/* | */tests/* | test/* | */test/* | __tests__/* | */__tests__/*)
      return 0
      ;;
  esac
  case "$base" in
    test_* | *_test.* | *.test.* | *.spec.*)
      return 0
      ;;
  esac
  return 1
}

is_security_or_public_api_path() {
  local lp
  lp="$(to_lower "$1")"
  case "$lp" in
    *crypto* | *cipher* | *tls* | *jwt* | *oauth* | api/* | */api/* | *openapi* | *swagger* | *.proto | *.graphql | *public-api* | *public_api*)
      return 0
      ;;
  esac
  return 1
}

is_doc_path() {
  local p="$1" pfile="$2" out
  out="$("$policy_eval" --policy "$pfile" --action skip-model-check --resource "$p" 2>/dev/null || true)"
  case "$out" in
    "ALLOW mcr.allow.docs"* | "ALLOW mcr.allow.readme"* | "ALLOW mcr.allow.scripts-readme"*)
      return 0
      ;;
  esac
  case "$p" in
    docs/*.md)
      case "$out" in
        "DENY mcr.deny."*) return 1 ;;
        *) return 0 ;;
      esac
      ;;
  esac
  return 1
}

# Check policy/rules skip-model-check for mcr.deny.* forbid rules.
# Prints the matching rule id and returns 0 when denied by mcr.deny.*.
check_mcr_deny() {
  local p="$1" pfile="$2" out rule
  out="$("$policy_eval" --policy "$pfile" --action skip-model-check --resource "$p" 2>/dev/null || true)"
  case "$out" in
    "DENY mcr.deny."*)
      rule="${out#DENY }"
      rule="${rule%% *}"
      printf '%s\n' "$rule"
      return 0
      ;;
  esac
  return 1
}

# ---- diff splitting & filtering -------------------------------------------

# Split a unified diff into per-file sections in $out_dir/sections/.
# Writes metadata lines to $out_dir/meta.tsv:
#   idx <TAB> old_path <TAB> new_path <TAB> is_pure_rename <TAB> sim <TAB> stripped_reason
split_and_filter_diff() {
  local diff_file="$1" out_dir="$2"
  local sec_dir="$out_dir/sections"
  local meta_file="$out_dir/meta.tsv"
  local filtered_file="$out_dir/filtered.diff"
  mkdir -p "$sec_dir"
  : > "$meta_file"
  : > "$filtered_file"

  awk -v sec_dir="$sec_dir" '
    BEGIN { idx = 0; out = "" }
    /^diff --git / {
      if (out != "") close(out)
      idx++
      out = sprintf("%s/%06d.diff", sec_dir, idx)
    }
    {
      if (idx == 0) {
        idx = 1
        out = sprintf("%s/%06d.diff", sec_dir, idx)
      }
      print > out
    }
    END { if (out != "") close(out) }
  ' "$diff_file"

  local f idx old_p new_p sim has_rf has_rt is_pure_ren strip_reason first_line
  for f in "$sec_dir"/*.diff; do
    [ -e "$f" ] || continue
    idx="$(basename "$f" .diff)"
    first_line="$(head -n 1 "$f")"
    old_p=""
    new_p=""
    case "$first_line" in
      "diff --git a/"*" b/"*)
        old_p="${first_line#diff --git a/}"
        old_p="${old_p%% b/*}"
        new_p="${first_line#* b/}"
        ;;
    esac
    has_rf=0
    has_rt=0
    sim=0
    if grep -q '^rename from ' "$f" 2>/dev/null; then
      has_rf=1
      old_p="$(sed -n 's/^rename from //p' "$f" | head -n 1)"
    fi
    if grep -q '^rename to ' "$f" 2>/dev/null; then
      has_rt=1
      new_p="$(sed -n 's/^rename to //p' "$f" | head -n 1)"
    fi
    if grep -q '^similarity index [0-9][0-9]*%' "$f" 2>/dev/null; then
      sim="$(sed -n 's/^similarity index \([0-9][0-9]*\)%.*/\1/p' "$f" | head -n 1)"
      is_uint "$sim" || sim=0
    fi
    is_pure_ren=0
    if [ "$has_rf" = 1 ] && [ "$has_rt" = 1 ] && [ "$sim" -ge 95 ]; then
      is_pure_ren=1
    fi

    strip_reason=""
    if [ "$is_pure_ren" = 1 ]; then
      strip_reason="rename"
    elif [ -n "$new_p" ] && is_lockfile "$new_p"; then
      strip_reason="lockfile"
    elif [ -n "$new_p" ] && is_generated_path "$new_p"; then
      strip_reason="generated"
    elif [ -n "$old_p" ] && is_lockfile "$old_p"; then
      strip_reason="lockfile"
    elif [ -n "$old_p" ] && is_generated_path "$old_p"; then
      strip_reason="generated"
    fi

    printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$idx" "$old_p" "$new_p" "$is_pure_ren" "$sim" "$strip_reason" >> "$meta_file"
    if [ -z "$strip_reason" ]; then
      cat "$f" >> "$filtered_file"
    fi
  done
}

# ---- subcommand: tier -----------------------------------------------------

emit_tier_json() {
  local tier="$1" reason="$2" model_tier="$3" sec="$4" fbytes="$5" rbytes="$6" item="$7"
  if [ -n "$item" ]; then
    [ -f "$item" ] || die "tier: item file not found: $item" 2
    jq --arg t "$tier" --arg r "$reason" '.tier = $t | .tier_reason = $r' "$item" > "$item.tmp" && mv "$item.tmp" "$item"
  fi
  jq -cn \
    --arg tier "$tier" \
    --arg reason "$reason" \
    --arg model_tier "$model_tier" \
    --argjson security_sensitive "$sec" \
    --argjson filtered_bytes "$fbytes" \
    --argjson raw_bytes "$rbytes" \
    '{tier:$tier,reason:$reason,model_tier:$model_tier,security_sensitive:$security_sensitive,filtered_bytes:$filtered_bytes,raw_bytes:$raw_bytes}'
}

cmd_tier() {
  local repo="" base="" head_ref="" diff_file="" ci_state="unknown"
  local mutation_dropped="unknown" tests_unchanged="auto" item_file=""
  local light_max_bytes=40960 pfile="$default_policy"

  while [ $# -gt 0 ]; do
    case "$1" in
      --help | -h)
        cat <<'EOF'
Usage: scripts/model-check-route.sh tier [options]
  --repo DIR --base REF --head REF   Inspect git diff -M between BASE and HEAD
  --diff-file FILE                   Inspect unified diff file directly
  --ci-state green|red|pending|unknown (default: unknown)
  --mutation-dropped 0|1|unknown     (default: unknown)
  --tests-unchanged 0|1|auto         (default: auto)
  --item FILE                        Record .tier and .tier_reason on JSON item
  --light-max-bytes N                Max filtered bytes for light tier (default: 40960)
  --policy-file FILE                 Policy rules file (default: policy/rules)
EOF
        return 0
        ;;
      --repo) repo="${2:-}"; shift 2 ;;
      --base) base="${2:-}"; shift 2 ;;
      --head) head_ref="${2:-}"; shift 2 ;;
      --diff-file) diff_file="${2:-}"; shift 2 ;;
      --ci-state) ci_state="${2:-}"; shift 2 ;;
      --mutation-dropped) mutation_dropped="${2:-}"; shift 2 ;;
      --tests-unchanged) tests_unchanged="${2:-}"; shift 2 ;;
      --item) item_file="${2:-}"; shift 2 ;;
      --light-max-bytes) light_max_bytes="${2:-}"; shift 2 ;;
      --policy-file) pfile="${2:-}"; shift 2 ;;
      *) die "tier: unknown option: $1" 2 ;;
    esac
  done

  is_uint "$light_max_bytes" || die "tier: --light-max-bytes must be a non-negative integer" 2
  [ -r "$pfile" ] || die "tier: policy file not readable: $pfile" 2

  local tmpd
  tmpd="$(mktemp -d "${TMPDIR:-/tmp}/model-check-tier.XXXXXX")" || die "tier: cannot create temp dir" 3
  active_tmpd="$tmpd"

  local work_diff="$tmpd/input.diff"
  local paths_file="$tmpd/paths.tsv"
  : > "$paths_file"

  if [ -n "$repo" ]; then
    if [ -z "$base" ] || [ -z "$head_ref" ]; then die "tier: --repo requires --base and --head" 2; fi
    if ! git -C "$repo" diff -M --raw "$base" "$head_ref" > "$tmpd/raw.txt" 2>/dev/null ||
       ! git -C "$repo" diff -M "$base" "$head_ref" > "$work_diff" 2>/dev/null; then
      emit_tier_json "full" "cannot read git diff (fail closed)" "strong" false 0 0 "$item_file"
      return 0
    fi
    local tab line rest st p1 p2 sim
    tab="$(printf '\t')"
    while IFS= read -r line; do
      [ -n "$line" ] || continue
      rest="${line#*"$tab"}"
      st="${line%%"$tab"*}"
      st="${st##* }"
      case "$rest" in
        *"$tab"*)
          p1="${rest%%"$tab"*}"
          p2="${rest#*"$tab"}"
          ;;
        *)
          p1="$rest"
          p2="$rest"
          ;;
      esac
      sim=0
      case "$st" in
        R[0-9][0-9][0-9])
          sim="${st#R}"
          sim=$((10#$sim))
          ;;
      esac
      printf '%s\t%s\t%s\t%s\n' "$st" "$sim" "$p1" "$p2" >> "$paths_file"
    done < "$tmpd/raw.txt"
  elif [ -n "$diff_file" ]; then
    [ -r "$diff_file" ] || die "tier: diff file not readable: $diff_file" 2
    cp "$diff_file" "$work_diff"
    split_and_filter_diff "$work_diff" "$tmpd/pre"
    local idx old_p new_p is_pr sim sr st
    while IFS="$(printf '\t')" read -r idx old_p new_p is_pr sim sr; do
      [ -n "$idx" ] || continue
      if [ -z "$old_p" ] && [ -z "$new_p" ]; then
        continue
      fi
      [ -n "$old_p" ] || old_p="$new_p"
      [ -n "$new_p" ] || new_p="$old_p"
      if [ "$is_pr" = 1 ]; then
        st="R$sim"
      else
        st="M"
      fi
      printf '%s\t%s\t%s\t%s\n' "$st" "$sim" "$old_p" "$new_p" >> "$paths_file"
    done < "$tmpd/pre/meta.tsv"
  else
    die "tier: specify either --repo/--base/--head or --diff-file" 2
  fi

  local raw_bytes=0 filtered_bytes=0
  raw_bytes="$(file_bytes "$work_diff")"
  split_and_filter_diff "$work_diff" "$tmpd/flt"
  filtered_bytes="$(file_bytes "$tmpd/flt/filtered.diff")"

  if [ ! -s "$paths_file" ]; then
    emit_tier_json "full" "no changed paths detected (fail closed)" "strong" false "$filtered_bytes" "$raw_bytes" "$item_file"
    return 0
  fi

  local total_files=0
  local all_docs=1
  local all_generated=1
  local all_pure_rename=1
  local any_test_changed=0
  local has_lockfile=0
  local all_dep_bump=1
  local full_reason=""
  local security_sensitive=false

  local lock_dirs_file="$tmpd/lock_dirs.txt"
  local manifest_list_file="$tmpd/manifests.tsv"
  : > "$lock_dirs_file"
  : > "$manifest_list_file"

  local st sim p1 p2 deny_rule p d
  while IFS="$(printf '\t')" read -r st sim p1 p2; do
    [ -n "$p1" ] || continue
    total_files=$((total_files + 1))

    for p in "$p1" "$p2"; do
      [ -n "$p" ] || continue
      if [ -z "$full_reason" ]; then
        if deny_rule="$(check_mcr_deny "$p" "$pfile")"; then
          full_reason="deny-listed path ($deny_rule): $p"
          security_sensitive=true
        elif is_security_or_public_api_path "$p"; then
          full_reason="security or public API path: $p"
          security_sensitive=true
        fi
      fi
      if is_test_path "$p"; then
        any_test_changed=1
      fi
    done

    if ! is_doc_path "$p2" "$pfile" || { [ "$p1" != "$p2" ] && ! is_doc_path "$p1" "$pfile"; }; then
      all_docs=0
    fi

    if ! is_generated_path "$p2"; then
      all_generated=0
    fi

    case "$st" in
      R*)
        if ! is_uint "$sim" || [ "$sim" -lt 95 ]; then
          all_pure_rename=0
        fi
        ;;
      *)
        all_pure_rename=0
        ;;
    esac

    if is_lockfile "$p2"; then
      has_lockfile=1
      d="$(dirname "$p2")"
      printf '%s\t%s\n' "$d" "$(basename "$p2")" >> "$lock_dirs_file"
    elif manifest_expected_lockfile "$p2" >/dev/null 2>&1; then
      d="$(dirname "$p2")"
      printf '%s\t%s\n' "$d" "$(basename "$p2")" >> "$manifest_list_file"
    else
      all_dep_bump=0
    fi
  done < "$paths_file"

  if [ "$total_files" -eq 0 ]; then
    emit_tier_json "full" "no changed paths detected (fail closed)" "strong" false "$filtered_bytes" "$raw_bytes" "$item_file"
    return 0
  fi

  if [ -n "$full_reason" ]; then
    emit_tier_json "full" "$full_reason" "strong" "$security_sensitive" "$filtered_bytes" "$raw_bytes" "$item_file"
    return 0
  fi

  if [ "$all_dep_bump" = 1 ]; then
    if [ "$has_lockfile" != 1 ]; then
      all_dep_bump=0
    else
      local mdir mbase expected_locks cand matched
      while IFS="$(printf '\t')" read -r mdir mbase; do
        [ -n "$mbase" ] || continue
        expected_locks="$(manifest_expected_lockfile "$mbase" || true)"
        matched=0
        for cand in $expected_locks; do
          if grep -qxF "$(printf '%s\t%s' "$mdir" "$cand")" "$lock_dirs_file" 2>/dev/null; then
            matched=1
            break
          fi
        done
        if [ "$matched" != 1 ]; then
          all_dep_bump=0
          break
        fi
      done < "$manifest_list_file"
    fi
  fi

  if [ "$all_docs" = 1 ]; then
    emit_tier_json "skip" "docs only" "none" false "$filtered_bytes" "$raw_bytes" "$item_file"
    return 0
  fi
  if [ "$all_generated" = 1 ]; then
    emit_tier_json "skip" "generated files only" "none" false "$filtered_bytes" "$raw_bytes" "$item_file"
    return 0
  fi
  if [ "$all_dep_bump" = 1 ]; then
    emit_tier_json "skip" "dependency bump (lockfile and matching manifest)" "none" false "$filtered_bytes" "$raw_bytes" "$item_file"
    return 0
  fi
  if [ "$all_pure_rename" = 1 ]; then
    local eff_tests_unchanged=0
    case "$tests_unchanged" in
      1) eff_tests_unchanged=1 ;;
      0) eff_tests_unchanged=0 ;;
      auto)
        if [ "$any_test_changed" = 0 ]; then
          eff_tests_unchanged=1
        fi
        ;;
      *) eff_tests_unchanged=0 ;;
    esac
    if [ "$eff_tests_unchanged" = 1 ] && [ "$ci_state" = "green" ] && [ "$mutation_dropped" = "0" ]; then
      emit_tier_json "skip" "pure move or rename (>=95% similarity, tests unchanged, CI green, mutation not dropped)" "none" false "$filtered_bytes" "$raw_bytes" "$item_file"
      return 0
    fi
  fi

  if [ "$filtered_bytes" -le "$light_max_bytes" ]; then
    emit_tier_json "light" "remaining diff <= ${light_max_bytes} bytes with no deny-listed path" "low-cost" false "$filtered_bytes" "$raw_bytes" "$item_file"
    return 0
  fi

  emit_tier_json "full" "remaining diff (${filtered_bytes} bytes) exceeds light threshold (${light_max_bytes} bytes)" "strong" false "$filtered_bytes" "$raw_bytes" "$item_file"
  return 0
}

# ---- subcommand: prepare --------------------------------------------------

split_oversized_file() {
  local src="$1" max_bytes="$2" out_dir="$3" start_idx="$4"
  local idx="$start_idx" cur_bytes=0 cur_file line_bytes line
  cur_file="$(printf '%s/chunk-%03d.diff' "$out_dir" "$idx")"
  : > "$cur_file"
  while IFS= read -r line || [ -n "$line" ]; do
    line_bytes=$(( ${#line} + 1 ))
    if [ "$cur_bytes" -gt 0 ] && [ $((cur_bytes + line_bytes)) -gt "$max_bytes" ]; then
      idx=$((idx + 1))
      cur_file="$(printf '%s/chunk-%03d.diff' "$out_dir" "$idx")"
      : > "$cur_file"
      cur_bytes=0
    fi
    printf '%s\n' "$line" >> "$cur_file"
    cur_bytes=$((cur_bytes + line_bytes))
  done < "$src"
  printf '%s\n' "$idx"
}

cmd_prepare() {
  local diff_file="" out_dir="" kimi_max=61440 chunk_max=40960
  while [ $# -gt 0 ]; do
    case "$1" in
      --help | -h)
        cat <<'EOF'
Usage: scripts/model-check-route.sh prepare --diff-file FILE --out-dir DIR [options]
  --diff-file FILE       Input unified diff
  --out-dir DIR          Directory to write filtered.diff and chunk-NNN.diff files
  --kimi-max-bytes N     Max filtered bytes for Kimi lane (default: 61440, 60 KB)
  --chunk-max-bytes N    Max bytes per Gemini Flash Batch chunk (default: 40960, 40 KB)
EOF
        return 0
        ;;
      --diff-file) diff_file="${2:-}"; shift 2 ;;
      --out-dir) out_dir="${2:-}"; shift 2 ;;
      --kimi-max-bytes) kimi_max="${2:-}"; shift 2 ;;
      --chunk-max-bytes) chunk_max="${2:-}"; shift 2 ;;
      *) die "prepare: unknown option: $1" 2 ;;
    esac
  done

  if [ -z "$diff_file" ] || [ ! -r "$diff_file" ]; then die "prepare: --diff-file is required and must be readable" 2; fi
  [ -n "$out_dir" ] || die "prepare: --out-dir is required" 2
  is_uint "$kimi_max" || die "prepare: --kimi-max-bytes must be an integer" 2
  if ! is_uint "$chunk_max" || [ "$chunk_max" -le 0 ]; then die "prepare: --chunk-max-bytes must be a positive integer" 2; fi

  mkdir -p "$out_dir"
  rm -f "$out_dir"/chunk-*.diff

  local tmpd
  tmpd="$(mktemp -d "${TMPDIR:-/tmp}/model-check-prep.XXXXXX")" || die "prepare: cannot create temp dir" 3
  active_tmpd="$tmpd"

  local raw_bytes filtered_bytes
  raw_bytes="$(file_bytes "$diff_file")"
  split_and_filter_diff "$diff_file" "$tmpd"
  cp "$tmpd/filtered.diff" "$out_dir/filtered.diff"
  filtered_bytes="$(file_bytes "$out_dir/filtered.diff")"

  local stripped_json="[]"
  local idx old_p new_p is_pr sim sr
  while IFS="$(printf '\t')" read -r idx old_p new_p is_pr sim sr; do
    [ -n "$sr" ] || continue
    stripped_json="$(printf '%s' "$stripped_json" | jq -c --arg p "${new_p:-$old_p}" --arg r "$sr" '. + [{path:$p,reason:$r}]')"
  done < "$tmpd/meta.tsv"

  local lane="" chunks_json="[]" chunk_count=0
  if [ "$filtered_bytes" -le "$kimi_max" ]; then
    lane="kimi"
    cp "$out_dir/filtered.diff" "$out_dir/chunk-001.diff"
    chunks_json="$(jq -cn --arg f "$out_dir/chunk-001.diff" '[$f]')"
    chunk_count=1
  else
    lane="gemini-batch-flash"
    local cidx=0 cbytes=0 cfile="" sf sbytes
    while IFS="$(printf '\t')" read -r idx old_p new_p is_pr sim sr; do
      [ -z "$sr" ] || continue
      sf="$tmpd/sections/$idx.diff"
      [ -f "$sf" ] || continue
      sbytes="$(file_bytes "$sf")"
      if [ "$sbytes" -gt "$chunk_max" ]; then
        cidx=$((cidx + 1))
        cidx="$(split_oversized_file "$sf" "$chunk_max" "$out_dir" "$cidx")"
        cfile=""
        cbytes=0
        continue
      fi
      if [ -z "$cfile" ] || [ $((cbytes + sbytes)) -gt "$chunk_max" ]; then
        cidx=$((cidx + 1))
        cfile="$(printf '%s/chunk-%03d.diff' "$out_dir" "$cidx")"
        : > "$cfile"
        cbytes=0
      fi
      cat "$sf" >> "$cfile"
      cbytes=$((cbytes + sbytes))
    done < "$tmpd/meta.tsv"

    local cf
    for cf in "$out_dir"/chunk-*.diff; do
      [ -e "$cf" ] || continue
      chunk_count=$((chunk_count + 1))
      chunks_json="$(printf '%s' "$chunks_json" | jq -c --arg f "$cf" '. + [$f]')"
    done
  fi

  jq -cn \
    --arg lane "$lane" \
    --argjson filtered_bytes "$filtered_bytes" \
    --argjson raw_bytes "$raw_bytes" \
    --argjson chunk_count "$chunk_count" \
    --argjson chunks "$chunks_json" \
    --argjson stripped_files "$stripped_json" \
    '{lane:$lane,filtered_bytes:$filtered_bytes,raw_bytes:$raw_bytes,chunk_count:$chunk_count,chunks:$chunks,stripped_files:$stripped_files}'
}

# ---- subcommand: run-lanes ------------------------------------------------

cmd_run_lanes() {
  local out_file=""
  local lane_specs=()
  while [ $# -gt 0 ]; do
    case "$1" in
      --help | -h)
        cat <<'EOF'
Usage: scripts/model-check-route.sh run-lanes --out FILE --lane NAME:CMD [--lane NAME:CMD ...]
  Runs lanes in order. On finish_reason=length, never retries the same lane;
  advances immediately to the next lane.
EOF
        return 0
        ;;
      --out) out_file="${2:-}"; shift 2 ;;
      --lane)
        lane_specs[${#lane_specs[@]}]="${2:-}"
        shift 2
        ;;
      *) die "run-lanes: unknown option: $1" 2 ;;
    esac
  done

  [ -n "$out_file" ] || die "run-lanes: --out is required" 2
  [ "${#lane_specs[@]}" -gt 0 ] || die "run-lanes: at least one --lane NAME:CMD is required" 2

  local tmpd
  tmpd="$(mktemp -d "${TMPDIR:-/tmp}/model-check-lanes.XXXXXX")" || die "run-lanes: cannot create temp dir" 3
  active_tmpd="$tmpd"

  local attempts_json="[]" winner="" status="failed"
  local spec lname lcmd rc reason lout lerr
  for spec in ${lane_specs[@]+"${lane_specs[@]}"}; do
    case "$spec" in
      *:*)
        lname="${spec%%:*}"
        lcmd="${spec#*:}"
        ;;
      *)
        die "run-lanes: --lane must be NAME:CMD, got: $spec" 2
        ;;
    esac
    lout="$tmpd/lane.out"
    lerr="$tmpd/lane.err"
    : > "$lout"
    : > "$lerr"
    rc=0
    LANE_NAME="$lname" LANE_OUT="$out_file" sh -c "$lcmd" >"$lout" 2>"$lerr" || rc=$?
    if [ "$rc" -eq 0 ]; then
      attempts_json="$(printf '%s' "$attempts_json" | jq -c --arg l "$lname" --argjson rc "$rc" '. + [{lane:$l,exit_code:$rc,reason:"ok",retried:false}]')"
      winner="$lname"
      status="ok"
      break
    fi
    reason="error"
    if [ "$rc" -eq 65 ] || grep -q 'finish_reason=length' "$lerr" "$lout" 2>/dev/null; then
      reason="finish_reason=length"
    fi
    attempts_json="$(printf '%s' "$attempts_json" | jq -c --arg l "$lname" --argjson rc "$rc" --arg r "$reason" '. + [{lane:$l,exit_code:$rc,reason:$r,retried:false}]')"
  done

  jq -cn \
    --arg status "$status" \
    --arg winner "$winner" \
    --argjson attempts "$attempts_json" \
    '{status:$status,winner:$winner,attempts:$attempts}'

  [ "$status" = "ok" ]
}

# ---- subcommand: scan-diff ------------------------------------------------

extract_added_lines() {
  local src="$1" dst="$2"
  if grep -Eq '^(diff --git |@@ )' "$src" 2>/dev/null; then
    awk '
      /^\+\+\+ / { next }
      /^\+/ { print substr($0, 2) }
    ' "$src" > "$dst"
  else
    cp "$src" "$dst"
  fi
}

cmd_scan_diff() {
  local diff_file="" deny_file="" pfile="$default_policy"
  while [ $# -gt 0 ]; do
    case "$1" in
      --help | -h)
        cat <<'EOF'
Usage: scripts/model-check-route.sh scan-diff --diff-file FILE [--deny-file FILE] [--policy-file FILE]
  Scans only added (+) lines of a unified diff against policy/rules
  gemini-batch.input-scan rules (and optional deny file). Fails closed to full
  file scan if input is not a unified diff.
EOF
        return 0
        ;;
      --diff-file) diff_file="${2:-}"; shift 2 ;;
      --deny-file) deny_file="${2:-}"; shift 2 ;;
      --policy-file) pfile="${2:-}"; shift 2 ;;
      *) die "scan-diff: unknown option: $1" 2 ;;
    esac
  done

  if [ -z "$diff_file" ] || [ ! -r "$diff_file" ]; then die "scan-diff: --diff-file is required and must be readable" 2; fi
  [ -r "$pfile" ] || die "scan-diff: policy file not readable: $pfile" 2

  local tmpd
  tmpd="$(mktemp -d "${TMPDIR:-/tmp}/model-check-scan.XXXXXX")" || die "scan-diff: cannot create temp dir" 3
  active_tmpd="$tmpd"

  local target="$tmpd/added.txt"
  extract_added_lines "$diff_file" "$target"

  local ere label hit=0
  while IFS="$(printf '\t')" read -r _ ere label; do
    [ -n "$ere" ] || continue
    if LC_ALL=C grep -Eq -- "$ere" "$target"; then
      printf '%s: secret pattern (%s) in added lines; refused\n' "$script" "$label" >&2
      hit=1
    fi
  done < <("$policy_eval" --policy "$pfile" --list-forbids --action gemini-batch.input-scan)

  if [ -n "$deny_file" ]; then
    if [ ! -f "$deny_file" ] || [ ! -r "$deny_file" ]; then die "scan-diff: deny file not readable: $deny_file" 1; fi
    local line trimmed tab cr rc
    tab="$(printf '\t')"
    cr="$(printf '\r')"
    while IFS= read -r line || [ -n "$line" ]; do
      line="${line%"$cr"}"
      trimmed="${line#"${line%%[![:space:]]*}"}"
      [ -n "$trimmed" ] || continue
      case "$trimmed" in '#'*) continue ;; esac
      case "$line" in
        [[:space:]]*) printf '%s: deny file: leading whitespace; refused\n' "$script" >&2; return 1 ;;
        *"$tab"*) ;;
        *) printf '%s: deny file: missing tab; refused\n' "$script" >&2; return 1 ;;
      esac
      label="${line%%"$tab"*}"
      ere="${line#*"$tab"}"
      if [ -z "$label" ] || [ -z "$ere" ]; then
        printf '%s: deny file: empty label or pattern; refused\n' "$script" >&2
        return 1
      fi
      rc=0
      LC_ALL=C grep -Eq -- "$ere" "$target" 2>/dev/null || rc=$?
      case "$rc" in
        0) printf '%s: deny pattern (%s) in added lines; refused\n' "$script" "$label" >&2; hit=1 ;;
        1) ;;
        *) printf '%s: deny pattern (%s) invalid ERE; refused\n' "$script" "$label" >&2; return 1 ;;
      esac
    done < "$deny_file"
  fi

  return "$hit"
}

# ---- subcommand: classify-result ------------------------------------------

cmd_classify_result() {
  local tier="" ci_state="unknown" result_file="" sec_sensitive=0 contradicts_ci=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --help | -h)
        cat <<'EOF'
Usage: scripts/model-check-route.sh classify-result --tier skip|light|full --ci-state green|red|pending|unknown [options]
  --result-file FILE          Model check output text to inspect
  --security-sensitive 0|1    Whether the PR touched security/full-tier paths (default: 0)
  --contradicts-ci 0|1        Explicitly mark that a finding contradicts green CI (default: 0)
EOF
        return 0
        ;;
      --tier) tier="${2:-}"; shift 2 ;;
      --ci-state) ci_state="${2:-}"; shift 2 ;;
      --result-file) result_file="${2:-}"; shift 2 ;;
      --security-sensitive) sec_sensitive="${2:-}"; shift 2 ;;
      --contradicts-ci) contradicts_ci="${2:-}"; shift 2 ;;
      *) die "classify-result: unknown option: $1" 2 ;;
    esac
  done

  case "$tier" in
    skip | light | full) ;;
    *) die "classify-result: --tier must be skip, light, or full" 2 ;;
  esac

  local has_major_or_blocker=0
  local has_sec_finding=0
  local detected_contradiction=0

  if [ -n "$result_file" ]; then
    [ -r "$result_file" ] || die "classify-result: result file not readable: $result_file" 2
    if LC_ALL=C awk '
      {
        line = tolower($0)
        if (line ~ /^[[:space:]*#-]*findings:/) {
          while (match(line, /(^|[^[:alnum:]_])0+[[:space:]]+(blocker|major|critical|high)([^[:alnum:]_]|$)/)) {
            line = substr(line, 1, RSTART - 1) " " substr(line, RSTART + RLENGTH)
          }
          print line
        } else {
          print $0
        }
      }
    ' "$result_file" | LC_ALL=C grep -Eiq '(^|[^[:alnum:]_])(blocker|major|critical|high)([^[:alnum:]_]|$)'; then
      has_major_or_blocker=1
    fi
    if [ "$ci_state" = "green" ] && [ "$has_major_or_blocker" = 1 ]; then
      if LC_ALL=C grep -Eiq '(tests? fail|test suite fail|does not compile|compile error|syntax error|build fail|lint fail|shellcheck fail|ci fail|ci is red)' "$result_file"; then
        detected_contradiction=1
      fi
    fi
    if [ "$has_major_or_blocker" = 1 ]; then
      if [ "$sec_sensitive" = 1 ] || LC_ALL=C grep -Eiq '(security|vulnerab|secret|credential|auth|crypto|permission|injection|xss|csrf|bypass|privilege)' "$result_file"; then
        has_sec_finding=1
      fi
    fi
  elif [ "$sec_sensitive" = 1 ]; then
    has_sec_finding=1
  fi

  local eff_contradicts=0
  if [ "$ci_state" = "green" ] && { [ "$contradicts_ci" = 1 ] || [ "$detected_contradiction" = 1 ]; }; then
    eff_contradicts=1
  fi

  local disposition="advisory" blocking="false" reason="model check results are advisory"
  if [ "$tier" != "full" ]; then
    disposition="advisory"
    blocking="false"
    reason="non-full tier ($tier) is advisory only"
  elif [ "$eff_contradicts" = 1 ]; then
    disposition="advisory"
    blocking="false"
    reason="finding contradicts green CI on the same head SHA; reported as advisory"
  elif [ "$has_sec_finding" = 1 ]; then
    disposition="blocking"
    blocking="true"
    reason="full-tier security-related finding does not contradict CI"
  else
    disposition="advisory"
    blocking="false"
    reason="no blocking security-related finding"
  fi

  jq -cn \
    --arg disposition "$disposition" \
    --argjson blocking "$blocking" \
    --arg tier "$tier" \
    --arg ci_state "$ci_state" \
    --arg reason "$reason" \
    '{disposition:$disposition,blocking:$blocking,tier:$tier,ci_state:$ci_state,reason:$reason}'
}

# ---- main -----------------------------------------------------------------

if [ $# -lt 1 ]; then
  usage >&2
  exit 2
fi

sub="$1"
shift
case "$sub" in
  tier) cmd_tier "$@" ;;
  prepare) cmd_prepare "$@" ;;
  run-lanes) cmd_run_lanes "$@" ;;
  scan-diff) cmd_scan_diff "$@" ;;
  classify-result) cmd_classify_result "$@" ;;
  --help | -h | help) usage ;;
  *) die "unknown command: $sub" 2 ;;
esac
