#!/bin/sh
# Upgrade this Cabane to the newest release, with a backup first, and go back from it.
#
#   sh upgrade.sh                        upgrade to the newest release, with a backup first
#   sh upgrade.sh check                  say whether a newer release is out, and what to read first
#   sh upgrade.sh rollback [<backup>]    go back to the release and database from before an upgrade
#
#   --yes          don't ask first
#   --no-backup    upgrade without taking a backup
#
# Run it from the folder holding compose.yaml. It needs curl, tar and Docker.
#
# Every command but `rollback` downloads the newest release and runs that release's copy of this
# script, with this folder in CABANE_UPGRADE_FOLDER. That variable and the arguments are all one
# release's script hands another: a fix to the upgrade reaches the upgrade that needs it.
set -eu
umask 077

LATEST=https://github.com/cabane-ai/cabane-releases/releases/latest/download/cabane.tar.gz
NOTES=https://cabane.ai/docs/release-notes
WAIT_SECONDS=600

say() { echo "$*" >&2; }

usage() {
  sed -n '4,9s/^#//p' "$0" >&2
  exit 2
}

command=upgrade
yes=no
backup=yes
named=""
# In a function, so the arguments are still whole for the handover.
parse() {
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --yes) yes=yes ;;
      --no-backup) backup=no ;;
      check | rollback)
        [ "$command" = upgrade ] || usage
        command=$1
        ;;
      -*) usage ;;
      *)
        [ "$command" = rollback ] && [ -z "$named" ] || usage
        named=${1%/}
        ;;
    esac
    shift
  done
  [ "$command" = upgrade ] || [ "$backup" = yes ] || usage
}
parse "$@"

# This script's own folder: the release folder, or the newest release unpacked beside it.
self=$(cd "$(dirname "$0")" && pwd)

# The installed copy only downloads the newest release and hands over to its copy.
if [ "$command" != rollback ] && [ -z "${CABANE_UPGRADE_FOLDER:-}" ]; then
  # The release's own modes are kept: a file a container reads, egress.conf among them, has to
  # stay readable to that container's user once it is copied into the release folder.
  download=$(mktemp -d)
  if ! curl -fsSL --max-time 300 -o "$download/cabane.tar.gz" "$LATEST" ||
    ! (umask 022 && tar -xzf "$download/cabane.tar.gz" -C "$download") ||
    [ ! -f "$download/cabane/upgrade.sh" ]; then
    rm -rf "$download"
    say "Couldn't download the newest release from github.com. Nothing was changed."
    exit 1
  fi
  rm -f "$download/cabane.tar.gz"
  CABANE_UPGRADE_FOLDER=$self
  export CABANE_UPGRADE_FOLDER
  exec sh "$download/cabane/upgrade.sh" "$@"
fi

folder=${CABANE_UPGRADE_FOLDER:-$self}
cd "$folder"

# The copy that was handed to removes the download when it ends: its own folder, and the
# folder that held it once that is empty.
if [ "$self" != "$folder" ]; then
  trap 'rm -rf "$self"; rmdir "$(dirname "$self")" 2>/dev/null || true' EXIT
fi

# The release a folder's compose.yaml is, from the first line the bundle writes into it.
version_of() {
  [ -f "$1/compose.yaml" ] &&
    sed -n '1s/^# Cabane \([0-9][0-9]*\.[0-9][0-9]*\.[0-9][0-9]*\), released from .*/\1/p' "$1/compose.yaml"
}

# Whether version $1 is newer than $2, each compared as three numbers.
newer() {
  awk -v a="$1" -v b="$2" 'BEGIN {
    split(a, x, "."); split(b, y, ".")
    for (i = 1; i <= 3; i++) { if (x[i] + 0 > y[i] + 0) exit 0; if (x[i] + 0 < y[i] + 0) exit 1 }
    exit 1
  }'
}

# The owner's own Companion image, from `.env` as Compose reads it: blank when the release's is
# used. A quoted value ends at its quote, an unquoted one at a ` #` comment.
own_image() {
  [ -f .env ] || return 0
  value=$(sed -n 's/^[[:space:]]*COMPANION_IMAGE[[:space:]]*=[[:space:]]*//p' .env | tail -n 1)
  case "$value" in
    \"*) value=${value#\"} && value=${value%%\"*} ;;
    \'*) value=${value#\'} && value=${value%%\'*} ;;
    *) value=$(printf '%s\n' "$value" | sed 's/[[:space:]]#.*//; s/[[:space:]]*$//') ;;
  esac
  echo "$value"
}

# The release's Companion image a folder's compose.yaml names when COMPANION_IMAGE is unset.
companion_image_of() {
  sed -n 's/.*\${COMPANION_IMAGE:-\([^}]*\)}.*/\1/p' "$1/compose.yaml" | head -n 1
}

# The services of the Compose project in the current folder, but those that run the owner's
# own image: a pull fails on an image that exists only on this machine.
pullable() {
  docker compose config | awk -v own="$1" '
    /^services:/ { in_services = 1; next }
    /^[^ ]/ { in_services = 0 }
    in_services && /^  [A-Za-z0-9_.-]+:[[:space:]]*$/ { name = $1; sub(/:$/, "", name); services[name] = 1; next }
    in_services && /^    image:/ {
      image = $0; sub(/^    image:[[:space:]]*/, "", image); gsub(/["\047]/, "", image)
      if (own != "" && image == own) delete services[name]
    }
    END { for (name in services) print name }
  '
}

# The pull, in the current folder, of every image but the owner's own.
pull() {
  services=$(pullable "$(own_image)") || return 1
  # shellcheck disable=SC2086 # one service name per word
  docker compose pull $services >&2
}

app_started() {
  docker compose exec -T app node -e \
    "fetch('http://127.0.0.1:8788/healthz').then((r) => process.exit(r.ok ? 0 : 1), () => process.exit(1))" \
    >/dev/null 2>&1
}

# Up to ten minutes for the application to answer, once Compose has started it.
wait_for_app() {
  docker compose up -d >&2 || return 1
  waited=0
  until app_started; do
    [ "$waited" -lt "$WAIT_SECONDS" ] || return 1
    sleep 5
    waited=$((waited + 5))
  done
}

# The regular files at the top of folder $1 put in folder $2, `.env` left out. Each is written
# beside its place and renamed into it, so a script that is running keeps reading its own.
copy_release() {
  for file in "$1"/* "$1"/.[!.]* "$1"/..?*; do
    [ -f "$file" ] || continue
    base=$(basename "$file")
    [ "$base" != .env ] || continue
    cp -p "$file" "$2/.$base.upgrading" && mv -f "$2/.$base.upgrading" "$2/$base" || return 1
  done
}

# The backups an upgrade took, oldest first: dated folders directly under `backups` that
# hold a `release` folder.
upgrade_backups() {
  [ -d backups ] || return 0
  for path in backups/*; do
    name=${path#backups/}
    case "$name" in
      [0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]-[0-9][0-9][0-9][0-9][0-9][0-9]) ;;
      *) continue ;;
    esac
    [ -d "$path/release" ] && echo "$path"
  done | sort
}

newest_backup() {
  [ -d backups ] || return 0
  ls backups | grep -E '^[0-9]{8}-[0-9]{6}$' | sort | tail -n 1
}

ask() {
  if [ "$yes" = yes ]; then return 0; fi
  if [ ! -t 0 ]; then
    say "Nothing was changed. $2"
    exit 1
  fi
  printf '%s' "$1" >&2
  answer=""
  read -r answer || true
  case $(echo "$answer" | tr 'A-Z' 'a-z') in
    y | yes) ;;
    *)
      say "Nothing was changed."
      exit 1
      ;;
  esac
}

installed_version() {
  installed=$(version_of .) || installed=""
  if [ -z "$installed" ]; then
    say "Couldn't read this server's release from compose.yaml. Run this from the release folder."
    exit 1
  fi
}

# What `check` says, on standard output. Returns 1 when no newer release is out.
report() {
  installed_version
  new=$(version_of "$self") || new=""
  if [ -z "$new" ]; then
    say "Couldn't download the newest release from github.com. Nothing was changed."
    exit 1
  fi
  if ! newer "$new" "$installed"; then
    echo "This server is on Cabane $installed. No newer release is out."
    return 1
  fi
  echo "This server is on Cabane $installed. Cabane $new is out."
  echo
  echo "Before upgrading, from the release notes:"
  echo
  if [ -f "$self/before-upgrading.txt" ]; then
    awk -v installed="$installed" '
      function newer(a, b,   x, y, i) {
        split(a, x, "."); split(b, y, ".")
        for (i = 1; i <= 3; i++) { if (x[i] + 0 > y[i] + 0) return 1; if (x[i] + 0 < y[i] + 0) return 0 }
        return 0
      }
      /^[0-9]+\.[0-9]+\.[0-9]+$/ { show = newer($0, installed) }
      show { print }
    ' "$self/before-upgrading.txt"
  fi
  echo "Release notes: $NOTES"
  if [ -n "$(own_image)" ]; then
    echo "COMPANION_IMAGE in .env names an image of your own. Before upgrading, build it again on $(companion_image_of "$self"): https://cabane.ai/docs/server-settings#custom-image"
  fi
}

cmd_check() {
  if report; then
    echo "To upgrade: sh upgrade.sh"
    exit 10
  fi
  exit 0
}

cmd_upgrade() {
  report || exit 0
  if [ "$backup" = yes ]; then
    ask "Upgrading takes a backup and starts Cabane $new, which stops any turn an agent is running on this machine. Upgrade now? [y/N] " \
      "To upgrade without being asked: sh upgrade.sh --yes"
  else
    ask "Upgrading starts Cabane $new with no backup first, so there is no going back from it. It stops any turn an agent is running on this machine. Upgrade now? [y/N] " \
      "To upgrade without being asked: sh upgrade.sh --yes"
  fi

  # The new images, against the new release's files and this server's settings, while the
  # release folder and the backups are as they were.
  say "Fetching Cabane $new."
  if [ -f .env ]; then cp .env "$self/.env"; fi
  if ! (cd "$self" && pull); then
    say "Couldn't fetch the images of Cabane $new. This server is still on $installed."
    exit 1
  fi
  rm -f "$self/.env"

  # The installed release's backup, before any file changes.
  taken=""
  if [ "$backup" = yes ]; then
    if ! sh ./backup.sh; then
      say "The backup failed, so nothing was upgraded."
      exit 1
    fi
    taken=backups/$(newest_backup)
    mkdir "$taken/release"
    copy_release . "$taken/release"
  fi

  copy_release "$self" .
  say "Starting Cabane $new."
  if ! wait_for_app; then
    say "Cabane $new hasn't started. Check: docker compose logs app"
    if [ -n "$taken" ]; then
      say "To go back to $installed: sh upgrade.sh rollback"
    else
      say "No backup was taken, so sh upgrade.sh rollback has nothing to go back to."
    fi
    exit 1
  fi

  kept=$(upgrade_backups | wc -l)
  for old in $(upgrade_backups | head -n "$((kept > 3 ? kept - 3 : 0))"); do
    rm -rf "$old"
    say "Removed the backup from an earlier upgrade: $old"
  done
  say "Cabane $new is running."
  if [ -n "$taken" ]; then say "To go back to $installed: sh upgrade.sh rollback"; fi
}

cmd_rollback() {
  if [ -n "$named" ]; then
    from=$named
    if [ ! -d "$from/release" ]; then
      say "$from wasn't taken by an upgrade, so it holds no release to go back to. To restore its database on this release: sh backup.sh restore $from database"
      exit 1
    fi
  else
    from=$(upgrade_backups | tail -n 1)
    if [ -z "$from" ]; then
      say "No backup from before an upgrade is in backups, so there is nothing to go back to."
      exit 1
    fi
  fi
  old=$(version_of "$from/release") || old=""
  if [ -z "$old" ]; then
    say "$from wasn't taken by an upgrade, so it holds no release to go back to. To restore its database on this release: sh backup.sh restore $from database"
    exit 1
  fi
  ask "This goes back to Cabane $old and the database in $from. What was written in Cabane since that backup is set aside with the database in use now. Go back now? [y/N] " \
    "To go back without being asked: sh upgrade.sh rollback --yes"

  # The release first: the restore starts the application from the release in this folder.
  copy_release "$from/release" .
  # The earlier images are usually still on this machine, and `up` says so if one isn't.
  pull || true
  if ! sh ./backup.sh restore "$from" database; then
    say "The database restore stopped. Its lines above say why, and what to run. The release folder holds Cabane $old. Once the restore is done, start it with: docker compose up -d"
    exit 1
  fi
  if ! wait_for_app; then
    say "Cabane $old hasn't started. Check: docker compose logs app"
    exit 1
  fi
  say "Cabane $old is running, on the database from $from."
}

case "$command" in
  check) cmd_check ;;
  upgrade) cmd_upgrade ;;
  rollback) cmd_rollback ;;
esac
