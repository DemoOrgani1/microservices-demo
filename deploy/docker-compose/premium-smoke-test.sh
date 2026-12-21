#!/usr/bin/env bash
# Smoke-test Premium membership against a running Sock Shop (through the edge router / front-end).
#
#   ./premium-smoke-test.sh http://localhost
#
# Needs: bash, curl, awk. Logs in as the seeded shopper user/password, joins Premium, checks the
# 10% member discount, free shipping and coupon stacking, places ONE real order, and leaves the
# shopper as a non-member with an empty cart.
set -u

BASE="${1:-http://localhost}"
JAR="$(mktemp -t sockshop-cookies.XXXXXX)"
trap 'rm -f "$JAR"' EXIT

COLOURFUL="3395a43e-2d88-40de-b95f-e00e1502085b"   # "Colourful" socks, $18.00
NERD_LEG="a0a4f044-b040-410d-8ead-4de0446aec7e"    # "Nerd leg" socks, $7.99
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

# field NAME -> first JSON scalar for "NAME" in BODY (strings unquoted); handles pretty-printed HAL too
field() { printf '%s' "$BODY" | tr -d '\n' | grep -o "\"$1\" *: *[^,}]*" | head -1 | sed 's/^[^:]*: *//' | tr -d ' "'; }

# approx A B -> true when A and B differ by less than half a cent
approx() { awk -v a="$1" -v b="$2" 'BEGIN { d = a - b; if (d < 0) d = -d; exit !(a != "" && d < 0.005) }'; }

expect_status() { # expect_status WANT LABEL
  if [ "$STATUS" = "$1" ]; then pass "$2 (HTTP $STATUS)"; else fail "$2: expected HTTP $1, got $STATUS: $(printf '%s' "$BODY" | head -c 300)"; fi
}

expect_field() { # expect_field NAME WANT LABEL   (numeric compare when WANT is a number)
  local got; got="$(field "$1")"
  if [[ "$2" =~ ^[0-9.]+$ ]]; then
    if approx "$got" "$2"; then pass "$3: $1=$got"; else fail "$3: expected $1=$2, got '$got'"; fi
  else
    if [ "$got" = "$2" ]; then pass "$3: $1=$got"; else fail "$3: expected $1=$2, got '$got'"; fi
  fi
}

expect_increase() { # expect_increase LABEL BEFORE AFTER DELTA
  if approx "$(awk -v a="$2" -v b="$3" 'BEGIN { printf "%.2f", b - a }')" "$4"; then
    pass "$1 rose by $4 ($2 -> $3)"
  else
    fail "$1: expected +$4, went $2 -> $3"
  fi
}

echo "== Premium smoke test against $BASE"

# --- 0. Shop is up and serving the new pages --------------------------------------------------
for i in $(seq 1 60); do
  if curl -s -m 5 "$BASE/js/client.js" | grep -q 'loadMembership'; then break; fi
  sleep 5
done
if curl -s -m 10 "$BASE/js/client.js" | grep -q 'loadMembership'; then pass "client.js has the membership helpers"; else fail "client.js is the old version (old front-end image or shop down)"; fi
if curl -s -m 10 "$BASE/topbar.html" | grep -q 'premiumBadge'; then pass "header shows the Premium badge for members"; else fail "topbar.html has no Premium badge"; fi
if curl -s -m 10 "$BASE/customer-orders.html" | grep -q 'id="premium"'; then pass "account page has the Premium panel"; else fail "customer-orders.html has no Premium panel"; fi
if curl -s -m 10 "$BASE/basket.html" | grep -q 'orderMemberDiscount'; then pass "basket shows the Premium discount row"; else fail "basket.html has no Premium discount row"; fi
if curl -s -m 10 "$BASE/category.html" | grep -q 'premium-price'; then pass "catalogue shows member prices"; else fail "category.html has no member prices"; fi

# --- 1. Logged-out shoppers cannot see or change membership -----------------------------------
STATUS=$(curl -s -m 30 -o /dev/null -w '%{http_code}' "$BASE/membership")
expect_status 401 "membership status refused when logged out"
STATUS=$(curl -s -m 30 -o /dev/null -w '%{http_code}' -X POST "$BASE/membership")
expect_status 401 "joining refused when logged out"

# --- 2. Log in and wait for orders (slow JVM start under emulation) ---------------------------
STATUS=$(curl -s -m 30 -b "$JAR" -c "$JAR" -u user:password -o /dev/null -w '%{http_code}' "$BASE/login")
expect_status 200 "login as user"
for i in $(seq 1 60); do
  req GET /membership
  if [ "$STATUS" = "200" ]; then break; fi
  sleep 5
done
if [ "$STATUS" = "200" ]; then pass "orders service answers membership requests"; else
  fail "orders service not answering membership requests after 5 minutes (last HTTP $STATUS: $BODY)"
  echo "== $FAILS check(s) FAILED"; exit 1
fi

# --- 3. Start as a non-member, then join ------------------------------------------------------
req DELETE /membership
expect_status 200 "cancel any existing membership"
expect_field premium false "status after cancelling"
PREMIUM_SAVINGS_BEFORE=$(field premiumSavings)
TOTAL_SAVINGS_BEFORE=$(field totalSavings)
MEMBER_ORDERS_BEFORE=$(field memberOrders)

req POST /membership
expect_status 200 "join Premium"
expect_field premium true "status after joining"
if [ -n "$(field joinedAt)" ] && [ "$(field joinedAt)" != "null" ]; then pass "joinedAt is set"; else fail "joinedAt missing: $BODY"; fi
req POST /membership
expect_field premium true "joining twice is harmless"

# --- 4. Member basket: 1 x Colourful ($18.00) ------------------------------------------------
req DELETE /cart
req POST /cart "{\"id\":\"$COLOURFUL\"}"
expect_status 201 "add 1 x Colourful to cart"

req POST /pricing/quote '{}'
expect_status 200 "member basket price"
expect_field premium true "member basket"
expect_field subtotal 18.00 "member basket"
expect_field memberDiscount 1.80 "member basket"
expect_field shipping 0 "member basket (free shipping)"
expect_field shippingDiscount 4.99 "member basket"
expect_field total 16.20 "member basket"
expect_field savings 6.79 "member basket"

req POST /pricing/quote '{"coupon":"SAVE10"}'
expect_status 200 "member basket with SAVE10"
expect_field discount 1.62 "member + SAVE10 (10% of the reduced 16.20)"
expect_field total 14.58 "member + SAVE10"
expect_field savings 8.41 "member + SAVE10"

# --- 5. Place the order: charged and recorded with Premium + coupon ---------------------------
req POST /orders '{"coupon":"save10"}'
expect_status 201 "member order placed with save10"
expect_field premium true "placed order"
expect_field memberDiscount 1.80 "placed order"
expect_field discount 1.62 "placed order"
expect_field couponCode SAVE10 "placed order"
expect_field shipping 0 "placed order"
expect_field shippingDiscount 4.99 "placed order"
expect_field total 14.58 "placed order (amount charged)"
ORDER_ID=$(field id)

# --- 6. Savings show on the account and in order history -------------------------------------
req GET /membership
expect_increase "Premium savings" "$PREMIUM_SAVINGS_BEFORE" "$(field premiumSavings)" 6.79
expect_increase "total savings" "$TOTAL_SAVINGS_BEFORE" "$(field totalSavings)" 8.41
expect_increase "member orders" "$MEMBER_ORDERS_BEFORE" "$(field memberOrders)" 1

if [[ "$ORDER_ID" =~ ^[0-9a-f]{24}$ ]]; then
  req GET "/orders/$ORDER_ID"
  expect_status 200 "order detail /orders/$ORDER_ID"
  expect_field premium true "order detail"
  expect_field memberDiscount 1.80 "order detail"
  expect_field total 14.58 "order detail"
else
  fail "placed order had no usable id: '$ORDER_ID'"
fi

# --- 7. Coupon minimum is checked after the member discount ----------------------------------
req DELETE /cart
req POST /cart "{\"id\":\"$COLOURFUL\"}"
req POST /cart "{\"id\":\"$NERD_LEG\"}"
expect_status 201 "add Colourful + Nerd leg (\$25.99) to cart"
req POST /pricing/quote '{"coupon":"FIVEOFF"}'
expect_status 406 "FIVEOFF refused for a member on \$25.99 (reduced to \$23.39)"
if printf '%s' "$BODY" | grep -qF 'minimum order of $25.00'; then pass "refusal names the \$25.00 minimum"; else fail "refusal message: $BODY"; fi

req DELETE /membership
expect_status 200 "cancel Premium"
expect_field premium false "status after cancelling"
req POST /pricing/quote '{"coupon":"FIVEOFF"}'
expect_status 200 "FIVEOFF accepted for a non-member on \$25.99"
expect_field premium false "non-member basket"
expect_field discount 5.00 "non-member + FIVEOFF"
expect_field shipping 4.99 "non-member pays shipping"
expect_field total 25.98 "non-member + FIVEOFF"

# --- 8. Logged-out shoppers are priced as non-members ----------------------------------------
STATUS=$(curl -s -m 30 -o /dev/null -w '%{http_code}' -X POST -H 'Content-Type: application/json' \
         --data '{}' "$BASE/pricing/quote")
expect_status 200 "logged-out basket is priced"

# --- 9. No order can ship unpaid: negative quantities and empty baskets are refused ----------
req POST /cart/update "{\"id\":\"$NERD_LEG\",\"quantity\":-20}"
expect_status 400 "negative quantity refused by the basket"
req POST /membership
expect_field premium true "re-join to test the free-shipping \$0 case"
req DELETE /cart
count_before=$( (req GET /orders; printf '%s' "$BODY") | grep -o '"customerId"' | wc -l | tr -d ' ')
req POST /orders '{}'
expect_status 406 "order with an empty basket refused for a member"
if printf '%s' "$BODY" | grep -q 'basket is empty'; then pass "refusal says the basket is empty"; else fail "empty-basket refusal message: $BODY"; fi
req GET /orders
count_after=$(printf '%s' "$BODY" | grep -o '"customerId"' | wc -l | tr -d ' ')
if [ "$count_after" -eq "$count_before" ]; then pass "no order created for the empty basket"; else fail "order count changed $count_before -> $count_after"; fi
req DELETE /membership
expect_field premium false "leave the shopper as a non-member"

# --- 10. Leave the shopper as a non-member with an empty cart ---------------------------------
req DELETE /cart

if [ "$FAILS" -eq 0 ]; then
  echo "== ALL PREMIUM CHECKS PASSED"
  exit 0
fi
echo "== $FAILS check(s) FAILED"
exit 1
