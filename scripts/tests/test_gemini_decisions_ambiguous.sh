#!/usr/bin/env bash
# Deterministic offline tests for scripts/gemini-decisions-ambiguous.sh.
# Stub gh and stub curl only; no network. Bash 3.2 compatible.
set -u

repo_root="$(cd "$(dirname "$0")/../.." && pwd)"
script="$repo_root/scripts/gemini-decisions-ambiguous.sh"

pass=0
fail=0
work_tmp="$(mktemp -d "${TMPDIR:-/tmp}/test-decisions-ambiguous.XXXXXX")"
trap 'rm -rf "$work_tmp"' EXIT

ok() { pass=$((pass + 1)); printf 'PASS %s\n' "$1"; }
bad() { fail=$((fail + 1)); printf 'FAIL %s: %s\n' "$1" "$2"; }

check() { # NAME EXPECTED ACTUAL
  if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "expected [$2], got [$3]"; fi
}

# ---- fixture repository ------------------------------------------------------
fx="$work_tmp/fx"
mkdir -p "$fx"
git -C "$fx" init -q
git -C "$fx" config user.name fixture
git -C "$fx" config user.email fixture
printf 'a\n' > "$fx/lib.sh"
git -C "$fx" add lib.sh
git -C "$fx" commit -q -m base
base_sha="$(git -C "$fx" rev-parse HEAD)"
printf 'a\nb\n' > "$fx/lib.sh"
git -C "$fx" commit -q -a -m change

# ---- stubs -------------------------------------------------------------------
stub="$work_tmp/stub"
mkdir -p "$stub"
cat > "$stub/gh" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "$STUB_LOG.gh"
case "${STUB_VISIBILITY:-PUBLIC}" in
  FAIL) exit 1 ;;
  GARBAGE) printf 'not json\n' ;;
  EMPTY) printf '{}\n' ;;
  *) printf '{"visibility":"%s"}\n' "${STUB_VISIBILITY:-PUBLIC}" ;;
esac
EOF
cat > "$stub/curl" <<'EOF'
#!/bin/sh
out=""
prev=""
key=""
for a in "$@"; do
  case "$prev" in
    -o) out="$a" ;;
  esac
  case "$a" in
    "x-goog-api-key: "*) key="${a#x-goog-api-key: }" ;;
    --data-binary) : ;;
  esac
  case "$prev" in
    --data-binary) cp "${a#@}" "$STUB_LOG.req" ;;
  esac
  prev="$a"
done
printf 'call\n' >> "$STUB_LOG.calls"
if [ "$key" = "${FREE_VALUE:-}" ] && [ -n "$key" ]; then
  printf 'free\n' >> "$STUB_LOG.keys"
elif [ "$key" = "${PAID_VALUE:-}" ] && [ -n "$key" ]; then
  printf 'paid\n' >> "$STUB_LOG.keys"
else
  printf 'other\n' >> "$STUB_LOG.keys"
fi
case "${STUB_CURL:-ok}" in
  fail) exit 7 ;;
  http500) printf '{}' > "$out"; printf '500'; exit 0 ;;
  malformed) printf '{"answers":{}}' > "$out"; printf '200'; exit 0 ;;
  stringly) printf '{"answers":{"public_api":{"type":"noul","noul":"0.9","confidence":0.9}}}' > "$out"; printf '200'; exit 0 ;;
  *)
    printf '{"answers":{"public_api":{"type":"noul","noul":%s,"confidence":%s}},"usage":{"total_input_tokens":1000,"total_output_tokens":0}}' \
      "${STUB_NOUL:-0.9}" "${STUB_CONF:-0.95}" > "$out"
    printf '200' ;;
esac
EOF
chmod +x "$stub/gh" "$stub/curl"

conf="$work_tmp/decisions.conf"
cat > "$conf" <<'EOF'
# fixture settings; placeholder numbers only
confidence_threshold=0.70
paid_input_price_microusd_per_m=7
month_cap_microusd=100
calls_per_month=10
EOF

FREE_VALUE="free-fixture-value"
PAID_VALUE="paid-fixture-value"
export FREE_VALUE PAID_VALUE

status=0
out=""
err=""
# run ENV=... -- args
run() {
  STUB_LOG="$work_tmp/log"
  export STUB_LOG
  rm -f "$STUB_LOG".*
  out="$(cd "$fx" && env -u GEMINI_DECISIONS_FREE_API_KEY -u GEMINI_DECISIONS_PAID_API_KEY \
    PATH="$stub:$PATH" "$@" bash "$script" "${args[@]+"${args[@]}"}" 2> "$work_tmp/err")"
  status=$?
  err="$(cat "$work_tmp/err")"
}

calls() { if [ -f "$work_tmp/log.calls" ]; then wc -l < "$work_tmp/log.calls" | tr -d ' '; else echo 0; fi; }
keys_used() { if [ -f "$work_tmp/log.keys" ]; then tr '\n' ' ' < "$work_tmp/log.keys" | sed 's/ $//'; fi; }
field() { printf '%s\n' "$out" | jq -r "$1" 2>/dev/null; }

amb=(--repo example/repo --tier ambiguous --base "$base_sha" --config "$conf")

# ---- deterministic tiers never call the API --------------------------------
for tier in skip light full; do
  args=(--repo example/repo --tier "$tier")
  run STUB_VISIBILITY=FAIL
  check "tier $tier keeps its outcome" "$tier" "$(field .outcome)"
  check "tier $tier exits 0" 0 "$status"
  check "tier $tier makes no API call" 0 "$(calls)"
  check "tier $tier makes no visibility lookup" "" "$(cat "$work_tmp/log.gh" 2>/dev/null)"
done

args=(--repo example/repo --tier maybe)
run
check "unknown tier is a usage error" 2 "$status"

args=(--repo example/repo)
run
check "missing tier is a usage error" 2 "$status"

args=(--tier ambiguous --base "$base_sha")
run
check "missing repo is a usage error" 2 "$status"

args=(--repo example/repo --tier ambiguous --config "$conf")
run
check "ambiguous without base is a usage error" 2 "$status"

# ---- ambiguous: public repository ------------------------------------------
args=("${amb[@]+"${amb[@]}"}")
run STUB_VISIBILITY=PUBLIC GEMINI_DECISIONS_FREE_API_KEY="$FREE_VALUE" GEMINI_DECISIONS_PAID_API_KEY="$PAID_VALUE" STUB_NOUL=0.9 STUB_CONF=0.95
check "public confident yes -> full" full "$(field .outcome)"
check "public confident yes exits 0" 0 "$status"
check "public uses the free key" free "$(keys_used)"
check "model is gemini-decision-2" gemini-decision-2 "$(jq -r .model "$work_tmp/log.req")"
check "question is a yes/no question" noul "$(jq -r .questions.public_api.type "$work_tmp/log.req")"
check "visibility lookup asks for visibility" "repo view example/repo --json visibility" "$(cat "$work_tmp/log.gh")"
check "free key tier is recorded" free "$(field .key_tier)"
check "output never contains a key" "" "$(printf '%s%s' "$out" "$err" | grep -F -e "$FREE_VALUE" -e "$PAID_VALUE")"

args=("${amb[@]+"${amb[@]}"}")
run STUB_VISIBILITY=PUBLIC GEMINI_DECISIONS_FREE_API_KEY="$FREE_VALUE" STUB_NOUL=0.1 STUB_CONF=0.95
check "public confident no -> light" light "$(field .outcome)"
check "public confident no exits 0" 0 "$status"

args=("${amb[@]+"${amb[@]}"}")
run STUB_VISIBILITY=PUBLIC GEMINI_DECISIONS_FREE_API_KEY="$FREE_VALUE" STUB_NOUL=0.9 STUB_CONF=0.69
check "low confidence -> ask-maintainer" ask-maintainer "$(field .outcome)"
check "low confidence exits 3" 3 "$status"

args=("${amb[@]+"${amb[@]}"}")
run STUB_VISIBILITY=PUBLIC GEMINI_DECISIONS_FREE_API_KEY="$FREE_VALUE" STUB_NOUL=0.9 STUB_CONF=0.70
check "confidence equal to threshold is accepted" full "$(field .outcome)"

args=("${amb[@]+"${amb[@]}"}")
run STUB_VISIBILITY=PUBLIC GEMINI_DECISIONS_PAID_API_KEY="$PAID_VALUE"
check "public without free key may use the paid key" paid "$(keys_used)"

args=("${amb[@]+"${amb[@]}"}")
run STUB_VISIBILITY=PUBLIC
check "public without any key -> ask-maintainer" ask-maintainer "$(field .outcome)"
check "public without any key sends nothing" 0 "$(calls)"

# ---- ambiguous: non-public or unknown visibility needs the paid key ---------
for vis in PRIVATE INTERNAL FAIL GARBAGE EMPTY WEIRD; do
  args=("${amb[@]+"${amb[@]}"}")
  run STUB_VISIBILITY="$vis" GEMINI_DECISIONS_FREE_API_KEY="$FREE_VALUE"
  check "visibility $vis with only a free key -> ask-maintainer" ask-maintainer "$(field .outcome)"
  check "visibility $vis with only a free key exits 3" 3 "$status"
  check "visibility $vis with only a free key sends nothing" 0 "$(calls)"

  args=("${amb[@]+"${amb[@]}"}")
  run STUB_VISIBILITY="$vis" GEMINI_DECISIONS_FREE_API_KEY="$FREE_VALUE" GEMINI_DECISIONS_PAID_API_KEY="$PAID_VALUE"
  check "visibility $vis uses the paid key" paid "$(keys_used)"
  check "visibility $vis records paid key tier" paid "$(field .key_tier)"
done

# gh missing: PATH without gh
nogh="$work_tmp/nogh"
mkdir -p "$nogh"
cp "$stub/curl" "$nogh/curl"
for c in bash git jq python3 mktemp wc tr cat sed rm env grep; do
  p="$(command -v "$c")" && ln -sf "$p" "$nogh/$c"
done
args=("${amb[@]+"${amb[@]}"}")
STUB_LOG="$work_tmp/log"; export STUB_LOG; rm -f "$STUB_LOG".*
out="$(cd "$fx" && env PATH="$nogh" GEMINI_DECISIONS_FREE_API_KEY="$FREE_VALUE" bash "$script" "${args[@]+"${args[@]}"}" 2>/dev/null)"; status=$?
check "missing gh with only a free key -> ask-maintainer" ask-maintainer "$(field .outcome)"
check "missing gh with only a free key sends nothing" 0 "$(calls)"

# ---- API and response failures fail closed ---------------------------------
for mode in fail http500 malformed stringly; do
  args=("${amb[@]+"${amb[@]}"}")
  run STUB_VISIBILITY=PUBLIC GEMINI_DECISIONS_FREE_API_KEY="$FREE_VALUE" STUB_CURL="$mode"
  check "API $mode -> ask-maintainer" ask-maintainer "$(field .outcome)"
  check "API $mode exits 3" 3 "$status"
done

args=(--repo example/repo --tier ambiguous --base does-not-exist --config "$conf")
run STUB_VISIBILITY=PUBLIC GEMINI_DECISIONS_FREE_API_KEY="$FREE_VALUE"
check "unresolvable base -> ask-maintainer" ask-maintainer "$(field .outcome)"
check "unresolvable base sends nothing" 0 "$(calls)"

args=(--repo example/repo --tier ambiguous --base "$base_sha" --head "$base_sha" --config "$conf")
run STUB_VISIBILITY=PUBLIC GEMINI_DECISIONS_FREE_API_KEY="$FREE_VALUE"
check "empty diff -> ask-maintainer" ask-maintainer "$(field .outcome)"
check "empty diff sends nothing" 0 "$(calls)"

# ---- consumer settings -------------------------------------------------------
args=(--repo example/repo --tier ambiguous --base "$base_sha" --config "$work_tmp/missing.conf")
run STUB_VISIBILITY=PUBLIC GEMINI_DECISIONS_FREE_API_KEY="$FREE_VALUE"
check "missing settings -> ask-maintainer" ask-maintainer "$(field .outcome)"
check "missing settings sends nothing" 0 "$(calls)"

args=(--repo example/repo --tier ambiguous --base "$base_sha" --config "$repo_root/templates/gemini-decisions.example")
run STUB_VISIBILITY=PUBLIC GEMINI_DECISIONS_FREE_API_KEY="$FREE_VALUE"
check "shipped template has empty values -> ask-maintainer" ask-maintainer "$(field .outcome)"
check "shipped template sends nothing" 0 "$(calls)"

printf 'paid_input_price_microusd_per_m=7\n' > "$work_tmp/nothreshold.conf"
args=(--repo example/repo --tier ambiguous --base "$base_sha" --config "$work_tmp/nothreshold.conf")
run STUB_VISIBILITY=PUBLIC GEMINI_DECISIONS_FREE_API_KEY="$FREE_VALUE"
check "settings without threshold -> ask-maintainer" ask-maintainer "$(field .outcome)"

printf 'confidence_threshold=1.5\n' > "$work_tmp/badthreshold.conf"
args=(--repo example/repo --tier ambiguous --base "$base_sha" --config "$work_tmp/badthreshold.conf")
run STUB_VISIBILITY=PUBLIC GEMINI_DECISIONS_FREE_API_KEY="$FREE_VALUE"
check "threshold outside 0..1 -> ask-maintainer" ask-maintainer "$(field .outcome)"

printf 'confidence_threshold=0.7\nunknown_key=1\n' > "$work_tmp/unknown.conf"
args=(--repo example/repo --tier ambiguous --base "$base_sha" --config "$work_tmp/unknown.conf")
run STUB_VISIBILITY=PUBLIC GEMINI_DECISIONS_FREE_API_KEY="$FREE_VALUE"
check "unknown settings key -> ask-maintainer" ask-maintainer "$(field .outcome)"

# ---- projected cost from consumer settings ---------------------------------
args=("${amb[@]+"${amb[@]}"}")
run STUB_VISIBILITY=PRIVATE GEMINI_DECISIONS_PAID_API_KEY="$PAID_VALUE"
check "paid call reports a projected call cost" 1 "$(field .call_cost_microusd)"
check "paid call reports the projected month fits the cap" true "$(field .projected_fits_cap)"

args=("${amb[@]+"${amb[@]}"}")
run STUB_VISIBILITY=PUBLIC GEMINI_DECISIONS_FREE_API_KEY="$FREE_VALUE"
check "free call reports no paid cost" null "$(field .call_cost_microusd)"

printf 'confidence_threshold=0.70\npaid_input_price_microusd_per_m=7\nmonth_cap_microusd=5\ncalls_per_month=10\n' > "$work_tmp/smallcap.conf"
args=(--repo example/repo --tier ambiguous --base "$base_sha" --config "$work_tmp/smallcap.conf")
run STUB_VISIBILITY=PRIVATE GEMINI_DECISIONS_PAID_API_KEY="$PAID_VALUE"
check "projection over the cap is reported" false "$(field .projected_fits_cap)"

# ---- kit ships no prices -----------------------------------------------------
if grep -Eq "\$ ?[0-9]|USD ?[0-9]|[0-9] ?USD" "$script"; then
  bad "script contains no price" "price-like value found"
else
  ok "script contains no price"
fi

# ---- offline comparison of recorded results --------------------------------
cat > "$work_tmp/d2.jsonl" <<'EOF'
{"id":"a","answer":true,"label":true,"confidence":0.9,"input_tokens":100}
{"id":"b","answer":false,"label":true,"confidence":0.6,"input_tokens":100}
{"id":"c","answer":true,"label":true,"confidence":0.8,"input_tokens":100}
EOF
cat > "$work_tmp/d1.jsonl" <<'EOF'
{"id":"a","answer":true,"label":true,"confidence":0.8,"input_tokens":100}
{"id":"b","answer":true,"label":true,"confidence":0.5,"input_tokens":100}
{"id":"c","answer":false,"label":true,"confidence":0.4,"input_tokens":100}
EOF
args=(--compare-results "$work_tmp/d2.jsonl" "$work_tmp/d1.jsonl" --threshold 0.7)
run
check "compare exits 0" 0 "$status"
check "compare counts paired ids" 3 "$(field .paired_ids)"
check "compare counts decision-2 agreement" 2 "$(field '."gemini-decision-2".agreed_with_label')"
check "compare counts model agreement" 1 "$(field .models_agree)"
check "compare counts decision-2 below threshold" 1 "$(field '."gemini-decision-2".below_threshold')"
check "compare makes no API call" 0 "$(calls)"

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
