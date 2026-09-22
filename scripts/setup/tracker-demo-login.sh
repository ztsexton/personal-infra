#!/usr/bin/env bash
# Make the demo studio login in 1Password actually sign in.
#
#   ./scripts/setup/tracker-demo-login.sh show
#   ./scripts/setup/tracker-demo-login.sh check
#   ./scripts/setup/tracker-demo-login.sh repair
#   ./scripts/setup/tracker-demo-login.sh demo-password
#
# ballroom-progress-tracker bootstraps its demo studio and one admin at app
# startup (src/instrumentation.ts), from BOOTSTRAP_ADMIN_EMAIL and
# BOOTSTRAP_ADMIN_PASSWORD. That bootstrap is CREATE-ONLY: once the studio and
# admin exist it does nothing, by design, so a restart cannot clobber real data.
#
# The consequence nobody wrote down: rotating BOOTSTRAP_ADMIN_PASSWORD in
# 1Password changes nothing in the database. The operator syncs the new value
# into the Secret, the pod restarts with it in its environment, the bootstrap
# sees an admin already there and returns -- and the password in the vault, the
# one a human would reach for, has never been the password that signs in.
#
# On staging as of 2026-09-22 the credential row was written 2026-09-09
# 03:29:38 and its updatedAt has never moved, while the 1Password item is on
# version 3.
#
# `repair` closes that gap in the only place it can be closed: the account row.
# Better Auth stores `<16-byte salt as hex>:<64-byte scrypt key as hex>` and
# derives the key with the salt passed as its hex STRING rather than as bytes,
# which is the detail that makes a hand-rolled hash silently not match. The
# parameters are Better Auth's defaults (N=16384, r=16, p=1, dkLen=64).
#
# Nothing here trusts that reimplementation: `repair` backs the old hash up,
# writes the new one, and then signs in for real against the running app. If
# that fails it puts the old hash back, so a wrong guess costs nothing.
#
# Requires an interactive 1Password session in this shell:  eval $(op signin)
set -euo pipefail

export PATH="$HOME/bin:$PATH"

REPO="$(cd "$(dirname "$0")/../.." && pwd)"
PY="${PY:-$REPO/.venv/bin/python}"
[ -x "$PY" ] || PY=python3

ENV_NAME="${TRACKER_ENV:-staging-ovh}"
KUBECONFIG_PATH="${KUBECONFIG:-$REPO/kubeconfig-$ENV_NAME.yaml}"
VAULT="${OP_VAULT:-Kubernetes}"
ITEM="${OP_ITEM:-ballroom-progress-tracker-auth}"
FIELD="BOOTSTRAP_ADMIN_PASSWORD"
APP_URL="${TRACKER_URL:-https://tracker-staging.zachsexton.com}"
NAMESPACE=web
DBNAME=ballroom_progress
BACKUP_DIR="${BACKUP_DIR:-$REPO/.argocd-backups}"

# --- the six demo accounts -----------------------------------------------------
#
# These are not this repo's invention. The app declares them in
# src/server/demo-tenant-spec.ts (DEMO_ACCOUNTS: admin, instructor, student,
# dualRole, dualAdmin, platformAdmin) and reconciles the database to them on
# every start, in every environment. `npm run demo:1password` writes one
# 1Password Login item per account and gives them all ONE shared password.
#
# The app refuses to create them when NODE_ENV=production unless
# DEMO_TENANT_PASSWORD is set, rather than putting the well-known development
# password on accounts that administer a live studio. That refusal is why
# staging had no demo accounts:
#
#   demo_tenant.skipped -- NODE_ENV=production and DEMO_TENANT_PASSWORD is not
#   set -- refusing to create demo accounts with the well-known development
#   password.
#
# So nothing here creates accounts. The only missing link was infrastructural:
# the shared password lives in the demo vault, and the cluster reads a different
# item. `demo-password` copies it across into the operator-synced item so the
# deployment can hand it to the app, which then does the work itself.
DEMO_VAULT="${DEMO_OP_VAULT:-Dev Vault}"
DEMO_ENV_LABEL="${DEMO_ENV_LABEL:-staging}"
# Title format is the app's, from itemTitle() in sync-1password-demo-accounts.ts.
# Any of the six carries the same password; the admin is just the stable pick.
DEMO_REF_ITEM="${DEMO_REF_ITEM:-Ballroom demo — Alex Admin ($DEMO_ENV_LABEL)}"
DEMO_FIELD="DEMO_TENANT_PASSWORD"

red()   { printf '\033[0;31m%s\033[0m\n' "$*" >&2; }
green() { printf '\033[0;32m%s\033[0m\n' "$*"; }
warn()  { printf '\033[1;33m%s\033[0m\n' "$*"; }
step()  { printf '\033[1;36m==> %s\033[0m\n' "$*"; }
die()   { red "error: $*"; exit 1; }

k() { kubectl --kubeconfig "$KUBECONFIG_PATH" --request-timeout=20s "$@"; }

need_session() {
  command -v op >/dev/null || die "the 1Password CLI is not on PATH"
  op whoami >/dev/null 2>&1 || die "no active 1Password session in this shell -- run: eval \$(op signin)"
}

need_cluster() {
  [ -f "$KUBECONFIG_PATH" ] || die "no kubeconfig at $KUBECONFIG_PATH"
  timeout 20 kubectl --kubeconfig "$KUBECONFIG_PATH" get ns --request-timeout=15s >/dev/null 2>&1 \
    || die "cannot reach the cluster with $KUBECONFIG_PATH"
}

# The Postgres primary. Found by label rather than hardcoded: the instance pod
# name carries a generated suffix that changes whenever PGO rebuilds it.
db_pod() {
  k -n "$NAMESPACE" get pods \
    -l postgres-operator.crunchydata.com/cluster=ballroom-db,postgres-operator.crunchydata.com/role=master \
    -o jsonpath='{.items[0].metadata.name}' 2>/dev/null \
    || true
}

# SQL on stdin, so no value ever reaches the pod's argument list.
psql_stdin() { # sql on stdin
  local pod; pod=$(db_pod)
  [ -n "$pod" ] || die "no Postgres primary pod found in namespace $NAMESPACE"
  k -n "$NAMESPACE" exec -i "$pod" -c database -- psql -U postgres -d "$DBNAME" -A -t -f - 2>/dev/null
}

admin_email() {
  k -n "$NAMESPACE" get deploy ballroom-progress-tracker \
    -o jsonpath='{.spec.template.spec.containers[0].env[?(@.name=="BOOTSTRAP_ADMIN_EMAIL")].value}' 2>/dev/null || true
}

op_password() {
  op item get "$ITEM" --vault "$VAULT" --format json --reveal 2>/dev/null | ITEM_FIELD="$FIELD" "$PY" -c '
import json, os, sys
want = os.environ["ITEM_FIELD"]
raw = sys.stdin.read().strip()
if not raw:
    sys.exit(0)
try:
    d = json.loads(raw)
except json.JSONDecodeError:
    sys.exit(0)
for f in d.get("fields", []):
    if (f.get("label") or f.get("id")) == want:
        sys.stdout.write(f.get("value") or "")
        break' || true
}

# Better Auth's scrypt, reproduced. The salt goes in as its hex string, not as
# decoded bytes -- that is the part that is easy to get wrong and impossible to
# notice, because a wrong-but-well-formed hash looks exactly like a right one.
scrypt_hash() { # password [salt-hex]
  PW="$1" SALT="${2:-}" "$PY" -c '
import hashlib, os, secrets, unicodedata
pw = unicodedata.normalize("NFKC", os.environ["PW"]).encode()
salt = os.environ.get("SALT") or secrets.token_hex(16)
key = hashlib.scrypt(pw, salt=salt.encode("ascii"), n=16384, r=16, p=1,
                     dklen=64, maxmem=200 * 1024 * 1024)
print("%s:%s" % (salt, key.hex()))'
}

# A real sign-in against the running app. Better Auth answers 200 with a session
# and 401 when the password is wrong, so this distinguishes "the vault value
# works" from "the vault value is merely present".
# Every variable goes in the assignment PREFIX. Putting one after `-c <script>`
# makes it an argument to python rather than an environment variable, so
# os.environ raises KeyError -- and this function used to swallow that into
# "could not reach the sign-in endpoint", which sent someone looking at the
# cluster for a bug that was in this file.
#
# SIGNIN_ERR carries the real reason out, so a failure to reach the app names
# itself instead of being guessed at.
SIGNIN_ERR=""
try_signin() { # password [email] -> 0 ok, 1 rejected, 2 could not tell
  local pw="$1" email out code
  email="${2:-$(admin_email)}"
  [ -n "$email" ] || { SIGNIN_ERR="the deployment declares no BOOTSTRAP_ADMIN_EMAIL"; return 2; }

  # "<code> <detail>" on one line; nothing is suppressed.
  out=$(PW="$pw" EMAIL="$email" URL="$APP_URL" "$PY" -c '
import json, os, urllib.request, urllib.error
url = os.environ["URL"].rstrip("/")
body = json.dumps({"email": os.environ["EMAIL"], "password": os.environ["PW"]}).encode()
req = urllib.request.Request(
    url + "/api/auth/sign-in/email", data=body, method="POST",
    headers={"Content-Type": "application/json", "Origin": url})
try:
    with urllib.request.urlopen(req, timeout=25) as r:
        print("%d ok" % r.status)
except urllib.error.HTTPError as e:
    detail = ""
    try:
        detail = e.read()[:160].decode("utf-8", "replace").replace("\n", " ")
    except Exception:
        pass
    print("%d %s" % (e.code, detail))
except Exception as ex:
    print("0 %s: %s" % (type(ex).__name__, ex))' 2>&1) || out="0 python failed: $out"

  code=${out%% *}
  SIGNIN_ERR=${out#* }
  case "$code" in
    200|201) return 0 ;;
    400|401|403) return 1 ;;
    # Better Auth rate-limits sign-in, and six accounts in a row trips it. That
    # is not a verdict on the credentials, so it gets its own code and the
    # caller backs off rather than reporting a working account as broken.
    429) return 3 ;;
    *) return 2 ;;
  esac
}

cmd_show() {
  need_session
  need_cluster
  step "1Password"
  local pw; pw=$(op_password)
  if [ -n "$pw" ]; then
    printf '  %-28s %s -> %d chars\n' "$ITEM" "$FIELD" "${#pw}"
  else
    red "  $ITEM / $FIELD is absent or unreadable"
  fi

  echo
  step "the app"
  printf '  url:   %s\n' "$APP_URL"
  printf '  admin: %s\n' "$(admin_email)"

  echo
  step "the credential row in $DBNAME"
  printf 'SELECT "createdAt", "updatedAt" FROM account WHERE "providerId"=%s;\n' "'credential'" \
    | psql_stdin | while IFS='|' read -r created updated; do
        [ -n "$created" ] || continue
        printf '  created: %s\n  updated: %s\n' "$created" "$updated"
        if [ "$created" = "$updated" ]; then
          warn "  never updated since the first bootstrap -- if the vault value has"
          warn "  changed since, it has never been the password that signs in"
        fi
      done
  echo
  echo "Values are not printed. Whether the stored login actually works:  $0 check"
}

cmd_check() {
  need_session
  need_cluster
  local pw; pw=$(op_password)
  [ -n "$pw" ] || die "$ITEM / $FIELD is absent or unreadable in vault '$VAULT'"

  step "signing in to $APP_URL as $(admin_email)"
  local rc=0
  try_signin "$pw" || rc=$?
  case "$rc" in
    0) green "  the password in 1Password signs in. Nothing to fix." ; return 0 ;;
    1) red   "  rejected: the password in 1Password is NOT the one in the database."
       red   "  fix it with:  $0 repair"
       return 1 ;;
    *) warn  "  could not get a verdict from $APP_URL"
       warn  "  $SIGNIN_ERR"
       return 2 ;;
  esac
}

cmd_repair() {
  need_session
  need_cluster

  local pw; pw=$(op_password)
  [ -n "$pw" ] || die "$ITEM / $FIELD is absent or unreadable in vault '$VAULT'"

  local email; email=$(admin_email)
  [ -n "$email" ] || die "the deployment declares no BOOTSTRAP_ADMIN_EMAIL"

  step "checking whether anything needs repairing"
  local rc=0
  try_signin "$pw" || rc=$?
  if [ "$rc" = "0" ]; then green "  the stored password already signs in -- nothing to do"; return 0; fi
  [ "$rc" = "1" ] || die "could not get a verdict from $APP_URL, so the database is untouched.
  $SIGNIN_ERR"

  mkdir -p "$BACKUP_DIR"; chmod 700 "$BACKUP_DIR"
  local backup="$BACKUP_DIR/tracker-credential-$ENV_NAME-$(date -u +%Y%m%dT%H%M%SZ).sql"
  step "backing up the existing hash"
  ( umask 077; printf 'SELECT id || %s || password FROM account WHERE "providerId"=%s;\n' "'|'" "'credential'" \
      | psql_stdin > "$backup" )
  [ -s "$backup" ] || die "could not read the existing credential row; nothing was changed"
  green "  saved to $backup"

  local old_id old_hash
  IFS='|' read -r old_id old_hash < "$backup"
  [ -n "$old_id" ] || die "could not parse the credential row from the backup"

  warn "This rewrites the demo admin's password hash to the value in 1Password."
  warn "Existing sessions are unaffected; the old password stops working."
  read -r -p "Type 'repair' to continue: " reply
  [ "$reply" = "repair" ] || die "aborted"

  local newhash; newhash=$(scrypt_hash "$pw")
  step "writing the new hash"
  printf 'UPDATE account SET password=%s, "updatedAt"=now() WHERE id=%s;\n' "'$newhash'" "'$old_id'" \
    | psql_stdin >/dev/null

  # The reimplementation is only believable if a real sign-in succeeds.
  step "verifying by signing in"
  rc=0
  try_signin "$pw" || rc=$?
  if [ "$rc" = "0" ]; then
    green "  the password in 1Password now signs in"
    echo
    echo "  user: $email"
    echo "  url:  $APP_URL"
    return 0
  fi

  red "  still rejected -- restoring the previous hash"
  printf 'UPDATE account SET password=%s WHERE id=%s;\n' "'$old_hash'" "'$old_id'" | psql_stdin >/dev/null
  die "the hash reimplementation does not match what this app expects.
  The previous hash has been put back from $backup, so nothing is lost.
  The remaining route is to reset the password through the app itself."
}

# op parses a field assignment as [<section>.]<field>=value, so a period in a
# name has to be escaped. No period here today, but the next field added may
# have one and the failure is silent.
esc_label() { printf '%s' "$1" | sed 's/\./\\./g'; }

cmd_demo_password() {
  need_session

  step "reading the shared demo password from '$DEMO_REF_ITEM'"
  local pw
  pw=$(op item get "$DEMO_REF_ITEM" --vault "$DEMO_VAULT" --fields password --reveal 2>/dev/null | tr -d '\n')
  [ -n "$pw" ] || die "could not read a password from '$DEMO_REF_ITEM' in vault '$DEMO_VAULT'.
  Generate the demo credentials first, in the tracker repo:
    npm run demo:1password -- --env $DEMO_ENV_LABEL --generate
  Then re-run this. Override the lookup with DEMO_OP_VAULT / DEMO_ENV_LABEL."
  green "  found it (${#pw} chars, not shown)"

  step "writing it to '$ITEM' in vault '$VAULT' as $DEMO_FIELD"
  if op item get "$ITEM" --vault "$VAULT" >/dev/null 2>&1; then
    op item edit "$ITEM" --vault "$VAULT" "$(esc_label "$DEMO_FIELD")[password]=$pw" >/dev/null \
      || die "op item edit failed"
  else
    die "'$ITEM' does not exist in vault '$VAULT' -- create it with:
    ./scripts/setup/app-auth-secret.sh create"
  fi

  # op has been seen to exit 0 having written nothing, so the value is read back
  # rather than believed.
  local back
  back=$(op item get "$ITEM" --vault "$VAULT" --format json --reveal 2>/dev/null | FIELD="$DEMO_FIELD" "$PY" -c '
import json, os, sys
want = os.environ["FIELD"]
raw = sys.stdin.read().strip()
if not raw:
    sys.exit(0)
for f in json.loads(raw).get("fields", []):
    if (f.get("label") or f.get("id")) == want:
        sys.stdout.write(f.get("value") or "")
        break')
  [ "$back" = "$pw" ] || die "wrote $DEMO_FIELD but it does not read back the same value"
  green "  verified: $DEMO_FIELD is ${#back} chars in '$ITEM'"

  echo
  echo "The operator syncs it into the ballroom-progress-tracker-auth Secret"
  echo "within a minute. The deployment already references it, so the next pod"
  echo "gets it and the app creates all six demo accounts at startup."
  echo
  echo "Confirm, once the pod has rolled:"
  echo "  $0 demo-check"
}

# Did the app actually build the demo tenant? Its own reconciler is the thing
# doing the work, so this asks the database rather than trusting a sync.
cmd_demo_check() {
  need_cluster

  # Walk the chain before reporting the accounts. "They are not there" is true
  # at every broken link and says nothing about which one, which is exactly how
  # someone ends up reading a pod log that never changed.
  step "the chain from 1Password to the pod"
  local ok=1

  local skeys
  skeys=$(k -n "$NAMESPACE" get secret ballroom-progress-tracker-auth \
    -o jsonpath='{.data}' 2>/dev/null | tr ',' '\n' | grep -o '"[A-Z_]*"' | tr -d '"' || true)
  if printf '%s\n' "$skeys" | grep -qx "$DEMO_FIELD"; then
    green "  1. Secret carries $DEMO_FIELD"
  else
    red   "  1. Secret does NOT carry $DEMO_FIELD"
    red   "     run:  $0 demo-password"
    ok=0
  fi

  if k -n "$NAMESPACE" get deploy ballroom-progress-tracker \
      -o jsonpath='{.spec.template.spec.containers[0].env[*].name}' 2>/dev/null \
      | tr ' ' '\n' | grep -qx "$DEMO_FIELD"; then
    green "  2. Deployment references $DEMO_FIELD"
  else
    red   "  2. Deployment does NOT reference $DEMO_FIELD"
    red   "     the manifest change is committed but not pushed -- git push,"
    red   "     then let Argo CD sync"
    ok=0
  fi

  local podenv
  podenv=$(k -n "$NAMESPACE" get pods -l app=ballroom-progress-tracker \
    -o jsonpath='{.items[0].spec.containers[0].env[*].name}' 2>/dev/null | tr ' ' '\n' || true)
  if printf '%s\n' "$podenv" | grep -qx "$DEMO_FIELD"; then
    green "  3. The running pod has it"
  else
    red   "  3. The running pod does NOT have it (env is resolved at pod creation)"
    [ "$ok" = "1" ] && red "     roll it:  kubectl --kubeconfig $KUBECONFIG_PATH -n $NAMESPACE rollout restart deploy/ballroom-progress-tracker"
    ok=0
  fi

  echo
  step "demo accounts in the database"
  printf 'SELECT u.email, m.roles FROM "user" u LEFT JOIN studio_membership m ON m."userId"=u.id ORDER BY u.email;\n' \
    | psql_stdin | while IFS='|' read -r email roles; do
        [ -n "$email" ] || continue
        printf '  %-32s %s\n' "$email" "${roles:-<no membership>}"
      done
  echo
  echo "Expected: six @example.com accounts (admin, instructor, student,"
  echo "dualRole, dualAdmin, platformAdmin) alongside the bootstrap owner."
  if [ "$ok" = "1" ]; then
    echo
    echo "The chain above is complete, so if they are still absent the app itself"
    echo "declined, and it says why:"
    echo "  kubectl --kubeconfig $KUBECONFIG_PATH -n $NAMESPACE logs deploy/ballroom-progress-tracker | grep demo_tenant"
  fi
}

# The slug collision, and the one row that resolves it.
#
# DEMO_STUDIO_SLUG is "demo-ballroom-studio" and the demo tenant deliberately
# prefers DEFAULT_STUDIO_SLUG when it is set -- "a demo tenant at a slug nothing
# routes to is a 404 with extra steps". The deployment sets DEFAULT_STUDIO_SLUG
# to exactly that, so the owner bootstrap and the demo tenant are meant to be
# the same studio.
#
# On staging the owner bootstrap got there first: it created the studio on
# 2026-09-09 with zsexton2011@gmail.com as its ADMIN. When the demo reconciler
# finally ran it created admin@example.com, found the studio already owned by
# someone outside its roster, and stopped rather than seizing it:
#
#   the demo studio exists but admin holds no membership and there is no
#   administrator to invite them -- repair the studio's ADMIN membership by hand
#
# That is the repair it is asking for, and nothing more: one ADMIN membership
# for admin@example.com, after which the reconciler can do the rest itself on
# the next start.
cmd_demo_repair_studio() {
  need_cluster

  step "before"
  printf 'SELECT u.email, coalesce(m.roles::text, %s) FROM "user" u LEFT JOIN studio_membership m ON m."userId"=u.id ORDER BY u.email;\n' "'<none>'" \
    | psql_stdin | while IFS='|' read -r email roles; do
        [ -n "$email" ] || continue
        printf '  %-32s %s\n' "$email" "$roles"
      done

  local studio
  studio=$(printf "SELECT id FROM studio WHERE slug='demo-ballroom-studio';\n" | psql_stdin | tr -d '[:space:]')
  [ -n "$studio" ] || die "no studio with slug demo-ballroom-studio; nothing to repair"

  mkdir -p "$BACKUP_DIR"; chmod 700 "$BACKUP_DIR"
  local backup="$BACKUP_DIR/studio-membership-$ENV_NAME-$(date -u +%Y%m%dT%H%M%SZ).txt"
  ( umask 077; printf 'SELECT id, "studioId", "userId", roles, status FROM studio_membership;\n' | psql_stdin > "$backup" )
  green "backed up memberships to $backup"

  echo
  warn "This grants admin@example.com ADMIN on demo-ballroom-studio, then restarts"
  warn "the app so its reconciler can finish building the demo tenant."
  warn ""
  warn "Worth knowing before you agree: the reconciler owns that studio's roster"
  warn "from then on. It may drop zsexton2011@gmail.com's ADMIN membership, since"
  warn "that account is not in DEMO_ACCOUNTS. Platform admin is a property of the"
  warn "user rather than the studio, so /platform stays reachable either way, and"
  warn "$backup has the rows to put back."
  read -r -p "Type 'repair' to continue: " reply
  [ "$reply" = "repair" ] || die "aborted"

  # ON CONFLICT so re-running is a no-op rather than a duplicate-key error.
  printf '%s\n' \
    'INSERT INTO studio_membership (id, "studioId", "userId", roles, "updatedAt")' \
    "SELECT 'c' || substr(md5(random()::text), 1, 24), s.id, u.id, '{ADMIN}'::\"StudioRole\"[], now()" \
    'FROM studio s, "user" u' \
    "WHERE s.slug = 'demo-ballroom-studio' AND u.email = 'admin@example.com'" \
    'ON CONFLICT ("studioId","userId") DO UPDATE SET roles = ' "'{ADMIN}'::\"StudioRole\"[], \"updatedAt\" = now();" \
    | psql_stdin >/dev/null

  local check
  check=$(printf "SELECT m.roles FROM studio_membership m JOIN \"user\" u ON u.id=m.\"userId\" WHERE u.email='admin@example.com';\n" | psql_stdin | tr -d '[:space:]')
  [ -n "$check" ] || die "the membership did not land; restore from $backup if anything looks wrong"
  green "admin@example.com now holds $check"

  step "restarting the app so the reconciler runs again"
  k -n "$NAMESPACE" rollout restart deploy/ballroom-progress-tracker >/dev/null
  k -n "$NAMESPACE" rollout status deploy/ballroom-progress-tracker --timeout=180s 2>&1 | tail -1

  echo
  cmd_demo_check
}

# The six accounts, as the app declares them in demo-tenant-spec.ts. Kept in the
# same order, with what each one is for, because the point of signing in as them
# is to look at a different authorization shape each time.
DEMO_SIGNINS=(
  "admin@example.com|Alex Admin|ADMIN -- owns the studio, manages users and catalog"
  "instructor@example.com|Ivy Instructor|INSTRUCTOR -- records progress, writes notes"
  "student@example.com|Sam Student|STUDENT -- sees only their own progress"
  "dual@example.com|Dual Role|INSTRUCTOR + STUDENT -- the 'viewing as' switcher"
  "dual-admin@example.com|Dual Admin|ADMIN + STUDENT -- the combination, not a new path"
  "platform-admin@example.com|Platform Admin|platform console, no studio membership"
)

# Sign in as every demo account, against the real deployment.
#
# The password comes from the cluster Secret rather than 1Password, so this
# needs no op session -- and it tests what the pod was actually given, which is
# the thing that decides whether a login works. It is never printed.
cmd_demo_signin() {
  need_cluster

  local pw
  pw=$(k -n "$NAMESPACE" get secret ballroom-progress-tracker-auth \
    -o jsonpath='{.data.DEMO_TENANT_PASSWORD}' 2>/dev/null | base64 -d 2>/dev/null || true)
  [ -n "$pw" ] || die "the ballroom-progress-tracker-auth Secret has no DEMO_TENANT_PASSWORD.
  Run:  $0 demo-password"

  step "signing in at $APP_URL as each demo account"
  local row email name purpose rc failed=0 first=1
  for row in "${DEMO_SIGNINS[@]}"; do
    IFS='|' read -r email name purpose <<<"$row"
    # Spaced out on purpose. Six sign-ins as fast as curl can issue them is
    # indistinguishable from an attack, and the rate limiter agrees.
    [ "$first" = "1" ] || sleep "${DEMO_SIGNIN_DELAY:-4}"
    first=0

    rc=0
    try_signin "$pw" "$email" || rc=$?
    # One backoff and retry, so a throttled account is not reported as failing.
    if [ "$rc" = "3" ]; then
      sleep "${DEMO_SIGNIN_BACKOFF:-20}"
      rc=0
      try_signin "$pw" "$email" || rc=$?
    fi

    case "$rc" in
      0) printf '  \033[0;32m%-28s ok\033[0m       %s\n' "$email" "$purpose" ;;
      1) printf '  \033[0;31m%-28s FAILED\033[0m   %s\n' "$email" "$SIGNIN_ERR"; failed=1 ;;
      3) printf '  \033[1;33m%-28s throttled\033[0m %s\n' "$email" "still rate-limited; raise DEMO_SIGNIN_BACKOFF"; failed=1 ;;
      *) printf '  \033[1;33m%-28s ?\033[0m        %s\n' "$email" "$SIGNIN_ERR"; failed=1 ;;
    esac
  done

  echo
  if [ "$failed" = "0" ]; then
    green "all six demo accounts sign in"
    echo
    echo "Now click around as them -- the password is in 1Password under"
    echo "\"Ballroom demo — <name> ($DEMO_ENV_LABEL)\", and each item's username"
    echo "and password autofill on $APP_URL/signin."
  else
    warn "some accounts did not sign in. If they do not exist at all:"
    warn "  $0 demo-check"
  fi
}

case "${1:-}" in
  show)   cmd_show ;;
  check)  cmd_check ;;
  repair) cmd_repair ;;
  demo-password) cmd_demo_password ;;
  demo-check)    cmd_demo_check ;;
  demo-repair-studio) cmd_demo_repair_studio ;;
  demo-signin)   cmd_demo_signin ;;
  *)
    cat >&2 <<EOF
usage: $0 <command>

  show     what is in 1Password, what is in the database, and when the
           credential was last written (read-only, prints no values)
  check    actually sign in with the stored password and say whether it works
  repair   rewrite the demo admin's hash to the 1Password value, then prove it
           by signing in; restores the old hash automatically if it does not

  demo-password  copy the shared demo-account password from the demo vault into
                 the operator-synced item, so the app can build the demo tenant
  demo-check     which accounts the app has actually created
  demo-signin    sign in as all six demo accounts against the real deployment
  demo-repair-studio
                 grant admin@example.com the ADMIN membership the app asks for
                 by hand, then restart so its reconciler can finish

  env      TRACKER_ENV (default staging-ovh), TRACKER_URL, OP_ITEM, OP_VAULT

Needs an interactive 1Password session:  eval \$(op signin)
EOF
    exit 1 ;;
esac
