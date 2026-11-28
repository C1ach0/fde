#!/usr/bin/env bash
set -Eeuo pipefail

APP_ID="${STEAM_APP_ID:-505460}"
GAME_DIR="${FOXHOLE_GAME_DIR:-/game}"
# Steam beta branches extracted in addition to the live game, e.g. "devbranch".
# Each one is a full separate installation under $BETA_GAME_ROOT/<branch>.
BETA_BRANCHES="${STEAM_BETA_BRANCHES:-}"
BETA_GAME_ROOT="${FOXHOLE_BETA_GAME_ROOT:-/game-beta}"
OUTPUT_DIR="${OUTPUT_DIR:-/output}"
STATE_DIR="${STATE_DIR:-/state}"
CONFIG="${EXTRACTION_CONFIG:-/app/config/extraction.json}"
MODS_DIR="${MODS_DIR:-/mods}"
STEAMCMD="${STEAMCMD:-/opt/steamcmd/steamcmd.sh}"
INTERVAL="${CHECK_INTERVAL_SECONDS:-21600}"
# Number of live update folders (output/update-XX) kept; older ones are deleted.
KEEP_UPDATES="${KEEP_UPDATES:-3}"

mkdir -p "$GAME_DIR" "$OUTPUT_DIR" "$STATE_DIR" "$MODS_DIR"

branches() {
  echo public
  local b
  for b in $BETA_BRANCHES; do [[ "$b" != public ]] && echo "$b"; done
}

branch_game_dir() { [[ "$1" == public ]] && echo "$GAME_DIR" || echo "$BETA_GAME_ROOT/$1"; }
# The live game keeps the historical state paths; beta branches get a sub-folder.
branch_state_dir() { [[ "$1" == public ]] && echo "$STATE_DIR" || echo "$STATE_DIR/$1"; }

steam_login_args() {
  if [[ -n "${STEAM_USER:-}" ]]; then
    if [[ -z "${STEAM_PASSWORD:-}" ]]; then
      echo "ERROR: STEAM_USER is set but STEAM_PASSWORD is missing." >&2
      exit 2
    fi
    printf '%s\n' "+login" "$STEAM_USER" "$STEAM_PASSWORD"
  else
    printf '%s\n' "+login" "anonymous"
  fi
}

update_game() {
  local branch="${1:-public}" dir
  dir="$(branch_game_dir "$branch")"
  mkdir -p "$dir"
  echo "==> Updating Foxhole (Steam app $APP_ID, branch $branch) in $dir"
  if [[ -n "${STEAM_USER:-}" ]]; then
    echo "==> Steam account: $STEAM_USER"
    if [[ -t 0 ]]; then
      echo "==> Steam Guard: if SteamCMD requests a code, enter it below."
    else
      echo "==> No interactive stdin. If Steam Guard is required, run: docker compose run --rm extractor update" >&2
    fi
  else
    echo "==> No STEAM_USER configured; trying anonymous login. Foxhole normally requires an owning account."
  fi

  local beta=()
  [[ "$branch" != public ]] && beta=(-beta "$branch")

  mapfile -t LOGIN < <(steam_login_args)
  "$STEAMCMD" \
    +@ShutdownOnFailedCommand 1 \
    +@sSteamCmdForcePlatformType windows \
    +force_install_dir "$dir" \
    "${LOGIN[@]}" \
    +app_update "$APP_ID" "${beta[@]}" validate \
    +quit
}

build_id() {
  local dir="${1:-$GAME_DIR}" manifest
  manifest="$(find "$dir" -type f -name "appmanifest_${APP_ID}.acf" -print -quit 2>/dev/null || true)"
  if [[ -n "$manifest" ]]; then
    awk -F'"' '/"buildid"/ { print $4; exit }' "$manifest"
    return
  fi
  find "$dir" -type f -name '*.pak' -printf '%P|%s|%T@\n' 2>/dev/null \
    | sort | sha256sum | awk '{print "pak-"$1}'
}

# Prints "<version> <update-dir>" (e.g. "1.67.10.2 update-67"). Falls back to the Steam
# build id when the version cannot be read from the game executable.
game_version() {
  local dir="${1:-$GAME_DIR}" id="${2:-}" detected
  [[ -z "$id" ]] && id="$(build_id "$dir")"
  if detected="$(dotnet /app/FoxholeDataExtractor.dll version --game-dir "$dir" 2>/dev/null)" && [[ -n "$detected" ]]; then
    echo "$detected"
  else
    echo "WARN: game version not found in $dir; using build id for the output folder." >&2
    echo "unknown build-${id:-unknown}"
  fi
}

extract_game() {
  local branch="${1:-public}" id="${2:-}" target="${3:-}" dir
  dir="$(branch_game_dir "$branch")"
  [[ -z "$id" ]] && id="$(build_id "$dir")"
  if [[ -z "$target" ]]; then
    local version folder
    read -r version folder < <(game_version "$dir" "$id")
    target="$OUTPUT_DIR/$folder"
  fi
  # Mod PAKs (clean icons...) target the live game: not extracted for beta branches (no dev-XX/mods/).
  local mods=(--mods-dir "$MODS_DIR")
  [[ "$branch" != public ]] && mods=(--no-mods)
  echo "==> Extracting Foxhole data (branch: $branch, build: ${id:-unknown}) -> $target"
  dotnet /app/FoxholeDataExtractor.dll extract \
    --game-dir "$dir" \
    --output "$target" \
    --config "$CONFIG" \
    "${mods[@]}" \
    --build-id "${id:-unknown}" \
    --branch "$branch"
}

# Rewrites output/latest.json from the per-branch entries kept in state.
write_latest() {
  local b f first=1
  {
    echo "{"
    for b in $(branches); do
      f="$(branch_state_dir "$b")/latest.entry"
      [[ -f "$f" ]] || continue
      [[ $first -eq 1 ]] || echo ","
      printf '  "%s": %s' "$b" "$(cat "$f")"
      first=0
    done
    echo
    echo "}"
  } > "$OUTPUT_DIR/latest.json"
}

LIVE_UPDATE=""

# Updates and extracts one branch. Beta branches are only written when they are on a newer
# update than the live game, so output/update-XX/ never mixes live and beta data.
run_branch() {
  local branch="$1" dir state current previous version folder target update
  dir="$(branch_game_dir "$branch")"
  state="$(branch_state_dir "$branch")"
  mkdir -p "$state"

  update_game "$branch" || return 1
  current="$(build_id "$dir")"
  previous="$(cat "$state/last-build-id" 2>/dev/null || true)"
  read -r version folder < <(game_version "$dir" "$current")
  update="${folder#update-}"
  # Beta branches never share a folder with live: devbranch -> dev-XX, other betas -> <branch>-XX.
  local prefix="$branch"
  [[ "$branch" == devbranch ]] && prefix=dev
  [[ "$branch" != public && "$update" =~ ^[0-9]+$ ]] && folder="$prefix-$update"
  target="$OUTPUT_DIR/$folder"
  echo "==> [$branch] Game version: $version -> output/$folder"

  if [[ "$branch" != public && -z "$LIVE_UPDATE" && -f "$STATE_DIR/latest.entry" ]]; then
    LIVE_UPDATE="$(sed -n 's/.*"Directory": "update-\([0-9]*\)".*/\1/p' "$STATE_DIR/latest.entry")"
  fi
  if [[ "$branch" == public ]]; then
    [[ "$update" =~ ^[0-9]+$ ]] && LIVE_UPDATE="$update"
  elif [[ "$update" =~ ^[0-9]+$ && "$LIVE_UPDATE" =~ ^[0-9]+$ && "$update" -le "$LIVE_UPDATE" ]]; then
    echo "==> [$branch] Same update as live (Update $LIVE_UPDATE); nothing to do."
    rm -f "$state/latest.entry"
    return 0
  fi

  if [[ "${FORCE:-0}" != "1" && -n "$current" && "$current" == "$previous" && -f "$target/catalog.json" ]]; then
    echo "==> [$branch] Build $current already extracted; nothing to do."
    return 0
  fi

  # changes.json: live is compared with the previous live extraction; a beta branch is
  # compared with the current live catalog, i.e. "what the next update changes".
  local last="$state/catalog.last.json" reference
  if [[ "$branch" == public && ! -f "$last" && -f "$OUTPUT_DIR/catalog.json" ]]; then
    cp "$OUTPUT_DIR/catalog.json" "$last"   # legacy flat layout
  fi
  reference="$last"
  [[ "$branch" != public ]] && reference="$STATE_DIR/catalog.last.json"
  rm -f "$state/catalog.previous.json"
  [[ -f "$reference" ]] && cp "$reference" "$state/catalog.previous.json"

  extract_game "$branch" "$current" "$target" || return 1

  if [[ -f "$state/catalog.previous.json" && -f "$target/catalog.json" ]]; then
    dotnet /app/FoxholeDataExtractor.dll diff \
      --old "$state/catalog.previous.json" \
      --new "$target/catalog.json" \
      --output "$target" || return 1
  fi

  cp "$target/catalog.json" "$last"
  printf '{ "GameVersion": "%s", "Directory": "%s", "SteamBuildId": "%s" }' \
    "$version" "$folder" "$current" > "$state/latest.entry"
  printf '%s' "$current" > "$state/last-build-id"
  date -u +'%Y-%m-%dT%H:%M:%SZ' > "$state/last-success.txt"
  echo "==> [$branch] Done. Output: $target"
}

# Prints the numbers of the output/<prefix>-NN folders, newest first.
folder_numbers() {
  local d n
  for d in "$OUTPUT_DIR/$1"-*; do
    n="${d##*-}"
    if [[ -d "$d" && "$n" =~ ^[0-9]+$ ]]; then echo "$n"; fi
  done | sort -rn
}

# Keeps the $KEEP_UPDATES newest update-XX folders and a single folder per beta branch
# (dev-XX), removed as soon as its update is live: update-XX is always a fresh live extraction.
prune_output() {
  local n i=0 b prefix newest
  for n in $(folder_numbers update); do
    i=$((i + 1))
    if (( i > KEEP_UPDATES )); then
      echo "==> Removing old update-$n (keeping $KEEP_UPDATES updates)"
      rm -rf "$OUTPUT_DIR/update-$n"
    fi
  done
  if [[ -z "$LIVE_UPDATE" && -f "$STATE_DIR/latest.entry" ]]; then
    LIVE_UPDATE="$(sed -n 's/.*"Directory": "update-\([0-9]*\)".*/\1/p' "$STATE_DIR/latest.entry")"
  fi
  [[ "$LIVE_UPDATE" =~ ^[0-9]+$ ]] || return 0
  for b in devbranch $BETA_BRANCHES; do
    prefix="$b"; [[ "$b" == devbranch ]] && prefix=dev
    [[ "$b" == public ]] && continue
    newest="$(folder_numbers "$prefix" | head -n1)"
    for n in $(folder_numbers "$prefix"); do
      if (( n <= LIVE_UPDATE )); then
        echo "==> Removing $prefix-$n: Update $n is live (update-$n)"
        rm -rf "${OUTPUT_DIR:?}/$prefix-$n"
      elif [[ "$n" != "$newest" ]]; then
        echo "==> Removing $prefix-$n: replaced by $prefix-$newest"
        rm -rf "${OUTPUT_DIR:?}/$prefix-$n"
      fi
    done
  done
}

run_once() {
  local b failed=0
  LIVE_UPDATE=""
  for b in $(branches); do
    if ! run_branch "$b"; then
      echo "WARN: branch $b failed." >&2
      failed=1
    fi
  done
  prune_output
  write_latest
  return "$failed"
}

case "${1:-run}" in
  run|update-extract) run_once ;;
  force) FORCE=1 run_once ;;
  update) for b in $(branches); do update_game "$b"; done ;;
  extract) extract_game "${2:-public}" ;;
  version) for b in $(branches); do echo "$b: $(game_version "$(branch_game_dir "$b")")"; done ;;
  daemon)
    while true; do
      if ! run_once; then
        echo "WARN: update/extraction failed; retrying in ${INTERVAL}s" >&2
      fi
      sleep "$INTERVAL"
    done
    ;;
  steam-login)
    if [[ -z "${STEAM_USER:-}" || -z "${STEAM_PASSWORD:-}" ]]; then
      echo "ERROR: configure STEAM_USER and STEAM_PASSWORD in .env first." >&2
      exit 2
    fi
    echo "==> Interactive Steam login. Enter a Steam Guard code only if Steam asks for it."
    "$STEAMCMD" +@sSteamCmdForcePlatformType windows +login "$STEAM_USER" "$STEAM_PASSWORD"
    ;;
  info)
    echo "Game dir: $GAME_DIR"
    echo "Branches: $(branches | tr '\n' ' ')"
    echo "Output:   $OUTPUT_DIR"
    echo "State:    $STATE_DIR"
    echo "Mods:     $MODS_DIR"
    for b in $(branches); do
      echo "[$b] build $(build_id "$(branch_game_dir "$b")"), version $(game_version "$(branch_game_dir "$b")")"
    done
    dotnet /app/FoxholeDataExtractor.dll info --game-dir "$GAME_DIR" --output "$OUTPUT_DIR" || true
    ;;
  shell) exec /bin/bash ;;
  *) echo "Usage: $0 {run|force|update|extract [branch]|version|daemon|steam-login|info|shell}" >&2; exit 2 ;;
esac
