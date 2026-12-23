#!/usr/bin/env bash
# Smoke-test cancellation refunds against a running Sock Shop (through the edge router / front-end).
#
#   ./refund-smoke-test.sh http://localhost
#
# Needs: bash, curl, awk, docker compose (uses this script's directory for compose; it stops and restarts the
# payment container to check the payment-down case). Logs in as the seeded shopper user/password and buys
# Colourful socks ($18.00, shipping $4.99 for non-members):
#   1. non-member order cancelled -> refund 18.00 (shipping kept), stock back;
#   2. SAVE10 order cancelled -> refund 16.20;
#   3. Premium order cancelled -> refund 16.20 = everything paid (free shipping);
#   4. payment down while cancelling -> cancelled anyway, stock back, refund PENDING; payment back -> REFUNDED,
#      paid once;
#   5. a cancelled order is never handed to shipping after the dispatch window;
#   6. the order pages show the refund.
# Leaves membership off, the cart empty and stock as it was.
set -u

BASE="${1:-http://localhost}"
HERE="$(cd "$(dirname "$0")" && pwd)"
JAR="$(mktemp -t sockshop-refunds.XXXXXX)"
COMPOSE=(docker compose -f "$HERE/docker-compose.yml" -f "$HERE/docker-compose.local-coupons.yml")
PAYMENT_STOPPED=0
cleanup() {
  if [ "$PAYMENT_STOPPED" = "1" ]; then "${COMPOSE[@]}" start payment >/dev/null 2>&1; fi
  rm -f "$JAR"
}
trap cleanup EXIT

COLOURFUL="3395a43e-2d88-40de-b95f-e00e1502085b"   # "Colourful", $18.00
DISPATCH_WINDOW=120                                  # DISPATCH_WINDOW_SECONDS in docker-compose.local-coupons.yml
FAILS=0
STATUS=""
BODY=""

pass() { echo "PASS: $*"; }
fail() { echo "FAIL: $*"; FAILS=$((FAILS + 1)); }

req() { # req METHOD PATH [JSON] -> STATUS, BODY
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

expect_amount() { # expect_amount NAME WANT LABEL  (numeric, to the cent)
  local got; got="$(field "$1")"
  if awk -v a="$got" -v b="$2" 'BEGIN { d = a - b; if (d < 0) d = -d; exit !(a != "" && d < 0.005) }'; then
    pass "$3: $1=$got"
  else
    fail "$3: expected $1=$2, got '$got'"
  fi
}

stock() { req GET "/catalogue/$COLOURFUL"; field count; }

# empty_cart LABEL: deletes the basket and checks it is really empty (retrying), so amounts aren't skewed
empty_cart() {
  local i items
  for i in 1 2 3 4 5 6 7 8 9 10; do
    req DELETE /cart
    req GET /cart
    items=$(printf '%s' "$BODY" | grep -o '"itemId"' | wc -l | tr -d ' ')
    if [ "$STATUS" = "200" ] && [ "$items" = "0" ]; then return 0; fi
    sleep 1
  done
  fail "$1: basket still holds $items item line(s) after emptying it: $(printf '%s' "$BODY" | head -c 200)"
}

# order_colourful JSON LABEL -> ORDER_ID, ORDER_TOTAL; asserts 201 and that exactly one pair was ordered
order_colourful() {
  empty_cart "$2"
  req POST /cart "{\"id\":\"$COLOURFUL\"}"
  req GET /cart
  if printf '%s' "$BODY" | tr -d ' \n' | grep -q '"quantity":1[,}]' && \
     [ "$(printf '%s' "$BODY" | grep -o '"itemId"' | wc -l | tr -d ' ')" = "1" ]; then
    pass "$2: basket holds one pair of Colourful"
  else
    fail "$2: basket should hold one pair of Colourful: $(printf '%s' "$BODY" | head -c 200)"
  fi
  req POST /orders "$1"
  expect_status 201 "$2: order placed"
  ORDER_ID=$(field id)
  ORDER_TOTAL=$(field total)
}

echo "== Refund smoke test against $BASE"

# --- 0. New pages and services ---------------------------------------------------------------------
for i in $(seq 1 60); do
  if curl -s -m 5 "$BASE/js/client.js" | grep -q 'function refundLabel'; then break; fi
  sleep 5
done
if curl -s -m 10 "$BASE/js/client.js" | grep -q 'Shipping is not refunded'; then pass "pages explain the refund"; else
  fail "client.js has no refund text (old front-end image?)"; fi
if curl -s -m 10 "$BASE/customer-order.html" | grep -q 'refundLabel(order)'; then pass "order page shows the refund"; else
  fail "customer-order.html doesn't show the refund"; fi
if curl -s -m 10 "$BASE/customer-orders.html" | grep -q 'orderListLabel(element)'; then pass "order history shows refund state"; else
  fail "customer-orders.html doesn't show the refund state"; fi

STATUS=$(curl -s -m 30 -b "$JAR" -c "$JAR" -u user:password -o /dev/null -w '%{http_code}' "$BASE/login")
expect_status 200 "login as user"
for i in $(seq 1 60); do
  req GET /membership
  if [ "$STATUS" = "200" ]; then break; fi
  sleep 5
done
if [ "$STATUS" = "200" ]; then pass "orders service is up"; else
  fail "orders not answering after 5 minutes (last HTTP $STATUS)"; echo "== $FAILS check(s) FAILED"; exit 1
fi
req DELETE /membership
START=$(stock)

# --- 1. Non-member: items refunded, shipping kept -----------------------------------------------------
order_colourful '{}' "non-member"
FIRST_ID="$ORDER_ID"; FIRST_PLACED=$SECONDS
if awk -v t="$ORDER_TOTAL" 'BEGIN { exit !(t > 22.98 && t < 23.00) }'; then pass "charged 22.99 (18.00 + 4.99 shipping)"; else
  fail "expected the order to cost 22.99, got '$ORDER_TOTAL'"; fi
req POST "/orders/$FIRST_ID/cancel" '{}'
expect_status 200 "cancel the non-member order"
expect_field status CANCELLED "cancelled order"
expect_field refundStatus REFUNDED "non-member refund"
expect_amount refundAmount 18.00 "non-member refund (items only, shipping kept)"
if [ -n "$(field refundedAt)" ] && [ "$(field refundedAt)" != "null" ]; then pass "refundedAt is set"; else fail "refundedAt missing"; fi
if [ "$(stock)" = "$START" ]; then pass "stock back to $START"; else fail "stock after cancelling: $(field count) (was $START)"; fi

req POST "/orders/$FIRST_ID/cancel" '{}'
expect_status 409 "cancelling again is refused (no second refund)"

# --- 2. Coupon ---------------------------------------------------------------------------------------
order_colourful '{"coupon":"SAVE10"}' "SAVE10"
req POST "/orders/$ORDER_ID/cancel" '{}'
expect_status 200 "cancel the SAVE10 order"
expect_field refundStatus REFUNDED "SAVE10 refund"
expect_amount refundAmount 16.20 "SAVE10 refund (18.00 - 1.80, shipping kept)"

# --- 3. Premium: free shipping, so everything paid comes back ------------------------------------------
req POST /membership
expect_field premium true "join Premium"
order_colourful '{}' "Premium"
expect_amount total 16.20 "Premium order charged"
req POST "/orders/$ORDER_ID/cancel" '{}'
expect_status 200 "cancel the Premium order"
expect_field refundStatus REFUNDED "Premium refund"
expect_amount refundAmount 16.20 "Premium refund (everything paid)"
req DELETE /membership

# --- 4. Payment down while cancelling -----------------------------------------------------------------
order_colourful '{}' "payment-down"
DOWN_ID="$ORDER_ID"
if "${COMPOSE[@]}" stop payment >/dev/null 2>&1; then PAYMENT_STOPPED=1; pass "payment stopped"; else fail "could not stop payment"; fi
req POST "/orders/$DOWN_ID/cancel" '{}'
expect_status 200 "cancelling while payment is down still works"
expect_field status CANCELLED "cancelled while payment down"
expect_field stockRestored true "cancelled while payment down"
expect_field refundStatus PENDING "refund while payment down"
expect_amount refundAmount 18.00 "pending refund amount"
if [ "$(stock)" = "$START" ]; then pass "stock back to $START while payment is down"; else fail "stock: $(field count) (was $START)"; fi
req GET "/orders/$DOWN_ID"
expect_field refundStatus PENDING "order detail while payment down"

if "${COMPOSE[@]}" start payment >/dev/null 2>&1; then PAYMENT_STOPPED=0; pass "payment started again"; else fail "could not start payment"; fi
echo "   waiting for the refund to be retried (first retry after 1 minute, checked every 15 s)..."
REFUND=""
for i in $(seq 1 30); do
  req GET "/orders/$DOWN_ID"
  REFUND=$(field refundStatus)
  if [ "$REFUND" = "REFUNDED" ]; then break; fi
  sleep 10
done
expect_field refundStatus REFUNDED "refund after payment came back"
PAID=$("${COMPOSE[@]}" logs payment 2>/dev/null | grep "refundId=$DOWN_ID" | grep -c 'Refund of')
if [ "$PAID" = "1" ]; then pass "payment paid that refund exactly once"; else fail "payment paid refund $DOWN_ID $PAID time(s)"; fi

# --- 5. Cancelled orders are never shipped ----------------------------------------------------------------
WAIT=$((DISPATCH_WINDOW + 30 - (SECONDS - FIRST_PLACED)))
if [ "$WAIT" -gt 0 ]; then echo "   waiting ${WAIT}s for the dispatch window of the first order to pass..."; sleep "$WAIT"; fi
req GET "/orders/$FIRST_ID"
expect_field status CANCELLED "first order after the dispatch window"
if printf '%s' "$BODY" | tr -d '\n ' | grep -q '"shipment":{'; then fail "cancelled order was handed to shipping"; else
  pass "cancelled order was never handed to shipping"; fi

req DELETE /cart
if [ "$(stock)" = "$START" ]; then pass "stock left as found ($START)"; else fail "stock at the end: $(field count) (was $START)"; fi

if [ "$FAILS" -eq 0 ]; then
  echo "== ALL REFUND CHECKS PASSED"
else
  echo "== $FAILS check(s) FAILED"
  exit 1
fi
