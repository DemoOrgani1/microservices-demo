#!/usr/bin/env bash
# Smoke-test returns and replacements of delivered orders against a running Sock Shop (through the edge router /
# front-end), with the local images from docker-compose.local-coupons.yml.
#
#   ./returns-smoke-test.sh http://localhost
#
# Needs: bash, curl, awk, docker compose (this script's directory). Staff and internal steps run as the stack would:
# shipping/delivering an order through orders from inside the front-end container with INTERNAL_TOKEN, and the
# staff page with STAFF_PASSWORD (both read from the running front-end container).
#   0. new pages are served; staff routes and internal endpoints refuse without a staff login / the token;
#   1. buy Colourful (18.00 + 4.99 shipping), ship and deliver it; ask for a refund -> REQUESTED, stock unchanged;
#   2. staff see it waiting, mark it received -> REFUNDED, 18.00 back, stock +1; receiving again -> 409;
#   3. buy again, deliver; ask for a replacement -> stock set aside; cancel it -> stock back; ask again (the
#      cancelled quantity is returnable again) -> staff receive it -> REPLACEMENT_SHIPPED, stock as before it;
#   4. the shopper can't receive their own return; returning more than bought is refused.
# Stock ends one pair lower than it started: the second order's pair was sold and kept (replaced, not refunded).
set -u

BASE="${1:-http://localhost}"
HERE="$(cd "$(dirname "$0")" && pwd)"
JAR="$(mktemp -t sockshop-returns.XXXXXX)"
STAFF_JAR="$(mktemp -t sockshop-staff.XXXXXX)"
COMPOSE=(docker compose -f "$HERE/docker-compose.yml" -f "$HERE/docker-compose.local-coupons.yml")
trap 'rm -f "$JAR" "$STAFF_JAR"' EXIT

COLOURFUL="3395a43e-2d88-40de-b95f-e00e1502085b"   # "Colourful", $18.00
FAILS=0
STATUS=""
BODY=""

pass() { echo "PASS: $*"; }
fail() { echo "FAIL: $*"; FAILS=$((FAILS + 1)); }

req() { # req JAR METHOD PATH [JSON] -> STATUS, BODY
  local jar="$1" method="$2" path="$3" data="${4:-}" out
  if [ -n "$data" ]; then
    out=$(curl -s --path-as-is -m 30 -b "$jar" -c "$jar" -X "$method" -H 'Content-Type: application/json' \
          --data "$data" -w $'\n%{http_code}' "$BASE$path")
  else
    out=$(curl -s --path-as-is -m 30 -b "$jar" -c "$jar" -X "$method" -w $'\n%{http_code}' "$BASE$path")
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

expect_amount() {
  local got; got="$(field "$1")"
  if awk -v a="$got" -v b="$2" 'BEGIN { d = a - b; if (d < 0) d = -d; exit !(a != "" && d < 0.005) }'; then
    pass "$3: $1=$got"
  else
    fail "$3: expected $1=$2, got '$got'"
  fi
}

stock() { req "$JAR" GET "/catalogue/$COLOURFUL"; field count; }

expect_stock() {
  local got; got="$(stock)"
  if [ "$got" = "$1" ]; then pass "$2: stock $got"; else fail "$2: expected stock $1, got '$got'"; fi
}

frontend_env() { "${COMPOSE[@]}" exec -T front-end printenv "$1" 2>/dev/null | tr -d '\r'; }

# internal METHOD HOST PATH TOKEN -> HTTP status, called from inside the front-end container (any service could).
internal() {
  "${COMPOSE[@]}" exec -T front-end node -e '
    var http = require("http");
    var headers = {"Content-Type": "application/json", "Content-Length": 2};
    if (process.argv[4]) { headers["X-Internal-Token"] = process.argv[4]; }
    var req = http.request({host: process.argv[2], port: 80, path: process.argv[3], method: process.argv[1],
      headers: headers}, function (res) { console.log(res.statusCode); res.resume(); });
    req.on("error", function (e) { console.log("ERR " + e.message); });
    req.end("{}");
  ' "$1" "$2" "$3" "${4:-}" 2>/dev/null | tail -1 | tr -d '\r'
}

empty_cart() {
  local i items
  for i in 1 2 3 4 5 6 7 8 9 10; do
    req "$JAR" DELETE /cart
    req "$JAR" GET /cart
    items=$(printf '%s' "$BODY" | grep -o '"itemId"' | wc -l | tr -d ' ')
    if [ "$STATUS" = "200" ] && [ "$items" = "0" ]; then return 0; fi
    sleep 1
  done
  fail "$1: basket still holds $items item line(s)"
}

# buy_and_deliver LABEL -> ORDER_ID (one pair of Colourful, delivered)
buy_and_deliver() {
  empty_cart "$1"
  req "$JAR" POST /cart "{\"id\":\"$COLOURFUL\"}"
  req "$JAR" POST /orders '{}'
  expect_status 201 "$1: order placed"
  ORDER_ID=$(field id)
  local code
  code=$(internal POST orders "/orders/$ORDER_ID/ship" "$TOKEN")
  if [ "$code" = "200" ]; then pass "$1: shipped (with the internal token)"; else fail "$1: ship answered '$code'"; fi
  code=$(internal POST orders "/orders/$ORDER_ID/deliver" "$TOKEN")
  if [ "$code" = "200" ]; then pass "$1: delivered (with the internal token)"; else fail "$1: deliver answered '$code'"; fi
  req "$JAR" GET "/orders/$ORDER_ID"
  expect_field status DELIVERED "$1: order"
}

staff_receive() { # staff_receive RETURN_ID LABEL
  req "$STAFF_JAR" GET /staff/returns
  expect_status 200 "$2: staff list"
  if printf '%s' "$BODY" | grep -q "\"$1\""; then pass "$2: $1 is waiting to arrive"; else
    fail "$2: $1 not in the staff list: $(printf '%s' "$BODY" | head -c 300)"; fi
  req "$STAFF_JAR" POST "/staff/returns/$1/receive" '{"damaged":[]}'
  expect_status 200 "$2: staff mark it received"
}

echo "== Returns smoke test against $BASE"

# --- 0. New pages, staff and token checks -------------------------------------------------------------------
for i in $(seq 1 60); do
  if curl -s -m 5 "$BASE/customer-order.html" | grep -q 'function cancelReturn'; then break; fi
  sleep 5
done
if curl -s -m 10 "$BASE/customer-order.html" | grep -q 'function cancelReturn'; then pass "order page has returns and cancel"; else
  fail "customer-order.html has no returns (old front-end image?)"; fi
if curl -s -m 10 "$BASE/staff-returns.html" | grep -q 'Returns waiting to arrive'; then pass "staff returns page is served"; else
  fail "staff-returns.html missing"; fi

TOKEN="$(frontend_env INTERNAL_TOKEN)"
STAFF_PASSWORD="$(frontend_env STAFF_PASSWORD)"
if [ -n "$TOKEN" ] && [ -n "$STAFF_PASSWORD" ]; then pass "front-end has INTERNAL_TOKEN and STAFF_PASSWORD"; else
  fail "front-end lacks INTERNAL_TOKEN or STAFF_PASSWORD (docker-compose.local-coupons.yml)"; echo "== $FAILS check(s) FAILED"; exit 1
fi

STATUS=$(curl -s -m 30 -b "$JAR" -c "$JAR" -u user:password -o /dev/null -w '%{http_code}' "$BASE/login")
expect_status 200 "login as user"
for i in $(seq 1 60); do
  req "$JAR" GET /membership
  if [ "$STATUS" = "200" ]; then break; fi
  sleep 5
done
if [ "$STATUS" = "200" ]; then pass "orders service is up"; else
  fail "orders not answering after 5 minutes (last HTTP $STATUS)"; echo "== $FAILS check(s) FAILED"; exit 1
fi
req "$JAR" DELETE /membership

req "$JAR" GET /staff/returns
expect_status 401 "a shopper can't see the staff list"
req "$STAFF_JAR" POST /staff/login '{"password":"not-the-password"}'
expect_status 401 "wrong staff password"
req "$STAFF_JAR" POST /staff/login "{\"password\":\"$STAFF_PASSWORD\"}"
expect_status 200 "staff sign in"

CODE=$(internal POST orders /orders/000000000000000000000000/deliver "")
if [ "$CODE" = "401" ]; then pass "orders refuses deliver without the internal token (401)"; else fail "deliver without token answered '$CODE'"; fi
CODE=$(internal POST orders /orders/000000000000000000000000/deliver "wrong-token")
if [ "$CODE" = "401" ]; then pass "orders refuses deliver with a wrong token (401)"; else fail "deliver with wrong token answered '$CODE'"; fi
CODE=$(internal POST catalogue /stock/restock "")
if [ "$CODE" = "401" ]; then pass "catalogue refuses restock without the internal token (401)"; else fail "restock without token answered '$CODE'"; fi

START=$(stock)

# --- 1. Refund return -------------------------------------------------------------------------------------------
buy_and_deliver "refund order"
REFUND_ORDER="$ORDER_ID"
expect_stock $((START - 1)) "after buying"
req "$JAR" POST "/orders/$REFUND_ORDER/returns" '{"type":"REFUND","reason":"Too small","lines":[{"itemId":"'"$COLOURFUL"'","quantity":2}]}'
expect_status 409 "returning more than was bought is refused"
req "$JAR" POST "/orders/$REFUND_ORDER/returns" '{"type":"REFUND","reason":"Too small","lines":[{"itemId":"'"$COLOURFUL"'","quantity":1}]}'
expect_status 201 "ask for a refund"
expect_field status REQUESTED "refund return"
REFUND_RETURN=$(field id)
expect_stock $((START - 1)) "nothing restocked before it arrives"
req "$JAR" POST "/returns/$REFUND_RETURN/receive" '{}'
if [ "$STATUS" != "200" ]; then pass "the shopper can't mark their own return received (HTTP $STATUS)"; else fail "shopper received their own return"; fi

# --- 2. Staff receive it ----------------------------------------------------------------------------------------
staff_receive "$REFUND_RETURN" "refund"
expect_field status REFUNDED "received refund return"
expect_amount refundAmount 18.00 "refund (items only, shipping kept)"
expect_stock "$START" "returned pair back in stock"
req "$STAFF_JAR" POST "/staff/returns/$REFUND_RETURN/receive" '{"damaged":[]}'
expect_status 409 "receiving again is refused"
req "$JAR" GET "/orders/$REFUND_ORDER/returns"
expect_status 200 "the shopper sees their returns"
expect_field status REFUNDED "shopper's view of the return"

# --- 3. Replacement: cancel, ask again, receive -------------------------------------------------------------
buy_and_deliver "replacement order"
REPLACE_ORDER="$ORDER_ID"
expect_stock $((START - 1)) "after buying again"
req "$JAR" POST "/orders/$REPLACE_ORDER/returns" '{"type":"REPLACEMENT","lines":[{"itemId":"'"$COLOURFUL"'","quantity":1}]}'
expect_status 201 "ask for a replacement"
FIRST_REPLACEMENT=$(field id)
expect_stock $((START - 2)) "replacement pair set aside at once"
req "$JAR" POST "/orders/$REPLACE_ORDER/returns/$FIRST_REPLACEMENT/cancel" '{}'
expect_status 200 "cancel the replacement"
expect_field status CANCELLED "cancelled replacement"
expect_stock $((START - 1)) "set-aside pair back in stock"
req "$JAR" POST "/orders/$REPLACE_ORDER/returns/$FIRST_REPLACEMENT/cancel" '{}'
expect_status 409 "cancelling again is refused"

req "$JAR" POST "/orders/$REPLACE_ORDER/returns" '{"type":"REPLACEMENT","lines":[{"itemId":"'"$COLOURFUL"'","quantity":1}]}'
expect_status 201 "ask again (the cancelled pair is returnable again)"
SECOND_REPLACEMENT=$(field id)
expect_stock $((START - 2)) "replacement pair set aside again"
staff_receive "$SECOND_REPLACEMENT" "replacement"
expect_field status REPLACEMENT_SHIPPED "received replacement"
expect_field shipmentConfirmed true "replacement handed to shipping"
expect_stock $((START - 1)) "returned pair restocked, replacement sent"

req "$STAFF_JAR" POST /staff/logout '{}'
req "$STAFF_JAR" GET /staff/returns
expect_status 401 "staff list after signing out"
req "$JAR" DELETE /cart

if [ "$FAILS" -eq 0 ]; then
  echo "== ALL RETURNS CHECKS PASSED"
else
  echo "== $FAILS check(s) FAILED"
  exit 1
fi
