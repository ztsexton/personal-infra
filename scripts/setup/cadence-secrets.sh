#!/usr/bin/env bash
# The two 1Password items Cadence staging runs on (k8s/cadence/staging).
#
#   ./scripts/setup/cadence-secrets.sh show      which fields exist, lengths only; and the cluster's copies
#   ./scripts/setup/cadence-secrets.sh create    generate both items (refuses if either exists)
#   ./scripts/setup/cadence-secrets.sh webhook   store Resend's webhook signing secret (prompted, not echoed)
#   ./scripts/setup/cadence-secrets.sh resend-key  copy the Resend key again from ballroom's item, whitespace stripped
#
# cadence-staging-app  -> web, worker, migrate, ops-check (envFrom)
#     DATABASE_URL, DATABASE_PLATFORM_URL   app_user / app_platform at cadence-db
#     MESSAGE_LINK_SECRET                   generated, 64 hex characters
#     RESEND_API_KEY                        copied from resend-api-key-ballroom-competition-web
#     MAIL_FROM_ADDRESS                     no-reply@<the domain of that item's RESEND_FROM>
#     RESEND_WEBHOOK_SECRET                 from Resend, via `webhook`
# cadence-staging-db   -> Postgres, the roles Job, the migrate Job
#     POSTGRES_PASSWORD, ADMIN_URL          the database's superuser (runs create-roles.sql only)
#     CADENCE_OWNER_PASSWORD, APP_USER_PASSWORD, APP_PLATFORM_PASSWORD,
#     CADENCE_BACKUP_PASSWORD, CADENCE_RESTORE_PASSWORD
#     DATABASE_OWNER_URL                    cadence_owner, for migrate only
#
# Every password is generated here as hex, so the URLs need no escaping. Nothing
# is printed and nothing is passed on a command line: each item is written from
# a 0600 template file that is shredded afterwards.
#
# There is no `rotate`. The roles Job never changes an existing role's password
# (ops/sql/create-roles.sql), so a new password here would not reach Postgres.
# On staging the way to rotate is to drop the database volume and let Argo CD
# rebuild it -- the data is invented.
#
# The Resend webhook: in Resend's dashboard, add an endpoint
#   https://saas.zachsexton.com/webhooks/email/resend
# with the email.* events, copy its signing secret (whsec_...), then run `webhook`.
set -euo pipefail

REPO="$(cd "$(dirname "$0")/../.." && pwd)"
VAULT="${OP_VAULT:-Kubernetes}"
APP_ITEM="cadence-staging-app"
DB_ITEM="cadence-staging-db"
RESEND_SOURCE_ITEM="resend-api-key-ballroom-competition-web"
DB_HOST="cadence-db.web.svc.cluster.local:5432"
KUBECONFIG_STAGING="${KUBECONFIG:-$REPO/kubeconfig-staging-ovh.yaml}"
PY="${PY:-python3}"

red()   { printf '\033[0;31m%s\033[0m\n' "$*" >&2; }
green() { printf '\033[0;32m%s\033[0m\n' "$*"; }
warn()  { printf '\033[1;33m%s\033[0m\n' "$*"; }
step()  { printf '\033[1;36m==> %s\033[0m\n' "$*"; }
die()   { red "error: $*"; exit 1; }

need_session() {
  command -v op >/dev/null || die "1Password CLI not installed"
  command -v "$PY" >/dev/null || die "$PY not found (set PY=...)"
  op whoami >/dev/null 2>&1 || die "no active 1Password session in this shell -- run: eval \$(op signin)"
}

item_exists() { op item get "$1" --vault "$VAULT" >/dev/null 2>&1; }

# One field's value, for use inside this script only. Empty if absent.
field_value() { # item label
  op item get "$1" --vault "$VAULT" --format json 2>/dev/null | LABEL="$2" "$PY" -c '
import json, os, sys
raw = sys.stdin.read().strip()
if not raw: sys.exit()
for f in json.loads(raw).get("fields", []):
    if (f.get("label") or f.get("id")) == os.environ["LABEL"]:
        sys.stdout.write(f.get("value") or ""); break'
}

# label=length lines, never values.
item_shape() { # item
  local out
  out=$(op item get "$1" --vault "$VAULT" --format json 2>/dev/null) || { echo "  (missing)"; return 0; }
  printf '%s' "$out" | "$PY" -c '
import json, sys
for f in json.load(sys.stdin).get("fields", []):
    label = f.get("label") or f.get("id")
    if label in ("notesPlain", "") or f.get("purpose") == "NOTES": continue
    v = f.get("value") or ""
    print("  %-26s %s" % (label, ("%d chars" % len(v)) if v else "EMPTY"))'
}

hex() { openssl rand -hex "$1"; }

# Writes an item from NAME=VALUE lines on stdin, as concealed fields, via a
# template file only this user can read.
create_item() { # title
  local title="$1" tmp rc=0
  tmp=$(mktemp); chmod 600 "$tmp"
  TITLE="$title" "$PY" -c '
import json, os, sys
fields = []
for line in sys.stdin.read().splitlines():
    if not line: continue
    k, v = line.split("=", 1)
    fields.append({"id": k, "label": k, "type": "CONCEALED", "value": v})
json.dump({"title": os.environ["TITLE"], "category": "SECURE_NOTE", "fields": fields}, sys.stdout)' > "$tmp"
  # </dev/null: this function's stdin is the heredoc of fields, and op reads any
  # non-terminal stdin as a second template ("cannot create an item from
  # template and stdin at the same time"). /dev/null is a character device, so
  # op does not take it for piped input.
  op item create --vault "$VAULT" --template "$tmp" </dev/null >/dev/null || rc=$?
  shred -u "$tmp" 2>/dev/null || rm -f "$tmp"
  return $rc
}

# Cadence's own rule (app/platform/env.server.ts): re_ then no whitespace at all.
valid_resend_key() { [[ "$1" =~ ^re_[^[:space:]]+$ ]]; }

# Ballroom's item holds the key with a trailing newline, which that app
# tolerates and Cadence refuses ("RESEND_API_KEY must start with re_"), so the
# copy is trimmed.
source_resend_key() {
  field_value "$RESEND_SOURCE_ITEM" RESEND_API_KEY | "$PY" -c 'import sys; sys.stdout.write(sys.stdin.read().strip())'
}

# Replaces (or adds) one concealed field on the app item, through a 0600
# template file: `op item edit` takes values only as command-line assignments
# otherwise. </dev/null so op does not read stdin as a second template.
set_app_field() { # label value
  local tmp rc=0; tmp=$(mktemp); chmod 600 "$tmp"
  op item get "$APP_ITEM" --vault "$VAULT" --format json | LABEL="$1" VALUE="$2" "$PY" -c '
import json, os, sys
d = json.load(sys.stdin)
label = os.environ["LABEL"]
d["fields"] = [f for f in d.get("fields", []) if (f.get("label") or f.get("id")) != label]
d["fields"].append({"id": label, "label": label, "type": "CONCEALED", "value": os.environ["VALUE"]})
json.dump(d, sys.stdout)' > "$tmp"
  op item edit "$APP_ITEM" --vault "$VAULT" --template "$tmp" </dev/null >/dev/null || rc=$?
  shred -u "$tmp" 2>/dev/null || rm -f "$tmp"
  [ "$rc" -eq 0 ] || die "op rejected the edit"
  [ "$(field_value "$APP_ITEM" "$1")" = "$2" ] || die "$1 did not read back; check $APP_ITEM in 1Password"
}

valid_webhook_secret() { [[ "$1" =~ ^whsec_[A-Za-z0-9+/]{22,}={0,2}$ ]]; }

cmd_show() {
  need_session
  for item in "$APP_ITEM" "$DB_ITEM"; do
    step "1Password: $VAULT/$item"
    item_shape "$item"
  done
  local from; from=$(field_value "$APP_ITEM" MAIL_FROM_ADDRESS)
  [ -n "$from" ] && echo "  mail is sent from the domain: ${from##*@}"

  if command -v kubectl >/dev/null && [ -f "$KUBECONFIG_STAGING" ]; then
    for item in "$APP_ITEM" "$DB_ITEM"; do
      step "cluster: secret web/$item (keys only)"
      # Captured first: piping an absent secret's empty output into json.load
      # printed a traceback instead of the one-line answer below.
      local secret_json
      secret_json=$(KUBECONFIG="$KUBECONFIG_STAGING" kubectl -n web get secret "$item" -o json 2>/dev/null || true)
      if [ -n "$secret_json" ]; then
        printf '%s' "$secret_json" | "$PY" -c 'import json,sys; print("  " + ", ".join(sorted(json.load(sys.stdin)["data"])))'
      else
        echo "  (not synced yet -- the operator polls every 10 minutes; is the cadence Application in Argo CD?)"
      fi
    done
  fi
}

cmd_create() {
  need_session
  if item_exists "$APP_ITEM" || item_exists "$DB_ITEM"; then
    die "$APP_ITEM or $DB_ITEM already exists. The two must be generated together (they share passwords); see 'show'. To start over, delete both items AND the cadence-db volume."
  fi
  item_exists "$RESEND_SOURCE_ITEM" || die "cannot read $VAULT/$RESEND_SOURCE_ITEM, where the Resend key is copied from"

  local resend_key resend_from
  resend_key=$(source_resend_key)
  resend_from=$(field_value "$RESEND_SOURCE_ITEM" RESEND_FROM)
  valid_resend_key "$resend_key" || die "$RESEND_SOURCE_ITEM has no usable RESEND_API_KEY (re_ and no spaces)"
  # RESEND_FROM may be "Name <addr@domain>" or a bare address.
  local domain="${resend_from##*@}"; domain="${domain%%>*}"
  [[ "$domain" =~ ^[A-Za-z0-9.-]+\.[A-Za-z]{2,}$ ]] || die "could not read a domain from $RESEND_SOURCE_ITEM's RESEND_FROM"

  local webhook="${RESEND_WEBHOOK_SECRET:-}"
  if [ -z "$webhook" ] && [ -t 0 ]; then
    read -r -s -p "Resend webhook signing secret (whsec_..., Enter to add later with 'webhook'): " webhook; echo
  fi
  if [ -n "$webhook" ] && ! valid_webhook_secret "$webhook"; then
    die "that is not a Resend signing secret (whsec_ followed by base64); nothing was written"
  fi

  local pg owner tenant platform backup restore
  pg=$(hex 24); owner=$(hex 24); tenant=$(hex 24); platform=$(hex 24); backup=$(hex 24); restore=$(hex 24)

  step "writing $VAULT/$DB_ITEM"
  create_item "$DB_ITEM" <<EOF || die "op rejected $DB_ITEM; nothing was written"
POSTGRES_PASSWORD=$pg
ADMIN_URL=postgres://postgres:$pg@$DB_HOST/postgres
CADENCE_OWNER_PASSWORD=$owner
APP_USER_PASSWORD=$tenant
APP_PLATFORM_PASSWORD=$platform
CADENCE_BACKUP_PASSWORD=$backup
CADENCE_RESTORE_PASSWORD=$restore
DATABASE_OWNER_URL=postgres://cadence_owner:$owner@$DB_HOST/cadence
EOF

  step "writing $VAULT/$APP_ITEM"
  create_item "$APP_ITEM" <<EOF || die "op rejected $APP_ITEM after $DB_ITEM was written; delete $DB_ITEM and re-run"
DATABASE_URL=postgres://app_user:$tenant@$DB_HOST/cadence
DATABASE_PLATFORM_URL=postgres://app_platform:$platform@$DB_HOST/cadence
MESSAGE_LINK_SECRET=$(hex 32)
RESEND_API_KEY=$resend_key
MAIL_FROM_ADDRESS=no-reply@$domain
${webhook:+RESEND_WEBHOOK_SECRET=$webhook}
EOF

  # Read back rather than trusting exit codes.
  [ -n "$(field_value "$APP_ITEM" DATABASE_URL)" ] && [ -n "$(field_value "$DB_ITEM" ADMIN_URL)" ] \
    || die "the items were not readable afterwards; check them in 1Password"
  green "created $APP_ITEM and $DB_ITEM (mail from no-reply@$domain)"
  [ -n "$webhook" ] || warn "RESEND_WEBHOOK_SECRET is not set yet; web and worker will not start until it is. Run: $0 webhook"
  cmd_show
}

cmd_webhook() {
  need_session
  item_exists "$APP_ITEM" || die "$APP_ITEM does not exist yet; run '$0 create' first"
  local webhook="${RESEND_WEBHOOK_SECRET:-}"
  if [ -z "$webhook" ]; then
    [ -t 0 ] || die "no terminal to prompt on; set RESEND_WEBHOOK_SECRET in the environment instead"
    read -r -s -p "Resend webhook signing secret (whsec_...): " webhook; echo
  fi
  valid_webhook_secret "$webhook" || die "that is not a Resend signing secret (whsec_ followed by base64); nothing was written"

  set_app_field RESEND_WEBHOOK_SECRET "$webhook"
  green "RESEND_WEBHOOK_SECRET stored. The operator syncs it within a few minutes and restarts web and worker."
}

cmd_resend_key() {
  need_session
  item_exists "$APP_ITEM" || die "$APP_ITEM does not exist yet; run '$0 create' first"
  local key; key=$(source_resend_key)
  valid_resend_key "$key" || die "$RESEND_SOURCE_ITEM has no usable RESEND_API_KEY (re_ and no spaces); nothing was written"
  set_app_field RESEND_API_KEY "$key"
  green "RESEND_API_KEY copied again (${#key} chars, trimmed). The operator syncs it within 10 minutes."
}

case "${1:-}" in
  show)    cmd_show ;;
  create)  cmd_create ;;
  webhook) cmd_webhook ;;
  resend-key) cmd_resend_key ;;
  *)
    sed -n '2,7p' "$0" | sed 's/^# \{0,1\}//' >&2
    exit 1 ;;
esac
