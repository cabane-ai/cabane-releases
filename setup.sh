#!/usr/bin/env bash
# Set up this Cabane once `docker compose up -d` has started it: wait for it,
# sign the built-in Companion in to a model, and print the link that creates the
# first account.
#
#   ./setup.sh        from the folder holding compose.yaml
#
# The sign-in can be skipped, and the link is printed whatever happened to it.
# Run again on an instance that has its account, it prints no link and still
# offers the sign-in.
set -euo pipefail
cd "$(dirname "$0")"

# The project name as Compose itself resolves it, read only to be sure there is
# a Cabane here before anything waits on one.
project=$(docker compose config --format json | sed -n 's/^  "name": "\([^"]*\)",\{0,1\}$/\1/p' | head -n 1) || project=""
case "$project" in
  '' | *[!a-z0-9_-]*)
    echo "Couldn't read this Cabane's project name from docker compose config." >&2
    exit 1
    ;;
esac

# One budget for the app and the Companion together.
deadline=$((SECONDS + 300))
wait_for() {
  until "$1"; do
    if ((SECONDS >= deadline)); then
      echo "Cabane hasn’t started. Check  docker compose logs app  and  docker compose logs companion" >&2
      exit 1
    fi
    sleep 2
  done
}

# The app's own health check, from inside its container.
app_started() {
  docker compose exec -T app node -e \
    "fetch('http://127.0.0.1:8788/healthz').then((r) => process.exit(r.ok ? 0 : 1), () => process.exit(1))" \
    >/dev/null 2>&1
}

# Whether the instance has an account, from the app's own command: `none`, with
# the setup link in $link, or `set`. Anything else the command or Compose
# answered is an error: what it said goes to the terminal, and the script stops.
read_account() {
  local err code=0
  err=$(mktemp)
  link=$(docker compose exec -T app node dist/workspace.js setup-link 2>"$err") || code=$?
  if [ "$code" -eq 0 ] && [ -n "$link" ]; then
    account=none
  elif [ "$code" -eq 1 ] && grep -qxF 'This Cabane server is already set up.' "$err"; then
    account=set
  else
    cat "$err" >&2
    rm -f "$err"
    exit 1
  fi
  rm -f "$err"
}

# The Companion keeps a marker, with its process id, while it waits to pair itself
# with the first account.
companion_waiting() {
  # shellcheck disable=SC2016 # expanded by the Companion's shell
  docker compose exec -T companion sh -c \
    'pid=$(cat "${CABANE_COMPANION_HOME:-$HOME}/.cabane/waiting-for-first-account" 2>/dev/null) && kill -0 "$pid"' \
    >/dev/null 2>&1
}

# Connect a harness to the Companion, which checks its sign-in there and prints its own
# line: connected, or, before this Cabane's first account exists, signed in and
# connecting when the Companion pairs. Its exit code says whether the check passed.
companion_connect() {
  docker compose exec -T companion cabane connect "$1" </dev/null
}

echo "Waiting for Cabane to start…"
wait_for app_started

read_account

# The Companion is in the stack unless BUILT_IN_COMPANION=0 scaled it to nothing.
companion=$(docker compose ps -a -q companion 2>/dev/null || true)

if [ "$account" = set ]; then
  echo "This Cabane is already set up."
  if [ -z "$companion" ]; then
    exit 0
  fi
elif [ -n "$companion" ]; then
  wait_for companion_waiting
fi

if [ -n "$companion" ]; then
  while :; do
    printf '%s\n' \
      "Sign the Companion in to a model, so your agents can answer:" \
      "  1) Claude Code" \
      "  2) Codex" \
      "  3) Skip for now"
    printf 'Choose 1, 2 or 3: '
    # No more input is the same as skipping.
    read -r choice || choice=3
    case "$choice" in
      1)
        harness="Claude Code"
        login=(claude auth login)
        runtime=claude-code
        ;;
      2)
        harness="Codex"
        login=(codex login --device-auth)
        runtime=codex
        ;;
      3)
        echo "Skipped. Run  ./setup.sh  again when you’re ready to sign in."
        break
        ;;
      *) continue ;;
    esac
    # On this terminal: the login prints a link to open, and may ask for a code back.
    signed=0
    docker compose exec companion "${login[@]}" || signed=$?
    # A sign-in stopped part way leaves the cursor at the end of its own prompt.
    if [ "$signed" -ne 0 ]; then
      echo
    fi
    if companion_connect "$runtime"; then
      break
    fi
    echo "$harness isn’t connected yet."
  done
fi

# Read again: the account may have been created while the sign-in ran.
if [ "$account" = none ]; then
  read_account
  if [ "$account" = none ]; then
    printf '\n%s\n  %s\n' "Create the first account:" "$link"
  fi
fi
