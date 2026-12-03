#!/usr/bin/env bash
# Deploy tezibusiness.com on the VPS (see DEPLOYMENT.md).
#
# Usage (run as the deploy user, from anywhere):
#   ./deploy.sh                 deploy the latest origin/main
#   ./deploy.sh --ref <sha>     deploy a specific commit (must be on origin/main; also used to roll back)
#   ./deploy.sh --status        show what is deployed
#   ./deploy.sh --ssh-forced-command
#                               for ~/.ssh/authorized_keys command="..."; reads $SSH_ORIGINAL_COMMAND
#                               and only allows "<path>/deploy.sh [--ref <40-hex sha>]" or "... --status"
#
# What it does: lock -> check clean tree -> fetch origin/main -> check out the commit (detached)
# -> build image tezibusiness-web:<sha> -> recreate only the "web" service -> wait for the
# Docker health check + HTTP smoke test -> on failure roll back to the previous image and exit 1
# -> remove old tezibusiness-web images (keeps the newest few for rollback).
#
# It never touches other containers, networks or volumes and never runs broad prune commands.
#
# Tunables (environment): TEZI_HEALTH_TIMEOUT (s, default 120), TEZI_KEEP_IMAGES (default 3),
# TEZI_LOCK_TIMEOUT (s, default 900), TEZI_BUILD_PULL (1 = refresh base images on every build,
# default; 0 = use cached base images, e.g. while Docker Hub is unreachable),
# TEZI_HTTP_PORT (via .env, default 9007).
#
# The whole script is wrapped in functions and main is called on the last line, so bash has
# parsed everything before `git checkout` can replace this file on disk.

set -Eeuo pipefail

readonly SERVICE="web"
readonly CONTAINER="tezibusiness-web"
readonly IMAGE_REPO="tezibusiness-web"
readonly BRANCH="main"
readonly REMOTE="origin"

log()  { printf '[deploy %s] %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*"; }
warn() { log "WARNING: $*" >&2; }
die()  { log "ERROR: $*" >&2; exit 1; }

usage() { sed -n '2,26p' "$0" | sed 's/^# \{0,1\}//'; }

compose() { docker compose --project-directory "$REPO_DIR" -f "$REPO_DIR/compose.yaml" "$@"; }

# Parse $SSH_ORIGINAL_COMMAND when invoked as an authorized_keys forced command.
forced_command_args() {
  local cmd="${SSH_ORIGINAL_COMMAND:-}"
  local re_script='^([^[:space:];&|`$<>]*/)?deploy\.sh'
  if [[ "$cmd" =~ ${re_script}$ ]]; then
    FORCED_ARGS=()
  elif [[ "$cmd" =~ ${re_script}\ --ref\ ([0-9a-f]{40})$ ]]; then
    FORCED_ARGS=(--ref "${BASH_REMATCH[2]}")
  elif [[ "$cmd" =~ ${re_script}\ --status$ ]]; then
    FORCED_ARGS=(--status)
  else
    die "rejected SSH command; allowed: 'deploy.sh', 'deploy.sh --ref <40-char sha>', 'deploy.sh --status'"
  fi
}

require_tools() {
  local t
  for t in git docker flock curl; do
    command -v "$t" >/dev/null 2>&1 || die "'$t' is not installed or not in PATH"
  done
  docker compose version >/dev/null 2>&1 || die "Docker Compose v2 plugin ('docker compose') is not available"
  docker info >/dev/null 2>&1 || die "cannot talk to the Docker daemon as user '$(id -un)' (is it in the docker group?)"
}

acquire_lock() {
  local lock_file
  lock_file="$(git rev-parse --absolute-git-dir)/tezi-deploy.lock"
  exec 9>"$lock_file"
  if ! flock -n 9; then
    log "another deployment is running; waiting up to ${LOCK_TIMEOUT}s for the lock"
    flock -w "$LOCK_TIMEOUT" 9 || die "timed out waiting for deployment lock $lock_file"
  fi
}

container_image() { docker inspect --format '{{.Config.Image}}' "$CONTAINER" 2>/dev/null || true; }
container_health() {
  docker inspect --format '{{.State.Status}}/{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' \
    "$CONTAINER" 2>/dev/null || echo "missing/none"
}

host_url() {
  local hp
  hp="$(compose port "$SERVICE" 80 2>/dev/null | tail -n1)"
  [[ -n "$hp" ]] || hp="127.0.0.1:${TEZI_HTTP_PORT:-9007}"
  printf 'http://%s' "$hp"
}

diagnostics() {
  log "---- diagnostics ----"
  compose ps -a "$SERVICE" || true
  log "health: $(container_health)"
  docker inspect --format '{{range .State.Health.Log}}{{.End}} exit={{.ExitCode}} {{.Output}}{{end}}' \
    "$CONTAINER" 2>/dev/null | tail -n 5 || true
  log "last 50 log lines of $CONTAINER:"
  docker logs --tail 50 "$CONTAINER" 2>&1 || true
  log "---------------------"
}

# Wait for Docker's health check to report healthy, then run the HTTP smoke test from the host.
wait_until_healthy() {
  local deadline=$((SECONDS + HEALTH_TIMEOUT)) state
  while :; do
    state="$(container_health)"
    case "$state" in
      running/healthy) break ;;
      running/starting|created/*|restarting/*) ;;
      running/none) log "container has no health check configured"; return 1 ;;
      *) log "container state is '$state'"; return 1 ;;
    esac
    if (( SECONDS >= deadline )); then
      log "container not healthy after ${HEALTH_TIMEOUT}s (state '$state')"
      return 1
    fi
    sleep 3
  done
  log "container is healthy; running HTTP smoke test against $(host_url)"
  "$REPO_DIR/scripts/smoke-test.sh" "$(host_url)"
}

start_tag() {
  TEZI_IMAGE_TAG="$1" compose up -d --no-deps --no-build "$SERVICE"
}

remove_old_images() {
  local current_tag="$1" kept=0 tag
  # Newest first. Only images of this repository are considered, and
  # `docker image rm` (without -f) refuses to remove an image a container uses.
  while read -r _ _ _ tag; do
    [[ -z "$tag" || "$tag" == "<none>" || "$tag" == "latest" ]] && continue
    if [[ "$tag" == "$current_tag" ]] || (( kept < KEEP_IMAGES )); then
      kept=$((kept + 1))
      continue
    fi
    if docker image rm "$IMAGE_REPO:$tag" >/dev/null 2>&1; then
      log "removed old image $IMAGE_REPO:$tag"
    fi
  done < <(docker image ls "$IMAGE_REPO" --format '{{.CreatedAt}} {{.Tag}}' | awk '{print $1, $2, $3, $NF}' | sort -r)
  # Untagged leftovers of this image only (matched by its OCI title label).
  docker image prune -f --filter "label=org.opencontainers.image.title=$IMAGE_REPO" >/dev/null 2>&1 || true
}

record() {
  printf '%s %s %s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$1" "$2" "${3:-}" \
    >>"$(git rev-parse --absolute-git-dir)/tezi-deploy-history.log" || true
}

show_status() {
  log "repository: $REPO_DIR"
  log "checked out: $(git rev-parse HEAD 2>/dev/null) $(git log -1 --format='%s' 2>/dev/null)"
  log "container:  $CONTAINER image=$(container_image) state=$(container_health)"
  docker inspect --format 'image revision label: {{index .Config.Labels "org.opencontainers.image.revision"}}' \
    "$CONTAINER" 2>/dev/null || true
  log "available images (rollback candidates):"
  docker image ls "$IMAGE_REPO" --format '  {{.Repository}}:{{.Tag}}  {{.ID}}  {{.CreatedSince}}' || true
  local hist
  hist="$(git rev-parse --absolute-git-dir)/tezi-deploy-history.log"
  [[ -f "$hist" ]] && { log "recent deployments:"; tail -n 10 "$hist"; }
  return 0
}

main() {
  REPO_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
  HEALTH_TIMEOUT="${TEZI_HEALTH_TIMEOUT:-120}"
  KEEP_IMAGES="${TEZI_KEEP_IMAGES:-3}"
  LOCK_TIMEOUT="${TEZI_LOCK_TIMEOUT:-900}"
  BUILD_FLAGS=(--pull)
  [[ "${TEZI_BUILD_PULL:-1}" == "0" ]] && BUILD_FLAGS=()

  if [[ "${1:-}" == "--ssh-forced-command" ]]; then
    forced_command_args
    set -- "${FORCED_ARGS[@]+"${FORCED_ARGS[@]}"}"
  fi

  local ref="" mode="deploy"
  while (( $# )); do
    case "$1" in
      --ref) [[ $# -ge 2 ]] || die "--ref needs a commit"; ref="$2"; shift 2 ;;
      --status) mode="status"; shift ;;
      -h|--help) usage; exit 0 ;;
      *) die "unknown argument '$1' (see --help)" ;;
    esac
  done

  cd "$REPO_DIR"
  git rev-parse --is-inside-work-tree >/dev/null 2>&1 || die "$REPO_DIR is not a git checkout"

  if [[ "$mode" == "status" ]]; then
    show_status
    return 0
  fi

  require_tools
  acquire_lock

  # 1. Refuse to deploy over local modifications (ignored files such as .env are fine).
  local dirty
  dirty="$(git status --porcelain --untracked-files=normal)"
  if [[ -n "$dirty" ]]; then
    printf '%s\n' "$dirty" >&2
    die "working tree in $REPO_DIR has local changes; commit, stash or remove them before deploying"
  fi

  # 2. Fetch main and resolve the commit to deploy.
  log "fetching $REMOTE/$BRANCH"
  git fetch --quiet --prune "$REMOTE" "+refs/heads/$BRANCH:refs/remotes/$REMOTE/$BRANCH" \
    || die "git fetch failed"
  local target
  target="$(git rev-parse --verify --quiet "${ref:-$REMOTE/$BRANCH}^{commit}")" \
    || die "commit '${ref:-$REMOTE/$BRANCH}' not found after fetch"
  git merge-base --is-ancestor "$target" "$REMOTE/$BRANCH" \
    || die "commit $target is not on $REMOTE/$BRANCH; refusing to deploy it"

  local tag="${target:0:12}"
  local prev_commit prev_image
  prev_commit="$(git rev-parse HEAD)"
  prev_image="$(container_image)"

  log "deploying $target ($(git log -1 --format='%s' "$target"))"
  log "previous commit $prev_commit, previous image ${prev_image:-<none>}"
  if [[ "$target" != "$(git rev-parse "$REMOTE/$BRANCH")" ]]; then
    warn "$target is not the tip of $REMOTE/$BRANCH (deploying an older commit, e.g. a rollback)"
  fi

  # 3. Check out the commit (detached HEAD; fails rather than overwriting local changes).
  git checkout --quiet --detach "$target" || die "git checkout $target failed"
  # From here on, return the checkout to the previous commit if we fail.
  restore_checkout() { git checkout --quiet --detach "$prev_commit" 2>/dev/null || true; }

  # 4. Build the image. The running container is untouched if this fails.
  log "building image $IMAGE_REPO:$tag"
  if ! TEZI_IMAGE_TAG="$tag" TEZI_GIT_SHA="$target" compose build "${BUILD_FLAGS[@]+"${BUILD_FLAGS[@]}"}" "$SERVICE"; then
    restore_checkout
    record "$target" "FAILED" "image build failed"
    die "image build failed; nothing was changed on the running site"
  fi

  # 5. Recreate only this service with the new image.
  log "starting $SERVICE with $IMAGE_REPO:$tag"
  if start_tag "$tag" && wait_until_healthy; then
    docker tag "$IMAGE_REPO:$tag" "$IMAGE_REPO:latest"
    record "$target" "OK" "$IMAGE_REPO:$tag"
  else
    diagnostics
    if [[ -n "$prev_image" && "$prev_image" == "$IMAGE_REPO:"* && "$prev_image" != "$IMAGE_REPO:$tag" ]] \
       && docker image inspect "$prev_image" >/dev/null 2>&1; then
      log "rolling back to $prev_image"
      restore_checkout
      if start_tag "${prev_image#"$IMAGE_REPO:"}" && wait_until_healthy; then
        # Drop the bad image so it is never picked as a rollback candidate.
        docker image rm "$IMAGE_REPO:$tag" >/dev/null 2>&1 || true
        record "$target" "FAILED" "rolled back to $prev_image"
        die "deployment of $target FAILED; rolled back to $prev_image (site is up on the previous version)"
      fi
      diagnostics
      record "$target" "FAILED" "rollback to $prev_image also failed"
      die "deployment of $target FAILED and rollback to $prev_image also FAILED; the site may be down"
    fi
    restore_checkout
    record "$target" "FAILED" "no previous image to roll back to"
    die "deployment of $target FAILED and there is no previous image to roll back to; the site may be down"
  fi

  # 6. Housekeeping limited to this application's images.
  remove_old_images "$tag"

  log "SUCCESS: deployed $target"
  log "image $IMAGE_REPO:$tag ($(docker image inspect --format '{{.Id}}' "$IMAGE_REPO:$tag" | cut -c1-19))"
  log "container $CONTAINER $(container_health), serving $(host_url)"
}

main "$@"; exit $?
