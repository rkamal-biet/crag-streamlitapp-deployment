#!/usr/bin/env bash
# Gets the code onto the server, puts app/.env in place, then runs setup_server.sh.
# Used by Option 1 (deploy.ps1 copies this file to the server and runs it over SSH).
#
#   bash bootstrap.sh <git-repo-url> <branch> <path-to-uploaded-.env> [path-to-git-token-file]
#
# The optional token file (for PRIVATE GitHub repos over HTTPS) is read once and deleted.
# The token is sent as an HTTP header, never stored in the repo's git config or URL.
set -euo pipefail

REPO_URL="${1:?usage: bootstrap.sh <git-repo-url> <branch> <env-file> [token-file]}"
BRANCH="${2:?branch missing}"
ENV_FILE="${3:?env file missing}"
TOKEN_FILE="${4:-}"
REPO_DIR="${REPO_DIR:-$HOME/banking-crag}"

git_auth=()
if [ -n "$TOKEN_FILE" ] && [ -s "$TOKEN_FILE" ]; then
  token="$(tr -d '\r\n' < "$TOKEN_FILE")"
  rm -f "$TOKEN_FILE"
  basic="$(printf 'x-access-token:%s' "$token" | base64 -w0)"
  git_auth=(-c "http.extraHeader=Authorization: Basic $basic")
fi
[ -z "$TOKEN_FILE" ] || rm -f "$TOKEN_FILE"

command -v git >/dev/null || { sudo apt-get update -qq && sudo apt-get install -y -qq git >/dev/null; }

if [ -d "$REPO_DIR/.git" ]; then
  echo "==> Updating $REPO_DIR to the latest '$BRANCH'"
  git -C "$REPO_DIR" "${git_auth[@]}" fetch --quiet origin "$BRANCH"
  git -C "$REPO_DIR" checkout --quiet -B "$BRANCH" "origin/$BRANCH"
  git -C "$REPO_DIR" reset --quiet --hard "origin/$BRANCH"   # app/.env is git-ignored, so it survives
else
  echo "==> Cloning $REPO_URL ($BRANCH) into $REPO_DIR"
  git "${git_auth[@]}" clone --quiet --branch "$BRANCH" "$REPO_URL" "$REPO_DIR"
fi

echo "==> Installing app/.env"
sed 's/\r$//' "$ENV_FILE" > "$REPO_DIR/app/.env"
chmod 600 "$REPO_DIR/app/.env"
rm -f "$ENV_FILE"

exec bash "$REPO_DIR/deployment/ec2/setup_server.sh"
