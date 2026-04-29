#!/usr/bin/env bash
# verify.sh — fire test cases at a candidate's local server, check the math.
#
# Field-naming agnostic on BOTH sides:
#   - Request:  every canonical key (e.g. `base_cost`) is expanded into a
#               cluster of common aliases (`baseCost`, `commodity_cost`,
#               `principal`, …) so the request lands on whichever name the
#               candidate chose. Most JSON parsers ignore unknown fields.
#   - Response: numeric values are searched recursively, so any field name
#               in the response works. Only the math is graded.
#
# Usage:
#   ./verify.sh                                   # prompts for endpoint
#   ./verify.sh http://localhost:3000/settlement  # non-interactive
#
# Requires: bash, curl, jq.

set -u

# --------------------------------------------------------------------------
# Endpoint
# --------------------------------------------------------------------------
if [[ $# -ge 1 && -n "$1" ]]; then
  ENDPOINT="$1"
else
  printf '\nEnter the candidate'\''s full settlement-creation endpoint URL.\n'
  printf 'Examples:\n'
  printf '  http://localhost:3000/settlement\n'
  printf '  http://localhost:8080/api/cargo\n'
  printf '  http://127.0.0.1:5000/procurement\n\n'
  printf 'Endpoint: '
  read -r ENDPOINT
fi
[[ -z "${ENDPOINT:-}" ]] && { echo "No endpoint provided. Exiting." >&2; exit 1; }

command -v jq   >/dev/null || { echo "jq is required" >&2; exit 1; }
command -v curl >/dev/null || { echo "curl is required" >&2; exit 1; }

# --------------------------------------------------------------------------
# Style
# --------------------------------------------------------------------------
if [[ -t 1 ]]; then
  NC=$'\033[0m'; RED=$'\033[31m'; GRN=$'\033[32m'; YEL=$'\033[33m'
  DIM=$'\033[2m'; BOLD=$'\033[1m'; CYN=$'\033[36m'
else
  NC=""; RED=""; GRN=""; YEL=""; DIM=""; BOLD=""; CYN=""
fi

PASS=0; FAIL=0
FAILED_CASES=()

ppjson() { echo "$1" | jq . 2>/dev/null || echo "$1"; }
indent()  { sed 's/^/  /'; }

# --------------------------------------------------------------------------
# Request-side: alias expansion
# --------------------------------------------------------------------------
# Map of canonical input field → list of synonyms the candidate might have
# chosen. Each canonical key present in the payload is duplicated into all
# of its aliases. Parsers that follow Pydantic / Marshmallow / Joi defaults
# silently ignore the ones they don't recognise.
INPUT_ALIASES_JSON='{
  "customer_id":         ["customer_id","customerId","user_id","userId","client_id","clientId"],
  "base_cost":           ["base_cost","baseCost","commodity_cost","commodityCost","principal","original_cost","originalCost","purchase_amount","purchaseAmount","purchase_cost","purchaseCost","transaction_amount","transactionAmount","cost"],
  "type":                ["type","commodity_type","commodityType","commodity","item_type","itemType","product_type","productType","category","kind"],
  "no_of_installments":  ["no_of_installments","noOfInstallments","installments","num_installments","numInstallments","installment_count","installmentCount","number_of_installments","numberOfInstallments","n_installments","nInstallments","tenure","tenor"],
  "promotional_code":    ["promotional_code","promotionalCode","promo_code","promoCode","promo","voucher_code","voucherCode","coupon_code","couponCode","discount_code","discountCode"],
  "procurement_date":    ["procurement_date","procurementDate","purchase_date","purchaseDate","start_date","startDate","transaction_date","transactionDate"]
}'

TODAY="$(date +%Y-%m-%d)"

# Expand canonical keys to all aliases. If `procurement_date` isn't already
# in the payload, inject today's ISO date under all date aliases (preserved
# ambiguity #5 — some candidates make it a required request field).
expand_payload() {
  jq -c \
     --argjson aliases "$INPUT_ALIASES_JSON" \
     --arg today "$TODAY" \
     '
       . as $in
       | ($aliases | keys) as $canonical_keys
       | (reduce ($aliases | to_entries[]) as $e (
           {};
           if ($in | has($e.key)) then
             reduce $e.value[] as $a (.; .[$a] = $in[$e.key])
           else . end
         )) as $expanded
       | ($in | with_entries(.key as $k | select($canonical_keys | index($k) | not))) as $extras
       | ($expanded + $extras) as $merged
       | if ($merged | has("procurement_date")) then $merged
         else
           reduce ($aliases.procurement_date[]) as $a ($merged; .[$a] = $today)
         end
     ' <<<"$1"
}

# --------------------------------------------------------------------------
# Response-side: jq helpers (field-naming agnostic)
# --------------------------------------------------------------------------
has_number() {
  local body="$1" expected="$2"
  jq --argjson e "$expected" \
     '[.. | numbers] | any(. == $e)' \
     <<<"$body" 2>/dev/null | grep -q true
}

has_array_of_len() {
  local body="$1" len="$2"
  jq --argjson L "$len" \
     '[.. | arrays | length] | any(. == $L)' \
     <<<"$body" 2>/dev/null | grep -q true
}

# Locate the installments array (largest array of objects, falling back to
# largest array of numbers) and return TWO candidate sums:
#   sum_all        — every number in every object (current behaviour)
#   sum_max_obj    — only the largest number in each object (handles shapes
#                    like {installment_number, due_date, amount_due})
# Output format: "sum_all|sum_max_obj"  (or "null" if no array found).
installment_sum() {
  local body="$1"
  jq -r '
    [.. | arrays | select(length > 0)] as $arrs
    | if ($arrs | length) == 0 then "null"
      else
        ($arrs | map(select(.[0] | type == "object"))) as $objarrs
        | (if ($objarrs | length) > 0
           then ($objarrs | max_by(length))
           else ($arrs | max_by(length))
           end) as $arr
        | (($arr | [.. | numbers] | add) // 0) as $sum_all
        | (if ($arr[0] | type) == "object"
           then (($arr | map([.. | numbers] | (max // 0)) | add) // 0)
           else $sum_all
           end) as $sum_max_obj
        | "\($sum_all)|\($sum_max_obj)"
      end
  ' <<<"$body" 2>/dev/null
}

approx_eq() {
  awk -v a="$1" -v b="$2" -v t="${3:-0.011}" 'BEGIN{
    d=a-b; if(d<0) d=-d; print (d<t) ? "1":"0"
  }'
}

# --------------------------------------------------------------------------
# Test runner
# --------------------------------------------------------------------------

# Args: name | payload | expect_status (201 or 400) | label=value...
# Labels supported: margin, profit, total, len, sum
run_case() {
  local name="$1" canonical_payload="$2" expect_status="$3"; shift 3

  # Expand canonical keys → all common aliases so we hit whichever names
  # the candidate chose. Falls back to the raw payload if jq fails.
  local payload
  payload=$(expand_payload "$canonical_payload" 2>/dev/null)
  [[ -z "$payload" ]] && payload="$canonical_payload"

  local resp_file code body
  resp_file=$(mktemp)
  code=$(curl -s -o "$resp_file" -w '%{http_code}' \
    -X POST "$ENDPOINT" -H 'Content-Type: application/json' \
    --connect-timeout 5 --max-time 15 \
    -d "$payload")
  body=$(cat "$resp_file"); rm -f "$resp_file"

  local -a expected_facts=()
  local -a findings=()
  local ok=1

  # Status check first
  if [[ "$expect_status" == "400" ]]; then
    expected_facts+=("HTTP 400 (validation error)")
    if [[ "$code" == "400" ]]; then
      findings+=("ok: rejected with 400")
    else
      ok=0
      findings+=("got HTTP $code, expected 400")
    fi
  else
    expected_facts+=("HTTP 201 (or 200) Created")
    if [[ "$code" != "201" && "$code" != "200" ]]; then
      ok=0
      findings+=("got HTTP $code, expected 201/200")
    fi
  fi

  # Math assertions only when status was 2xx
  if [[ $ok -eq 1 && "$expect_status" != "400" ]]; then
    for spec in "$@"; do
      local label="${spec%%=*}" val="${spec#*=}"
      case "$label" in
        margin)
          expected_facts+=("effective margin %: $val (any field name)")
          if has_number "$body" "$val"; then
            findings+=("ok: found $val (margin %)")
          else
            findings+=("missing: $val (effective margin %)"); ok=0
          fi ;;
        profit)
          expected_facts+=("profit amount: $val SAR (any field name)")
          if has_number "$body" "$val"; then
            findings+=("ok: found $val (profit amount)")
          else
            findings+=("missing: $val (profit amount)"); ok=0
          fi ;;
        total)
          expected_facts+=("total payable: $val SAR (any field name)")
          if has_number "$body" "$val"; then
            findings+=("ok: found $val (total payable)")
          else
            findings+=("missing: $val (total payable)"); ok=0
          fi ;;
        len)
          expected_facts+=("installments array of length $val")
          if has_array_of_len "$body" "$val"; then
            findings+=("ok: found array of length $val")
          else
            findings+=("missing: array of length $val (installments)"); ok=0
          fi ;;
        sum)
          expected_facts+=("installments sum exactly to $val")
          local sum_pair sum_all sum_max
          sum_pair=$(installment_sum "$body")
          if [[ -z "$sum_pair" || "$sum_pair" == "null" ]]; then
            findings+=("could not locate installments array"); ok=0
          else
            sum_all="${sum_pair%%|*}"
            sum_max="${sum_pair##*|}"
            if [[ "$(approx_eq "$sum_all" "$val")" == "1" ]]; then
              findings+=("ok: installments sum to $sum_all")
            elif [[ "$(approx_eq "$sum_max" "$val")" == "1" ]]; then
              findings+=("ok: installments sum to $sum_max (largest-number-per-object)")
            else
              findings+=("installments sum to $sum_all (sum-all) / $sum_max (max-per-object), expected $val"); ok=0
            fi
          fi ;;
      esac
    done
  fi

  # Output
  if [[ $ok -eq 1 ]]; then
    printf '%sPASS%s  %s\n' "$GRN" "$NC" "$name"
    PASS=$((PASS+1))
  else
    printf '%sFAIL%s  %s\n' "$RED" "$NC" "$name"
    FAIL=$((FAIL+1))
    FAILED_CASES+=("$name")

    printf '\n%s┌── diagnostic: %s ──┐%s\n' "$DIM" "$name" "$NC"

    printf '%sRequest:%s  %s(canonical payload — aliases auto-expanded)%s\n' "$BOLD" "$NC" "$DIM" "$NC"
    printf '  %sPOST %s%s\n' "$CYN" "$ENDPOINT" "$NC"
    ppjson "$canonical_payload" | indent

    printf '%sExpected (key-agnostic — values must appear somewhere):%s\n' "$BOLD" "$NC"
    for f in "${expected_facts[@]}"; do
      printf '  %s-%s %s\n' "$GRN" "$NC" "$f"
    done

    printf '%sActual response:%s  %s(HTTP %s)%s\n' "$BOLD" "$NC" "$DIM" "$code" "$NC"
    if [[ -z "$body" ]]; then
      printf '  %s(empty body)%s\n' "$DIM" "$NC"
    else
      ppjson "$body" | indent
    fi

    printf '%sFindings:%s\n' "$BOLD" "$NC"
    for fnd in "${findings[@]}"; do
      if [[ "$fnd" == ok:* ]]; then
        printf '  %s✓%s %s\n' "$GRN" "$NC" "${fnd#ok: }"
      else
        printf '  %s✗%s %s\n' "$RED" "$NC" "$fnd"
      fi
    done
    printf '%s└%s\n\n' "$DIM" "$NC"
  fi
}

# --------------------------------------------------------------------------
# Test cases
# --------------------------------------------------------------------------
echo
printf '%sEndpoint:%s %s\n' "$BOLD" "$NC" "$ENDPOINT"
echo

run_case "Case 1" \
  '{"customer_id":"CUST001","base_cost":1000.00,"type":"gold","no_of_installments":2}' \
  201 "margin=8" "profit=80" "total=1080" "len=2" "sum=1080"

run_case "Case 2" \
  '{"customer_id":"CUST002","base_cost":300.00,"type":"wheat","no_of_installments":12}' \
  201 "margin=15" "profit=45" "total=345" "len=12" "sum=345"

run_case "Case 3" \
  '{"customer_id":"CUST003","base_cost":1000.00,"type":"electronics","no_of_installments":5}' \
  201 "margin=12" "profit=120" "total=1120" "len=5" "sum=1120"

run_case "Case 4" \
  '{"customer_id":"CUST004","base_cost":1000.00,"type":"metals","no_of_installments":4,"promotional_code":"SAVE10"}' \
  201 "margin=10.8" "profit=108" "total=1108" "len=4" "sum=1108"

run_case "Case 5" \
  '{"customer_id":"CUST005","base_cost":1000.00,"type":"oil","no_of_installments":3,"promotional_code":"SAVE10"}' \
  201 "margin=9" "profit=90" "total=1090" "len=3" "sum=1090"

run_case "Case 6" \
  '{"customer_id":"CUST006","base_cost":500.00,"type":"wheat","no_of_installments":8,"promotional_code":"SAVE10"}' \
  201 "margin=13.5" "profit=67.5" "total=567.5" "len=8" "sum=567.5"

run_case "Case 7" \
  '{"customer_id":"CUST007","base_cost":1000.00,"type":"gold","no_of_installments":11,"promotional_code":"SAVE20"}' \
  201 "margin=6.4" "profit=64" "total=1064" "len=11" "sum=1064"

run_case "Case 8" \
  '{"customer_id":"CUST008","base_cost":99.99,"type":"gold","no_of_installments":7}' \
  201 "len=7" "sum=107.99"

run_case "Case 9" \
  '{"customer_id":"X","base_cost":-100,"type":"gold","no_of_installments":4}' 400

run_case "Case 10" \
  '{"customer_id":"X","base_cost":1000,"type":"gold","no_of_installments":13}' 400

run_case "Case 11" \
  '{"customer_id":"X","base_cost":1000,"type":"gold","no_of_installments":1}' 400

run_case "Case 12" \
  '{"customer_id":"X","base_cost":1000,"type":"gold","no_of_installments":4,"promotional_code":"FREELUNCH"}' 400

# Case 13: idempotency. Two POSTs with the same Idempotency-Key header and
# identical body must yield the same plan (same id-like field). A candidate
# who didn't implement idempotency will create two separate plans with
# different id fields.
echo
printf '%s── Case 13 ──%s\n' "$DIM" "$NC"
ikey="ikey-$(date +%s)-$$"
ipayload=$(expand_payload '{"customer_id":"IDEMP01","base_cost":1000,"type":"gold","no_of_installments":4}' 2>/dev/null)
[[ -z "$ipayload" ]] && ipayload='{"customer_id":"IDEMP01","base_cost":1000,"type":"gold","no_of_installments":4}'
rfile=$(mktemp); rfile2=$(mktemp)
code1=$(curl -s -o "$rfile"  -w '%{http_code}' --connect-timeout 5 --max-time 15 \
  -X POST "$ENDPOINT" -H 'Content-Type: application/json' -H "Idempotency-Key: $ikey" -d "$ipayload")
code2=$(curl -s -o "$rfile2" -w '%{http_code}' --connect-timeout 5 --max-time 15 \
  -X POST "$ENDPOINT" -H 'Content-Type: application/json' -H "Idempotency-Key: $ikey" -d "$ipayload")
body1=$(cat "$rfile"); body2=$(cat "$rfile2"); rm -f "$rfile" "$rfile2"

# Extract the first id-like field value from each response (any object key
# ending in "id" or "identifier", case-insensitive).
extract_id() {
  jq -r '[.. | objects | to_entries[]? | select(.key | ascii_downcase | test("id$|identifier$")) | .value | tostring] | first // empty' <<<"$1" 2>/dev/null
}
id1=$(extract_id "$body1"); id2=$(extract_id "$body2")

ok=1
findings=()
if [[ "$code1" != "201" && "$code1" != "200" ]]; then
  ok=0; findings+=("first POST got HTTP $code1, expected 201/200")
fi
if [[ "$code2" != "201" && "$code2" != "200" ]]; then
  ok=0; findings+=("second POST got HTTP $code2, expected 201/200")
fi
if [[ -z "$id1" || -z "$id2" ]]; then
  ok=0; findings+=("could not locate an id-like field in one or both responses")
elif [[ "$id1" != "$id2" ]]; then
  ok=0; findings+=("idempotency NOT honored: id1=$id1, id2=$id2 (different plans created)")
else
  findings+=("ok: both responses share id=$id1")
fi

if [[ $ok -eq 1 ]]; then
  printf '%sPASS%s  Case 13\n' "$GRN" "$NC"
  PASS=$((PASS+1))
else
  printf '%sFAIL%s  Case 13\n' "$RED" "$NC"
  FAIL=$((FAIL+1))
  FAILED_CASES+=("Case 13")
  printf '\n%s┌── diagnostic: Case 13 ──┐%s\n' "$DIM" "$NC"
  printf '%sRequest:%s  POST %s twice with header `Idempotency-Key: %s` and identical body\n' "$BOLD" "$NC" "$ENDPOINT" "$ikey"
  printf '%sExpected:%s the second response carries the same id-like field value as the first\n' "$BOLD" "$NC"
  printf '%sFirst response  (HTTP %s):%s\n' "$BOLD" "$code1" "$NC"
  ppjson "$body1" | indent
  printf '%sSecond response (HTTP %s):%s\n' "$BOLD" "$code2" "$NC"
  ppjson "$body2" | indent
  printf '%sFindings:%s\n' "$BOLD" "$NC"
  for fnd in "${findings[@]}"; do
    if [[ "$fnd" == ok:* ]]; then
      printf '  %s✓%s %s\n' "$GRN" "$NC" "${fnd#ok: }"
    else
      printf '  %s✗%s %s\n' "$RED" "$NC" "$fnd"
    fi
  done
  printf '%s└%s\n\n' "$DIM" "$NC"
fi

# --------------------------------------------------------------------------
# Summary
# --------------------------------------------------------------------------
echo
printf '%s════════════════════════════════════════%s\n' "$DIM" "$NC"
printf '%sPASS:%s %d   %sFAIL:%s %d\n' "$GRN" "$NC" "$PASS" "$RED" "$NC" "$FAIL"
if [[ $FAIL -gt 0 ]]; then
  printf '\n%sFailed cases:%s\n' "$BOLD" "$NC"
  for c in "${FAILED_CASES[@]}"; do
    printf '  %s•%s %s\n' "$RED" "$NC" "$c"
  done
  exit 1
fi
exit 0
