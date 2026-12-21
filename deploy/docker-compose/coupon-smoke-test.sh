#!/usr/bin/env bash
# Smoke-test the coupon feature against a running Sock Shop (through the edge router / front-end).
#
#   ./coupon-smoke-test.sh http://localhost
#
# Needs: bash, curl, awk. Logs in as the seeded shopper user/password, uses the seeded coupons
# SAVE10 (10% off) and FIVEOFF ($5 off orders of $25+), and places ONE real order with SAVE10.
set -u

BASE="${1:-http://localhost}"
JAR="$(mktemp -t sockshop-cookies.XXXXXX)"
trap 'rm -f "$JAR"' EXIT

COLOURFUL="3395a43e-2d88-40de-b95f-e00e1502085b"   # "Colourful" socks, $18.00
FAILS=0
STATUS=""
BODY=""

pass() { echo "PASS: $*"; }
fail() { echo "FAIL: $*"; FAILS=$((FAILS + 1)); }

# req METHOD PATH [JSON]  -> sets STATUS and BODY, using the shopper's cookie jar
req() {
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

# field NAME -> first JSON scalar value for "NAME" in BODY (strings unquoted)
# Accepts compact JSON and the pretty-printed HAL that orders returns through the /orders/<id> proxy.
field() { printf '%s' "$BODY" | tr -d '\n' | grep -o "\"$1\" *: *[^,}]*" | head -1 | sed 's/^[^:]*: *//' | tr -d ' "'; }

# approx A B -> true when A and B differ by less than half a cent
approx() { awk -v a="$1" -v b="$2" 'BEGIN { d = a - b; if (d < 0) d = -d; exit !(a != "" && d < 0.005) }'; }

expect_status() { # expect_status WANT LABEL
  if [ "$STATUS" = "$1" ]; then pass "$2 (HTTP $STATUS)"; else fail "$2: expected HTTP $1, got $STATUS: $BODY"; fi
}

expect_field() { # expect_field NAME WANT LABEL   (numeric compare when WANT is a number)
  local got; got="$(field "$1")"
  if [[ "$2" =~ ^[0-9.]+$ ]]; then
    if approx "$got" "$2"; then pass "$3: $1=$got"; else fail "$3: expected $1=$2, got '$got'"; fi
  else
    if [ "$got" = "$2" ]; then pass "$3: $1=$got"; else fail "$3: expected $1=$2, got '$got'"; fi
  fi
}

# Must be called directly (not in $(...)) so STATUS/BODY stay visible; sets ORDER_COUNT.
count_orders() { req GET /orders; ORDER_COUNT=$(printf '%s' "$BODY" | grep -o '"customerId"' | wc -l | tr -d ' '); }

echo "== Coupon smoke test against $BASE"

# --- 0. Shop is up and serving the new pages --------------------------------------------------
for i in $(seq 1 60); do
  if curl -s -m 5 "$BASE/basket.html" | grep -q 'id="couponCode"'; then break; fi
  sleep 5
done
if curl -s -m 10 "$BASE/basket.html" | grep -q 'id="couponCode"'; then pass "basket.html has the coupon box"; else fail "basket.html has no coupon box (old front-end image or shop down)"; fi
if curl -s -m 10 "$BASE/js/client.js" | grep -q 'getAppliedCoupon'; then pass "client.js sends the applied coupon"; else fail "client.js is the old version"; fi

# --- 1. Logged-out shoppers cannot quote ------------------------------------------------------
STATUS=$(curl -s -m 30 -o /dev/null -w '%{http_code}' -X POST -H 'Content-Type: application/json' \
         --data '{"code":"SAVE10"}' "$BASE/coupons/quote")
expect_status 401 "quote refused when logged out"

# --- 2. Log in as the seeded shopper ----------------------------------------------------------
req GET /login
STATUS=$(curl -s -m 30 -b "$JAR" -c "$JAR" -u user:password -o /dev/null -w '%{http_code}' "$BASE/login")
expect_status 200 "login as user"

# --- 3. Wait for orders (slow JVM start under emulation): quote on an empty cart -------------
req DELETE /cart
for i in $(seq 1 60); do
  req POST /coupons/quote '{"code":"SAVE10"}'
  if [ "$STATUS" = "200" ] || [ "$STATUS" = "406" ]; then break; fi
  sleep 5
done
if [ "$STATUS" = "200" ] || [ "$STATUS" = "406" ]; then pass "orders service answers coupon quotes"; else
  fail "orders service not answering coupon quotes after 5 minutes (last HTTP $STATUS: $BODY)"
  echo "== $FAILS check(s) FAILED"; exit 1
fi

# The numbers below are for a non-member: make sure Premium (10% off, free shipping) is off.
req DELETE /membership

# --- 4. One pair of Colourful ($18.00): FIVEOFF below minimum, SAVE10 gives 10% ---------------
req DELETE /cart
req POST /cart "{\"id\":\"$COLOURFUL\"}"
expect_status 201 "add 1 x Colourful to cart"

req POST /coupons/quote '{"code":"FIVEOFF"}'
expect_status 406 "FIVEOFF refused on an \$18.00 cart"
if printf '%s' "$BODY" | grep -qF 'minimum order of $25.00'; then pass "FIVEOFF message names the \$25.00 minimum"; else fail "FIVEOFF message: $BODY"; fi

req POST /coupons/quote '{"code":"SAVE10"}'
expect_status 200 "SAVE10 quote"
expect_field code SAVE10 "SAVE10 quote"
expect_field subtotal 18.00 "SAVE10 quote"
expect_field discount 1.80 "SAVE10 quote"
expect_field shipping 4.99 "SAVE10 quote"
expect_field total 21.19 "SAVE10 quote"

# --- 5. Place an order with save10 (lower case): charged and recorded with the discount -------
count_orders; BEFORE=$ORDER_COUNT
req POST /orders '{"coupon":"save10"}'
expect_status 201 "order placed with save10"
expect_field couponCode SAVE10 "placed order"
expect_field discount 1.80 "placed order"
expect_field subtotal 18.00 "placed order"
expect_field total 21.19 "placed order"
ORDER_ID=$(field id)   # the order's own id is its first field

# --- 6. Order history shows it ----------------------------------------------------------------
count_orders; AFTER=$ORDER_COUNT
if [ "$AFTER" -eq $((BEFORE + 1)) ]; then pass "order history grew by one ($BEFORE -> $AFTER)"; else fail "order history count $BEFORE -> $AFTER"; fi
# History entries carry a self link to /orders/<id>; customer-orders.html builds its View link from it.
if printf '%s' "$BODY" | grep -q "\"href\":\"[^\"]*/orders/$ORDER_ID\""; then
  pass "order history lists order $ORDER_ID with its self link"
else
  fail "order history has no self link for order $ORDER_ID: $(printf '%s' "$BODY" | head -c 600)"
fi
if printf '%s' "$BODY" | grep -q '"couponCode":"SAVE10"'; then pass "order history shows couponCode SAVE10"; else fail "order history has no SAVE10 order"; fi
if [[ "$ORDER_ID" =~ ^[0-9a-f]{24}$ ]]; then
  req GET "/orders/$ORDER_ID"
  expect_status 200 "order detail /orders/$ORDER_ID"
  expect_field couponCode SAVE10 "order detail"
  expect_field discount 1.80 "order detail"
  expect_field total 21.19 "order detail"
else
  fail "placed order had no usable id: '$ORDER_ID'"
fi

# --- 7. Two pairs ($36.00): FIVEOFF takes $5 off ---------------------------------------------
req DELETE /cart
req POST /cart "{\"id\":\"$COLOURFUL\"}"
req POST /cart "{\"id\":\"$COLOURFUL\"}"
expect_status 201 "add 2 x Colourful to cart"
req POST /coupons/quote '{"code":"FIVEOFF"}'
expect_status 200 "FIVEOFF quote on \$36.00"
expect_field subtotal 36.00 "FIVEOFF quote"
expect_field discount 5.00 "FIVEOFF quote"
expect_field total 35.99 "FIVEOFF quote"

# --- 8. Coupon admin API is not reachable through the front-end -------------------------------
STATUS=$(curl -s --path-as-is -m 30 -o /dev/null -w '%{http_code}' "$BASE/orders/%2e%2e/coupons")
expect_status 404 "coupon admin list hidden (/orders/%2e%2e/coupons)"
STATUS=$(curl -s --path-as-is -m 30 -o /dev/null -w '%{http_code}' "$BASE/orders/../coupons")
expect_status 404 "coupon admin list hidden (/orders/../coupons)"

# --- 9. Invalid coupon at checkout: refused, no order created ---------------------------------
count_orders; BEFORE=$ORDER_COUNT
req POST /orders '{"coupon":"NOPE"}'
expect_status 406 "order with unknown coupon refused"
count_orders; AFTER=$ORDER_COUNT
if [ "$AFTER" -eq "$BEFORE" ]; then pass "no order created for the refused coupon"; else fail "order count changed $BEFORE -> $AFTER"; fi

req DELETE /cart

if [ "$FAILS" -eq 0 ]; then
  echo "== ALL COUPON CHECKS PASSED"
  exit 0
fi
echo "== $FAILS check(s) FAILED"
exit 1
