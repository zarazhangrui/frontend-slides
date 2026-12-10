#!/usr/bin/env bash
# deploy.sh — Deploy a slide deck to Vercel for instant sharing
#
# Usage:
#   bash scripts/deploy.sh <path-to-slide-folder-or-html> [--dry-run]
#
# Examples:
#   bash scripts/deploy.sh ./my-pitch-deck/
#   bash scripts/deploy.sh ./presentation.html
#
# What this does:
#   1. Checks if Vercel CLI is installed (installs if not)
#   2. Checks if user is logged in (guides through login if not)
#   3. Deploys the slide deck to a public URL
#   4. Prints the live URL
#
# The deployed URL is permanent and works on any device (mobile, tablet, desktop).
# No server to maintain — Vercel hosts it for free.
set -euo pipefail

# ─── Colors ────────────────────────────────────────────────
RED='\033[0;31m'
GREEN='\033[0;32m'
CYAN='\033[0;36m'
YELLOW='\033[1;33m'
BOLD='\033[1m'
NC='\033[0m'

info()  { echo -e "${CYAN}ℹ${NC} $*"; }
ok()    { echo -e "${GREEN}✓${NC} $*"; }
warn()  { echo -e "${YELLOW}⚠${NC} $*"; }
err()   { echo -e "${RED}✗${NC} $*" >&2; }

# ─── Input validation ─────────────────────────────────────

if [[ $# -lt 1 ]]; then
    err "Usage: bash scripts/deploy.sh <path-to-slide-folder-or-html> [--dry-run]"
    err ""
    err "Examples:"
    err "  bash scripts/deploy.sh ./my-pitch-deck/"
    err "  bash scripts/deploy.sh ./presentation.html"
    exit 1
fi

INPUT="$1"
DRY_RUN=false
[[ "${2:-}" == "--dry-run" ]] && DRY_RUN=true

# ─── Collect exactly what gets uploaded ──────────────────
# Only regular files referenced by the HTML and resolving inside its folder
# are copied (no directories, symlinks, "..", absolute paths or secrets).
# A manifest is always printed before uploading; --dry-run stops there.

is_sensitive() {
    case "$(basename "$1")" in
        .env|.env.*|*.pem|*.key|*.p12|*.pfx|id_rsa*|id_ed25519*|id_ecdsa*|.npmrc|.netrc|.git*|.DS_Store) return 0 ;;
    esac
    case "/$1/" in */.git/*|*/.ssh/*|*/node_modules/*) return 0 ;; esac
    return 1
}

extract_refs() {
    # src=/href=/poster= with double, single or no quotes, plus CSS url(...)
    grep -oE "(src|href|poster)[[:space:]]*=[[:space:]]*(\"[^\"]*\"|'[^']*'|[^[:space:]>\"']+)|url\([[:space:]]*(\"[^\"]*\"|'[^']*'|[^)\"']+)[[:space:]]*\)" "$1" 2>/dev/null \
        | sed -E "s/^(src|href|poster)[[:space:]]*=[[:space:]]*//; s/^url\([[:space:]]*//; s/[[:space:]]*\)\$//; s/^[\"']//; s/[\"']\$//" \
        | sort -u
}

WORK_ROOT=""
if [[ -f "$INPUT" && "$INPUT" == *.html ]]; then
    WORK_ROOT=$(mktemp -d)
    DEPLOY_DIR="$WORK_ROOT/deck"
    mkdir -p "$DEPLOY_DIR"
    cp "$INPUT" "$DEPLOY_DIR/index.html"
    PARENT_DIR=$(cd "$(dirname "$INPUT")" && pwd -P)

    COPIED=0; SKIPPED=0
    while IFS= read -r ref; do
        ref="${ref%%[?#]*}"                       # drop ?query and #fragment
        [[ -z "$ref" ]] && continue
        case "$ref" in
            /*|*:*|.|./|..|../*|*/../*|*/..|~*) continue ;;   # absolute, URL/scheme, traversal
        esac
        ref="${ref#./}"
        SOURCE_FILE="$PARENT_DIR/$ref"
        [[ -f "$SOURCE_FILE" && ! -L "$SOURCE_FILE" ]] || continue   # regular files only
        SRC_DIR=$(cd "$(dirname "$SOURCE_FILE")" 2>/dev/null && pwd -P) || continue
        case "$SRC_DIR/" in "$PARENT_DIR"/*) ;; *) continue ;; esac  # must stay inside deck folder
        if is_sensitive "$ref"; then
            warn "Skipping sensitive-looking file: $ref"; SKIPPED=$((SKIPPED+1)); continue
        fi
        mkdir -p "$DEPLOY_DIR/$(dirname "$ref")"
        cp "$SOURCE_FILE" "$DEPLOY_DIR/$ref"
        COPIED=$((COPIED+1))
    done < <(extract_refs "$INPUT")

    CLEANUP_TEMP=true
    info "Single HTML file detected — copied index.html + $COPIED referenced file(s) ($SKIPPED skipped)."
elif [[ -d "$INPUT" ]]; then
    # Verify the folder has an index.html
    if [[ ! -f "$INPUT/index.html" ]]; then
        err "Folder '$INPUT' does not contain an index.html file."
        err "Make sure your presentation folder has an index.html."
        exit 1
    fi
    INPUT_REAL=$(cd "$INPUT" && pwd -P)
    if [[ "$INPUT_REAL" == "$(cd ~ && pwd -P)" || -e "$INPUT/.git" ]] || compgen -G "$INPUT/.env*" >/dev/null; then
        err "Refusing to deploy '$INPUT': it looks like a home or project folder (.git or .env present)."
        err "Put only the deck (index.html + its assets) in a new, empty folder and deploy that."
        exit 1
    fi
    DEPLOY_DIR="$INPUT"
    CLEANUP_TEMP=false
else
    err "'$INPUT' is not a valid HTML file or directory."
    exit 1
fi

# ─── Manifest: exactly what will be uploaded ──────────────
echo ""
info "Files that will be uploaded (publicly) from: $DEPLOY_DIR"
( cd "$DEPLOY_DIR" && find . -type f | sed 's|^\./|    |' | sort )
FILE_COUNT=$(find "$DEPLOY_DIR" -type f | wc -l | tr -d ' ')
info "Total: $FILE_COUNT file(s), $(du -sh "$DEPLOY_DIR" | cut -f1)"
if [[ "$DRY_RUN" == "true" ]]; then
    ok "Dry run — nothing was uploaded."
    [[ "$CLEANUP_TEMP" == "true" ]] && rm -rf "$WORK_ROOT"
    exit 0
fi

# ─── Step 1: Check for Vercel CLI ─────────────────────────

echo ""
echo -e "${BOLD}╔══════════════════════════════════════╗${NC}"
echo -e "${BOLD}║       Deploy Slides to Vercel         ║${NC}"
echo -e "${BOLD}╚══════════════════════════════════════╝${NC}"
echo ""

if ! command -v npx &>/dev/null; then
    err "Node.js is required but not installed."
    err ""
    err "Install Node.js:"
    err "  macOS:   brew install node"
    err "  or visit https://nodejs.org and download the installer"
    exit 1
fi

info "Checking Vercel CLI..."

# Check if vercel is available (either globally or via npx)
if command -v vercel &>/dev/null; then
    VERCEL_CMD="vercel"
    ok "Vercel CLI found"
elif npx --yes vercel --version &>/dev/null 2>&1; then
    VERCEL_CMD="npx --yes vercel"
    ok "Vercel CLI available via npx"
else
    info "Installing Vercel CLI..."
    npm install -g vercel
    VERCEL_CMD="vercel"
    ok "Vercel CLI installed"
fi

# ─── Step 2: Check login status ───────────────────────────

echo ""
info "Checking Vercel login status..."

# Try to check if logged in by running whoami
if ! $VERCEL_CMD whoami &>/dev/null 2>&1; then
    echo ""
    warn "You're not logged in to Vercel yet."
    echo ""
    echo -e "${BOLD}To log in, run this command and follow the prompts:${NC}"
    echo ""
    echo "    vercel login"
    echo ""
    echo "If you don't have a Vercel account yet:"
    echo "  1. Go to https://vercel.com/signup"
    echo "  2. Sign up with GitHub, GitLab, email, or any method"
    echo "  3. Come back here and run: vercel login"
    echo "  4. Then re-run this deploy script"
    echo ""

    # Try interactive login
    echo -e "${YELLOW}Attempting interactive login now...${NC}"
    echo ""
    $VERCEL_CMD login || {
        err "Login failed. Please run 'vercel login' manually and try again."
        [[ "$CLEANUP_TEMP" == "true" ]] && rm -rf "$WORK_ROOT"
        exit 1
    }
    echo ""
    ok "Logged in to Vercel!"
fi

VERCEL_USER=$($VERCEL_CMD whoami 2>/dev/null || echo "unknown")
ok "Logged in as: $VERCEL_USER"

# ─── Step 3: Deploy ───────────────────────────────────────

echo ""
info "Deploying slides..."
echo ""

# Deploy with sensible defaults:
#   --yes: skip confirmation prompts
#   --prod: deploy to production URL (not preview)
#   --name: use the folder name as the project name
DECK_NAME=$(basename "$DEPLOY_DIR")
# If we used a temp dir, use the original filename without .html
if [[ "$CLEANUP_TEMP" == "true" ]]; then
    DECK_NAME=$(basename "$INPUT" .html)
fi

# Sanitize project name for Vercel:
# - lowercase, replace spaces/special chars with hyphens
# - collapse multiple hyphens, trim to 100 chars
DECK_NAME=$(echo "$DECK_NAME" | tr '[:upper:]' '[:lower:]' | sed 's/[^a-z0-9._-]/-/g' | sed 's/--*/-/g' | sed 's/^-//;s/-$//' | cut -c1-100)
# Never allow an empty / dot-only name (would make the rename target $TMPDIR itself)
[[ -z "${DECK_NAME//./}" ]] && DECK_NAME="slides-deck"

# Vercel uses the directory name as the project name, so rename the deploy
# directory to the sanitized deck name (avoids deprecated --name flag)
if [[ "$CLEANUP_TEMP" == "true" ]]; then
    RENAMED_DIR="$WORK_ROOT/$DECK_NAME"
    mv "$DEPLOY_DIR" "$RENAMED_DIR"
    DEPLOY_DIR="$RENAMED_DIR"
fi

DEPLOY_OUTPUT=$($VERCEL_CMD deploy "$DEPLOY_DIR" --yes --prod 2>&1) || {
    err "Deployment failed:"
    echo "$DEPLOY_OUTPUT"
    [[ "$CLEANUP_TEMP" == "true" ]] && rm -rf "$WORK_ROOT"
    exit 1
}

# Extract the URL from output
DEPLOY_URL=$(echo "$DEPLOY_OUTPUT" | grep -o 'https://[^ ]*' | tail -1)

# ─── Step 4: Success ──────────────────────────────────────

echo ""
echo -e "${BOLD}════════════════════════════════════════${NC}"
ok "Slides deployed successfully!"
echo ""
echo -e "  ${BOLD}Live URL:${NC}  $DEPLOY_URL"
echo ""
echo "  This URL works on any device — phones, tablets, laptops."
echo "  Share it via Slack, email, text, or anywhere."
echo ""
echo -e "  ${CYAN}Tip:${NC} To take it down later, visit https://vercel.com/dashboard"
echo -e "       and delete the project '${DECK_NAME}'."
echo -e "${BOLD}════════════════════════════════════════${NC}"
echo ""

# ─── Cleanup ──────────────────────────────────────────────

if [[ "$CLEANUP_TEMP" == "true" ]]; then
    rm -rf "$WORK_ROOT"
fi
