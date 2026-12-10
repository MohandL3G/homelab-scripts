#!/usr/bin/env bash
#
# update-compose-digests.sh — Scan Docker Compose stacks for @sha256:-pinned
# images, resolve the latest registry digest for each pinned tag, update the
# compose file in-place, pull & recreate affected services, verify health,
# automatically roll back on failure, and prune replaced old images.
#
# Run INSIDE the Docker host (e.g. Master CT 100) as root, or straight from
# GitHub raw:
#
#   dry run:   bash -c "$(curl -fsSL https://raw.githubusercontent.com/MohandL3G/homelab-scripts/main/Docker/update-compose-digests.sh)" _ --dry
#   real run:  bash -c "$(curl -fsSL https://raw.githubusercontent.com/MohandL3G/homelab-scripts/main/Docker/update-compose-digests.sh)"
#   targeted:  bash -c "$(curl -fsSL https://raw.githubusercontent.com/MohandL3G/homelab-scripts/main/Docker/update-compose-digests.sh)" _ --stack=immich --verbose
#
# Options (in any order, all optional):
#   --dry, -n            Check registry digests and report only; make no changes
#   --verbose, -v        Stream per-stack inspection, pull, recreate, and health logs
#   --force, -f          Re-pull and recreate pinned services even when up-to-date
#   --stack=NAME[,...]   Limit scan to specific compose stack directory names (repeatable)
#   --compose-dir=PATH   Base directory of compose stacks (default: /root/compose)
#   --timeout=SECONDS    Healthcheck wait timeout per stack in seconds (default: 90)
#   --no-prune           Keep replaced old Docker images after successful update
#   -h, --help           Show this help message
#
# The leading "_" is a throwaway $0 so the options land in $1 when invoked via bash -c.
#
# Behavior & Safety:
#   - Same-tag digest bumps only: keeps the exact pinned tag (e.g. :9 or
#     :18-vectorchord1.1.1-pgvector0.8.7) and updates only its @sha256:... digest
#     to the registry's latest manifest/index digest. Never switches major tags.
#   - Ignores unpinned images (e.g. :latest, :release) and parameterized ${VAR} refs.
#   - Pulls and recreates only the updated pinned service(s) in a stack, leaving
#     unrelated services untouched.
#   - Keeps a temporary rollback backup of the compose file in /tmp only for the
#     duration of the update; deletes it immediately after verification (zero
#     backup files left inside /root/compose for Zerobyte backups).
#   - Automatically restores the original compose file and recreates previous
#     containers if compose validation, pull, startup, or healthcheck fails.
#   - Removes replaced old image IDs once healthy (unless --no-prune or still in use).
#
set -uo pipefail

DRY=0
VERBOSE=0
FORCE=0
PRUNE=1
COMPOSE_DIR="/root/compose"
HEALTH_TIMEOUT=90
STACK_FILTER_RAW=""

usage() {
  cat <<'EOF'
usage: update-compose-digests.sh [--dry] [--verbose] [--force] [--stack=NAME[,NAME...]] [--compose-dir=PATH] [--timeout=SEC] [--no-prune]
  --dry, -n            report only, change nothing
  --verbose, -v        stream per-stack detail while running
  --force, -f          re-pull and recreate even when digest matches registry
  --stack=NAME[,...]   limit scan to specific stack directory names (repeatable)
  --compose-dir=PATH   base compose stacks directory (default: /root/compose)
  --timeout=SECONDS    healthcheck timeout per stack (default: 90)
  --no-prune           keep old replaced Docker images after verification
  -h, --help           show this help message
EOF
}

if [ $# -gt 0 ] && [ "$1" = "_" ]; then
  shift
fi

while [ $# -gt 0 ]; do
  case "$1" in
    --dry|-n)      DRY=1; shift ;;
    --verbose|-v)  VERBOSE=1; shift ;;
    --force|-f)    FORCE=1; shift ;;
    --no-prune)    PRUNE=0; shift ;;
    --stack=*)
      val="${1#--stack=}"
      [ -n "$val" ] || { echo "update-compose-digests.sh: --stack requires a name list" >&2; exit 2; }
      STACK_FILTER_RAW="${STACK_FILTER_RAW:+$STACK_FILTER_RAW,}$val"
      shift
      ;;
    --stack)
      if [ $# -lt 2 ] || [ -z "${2:-}" ]; then
        echo "update-compose-digests.sh: --stack requires a name list" >&2
        exit 2
      fi
      STACK_FILTER_RAW="${STACK_FILTER_RAW:+$STACK_FILTER_RAW,}$2"
      shift 2
      ;;
    --compose-dir=*)
      COMPOSE_DIR="${1#--compose-dir=}"
      [ -n "$COMPOSE_DIR" ] || { echo "update-compose-digests.sh: --compose-dir requires a path" >&2; exit 2; }
      shift
      ;;
    --compose-dir)
      if [ $# -lt 2 ] || [ -z "${2:-}" ]; then
        echo "update-compose-digests.sh: --compose-dir requires a path" >&2
        exit 2
      fi
      COMPOSE_DIR="$2"
      shift 2
      ;;
    --timeout=*)
      HEALTH_TIMEOUT="${1#--timeout=}"
      if ! printf '%s' "$HEALTH_TIMEOUT" | grep -Eq '^[0-9]+$' || [ "$HEALTH_TIMEOUT" -lt 5 ]; then
        echo "update-compose-digests.sh: --timeout must be an integer >= 5" >&2
        exit 2
      fi
      shift
      ;;
    --timeout)
      if [ $# -lt 2 ] || [ -z "${2:-}" ]; then
        echo "update-compose-digests.sh: --timeout requires seconds" >&2
        exit 2
      fi
      HEALTH_TIMEOUT="$2"
      if ! printf '%s' "$HEALTH_TIMEOUT" | grep -Eq '^[0-9]+$' || [ "$HEALTH_TIMEOUT" -lt 5 ]; then
        echo "update-compose-digests.sh: --timeout must be an integer >= 5" >&2
        exit 2
      fi
      shift 2
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "update-compose-digests.sh: unknown option: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

# ---- Pre-flight checks ----
for cmd in docker python3; do
  if ! command -v "$cmd" >/dev/null 2>&1; then
    echo "update-compose-digests.sh: '$cmd' is required but not installed." >&2
    exit 1
  fi
done

if ! docker info >/dev/null 2>&1; then
  echo "update-compose-digests.sh: Docker daemon is not reachable." >&2
  exit 1
fi

if ! docker compose version >/dev/null 2>&1; then
  echo "update-compose-digests.sh: 'docker compose' v2 plugin is required." >&2
  exit 1
fi

if ! docker buildx version >/dev/null 2>&1; then
  echo "update-compose-digests.sh: 'docker buildx' is required for registry digest inspection." >&2
  exit 1
fi

if [ ! -d "$COMPOSE_DIR" ]; then
  echo "update-compose-digests.sh: compose directory does not exist: $COMPOSE_DIR" >&2
  exit 1
fi

TMP_ROOT=$(mktemp -d /tmp/update-compose-digests.XXXXXX)
chmod 700 "$TMP_ROOT"
cleanup_tmp() {
  rm -rf "$TMP_ROOT"
}
trap cleanup_tmp EXIT

declare -A STACK_FILTER_MAP=()
declare -a STACK_FILTER_ORDER=()
if [ -n "$STACK_FILTER_RAW" ]; then
  IFS=',' read -ra _stack_parts <<< "$STACK_FILTER_RAW"
  for _s in "${_stack_parts[@]}"; do
    _s="${_s#"${_s%%[![:space:]]*}"}"
    _s="${_s%"${_s##*[![:space:]]}"}"
    [ -n "$_s" ] || continue
    if [ -z "${STACK_FILTER_MAP[$_s]+x}" ]; then
      STACK_FILTER_MAP["$_s"]=1
      STACK_FILTER_ORDER+=("$_s")
    fi
  done
fi

if [ -t 1 ]; then
  tput clear 2>/dev/null || clear 2>/dev/null || printf '\033[H\033[2J'
  printf '\033[3J'
fi

NOW=$(date '+%Y-%m-%d %H:%M:%S')
FLAGS=''
[ "$FORCE" -eq 1 ] && FLAGS="$FLAGS --force"
[ "$PRUNE" -eq 0 ] && FLAGS="$FLAGS --no-prune"
[ -n "$STACK_FILTER_RAW" ] && FLAGS="$FLAGS --stack=$STACK_FILTER_RAW"
[ "$COMPOSE_DIR" != "/root/compose" ] && FLAGS="$FLAGS --compose-dir=$COMPOSE_DIR"
[ "$VERBOSE" -eq 1 ] && FLAGS="$FLAGS --verbose"

if [ "$DRY" -eq 1 ]; then
  printf '=== Compose digest update (DRY RUN — nothing will be changed)%s — %s ===\n\n' "$FLAGS" "$NOW"
else
  printf '=== Compose digest update%s — %s ===\n\n' "$FLAGS" "$NOW"
fi

say() { [ "$VERBOSE" -eq 1 ] && printf '%s\n' "$*"; return 0; }

PROGRESS=0
[ -t 1 ] && [ "$VERBOSE" -eq 0 ] && PROGRESS=1
progress() { [ "$PROGRESS" -eq 1 ] && printf '\r\033[KScanning %s (%d/%d)...' "$1" "$2" "$3"; return 0; }
progress_clear() { [ "$PROGRESS" -eq 1 ] && printf '\r\033[K'; return 0; }

# ---- Embedded Python helper: scan compose YAML for @sha256 pins ----
# Outputs JSON array of service records found under `services:` that contain `@sha256:`.
scan_compose_json() {
  local compose_file="$1"
  python3 - "$compose_file" <<'PYEOF'
import json
import re
import sys

path = sys.argv[1]
with open(path, "r", encoding="utf-8") as f:
    lines = f.read().splitlines()

def strip_unquoted_comment(val: str) -> str:
    val = val.strip()
    if not val:
        return ""
    if val[0] in ("'", '"'):
        q = val[0]
        end = val.find(q, 1)
        if end != -1:
            return val[1:end].strip()
        return val[1:].strip()
    # Unquoted: '#' starts comment only at start or after whitespace
    m = re.search(r"\s#", val)
    if m:
        val = val[:m.start()]
    return val.strip()

in_services = False
svc_indent = None
current_svc = None
svc_prop_indent = None

services = {}
svc_order = []

for idx, raw in enumerate(lines):
    stripped = raw.strip()
    if not stripped or stripped.startswith("#"):
        continue

    indent = len(raw) - len(raw.lstrip(" "))

    if indent == 0:
        if re.match(r"^services:\s*(#.*)?$", stripped):
            in_services = True
            svc_indent = None
            current_svc = None
            svc_prop_indent = None
        else:
            in_services = False
            current_svc = None
        continue

    if not in_services:
        continue

    if svc_indent is None:
        svc_indent = indent

    if indent == svc_indent:
        m = re.match(r"""^(['"]?)([A-Za-z0-9_.-]+)\1\s*:\s*(#.*)?$""", stripped)
        if m:
            current_svc = m.group(2)
            svc_prop_indent = None
            if current_svc not in services:
                services[current_svc] = {
                    "service": current_svc,
                    "container_name": "",
                    "image_raw": "",
                    "line_index": -1,
                }
                svc_order.append(current_svc)
        else:
            current_svc = None
        continue

    if current_svc is None:
        continue

    if svc_prop_indent is None and indent > svc_indent:
        svc_prop_indent = indent

    if indent != svc_prop_indent:
        continue

    m_cname = re.match(r"^container_name:\s*(.+)$", stripped)
    if m_cname:
        services[current_svc]["container_name"] = strip_unquoted_comment(m_cname.group(1))
        continue

    m_img = re.match(r"^image:\s*(.+)$", stripped)
    if m_img:
        services[current_svc]["image_raw"] = strip_unquoted_comment(m_img.group(1))
        services[current_svc]["line_index"] = idx

results = []
for name in svc_order:
    rec = services[name]
    img = rec["image_raw"]
    if "@sha256:" not in img:
        continue

    if "$" in img:
        results.append({
            "service": rec["service"],
            "container_name": rec["container_name"],
            "line_index": rec["line_index"],
            "image_raw": img,
            "tag_ref": "",
            "digest": "",
            "skip_reason": "env-var",
        })
        continue

    m_pin = re.match(r"^([^\s@]+)@(sha256:[0-9a-fA-F]{64})$", img)
    if not m_pin:
        results.append({
            "service": rec["service"],
            "container_name": rec["container_name"],
            "line_index": rec["line_index"],
            "image_raw": img,
            "tag_ref": "",
            "digest": "",
            "skip_reason": "invalid-digest-format",
        })
        continue

    tag_ref = m_pin.group(1)
    digest = m_pin.group(2).lower()
    last_segment = tag_ref.rsplit("/", 1)[-1]
    if ":" not in last_segment:
        results.append({
            "service": rec["service"],
            "container_name": rec["container_name"],
            "line_index": rec["line_index"],
            "image_raw": img,
            "tag_ref": tag_ref,
            "digest": digest,
            "skip_reason": "no-tag",
        })
        continue

    results.append({
        "service": rec["service"],
        "container_name": rec["container_name"],
        "line_index": rec["line_index"],
        "image_raw": img,
        "tag_ref": tag_ref,
        "digest": digest,
        "skip_reason": "",
    })

print(json.dumps(results))
PYEOF
}

# ---- Embedded Python helper: lossless line-level @sha256 replacement ----
apply_digest_replacements() {
  local src_file="$1"
  local dst_file="$2"
  local ops_json="$3"
  python3 - "$src_file" "$dst_file" "$ops_json" <<'PYEOF'
import json
import sys

src_path, dst_path, ops_raw = sys.argv[1], sys.argv[2], sys.argv[3]
ops = json.loads(ops_raw)

with open(src_path, "r", encoding="utf-8", newline="") as f:
    lines = f.read().splitlines(keepends=True)

for op in ops:
    idx = int(op["line_index"])
    old_digest = op["old_digest"]
    new_digest = op["new_digest"]
    if idx < 0 or idx >= len(lines):
        raise RuntimeError(f"Line index out of range: {idx}")
    line = lines[idx]
    # Match case-insensitively on hex while preserving everything else on the line
    old_token = "@" + old_digest
    pos = line.lower().find(old_token.lower())
    if pos == -1:
        raise RuntimeError(f"Digest {old_digest} not found on line {idx + 1}")
    lines[idx] = line[:pos] + "@" + new_digest + line[pos + len(old_token):]

with open(dst_path, "w", encoding="utf-8", newline="") as f:
    f.writelines(lines)
PYEOF
}

# ---- Registry digest lookup via docker buildx imagetools inspect ----
resolve_latest_digest() {
  local tag_ref="$1"
  local out="" digest=""
  if ! out=$(docker buildx imagetools inspect "$tag_ref" 2>&1); then
    printf '%s' "$out" >&2
    return 1
  fi
  digest=$(printf '%s\n' "$out" | awk '/^Digest:[[:space:]]*sha256:/{print $2; exit}' | tr '[:upper:]' '[:lower:]')
  if ! printf '%s' "$digest" | grep -Eq '^sha256:[0-9a-f]{64}$'; then
    printf 'unexpected imagetools output (no Digest line) for %s\n' "$tag_ref" >&2
    return 1
  fi
  printf '%s' "$digest"
}

short_sha() {
  local d="$1"
  if [ -z "$d" ]; then
    printf '-'
    return 0
  fi
  d="${d#sha256:}"
  printf '%.12s' "$d"
}

find_compose_file() {
  local stack_dir="$1"
  local cand=""
  for cand in compose.yaml compose.yml docker-compose.yaml docker-compose.yml; do
    if [ -f "$stack_dir/$cand" ]; then
      printf '%s' "$stack_dir/$cand"
      return 0
    fi
  done
  return 1
}

get_service_container_id() {
  local compose_file="$1" svc="$2"
  docker compose -f "$compose_file" ps -a -q "$svc" 2>/dev/null | head -n1
}

get_container_health() {
  local cid="$1"
  if [ -z "$cid" ]; then
    printf 'not-created'
    return 0
  fi
  docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' "$cid" 2>/dev/null || printf 'unknown'
}

wait_for_services_healthy() {
  local compose_file="$1"
  shift
  local svcs=("$@")
  local deadline=$(( SECONDS + HEALTH_TIMEOUT ))
  local all_ok=0 s cid st has_hc hc

  while [ "$SECONDS" -le "$deadline" ]; do
    all_ok=1
    for s in "${svcs[@]}"; do
      cid=$(get_service_container_id "$compose_file" "$s")
      if [ -z "$cid" ]; then
        all_ok=0
        break
      fi
      st=$(docker inspect -f '{{.State.Status}}' "$cid" 2>/dev/null || echo "missing")
      if [ "$st" != "running" ]; then
        if [ "$st" = "exited" ] || [ "$st" = "dead" ]; then
          printf 'container for service %s exited (status=%s)' "$s" "$st"
          return 1
        fi
        all_ok=0
        break
      fi
      has_hc=$(docker inspect -f '{{if .State.Health}}yes{{end}}' "$cid" 2>/dev/null || true)
      if [ "$has_hc" = "yes" ]; then
        hc=$(docker inspect -f '{{.State.Health.Status}}' "$cid" 2>/dev/null || echo "starting")
        if [ "$hc" = "unhealthy" ]; then
          printf 'service %s became unhealthy' "$s"
          return 1
        elif [ "$hc" != "healthy" ]; then
          all_ok=0
          break
        fi
      fi
    done

    if [ "$all_ok" -eq 1 ]; then
      return 0
    fi
    sleep 2
  done

  printf 'healthcheck timed out after %ss' "$HEALTH_TIMEOUT"
  return 1
}

# ---- Discover stacks ----
declare -a TARGET_STACKS=()
if [ "${#STACK_FILTER_ORDER[@]}" -gt 0 ]; then
  TARGET_STACKS=("${STACK_FILTER_ORDER[@]}")
else
  while IFS= read -r entry; do
    [ -n "$entry" ] || continue
    TARGET_STACKS+=("$entry")
  done < <(find "$COMPOSE_DIR" -mindepth 1 -maxdepth 1 -type d ! -name '.*' -printf '%f\n' | LC_ALL=C sort)
fi

if [ "${#TARGET_STACKS[@]}" -eq 0 ]; then
  echo "No stack directories found under $COMPOSE_DIR."
  exit 0
fi

# ---- Summary table helpers ----
SUM_STACK=(); SUM_SVC=(); SUM_TAG=(); SUM_CUR=(); SUM_NEW=(); SUM_HEALTH=(); SUM_STATUS=()
sum_row() {
  SUM_STACK+=("$1"); SUM_SVC+=("$2"); SUM_TAG+=("$3")
  SUM_CUR+=("$4"); SUM_NEW+=("$5"); SUM_HEALTH+=("$6"); SUM_STATUS+=("$7")
}

CNT_UPDATED=0
CNT_UPTODATE=0
CNT_SKIPPED=0
CNT_ERRORS=0
STACKS_SCANNED=0
STACKS_WITH_PINS=0
T0=$SECONDS
NSTACKS=${#TARGET_STACKS[@]}
IDX=0

for stack in "${TARGET_STACKS[@]}"; do
  IDX=$(( IDX + 1 ))
  progress "$stack" "$IDX" "$NSTACKS"
  stack_dir="$COMPOSE_DIR/$stack"

  if [ ! -d "$stack_dir" ]; then
    say "== Stack '$stack': not found under $COMPOSE_DIR =="
    sum_row "$stack" '-' '-' '-' '-' '-' 'not found'
    CNT_ERRORS=$(( CNT_ERRORS + 1 ))
    continue
  fi

  STACKS_SCANNED=$(( STACKS_SCANNED + 1 ))
  compose_file=""
  if ! compose_file=$(find_compose_file "$stack_dir"); then
    say "== Stack '$stack': no compose file =="
    if [ "${#STACK_FILTER_ORDER[@]}" -gt 0 ]; then
      sum_row "$stack" '-' '-' '-' '-' '-' 'skipped (no compose)'
      CNT_SKIPPED=$(( CNT_SKIPPED + 1 ))
    fi
    continue
  fi

  pins_json=$(scan_compose_json "$compose_file" 2>/dev/null || echo '[]')
  pin_count=$(python3 -c 'import json,sys; print(len(json.loads(sys.argv[1])))' "$pins_json")

  if [ "$pin_count" -eq 0 ]; then
    say "== Stack '$stack': no @sha256 pins =="
    if [ "${#STACK_FILTER_ORDER[@]}" -gt 0 ]; then
      sum_row "$stack" '-' '-' '-' '-' '-' 'skipped (no @sha256 pins)'
      CNT_SKIPPED=$(( CNT_SKIPPED + 1 ))
    fi
    continue
  fi

  STACKS_WITH_PINS=$(( STACKS_WITH_PINS + 1 ))
  say "== Stack '$stack' ($compose_file) =="

  # Parse pinned service records into bash arrays via python3 pipe-delimited output
  # (Using '|' instead of '\t' because bash collapses consecutive IFS-whitespace tabs.)
  declare -a P_SVC=() P_LINE=() P_TAG=() P_DIGEST=() P_SKIP=() P_LATEST=() P_HEALTH=() P_ACTION=()
  while IFS='|' read -r p_svc p_line p_tag p_digest p_skip; do
    [ -n "$p_svc" ] || continue
    P_SVC+=("$p_svc")
    P_LINE+=("$p_line")
    P_TAG+=("$p_tag")
    P_DIGEST+=("$p_digest")
    P_SKIP+=("$p_skip")
  done < <(python3 -c '
import json, sys
for r in json.loads(sys.argv[1]):
    print("|".join([
        r["service"],
        str(r["line_index"]),
        r["tag_ref"],
        r["digest"],
        r["skip_reason"],
    ]))
' "$pins_json")

  declare -a UPDATE_OPS_JSON_PARTS=()
  declare -a TARGET_SVCS=()
  declare -a OLD_IMAGE_IDS=()

  for i in "${!P_SVC[@]}"; do
    svc="${P_SVC[i]}"
    tag_ref="${P_TAG[i]}"
    cur_digest="${P_DIGEST[i]}"
    skip_reason="${P_SKIP[i]}"

    cid=$(get_service_container_id "$compose_file" "$svc")
    cur_health=$(get_container_health "$cid")
    P_HEALTH[i]="$cur_health"

    if [ -n "$skip_reason" ]; then
      say "   $svc: skipped ($skip_reason)"
      P_LATEST[i]="-"
      P_ACTION[i]="skip:$skip_reason"
      sum_row "$stack" "$svc" "${tag_ref:--}" "$(short_sha "${cur_digest:-}")" '-' "$cur_health" "skipped ($skip_reason)"
      CNT_SKIPPED=$(( CNT_SKIPPED + 1 ))
      continue
    fi

    err_file="$TMP_ROOT/inspect.err"
    latest_digest=""
    if ! latest_digest=$(resolve_latest_digest "$tag_ref" 2>"$err_file"); then
      err_msg=$(tr '\n' ' ' < "$err_file" | sed 's/[[:space:]]\+/ /g')
      say "   $svc ($tag_ref): registry lookup error: $err_msg"
      P_LATEST[i]="-"
      P_ACTION[i]="error"
      sum_row "$stack" "$svc" "$tag_ref" "$(short_sha "$cur_digest")" '-' "$cur_health" 'error (registry)'
      CNT_ERRORS=$(( CNT_ERRORS + 1 ))
      continue
    fi

    P_LATEST[i]="$latest_digest"
    cur_short=$(short_sha "$cur_digest")
    new_short=$(short_sha "$latest_digest")

    if [ "$cur_digest" = "$latest_digest" ] && [ "$FORCE" -eq 0 ]; then
      say "   $svc ($tag_ref): up-to-date ($cur_short)"
      P_ACTION[i]="uptodate"
      sum_row "$stack" "$svc" "$tag_ref" "$cur_short" "$new_short" "$cur_health" 'up-to-date'
      CNT_UPTODATE=$(( CNT_UPTODATE + 1 ))
      continue
    fi

    if [ "$DRY" -eq 1 ]; then
      if [ "$cur_digest" = "$latest_digest" ]; then
        say "   $svc ($tag_ref): (dry) would force-recreate ($cur_short)"
        sum_row "$stack" "$svc" "$tag_ref" "$cur_short" "$new_short" "$cur_health" 'would-recreate'
      else
        say "   $svc ($tag_ref): (dry) needs update: $cur_short -> $new_short"
        sum_row "$stack" "$svc" "$tag_ref" "$cur_short" "$new_short" "$cur_health" 'needs-update'
      fi
      P_ACTION[i]="dry"
      continue
    fi

    if [ "$cur_digest" != "$latest_digest" ]; then
      P_ACTION[i]="update"
      say "   $svc ($tag_ref): queued update $cur_short -> $new_short"
      UPDATE_OPS_JSON_PARTS+=("$(python3 -c 'import json,sys; print(json.dumps({"line_index":int(sys.argv[1]),"old_digest":sys.argv[2],"new_digest":sys.argv[3]}))' "${P_LINE[i]}" "$cur_digest" "$latest_digest")")
    else
      P_ACTION[i]="force"
      say "   $svc ($tag_ref): queued force-recreate ($cur_short)"
    fi

    TARGET_SVCS+=("$svc")
    if [ -n "$cid" ]; then
      old_img=$(docker inspect -f '{{.Image}}' "$cid" 2>/dev/null || true)
      [ -n "$old_img" ] && OLD_IMAGE_IDS+=("$old_img")
    fi
  done

  if [ "$DRY" -eq 1 ] || [ "${#TARGET_SVCS[@]}" -eq 0 ]; then
    continue
  fi

  # ---- Transactional update for this stack ----
  [ "$PROGRESS" -eq 1 ] && printf '\r\033[KUpdating %s (%d/%d)...' "$stack" "$IDX" "$NSTACKS"

  stack_tmp="$TMP_ROOT/stack_${IDX}"
  mkdir -p "$stack_tmp"
  backup_file="$stack_tmp/compose.backup.yml"
  staged_file="$stack_tmp/compose.updated.yml"
  cp -p "$compose_file" "$backup_file"

  rollback_stack() {
    local reason="$1"
    local need_recreate="${2:-0}"
    say "   ROLLBACK ($stack): $reason"
    cat "$backup_file" > "$compose_file"
    if [ "$need_recreate" -eq 1 ]; then
      docker compose -f "$compose_file" up -d "${TARGET_SVCS[@]}" >/dev/null 2>&1 || true
    fi
    rm -rf "$stack_tmp"
  }

  if [ "${#UPDATE_OPS_JSON_PARTS[@]}" -gt 0 ]; then
    ops_json="[$(IFS=,; echo "${UPDATE_OPS_JSON_PARTS[*]}")]"
    if ! apply_digest_replacements "$compose_file" "$staged_file" "$ops_json" 2>&1; then
      rollback_stack "failed to stage updated compose file" 0
      for i in "${!P_SVC[@]}"; do
        if [ "${P_ACTION[i]}" = "update" ] || [ "${P_ACTION[i]}" = "force" ]; then
          sum_row "$stack" "${P_SVC[i]}" "${P_TAG[i]}" "$(short_sha "${P_DIGEST[i]}")" "$(short_sha "${P_LATEST[i]}")" "${P_HEALTH[i]}" 'error (stage)'
          CNT_ERRORS=$(( CNT_ERRORS + 1 ))
        fi
      done
      continue
    fi
    cat "$staged_file" > "$compose_file"
  fi

  # Validate compose syntax
  if ! val_out=$(docker compose -f "$compose_file" config --quiet 2>&1); then
    [ "$VERBOSE" -eq 1 ] && printf '%s\n' "$val_out" | sed 's/^/   /'
    rollback_stack "docker compose config validation failed" 0
    for i in "${!P_SVC[@]}"; do
      if [ "${P_ACTION[i]}" = "update" ] || [ "${P_ACTION[i]}" = "force" ]; then
        sum_row "$stack" "${P_SVC[i]}" "${P_TAG[i]}" "$(short_sha "${P_DIGEST[i]}")" "$(short_sha "${P_LATEST[i]}")" "${P_HEALTH[i]}" 'error (config)'
        CNT_ERRORS=$(( CNT_ERRORS + 1 ))
      fi
    done
    continue
  fi

  # Pull only target updated services
  say "   Pulling: ${TARGET_SVCS[*]}"
  if ! pull_out=$(docker compose -f "$compose_file" pull "${TARGET_SVCS[@]}" 2>&1); then
    [ "$VERBOSE" -eq 1 ] && printf '%s\n' "$pull_out" | sed 's/^/   /'
    rollback_stack "docker compose pull failed" 0
    for i in "${!P_SVC[@]}"; do
      if [ "${P_ACTION[i]}" = "update" ] || [ "${P_ACTION[i]}" = "force" ]; then
        sum_row "$stack" "${P_SVC[i]}" "${P_TAG[i]}" "$(short_sha "${P_DIGEST[i]}")" "$(short_sha "${P_LATEST[i]}")" "${P_HEALTH[i]}" 'error (pull)'
        CNT_ERRORS=$(( CNT_ERRORS + 1 ))
      fi
    done
    continue
  fi
  [ "$VERBOSE" -eq 1 ] && printf '%s\n' "$pull_out" | sed 's/^/   /'

  # Recreate target services
  up_args=(up -d)
  [ "$FORCE" -eq 1 ] && up_args+=(--force-recreate)
  say "   Running: docker compose ${up_args[*]} ${TARGET_SVCS[*]}"
  if ! up_out=$(docker compose -f "$compose_file" "${up_args[@]}" "${TARGET_SVCS[@]}" 2>&1); then
    [ "$VERBOSE" -eq 1 ] && printf '%s\n' "$up_out" | sed 's/^/   /'
    rollback_stack "docker compose up failed" 1
    for i in "${!P_SVC[@]}"; do
      if [ "${P_ACTION[i]}" = "update" ] || [ "${P_ACTION[i]}" = "force" ]; then
        sum_row "$stack" "${P_SVC[i]}" "${P_TAG[i]}" "$(short_sha "${P_DIGEST[i]}")" "$(short_sha "${P_LATEST[i]}")" 'rolled-back' 'error (rolled back)'
        CNT_ERRORS=$(( CNT_ERRORS + 1 ))
      fi
    done
    continue
  fi
  [ "$VERBOSE" -eq 1 ] && printf '%s\n' "$up_out" | sed 's/^/   /'

  # Wait for healthchecks
  say "   Verifying health (timeout ${HEALTH_TIMEOUT}s)..."
  if ! hc_err=$(wait_for_services_healthy "$compose_file" "${TARGET_SVCS[@]}"); then
    rollback_stack "$hc_err" 1
    for i in "${!P_SVC[@]}"; do
      if [ "${P_ACTION[i]}" = "update" ] || [ "${P_ACTION[i]}" = "force" ]; then
        sum_row "$stack" "${P_SVC[i]}" "${P_TAG[i]}" "$(short_sha "${P_DIGEST[i]}")" "$(short_sha "${P_LATEST[i]}")" 'rolled-back' 'error (rolled back)'
        CNT_ERRORS=$(( CNT_ERRORS + 1 ))
      fi
    done
    continue
  fi

  # Verified healthy — delete temporary backup immediately
  rm -rf "$stack_tmp"

  # Collect post-update image IDs & health, then prune replaced old images
  declare -A NEW_IMG_SET=()
  for i in "${!P_SVC[@]}"; do
    act="${P_ACTION[i]}"
    if [ "$act" != "update" ] && [ "$act" != "force" ]; then
      continue
    fi
    svc="${P_SVC[i]}"
    cid=$(get_service_container_id "$compose_file" "$svc")
    post_health=$(get_container_health "$cid")
    new_img=""
    if [ -n "$cid" ]; then
      new_img=$(docker inspect -f '{{.Image}}' "$cid" 2>/dev/null || true)
      [ -n "$new_img" ] && NEW_IMG_SET["$new_img"]=1
    fi
    if [ "$act" = "force" ]; then
      st="recreated"
    else
      st="updated"
    fi
    say "   $svc: $st ($(short_sha "${P_DIGEST[i]}") -> $(short_sha "${P_LATEST[i]}"), health=$post_health)"
    sum_row "$stack" "$svc" "${P_TAG[i]}" "$(short_sha "${P_DIGEST[i]}")" "$(short_sha "${P_LATEST[i]}")" "$post_health" "$st"
    CNT_UPDATED=$(( CNT_UPDATED + 1 ))
  done

  if [ "$PRUNE" -eq 1 ] && [ "${#OLD_IMAGE_IDS[@]}" -gt 0 ]; then
    declare -A PRUNED_DONE=()
    for old_id in "${OLD_IMAGE_IDS[@]}"; do
      [ -n "$old_id" ] || continue
      [ -z "${PRUNED_DONE[$old_id]+x}" ] || continue
      PRUNED_DONE["$old_id"]=1
      if [ -n "${NEW_IMG_SET[$old_id]+x}" ]; then
        continue
      fi
      in_use=$(docker ps -a -q --filter "ancestor=$old_id" 2>/dev/null | head -n1 || true)
      if [ -z "$in_use" ]; then
        if docker image rm "$old_id" >/dev/null 2>&1; then
          say "   pruned old image: $old_id"
        fi
      fi
    done
    unset PRUNED_DONE
  fi
  unset NEW_IMG_SET
done

# ---- Render summary table ----
progress_clear

echo
if [ "${#SUM_STACK[@]}" -eq 0 ]; then
  if [ "$DRY" -eq 1 ]; then
    echo "Summary (dry run — no @sha256:-pinned images found across $STACKS_SCANNED stacks)"
  else
    echo "Summary (no @sha256:-pinned images found across $STACKS_SCANNED stacks)"
  fi
  elapsed=$(( SECONDS - T0 ))
  printf 'Stacks scanned: %d   Pinned stacks: 0   Elapsed: %dm %ds\n' \
    "$STACKS_SCANNED" "$(( elapsed / 60 ))" "$(( elapsed % 60 ))"
  [ "$CNT_ERRORS" -eq 0 ] || exit 1
  exit 0
fi

stack_w=5; svc_w=7; tag_w=9; cur_w=7; new_w=6; health_w=6; status_w=6
for i in "${!SUM_STACK[@]}"; do
  [ "${#SUM_STACK[i]}"  -gt "$stack_w" ]  && stack_w="${#SUM_STACK[i]}"
  [ "${#SUM_SVC[i]}"    -gt "$svc_w" ]    && svc_w="${#SUM_SVC[i]}"
  [ "${#SUM_TAG[i]}"    -gt "$tag_w" ]    && tag_w="${#SUM_TAG[i]}"
  [ "${#SUM_CUR[i]}"    -gt "$cur_w" ]    && cur_w="${#SUM_CUR[i]}"
  [ "${#SUM_NEW[i]}"    -gt "$new_w" ]    && new_w="${#SUM_NEW[i]}"
  [ "${#SUM_HEALTH[i]}" -gt "$health_w" ] && health_w="${#SUM_HEALTH[i]}"
  [ "${#SUM_STATUS[i]}" -gt "$status_w" ] && status_w="${#SUM_STATUS[i]}"
done

pad() {
  printf '%-*s' "$1" "$2"
}

row() {
  printf '| %s | %s | %s | %s | %s | %s | %s |\n' \
    "$(pad "$stack_w"  "$1")" "$(pad "$svc_w"    "$2")" \
    "$(pad "$tag_w"    "$3")" "$(pad "$cur_w"    "$4")" \
    "$(pad "$new_w"    "$5")" "$(pad "$health_w" "$6")" \
    "$(pad "$status_w" "$7")"
}

rule() {
  local fill='-' seg line='+' w
  [ "$1" = heavy ] && fill='='
  for w in "$stack_w" "$svc_w" "$tag_w" "$cur_w" "$new_w" "$health_w" "$status_w"; do
    seg=$(printf "%$(( w + 2 ))s" '')
    line="$line${seg// /$fill}+"
  done
  printf '%s\n' "$line"
}

if [ "$DRY" -eq 1 ]; then
  echo "Summary (dry run — compose dir: $COMPOSE_DIR, no changes made)"
else
  echo "Summary (compose dir: $COMPOSE_DIR)"
fi
rule heavy
row Stack Service "Image Tag" Current Latest Health Status
rule heavy
n=${#SUM_STACK[@]}
i=0
while [ "$i" -lt "$n" ]; do
  row "${SUM_STACK[i]}" "${SUM_SVC[i]}" "${SUM_TAG[i]}" "${SUM_CUR[i]}" \
      "${SUM_NEW[i]}" "${SUM_HEALTH[i]}" "${SUM_STATUS[i]}"
  i=$(( i + 1 ))
  [ "$i" -lt "$n" ] && rule light
done
rule heavy

elapsed=$(( SECONDS - T0 ))
printf 'Updated: %d   Up-to-date: %d   Skipped: %d   Errors: %d   Stacks scanned: %d (%d pinned)   Elapsed: %dm %ds\n' \
  "$CNT_UPDATED" "$CNT_UPTODATE" "$CNT_SKIPPED" "$CNT_ERRORS" \
  "$STACKS_SCANNED" "$STACKS_WITH_PINS" "$(( elapsed / 60 ))" "$(( elapsed % 60 ))"

[ "$CNT_ERRORS" -eq 0 ] || exit 1
