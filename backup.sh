#!/bin/sh
# Back up, check and restore this Cabane, one part at a time: the database, the keys, the
# settings (`.env`), the included Companion's configuration and, only when named, the files.
#
#   sh backup.sh                                  back up the database, keys, settings and Companion
#   sh backup.sh backup [part] [--to <folder>]    parts: database keys settings companion
#   sh backup.sh backup files --to <folder>       back up file contents to a folder on another disk
#   sh backup.sh check [<backup>]                 read this server, or one backup
#   sh backup.sh restore <backup> [part]          put back one part, or all of them in order
#   sh backup.sh switch <database>                use a database a restore loaded or set aside
#   sh backup.sh discard <database>               remove one of those
#
# Run it from the folder holding compose.yaml. No restore erases or writes over anything.
set -eu
cd "$(dirname "$0")"
umask 077

say() { echo "$*" >&2; }

usage() {
  sed -n '5,11s/^# *//p' "$0" >&2
  exit 2
}

# The volumes are `<project>_<volume>`, with the project name as Compose itself resolves it:
# the shell, then `.env`, then compose.yaml's `name:`.
read_project() {
  project=$(docker compose config --format json | sed -n 's/^  "name": "\([^"]*\)",\{0,1\}$/\1/p' | head -n 1)
  case "$project" in
    '' | *[!a-z0-9_-]*)
      say "Couldn't read this Cabane's project name from docker compose config."
      exit 1
      ;;
  esac
}

start_app() {
  restart_app=no
  if ! docker compose up -d app >&2; then
    say "Couldn't start the application again. Start it with: docker compose up -d app"
    return 1
  fi
}

is_running() { docker compose ps --services --status running 2>/dev/null | grep -Fx "$1" >/dev/null; }

# Every variable here is the whole script's: a function keeps its own under its own names.

# What an interrupted command still owes: the application it stopped, and a database it
# started on a Cabane that was stopped.
restart_app=no
stop_db=no
settle() {
  code=$?
  if [ "$restart_app" = yes ]; then start_app || code=1; fi
  if [ "$stop_db" = yes ]; then docker compose stop db >&2 || code=1; fi
  exit "$code"
}
trap settle EXIT

# A command that only reads leaves a stopped Cabane stopped.
leave_db_as_found() {
  if ! is_running db; then stop_db=yes; fi
}

# The backup command, in a container of the server's image beside the server. It runs with the
# application stopped too, and on a machine that has never started it. `nodeps` is for a
# command that needs no database.
dir=""
shown=""
tool() {
  mode=$1
  shift
  set -- app node dist/backup.js "$@"
  if [ "$mode" = nodeps ]; then set -- --no-deps "$@"; fi
  if [ -n "$dir" ]; then
    set -- -v "$dir:/backup" -e CABANE_BACKUP_DIR=/backup -e "CABANE_BACKUP_SHOWN=$shown" "$@"
  fi
  docker compose run --rm -T -e "CABANE_BACKUP_OWNER=$(id -u):$(id -g)" "$@"
}

# `docker compose run` makes a missing volume, empty. A server whose data is gone must be
# told so before that happens.
need_volumes() {
  for volume in db storage secrets; do
    if ! docker volume inspect "${project}_${volume}" >/dev/null 2>&1; then
      say "Couldn't inspect the Docker volume ${project}_${volume}. Check the Compose project name and run docker volume inspect ${project}_${volume}"
      exit 1
    fi
  done
}

# Sets `dir`, `name` and `shown` from the backup folder the person named.
find_backup() {
  given=${1%/}
  case "$given" in
    *.tar.gz | *.tgz)
      if [ -f "$given" ]; then
        say "$given is an archive from an earlier release. Restore it with the restore.sh of the release it was taken on, then upgrade."
        exit 1
      fi
      ;;
  esac
  for part in parts.txt manifest.json keys settings.env companion-home.tar.gz; do
    if [ -e "$given/$part" ]; then
      name=$(basename "$given")
      shown=$(dirname "$given")
      dir=$(cd "$shown" && pwd)
      return 0
    fi
  done
  say "$given isn't a backup folder."
  exit 1
}

backup_settings() {
  if [ -f .env ]; then
    cp .env "$dir/$name/settings.env" || return 1
    say "Settings: .env saved."
  else
    say "Settings: there is no .env, so nothing was saved."
  fi
}

# Only the Companion's configuration: its pairing, the agents' credentials, the variables and
# the harnesses' sign-ins and settings. Working folders and harness sessions are left out.
# Tar fails on a named path that is missing, so only what exists is named. The folders above
# the files go in as entries of their own, so a restore into a new volume gives them back to
# the Companion's user rather than to root. Numeric owners keep that user's id. Tar's exit 1
# is a file that changed while it was read; any other is an archive not to keep.
backup_companion() {
  if ! docker volume inspect "${project}_companion_home" >/dev/null 2>&1; then
    say "Included Companion: none on this server, so nothing was saved."
    return 0
  fi
  docker run --rm -v "${project}_companion_home:/home:ro" -v "$dir/$name:/out" \
    -e "OWNER=$(id -u):$(id -g)" postgres:17 sh -c '
      umask 077
      cd /home || exit 2
      set -- --no-recursion .
      for folder in .cabane .claude .codex; do
        [ ! -d "$folder" ] || set -- "$@" "$folder"
      done
      for path in .cabane/config.json .cabane/credentials .cabane/credentials.json \
        .cabane/secrets.json .claude/.credentials.json .claude.json .claude/settings.json \
        .codex/auth.json .codex/config.toml; do
        [ ! -e "$path" ] || set -- "$@" --recursion "$path"
      done
      tar --numeric-owner -czf /out/.companion-home.partial "$@" || [ $? -eq 1 ] || exit 2
      chown "$OWNER" /out/.companion-home.partial' ||
    return 1
  mv "$dir/$name/.companion-home.partial" "$dir/$name/companion-home.tar.gz" || return 1
  say "Included Companion: configuration saved."
}

cmd_backup() {
  only=""
  to=""
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --to)
        [ "$#" -ge 2 ] || usage
        to=$2
        shift
        ;;
      database | files | keys | settings | companion) [ -z "$only" ] || usage; only=$1 ;;
      *) usage ;;
    esac
    shift
  done
  # A copy of the files on the server's own disk is lost with it, so they go only where named.
  if [ "$only" = files ] && [ -z "$to" ]; then
    say "Files: not saved. They are backed up to a folder on another disk, named with --to: sh backup.sh backup files --to <folder>"
    exit 1
  fi
  to=${to:-backups}
  read_project
  case "$only" in '' | database | files | keys) need_volumes ;; esac
  # One part asked for by name, with nothing of it on this server, is no backup at all.
  if [ "$only" = settings ] && [ ! -f .env ]; then
    say "Settings: there is no .env, so nothing was saved."
    exit 1
  fi
  if [ "$only" = companion ] && ! docker volume inspect "${project}_companion_home" >/dev/null 2>&1; then
    say "Included Companion: none on this server, so nothing was saved."
    exit 1
  fi
  mkdir -p "$to"
  shown=${to%/}
  dir=$(cd "$to" && pwd)
  name=$(date -u +%Y%m%d-%H%M%S)
  if ! mkdir "$dir/$name" 2>/dev/null; then
    say "$shown/$name already exists. Run this again in a second."
    exit 1
  fi
  # What this backup is taken to hold, written before any of it is saved: a part named here
  # and absent from the folder is lost, not left out.
  for part in ${only:-database keys settings companion}; do
    case "$part" in
      settings) [ -f .env ] || continue ;;
      companion) docker volume inspect "${project}_companion_home" >/dev/null 2>&1 || continue ;;
    esac
    echo "$part" >>"$dir/$name/parts.txt"
  done
  missing=""
  case "$only" in
    '' | database | files | keys)
      leave_db_as_found
      status=0
      failed=$(tool deps backup "$name" ${only:+"$only"}) || status=$?
      # A command that stopped without naming a part saved none of what it was asked for.
      if [ "$status" -ne 0 ] && [ -z "$failed" ]; then failed=${only:-database keys}; fi
      for part in $failed; do missing="${missing:+$missing, }$part"; done
      ;;
  esac
  case "$only" in
    '' | settings) backup_settings || missing="${missing:+$missing, }settings" ;;
  esac
  case "$only" in
    '' | companion) backup_companion || missing="${missing:+$missing, }companion" ;;
  esac
  if [ -z "$only" ]; then
    say "Files: not in this backup. To back them up to another disk: sh backup.sh backup files --to <folder>"
  fi
  if [ -n "$missing" ]; then
    say "The backup in $shown/$name is missing: $missing."
    exit 1
  fi
  if [ "$only" = files ]; then
    say "Backed up to $shown/$name."
  else
    say "Backed up to $shown/$name. Keep a copy of the whole $shown folder on another machine."
  fi
}

cmd_check() {
  [ "$#" -le 1 ] || usage
  read_project
  if [ "$#" -eq 0 ]; then
    need_volumes
    leave_db_as_found
    tool deps check
    return
  fi
  find_backup "$1"
  status=0
  tool nodeps check "$name" || status=$?
  # Without its list of parts the command has already said the backup is incomplete.
  parts_listed || return "$status"
  for part in settings companion; do
    if ! holds "$part"; then
      say "$(part_label "$part"): not in this backup."
    elif [ ! -f "$dir/$name/$(part_file "$part")" ]; then
      say "$(lost "$part")"
      status=1
    elif [ "$part" = settings ]; then
      say "Settings: saved."
    else
      say "Included Companion: configuration saved."
    fi
  done
  return "$status"
}

# Another server's `.env` can carry keys that would replace this server's at its next start,
# so it is put in place only on a machine with no database yet.
restore_settings() {
  if [ -e .env ]; then
    if cmp -s .env "$dir/$name/settings.env"; then
      say "Settings: .env is already the same as the backup's."
    else
      say "Settings: .env differs from the backup's and was left as it is. Compare it with $shown/$name/settings.env"
    fi
  elif docker volume inspect "${project}_db" >/dev/null 2>&1; then
    say "Settings: this server runs without a .env, and the backup's was not put in place. It can hold keys that would replace this server's. Compare with $shown/$name/settings.env"
  else
    cp "$dir/$name/settings.env" .env || return 1
    say "Settings: .env put back."
    # Its settings, a project name among them, are this Cabane's from here on.
    read_project
  fi
}

# The application is stopped only for the swap of names. It comes back with `up`, not
# `start`: the container is made again from the release in this folder.
switch_database() {
  if is_running app; then
    restart_app=yes
    if ! docker compose stop app >&2; then
      say "Couldn't stop the application, so nothing was changed."
      return 1
    fi
  fi
  switched=0
  tool deps switch "$1" || switched=$?
  if [ "$restart_app" = yes ]; then start_app || switched=1; fi
  return "$switched"
}

restore_database() {
  loaded=$(tool deps load "$name") || return 1
  [ -n "$loaded" ] || return 1
  switch_database "$loaded"
}

# Only into a home that holds nothing, in a volume labelled as Compose labels its own so
# `docker compose up` takes it as this project's. A file in the home marks a restore that has
# not finished, with the backup's name, so a second run of the same restore completes it.
restore_companion() {
  volume="${project}_companion_home"
  if ! docker volume inspect "$volume" >/dev/null 2>&1; then
    docker volume create \
      --label "com.docker.compose.project=${project}" \
      --label "com.docker.compose.volume=companion_home" \
      "$volume" >/dev/null || return 1
  fi
  extracted=0
  docker run --rm -e "BACKUP=$name" -v "$dir/$name/companion-home.tar.gz:/in/home.tar.gz:ro" \
    -v "$volume:/home" postgres:17 sh -c '
      mark=/home/.cabane-restore-unfinished
      if [ -e "$mark" ]; then
        [ "$(cat "$mark")" = "$BACKUP" ] || exit 4
      elif [ -n "$(ls -A /home)" ]; then
        exit 3
      fi
      echo "$BACKUP" >"$mark" &&
        tar --numeric-owner --same-permissions -xzf /in/home.tar.gz -C /home &&
        rm "$mark"' || extracted=$?
  case "$extracted" in
    0) say "Included Companion: configuration put back." ;;
    3) say "Included Companion: it already has a home on this server, which was left as it is." ;;
    4)
      say "Included Companion: its home holds an unfinished restore from another backup, and was left as it is. Restore the Companion from that backup to finish it."
      return 1
      ;;
    *) return 1 ;;
  esac
}

# The file or folder that holds a part, and how the part is named to the person.
part_file() {
  case "$1" in
    settings) echo settings.env ;;
    keys) echo keys ;;
    files) echo file-list.txt ;;
    database) echo database.dump ;;
    companion) echo companion-home.tar.gz ;;
  esac
}
part_label() {
  case "$1" in
    settings) echo Settings ;;
    keys) echo Keys ;;
    files) echo Files ;;
    database) echo Database ;;
    companion) echo "Included Companion" ;;
  esac
}

# The list is right when it names at least one part and nothing that is no part.
parts_listed() {
  [ -s "$dir/$name/parts.txt" ] &&
    ! grep -vxE 'database|files|keys|settings|companion' "$dir/$name/parts.txt" >/dev/null
}
holds() { grep -Fx "$1" "$dir/$name/parts.txt" >/dev/null 2>&1; }
lost() { echo "$(part_label "$1"): missing from this backup, which was taken with it. Take a new backup."; }

# 2 is a part the backup was never taken to hold.
restore_part() {
  if ! holds "$1"; then
    say "$(part_label "$1"): not in this backup."
    return 2
  fi
  if [ ! -e "$dir/$name/$(part_file "$1")" ]; then
    say "$(lost "$1")"
    return 1
  fi
  case "$1" in
    settings) restore_settings ;;
    keys) tool nodeps restore "$name" keys ;;
    files) tool nodeps restore "$name" files ;;
    database) restore_database ;;
    companion) restore_companion ;;
  esac
}

cmd_restore() {
  [ "$#" -ge 1 ] && [ "$#" -le 2 ] || usage
  find_backup "$1"
  if ! parts_listed; then
    say "$shown/$name doesn't say which parts it holds, so it is incomplete. Take a new backup."
    exit 1
  fi
  read_project
  if [ "$#" -eq 2 ]; then
    case "$2" in
      settings | keys | files | database | companion) ;;
      *) usage ;;
    esac
    status=0
    restore_part "$2" || status=$?
    [ "$status" -eq 0 ] || exit 1
    exit 0
  fi
  restored=""
  for part in settings keys files database companion; do
    status=0
    restore_part "$part" || status=$?
    # A part the backup doesn't hold is passed over; any other failure stops the restore.
    if [ "$status" -eq 2 ]; then continue; fi
    if [ "$status" -ne 0 ]; then
      say "Stopped at $part.${restored:+ Restored before it: $restored.} Nothing after it was touched."
      exit 1
    fi
    restored="${restored:+$restored, }$part"
  done
  if is_running app; then
    say "Restored from $shown/$name."
  else
    say "Restored from $shown/$name. Start Cabane with: docker compose up -d"
  fi
}

command=${1:-backup}
[ "$#" -eq 0 ] || shift
case "$command" in
  backup) cmd_backup "$@" ;;
  check) cmd_check "$@" ;;
  restore) cmd_restore "$@" ;;
  switch)
    [ "$#" -eq 1 ] || usage
    switch_database "$1"
    ;;
  discard)
    [ "$#" -eq 1 ] || usage
    tool deps discard "$1"
    ;;
  *) usage ;;
esac
