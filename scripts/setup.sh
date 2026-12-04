#!/usr/bin/env bash
# One-time Cloudflare resource bootstrap for self-hosting this CRM.
#
# Idempotent: safe to re-run. Reuses anything that already exists (by
# name) instead of erroring, and only writes into wrangler.jsonc the
# fields that are still placeholders.
#
# Requires: Cloudflare authentication, Node + pnpm.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

WORKER_DIR="apps/worker"
WEB_DIR="apps/web"
WORKER_CONFIG="$WORKER_DIR/wrangler.jsonc"
WEB_CONFIG="$WEB_DIR/wrangler.jsonc"
DB_NAME="whatsapp-ai"
MEDIA_BUCKET="whatsapp-ai-media"
BACKUP_BUCKET="whatsapp-ai-backups"
QUEUE_NAME="wa-broadcast-dispatch"
VECTORIZE_INDEX="wa-messages"
AGENT_VECTORIZE_INDEX="wa-docs"
KV_BINDING="REPLY_CACHE"

# Create wrangler.jsonc / .env.production from templates if missing.
node scripts/config.mjs

# Wrangler is a devDependency of apps/worker and apps/web.
# Every invocation below runs from inside apps/worker.
wrangler() {
  (cd "$WORKER_DIR" && pnpm exec wrangler "$@")
}

echo "==> Checking Cloudflare auth..."

if ! wrangler whoami >/dev/null 2>&1; then
  echo "Not logged in. Run '(cd apps/worker && pnpm exec wrangler login)' first, then re-run this script." >&2
  exit 1
fi

# ── D1 database (shared by both Workers) ────────────────────────────────

echo "==> D1 database ($DB_NAME)..."

CURRENT_DB_ID=$(
  grep -A2 '"d1_databases"' "$WORKER_CONFIG" |
  grep -o '"database_id": *"[^"]*"' |
  head -1 |
  sed 's/.*"\([^"]*\)"$/\1/'
)

if [ "$CURRENT_DB_ID" = "REPLACE_WITH_D1_DATABASE_ID" ] || [ -z "$CURRENT_DB_ID" ]; then

  # D1 LIST supports --json.
  EXISTING=$(
    wrangler d1 list --json | node -e "
      let s = '';

      process.stdin.on('data', d => s += d);

      process.stdin.on('end', () => {
        try {
          const parsed = JSON.parse(s);
          const list = Array.isArray(parsed)
            ? parsed
            : (Array.isArray(parsed.result) ? parsed.result : []);

          const db = list.find(d => d.name === '$DB_NAME');

          if (db) {
            console.log(db.uuid || db.database_id || '');
          }
        } catch (e) {
          console.error('Could not parse D1 database list:', e.message);
          process.exit(1);
        }
      });
    "
  )

  if [ -n "${EXISTING:-}" ]; then

    DB_ID="$EXISTING"
    echo "    found existing database, id=$DB_ID"

  else

    # D1 CREATE does NOT support --json.
    OUTPUT=$(wrangler d1 create "$DB_NAME")

    # Extract database_id from Wrangler's normal configuration output.
    DB_ID=$(
      printf '%s\n' "$OUTPUT" | node -e '
        let s = "";

        process.stdin.on("data", d => s += d);

        process.stdin.on("end", () => {
          const match = s.match(/"database_id"\s*:\s*"([^"]+)"/);

          if (!match) {
            console.error("Could not extract database_id from Wrangler output.");
            process.exit(1);
          }

          console.log(match[1]);
        });
      '
    )

    if [ -z "$DB_ID" ]; then
      echo "ERROR: D1 database was created but its ID could not be extracted." >&2
      exit 1
    fi

    echo "    created database, id=$DB_ID"

  fi

  # Write the database ID into both Worker configurations.
  node -e "
    const fs = require('fs');

    for (const path of ['$WORKER_CONFIG', '$WEB_CONFIG']) {
      let src = fs.readFileSync(path, 'utf8');

      src = src.replace(
        /\"database_id\": *\"[^\"]*\"/,
        '\"database_id\": \"$DB_ID\"'
      );

      fs.writeFileSync(path, src);
    }
  "

else

  DB_ID="$CURRENT_DB_ID"
  echo "    already configured, id=$DB_ID"

fi

# ── R2 bucket (media) ────────────────────────────────────────────────────

echo "==> R2 bucket ($MEDIA_BUCKET)..."

if wrangler r2 bucket list 2>/dev/null | grep -q "$MEDIA_BUCKET"; then
  echo "    already exists"
else
  CI=true wrangler r2 bucket create "$MEDIA_BUCKET"
fi

# ── R2 bucket (restricted encrypted backups) ────────────────────────────

echo "==> R2 backup bucket ($BACKUP_BUCKET)..."

if wrangler r2 bucket list 2>/dev/null | grep -q "$BACKUP_BUCKET"; then
  echo "    already exists"
else
  CI=true wrangler r2 bucket create "$BACKUP_BUCKET"
fi

# Configure backup expiration. Safe to skip if already configured.
wrangler r2 bucket lifecycle add \
  "$BACKUP_BUCKET" \
  "expire-d1-backups" \
  "backups/" \
  --expire-days 30 \
  --force >/dev/null 2>&1 || true

# ── Queue (safe-broadcast dispatch) ──────────────────────────────────────

echo "==> Queue ($QUEUE_NAME)..."

if wrangler queues list 2>/dev/null | grep -q "$QUEUE_NAME"; then
  echo "    already exists"
else
  wrangler queues create "$QUEUE_NAME"
fi

# ── Vectorize indexes (semantic search + agent RAG) ──────────────────────

for INDEX in "$VECTORIZE_INDEX" "$AGENT_VECTORIZE_INDEX"; do

  echo "==> Vectorize index ($INDEX)..."

  if wrangler vectorize list 2>/dev/null | grep -q "$INDEX"; then
    echo "    already exists"
  else
    wrangler vectorize create "$INDEX" --dimensions=1024 --metric=cosine
  fi

done

# ── KV namespace (AI agent reply cache) ──────────────────────────────────

echo "==> KV namespace ($KV_BINDING)..."

CURRENT_KV_ID=$(
  grep -A2 '"kv_namespaces"' "$WORKER_CONFIG" |
  grep -o '"id": *"[^"]*"' |
  head -1 |
  sed 's/.*"\([^"]*\)"$/\1/'
)

if [ "$CURRENT_KV_ID" = "REPLACE_WITH_KV_NAMESPACE_ID" ] || [ -z "$CURRENT_KV_ID" ]; then

  # Wrangler KV namespace list returns JSON directly.
  # It does NOT accept a --json flag.
  KV_LIST=$(wrangler kv namespace list)

  KV_ID=$(
    printf '%s\n' "$KV_LIST" | node -e "
      let s = '';

      process.stdin.on('data', d => s += d);

      process.stdin.on('end', () => {
        try {
          const parsed = JSON.parse(s);
          const list = Array.isArray(parsed)
            ? parsed
            : (Array.isArray(parsed.result) ? parsed.result : []);

          const ns = list.find(n => n.title === '$KV_BINDING');

          if (ns) {
            console.log(ns.id);
          }
        } catch (e) {
          console.error('Could not parse KV namespace list:', e.message);
          process.exit(1);
        }
      });
    "
  )

  if [ -z "${KV_ID:-}" ]; then

    echo "    creating namespace..."

    wrangler kv namespace create "$KV_BINDING" >/dev/null

    # Retrieve the ID after creation.
    KV_LIST=$(wrangler kv namespace list)

    KV_ID=$(
      printf '%s\n' "$KV_LIST" | node -e "
        let s = '';

        process.stdin.on('data', d => s += d);

        process.stdin.on('end', () => {
          try {
            const parsed = JSON.parse(s);
            const list = Array.isArray(parsed)
              ? parsed
              : (Array.isArray(parsed.result) ? parsed.result : []);

            const ns = list.find(n => n.title === '$KV_BINDING');

            if (ns) {
              console.log(ns.id);
            }
          } catch (e) {
            console.error('Could not parse KV namespace list:', e.message);
            process.exit(1);
          }
        });
      "
    )

  fi

  if [ -z "${KV_ID:-}" ]; then
    echo "ERROR: Could not resolve KV namespace ID." >&2
    exit 1
  fi

  # Write the namespace ID into worker configuration.
  node -e "
    const fs = require('fs');

    let src = fs.readFileSync('$WORKER_CONFIG', 'utf8');

    const pattern = /(\"kv_namespaces\"[\s\S]*?\"id\": *)\"[^\"]*\"/;

    if (!pattern.test(src)) {
      console.error('Could not find KV namespace ID field in worker config.');
      process.exit(1);
    }

    src = src.replace(pattern, '\$1\"$KV_ID\"');

    fs.writeFileSync('$WORKER_CONFIG', src);
  "

  echo "    wrote id into $WORKER_CONFIG"

else

  echo "    already configured, id=$CURRENT_KV_ID"

fi

# ── Run D1 migrations (remote) ───────────────────────────────────────────

echo "==> Applying D1 migrations..."

CI=true wrangler d1 migrations apply "$DB_NAME" --remote

# ── Auth secret ──────────────────────────────────────────────────────────

echo "==> Better Auth secret..."

if (
  cd "$WEB_DIR" &&
  pnpm exec wrangler secret list 2>/dev/null |
  grep -q "BETTER_AUTH_SECRET"
); then

  echo "    already set"

else

  GENERATED=$(node -e "console.log(require('crypto').randomBytes(32).toString('hex'))")

  (
    cd "$WEB_DIR" &&
    echo "$GENERATED" | pnpm exec wrangler secret put BETTER_AUTH_SECRET
  )

  echo "    generated and set a new secret"

fi

# ── WebSocket token secret ───────────────────────────────────────────────

# Signs/verifies the short-lived token the browser presents when opening a
# WebSocket to the engine's /ws endpoint.
# Must be the SAME value in both apps — generate it once here and set it
# in both.

echo "==> WebSocket token secret (WS_TOKEN_SECRET)..."

if (
  cd "$WEB_DIR" &&
  pnpm exec wrangler secret list 2>/dev/null |
  grep -q "WS_TOKEN_SECRET"
); then

  echo "    already set"

else

  GENERATED=$(node -e "console.log(require('crypto').randomBytes(32).toString('hex'))")

  (
    cd "$WEB_DIR" &&
    echo "$GENERATED" | pnpm exec wrangler secret put WS_TOKEN_SECRET
  )

  (
    cd "$WORKER_DIR" &&
    echo "$GENERATED" | pnpm exec wrangler secret put WS_TOKEN_SECRET
  )

  echo "    generated and set a new secret in both apps"

fi

# ── Engine internal secret (web -> engine auth) ──────────────────────────

echo "==> Engine internal secret (ENGINE_INTERNAL_SECRET)..."

if (
  cd "$WEB_DIR" &&
  pnpm exec wrangler secret list 2>/dev/null |
  grep -q "ENGINE_INTERNAL_SECRET"
); then

  echo "    already set"

else

  GENERATED=$(node -e "console.log(require('crypto').randomBytes(32).toString('hex'))")

  (
    cd "$WEB_DIR" &&
    echo "$GENERATED" | pnpm exec wrangler secret put ENGINE_INTERNAL_SECRET
  )

  (
    cd "$WORKER_DIR" &&
    echo "$GENERATED" | pnpm exec wrangler secret put ENGINE_INTERNAL_SECRET
  )

  echo "    generated and set a new secret in both apps"

fi

# ── Validate BETTER_AUTH_URL ─────────────────────────────────────────────

echo "==> Validating BETTER_AUTH_URL..."

AUTH_URL=$(
  grep -o '"BETTER_AUTH_URL": *"[^"]*"' "$WEB_CONFIG" |
  sed 's/.*"\([^"]*\)"$/\1/'
)

if [ "$AUTH_URL" = "http://localhost:3000" ]; then

  echo ""
  echo "  WARNING: BETTER_AUTH_URL is still set to http://localhost:3000" >&2
  echo "  Update it in $WEB_CONFIG to your production URL before deploying." >&2
  echo "  Example: \"BETTER_AUTH_URL\": \"https://app.yourdomain.com\"" >&2
  echo ""

fi

# ── Validate Resend from-email ───────────────────────────────────────────

echo "==> Validating RESEND_FROM_EMAIL..."

RESEND_FROM=$(
  grep -o '"RESEND_FROM_EMAIL": *"[^"]*"' "$WEB_CONFIG" |
  sed 's/.*"\([^"]*\)"$/\1/'
)

if [ "$RESEND_FROM" = "onboarding@resend.dev" ]; then

  echo ""
  echo "  WARNING: RESEND_FROM_EMAIL is still set to onboarding@resend.dev (sandbox mode)." >&2
  echo "  Invitation emails will fail silently in production." >&2
  echo "  Update it in $WEB_CONFIG to a domain you've verified with Resend." >&2
  echo ""

fi

echo ""
echo "Setup complete."
echo ""
echo "Next steps:"
echo "  1. Set BETTER_AUTH_URL in $WEB_CONFIG."
echo "  2. Set CORS_ORIGIN in $WORKER_CONFIG."
echo "  3. Set VITE_ENGINE_URL in $WEB_CONFIG and $WEB_DIR/.env.production."
echo "  4. Run 'pnpm deploy'."
