#!/usr/bin/env bash
# Smoke-test currencies (USD, EUR, GBP, INR) against a running Sock Shop (through the edge router / front-end).
#
#   ./currency-smoke-test.sh http://localhost
#
# Needs: bash, curl, awk, docker compose (reads the payment log). Uses the default rates in
# docker-compose.local-coupons.yml (1 USD = 0.92 EUR = 0.79 GBP = 83 INR). Logs in as user/password and checks:
#   1. rates are published and the pages carry the currency menu and money helpers;
#   2. EUR: the product price, the basket quote and the checkout agree; the order records EUR, the rate and the
#      converted item prices; payment is charged in EUR; cancelling refunds the items in EUR;
#   3. GBP with SAVE10: coupon and shipping converted; refund in GBP;
#   4. INR: Holy ($99.99) is declined for a non-member and accepted for a member, exactly as in USD;
#   5. the choice is remembered for the account after logging in again;
#   6. order history shows each order in its own currency.
# Leaves the shopper in USD, a non-member, with an empty cart and stock as it was.
set -u

BASE="${1:-http://localhost}"
HERE="$(cd "$(dirname "$0")" && pwd)"
JAR="$(mktemp -t sockshop-currency.XXXXXX)"
JAR2="$(mktemp -t sockshop-currency2.XXXXXX)"
COMPOSE=(docker compose -f "$HERE/docker-compose.yml" -f "$HERE/docker-compose.local-coupons.yml")

COLOURFUL="3395a43e-2d88-40de-b95f-e00e1502085b"   # $18.00
HOLY="03fef6ac-1896-4ce8-bd69-b798f85c6e0b"        # $99.99, seeded stock 1
FAILS=0
STATUS=""
BODY=""

pass() { echo "PASS: $*"; }
fail() { echo "FAIL: $*"; FAILS=$((FAILS + 1)); }

req() { # req METHOD PATH [JSON] -> STATUS, BODY (shopper's jar)
  local method="$1" path="$2" data="${3:-}" out
  if [ -n "$data" ]; then
    out=$(curl -s --path-as-is -m 30 -b "$JAR" -c "$JAR" -X "$method" -H 'Content-Type: application/json' \
          --data "$data" -w $'\n%{http_code}' "$BASE$path")
  else
    out=$(curl -s --path-as-is -m 30 -b "$JAR" -c "$JAR" -X "$method" -w $'\n%{http_code}' "$BASE$path")
  fi
  STATUS="${out##*$'\n'}"
  BODY="${out%$'\n'*}"
}

field() { printf '%s' "$BODY" | tr -d '\n' | grep -o "\"$1\" *: *[^,}]*" | head -1 | sed 's/^[^:]*: *//' | tr -d ' "'; }

expect_status() {
  if [ "$STATUS" = "$1" ]; then pass "$2 (HTTP $STATUS)"; else fail "$2: expected HTTP $1, got $STATUS: $(printf '%s' "$BODY" | head -c 300)"; fi
}

expect_field() {
  local got; got="$(field "$1")"
  if [ "$got" = "$2" ]; then pass "$3: $1=$got"; else fail "$3: expected $1=$2, got '$got'"; fi
}

expect_amount() { # numeric, to the cent
  local got; got="$(field "$1")"
  if awk -v a="$got" -v b="$2" 'BEGIN { d = a - b; if (d < 0) d = -d; exit !(a != "" && d < 0.005) }'; then
    pass "$3: $1=$got"
  else
    fail "$3: expected $1=$2, got '$got'"
  fi
}

same_amount() { # same_amount A B LABEL
  if awk -v a="$1" -v b="$2" 'BEGIN { d = a - b; if (d < 0) d = -d; exit !(d < 0.005) }'; then pass "$3 ($1)"; else fail "$3: $1 vs $2"; fi
}

# The conversion rule (same as orders and the browser): round(usd x rate, 2), half up.
convert() { awk -v u="$1" -v r="$2" 'BEGIN { c = int(u * 100 + 0.5); m = int(r * 1000000 + 0.5); printf "%.2f", int((c * m + 500000) / 1000000) / 100 }'; }

stock() { req GET "/catalogue/$1"; field count; }

empty_cart() {
  local i
  for i in 1 2 3 4 5 6 7 8 9 10; do
    req DELETE /cart
    req GET /cart
    if [ "$(printf '%s' "$BODY" | grep -o '"itemId"' | wc -l | tr -d ' ')" = "0" ]; then return 0; fi
    sleep 1
  done
  fail "$1: basket could not be emptied"
}

choose() { # choose CODE
  req POST /currency "{\"currency\":\"$1\"}"
  expect_status 200 "choose $1"
  if awk -v c="$1" '$6 == "currency" && $7 == c { found = 1 } END { exit !found }' "$JAR"; then
    pass "$1 remembered in the browser cookie"; else fail "no currency=$1 cookie in the jar"; fi
}

payment_log() { "${COMPOSE[@]}" logs --tail=400 payment 2>/dev/null; }

echo "== Currency smoke test against $BASE"

# --- 0. Pages and rates -------------------------------------------------------------------------
for i in $(seq 1 60); do
  if curl -s -m 5 "$BASE/js/client.js" | grep -q 'function convertPrice'; then break; fi
  sleep 5
done
if curl -s -m 10 "$BASE/js/client.js" | grep -q 'function formatUsd'; then pass "pages convert prices"; else fail "client.js has no currency support (old front-end image?)"; fi
if curl -s -m 10 "$BASE/topbar.html" | grep -q 'currencyMenu'; then pass "header has the currency menu"; else fail "topbar.html has no currency menu"; fi

STATUS=$(curl -s -m 30 -b "$JAR" -c "$JAR" -u user:password -o /dev/null -w '%{http_code}' "$BASE/login")
expect_status 200 "login as user"
for i in $(seq 1 60); do
  req GET /currencies
  if [ "$STATUS" = "200" ]; then break; fi
  sleep 5
done
expect_status 200 "currencies are published"
for pair in "EUR:0.92" "GBP:0.79" "INR:83"; do
  code="${pair%%:*}"; rate="${pair##*:}"
  if printf '%s' "$BODY" | tr -d ' \n' | grep -q "\"code\":\"$code\",\"symbol\":\"[^\"]*\",\"rate\":\"$rate\""; then
    pass "$code rate $rate"; else fail "$code rate $rate not in $(printf '%s' "$BODY" | head -c 300)"; fi
done
for i in $(seq 1 60); do
  req GET /membership
  if [ "$STATUS" = "200" ]; then break; fi
  sleep 5
done
req DELETE /membership

# --- 1. EUR: product page, basket and checkout agree ---------------------------------------------------
choose EUR
req GET /currency
expect_field currency EUR "the visit's currency"
COLOURFUL_START=$(stock "$COLOURFUL")
req GET "/catalogue/$COLOURFUL"
USD_PRICE=$(field price)
EUR_PRICE=$(convert "$USD_PRICE" 0.92)
same_amount "$EUR_PRICE" 16.56 "product page price for Colourful in EUR"

empty_cart "EUR"
req POST /cart "{\"id\":\"$COLOURFUL\"}"
req POST /cart "{\"id\":\"$COLOURFUL\"}"
req POST /pricing/quote '{}'
expect_status 200 "basket quote in EUR"
expect_field currency EUR "basket quote"
expect_amount subtotal "$(awk -v p="$EUR_PRICE" 'BEGIN { printf "%.2f", p * 2 }')" "basket = 2 x the product page price"
expect_amount shipping 4.59 "shipping converted"
expect_amount total 37.71 "basket total"

req POST /orders '{}'
expect_status 201 "checkout in EUR"
EUR_ORDER=$(field id)
expect_field currency EUR "EUR order"
expect_amount exchangeRate 0.92 "EUR order rate"
expect_amount total 37.71 "EUR order charged the basket total"
expect_amount unitPrice 16.56 "EUR order records the converted item price"
if payment_log | grep 'method=Authorise' | grep -q 'amount=37.71 currency=EUR'; then pass "payment charged 37.71 EUR"; else
  fail "payment log has no 37.71 EUR authorisation"; fi
req GET "/orders/$EUR_ORDER"
expect_field currency EUR "EUR order in history"
expect_amount total 37.71 "EUR order total in history"
req POST "/orders/$EUR_ORDER/cancel" '{}'
expect_status 200 "cancel the EUR order"
expect_field refundStatus REFUNDED "EUR refund"
expect_amount refundAmount 33.12 "EUR refund (items, not shipping)"
if payment_log | grep -q "refundId=$EUR_ORDER .*Refund of 33.12 EUR issued"; then pass "payment refunded 33.12 EUR"; else
  fail "payment log has no 33.12 EUR refund for $EUR_ORDER"; fi
if [ "$(stock "$COLOURFUL")" = "$COLOURFUL_START" ]; then pass "Colourful stock back"; else fail "Colourful stock not restored"; fi

# --- 2. GBP with a coupon -------------------------------------------------------------------------------
choose GBP
empty_cart "GBP"
req POST /cart "{\"id\":\"$COLOURFUL\"}"
req POST /orders '{"coupon":"SAVE10"}'
expect_status 201 "checkout in GBP with SAVE10"
GBP_ORDER=$(field id)
expect_field currency GBP "GBP order"
expect_amount subtotal 14.22 "GBP subtotal"
expect_amount discount 1.42 "SAVE10 in GBP"
expect_amount shipping 3.94 "GBP shipping"
expect_amount total 16.74 "GBP total"
req POST "/orders/$GBP_ORDER/cancel" '{}'
expect_field refundStatus REFUNDED "GBP refund"
expect_amount refundAmount 12.80 "GBP refund (16.74 - 3.94 shipping)"
if payment_log | grep -q "Refund of 12.80 GBP issued"; then pass "payment refunded 12.80 GBP"; else fail "payment log has no 12.80 GBP refund"; fi

# --- 3. INR: the $100 limit applies the same way -------------------------------------------------------
choose INR
HOLY_START=$(stock "$HOLY")
if [ "$HOLY_START" = "1" ]; then pass "Holy has 1 in stock"; else fail "expected Holy stock 1, found '$HOLY_START'"; fi
empty_cart "INR"
req POST /cart "{\"id\":\"$HOLY\"}"
req POST /orders '{}'
expect_status 406 "Holy for a non-member in INR (8713.34 INR = 104.98 USD) is declined, as in USD"
if printf '%s' "$BODY" | grep -q 'INR exceeds 100.00 USD'; then pass "decline names the INR amount"; else fail "decline message: $(printf '%s' "$BODY" | head -c 200)"; fi
if [ "$(stock "$HOLY")" = "1" ]; then pass "declined order put Holy back"; else fail "Holy stock after the decline: $(field count)"; fi

req POST /membership
expect_field premium true "join Premium"
req POST /orders '{}'
expect_status 201 "Holy for a member in INR (7469.25 INR = 89.99 USD) is accepted, as in USD"
INR_ORDER=$(field id)
expect_field currency INR "INR order"
expect_amount total 7469.25 "INR member total"
expect_amount unitPrice 8299.17 "INR item price"
req GET /membership
expect_field currency INR "Premium savings reported in INR"
req POST "/orders/$INR_ORDER/cancel" '{}'
expect_field refundStatus REFUNDED "INR refund"
expect_amount refundAmount 7469.25 "INR refund (free shipping: everything paid)"
if [ "$(stock "$HOLY")" = "1" ]; then pass "Holy stock back to 1"; else fail "Holy stock: $(field count)"; fi
req DELETE /membership

# --- 4. Remembered for the account ------------------------------------------------------------------------
STATUS=$(curl -s -m 30 -b "$JAR2" -c "$JAR2" -u user:password -o /dev/null -w '%{http_code}' "$BASE/login")
expect_status 200 "log in again from another browser"
OUT=$(curl -s -m 30 -b "$JAR2" -c "$JAR2" "$BASE/currency")
if printf '%s' "$OUT" | grep -q '"currency":"INR"'; then pass "INR remembered for the account"; else fail "after logging in again: $OUT"; fi

# --- 5. Order history: each order in its own currency ---------------------------------------------------------
req GET /orders
# One line per order (each order object starts with "customerId"), then check that order's own currency.
HISTORY=$(printf '%s' "$BODY" | tr -d ' \n' | awk '{ gsub(/"customerId":/, "\n&"); print }')
for pair in "$EUR_ORDER:EUR" "$GBP_ORDER:GBP" "$INR_ORDER:INR"; do
  id="${pair%%:*}"; code="${pair##*:}"
  LINE=$(printf '%s\n' "$HISTORY" | grep "orders/$id\"" | head -1)
  if [ -z "$LINE" ]; then
    fail "order $id not in history"
  elif printf '%s' "$LINE" | grep -q "\"currency\":\"$code\""; then
    pass "history shows order $id in $code"
  else
    fail "order $id in history without currency $code: $(printf '%s' "$LINE" | head -c 200)"
  fi
done

# --- Leave things as found -------------------------------------------------------------------------------------
empty_cart "cleanup"
choose USD
rm -f "$JAR" "$JAR2"

if [ "$FAILS" -eq 0 ]; then
  echo "== ALL CURRENCY CHECKS PASSED"
else
  echo "== $FAILS check(s) FAILED"
  exit 1
fi
