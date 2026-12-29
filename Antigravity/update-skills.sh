#!/usr/bin/env bash
#
# update-skills.sh — Check for updates to git-cloned agent skills, pull latest
# releases, sync skills into Antigravity, and update Anchor persistent memory.
#
# Run inside CT 103 (Antigravity guest) as root, or invoked straight from GitHub raw:
#
#   dry run:  bash -c "$(curl -fsSL https://raw.githubusercontent.com/MohandL3G/homelab-scripts/main/Antigravity/update-skills.sh)" _ --dry
#   real run: bash -c "$(curl -fsSL https://raw.githubusercontent.com/MohandL3G/homelab-scripts/main/Antigravity/update-skills.sh)"
#   force:    bash -c "$(curl -fsSL https://raw.githubusercontent.com/MohandL3G/homelab-scripts/main/Antigravity/update-skills.sh)" _ --force
#
# Options (in any order, all optional):
#   --dry, -n          Report available updates without pulling or copying files
#   --verbose, -v      Stream git fetch/pull commands and detailed output
#   --force, -f        Force reinstall/resync all skills even if git is up to date
#   --prune            Remove non-allowlisted skills from destination (never deletes repos)
#   --policy=FILE      Override skills allowlist file (default: skills-policy.conf next to script)
#   --ignore-policy    Ignore skills-policy.conf and allow all discovered skills
#   --reset-diverged   Reset clean, diverged external repos to origin/<branch> (excludes homelab-scripts)
#   --no-anchor        Skip updating Anchor persistent memory after successful sync
#   --no-memory        Alias for --no-anchor
#   --repos-dir=DIR    Override directory containing cloned repos (default: /root/antigravity)
#   --dest-dir=DIR     Override destination skills directory (default: ~/.gemini/config/skills)
#   --help, -h         Show this help message
#
# The leading "_" is a throwaway $0 so the options land in $1 when invoked via bash -c.
#
# Features:
#   - Auto-discovers git repositories in /root/antigravity (e.g. artcraft-skills, rust-skills)
#   - Detects remote updates via `git fetch origin`
#   - Fast-forwards tracking branch (`git pull --ff-only`)
#   - Detects diverged/ahead branches without aborting; skips diverged repos unless --reset-diverged is passed
#   - Continues across all repos on fetch/pull errors and exits non-zero if any failed or diverged
#   - Auto-discovers all `SKILL.md` folders and safely syncs them into Antigravity
#   - Automatically updates Anchor persistent memory note
#     ([Memory] Installed Agent Skills & External Repositories) with new version tags and installed skill sets
#   - Renders a clean ASCII summary table with dynamic column sizing
#
set -euo pipefail

# -----------------------------------------------------------------------------
# Defaults and Option Parsing
# -----------------------------------------------------------------------------
DRY_RUN=false
VERBOSE=false
FORCE=false
PRUNE=false
IGNORE_POLICY=false
RESET_DIVERGED=false
UPDATE_ANCHOR=true
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
POLICY_FILE="$SCRIPT_DIR/skills-policy.conf"
REPOS_DIR="/root/antigravity"
DEST_DIR="${HOME:-/root}/.gemini/config/skills"
ANCHOR_PY="/root/home/.agents/skills/anchor/scripts/anchor.py"
ANCHOR_NOTE="[Memory] Installed Agent Skills & External Repositories"
ANCHOR_NOTE_ID="d282de31-1ce2-460a-9cf7-14aaf9d84b7b"
ANCHOR_LAST_ERROR=""

anchor_append_with_retry() {
  local note_id="$1"
  local note_title="$2"
  local content="$3"
  local max_attempts=3
  local backoff=(2 5)
  local attempt=1
  local target=""
  local out=""
  local rc=0

  ANCHOR_LAST_ERROR=""

  while [ "$attempt" -le "$max_attempts" ]; do
    if [ -n "$note_id" ] && [ "$attempt" -lt "$max_attempts" ]; then
      target="$note_id"
    else
      target="$note_title"
    fi

    if out=$(python3 "$ANCHOR_PY" memory append "$target" --content "$content" 2>&1); then
      return 0
    else
      rc=$?
    fi

    if [ -n "$note_id" ] && [ "$target" = "$note_id" ] && [ -n "$note_title" ] && \
       printf '%s' "$out" | grep -qiE '404|not found'; then
      if [ "$VERBOSE" = true ]; then
        echo "Anchor ID lookup failed; falling back to title '$note_title'..." >&2
      fi
      if out=$(python3 "$ANCHOR_PY" memory append "$note_title" --content "$content" 2>&1); then
        return 0
      else
        rc=$?
      fi
    fi

    ANCHOR_LAST_ERROR=$(printf '%s' "$out" | tr '\r\n' ' ' | sed -E 's/[[:space:]]+/ /g; s/^ //; s/ $//' | cut -c1-300)
    if [ -z "$ANCHOR_LAST_ERROR" ]; then
      ANCHOR_LAST_ERROR="exit code $rc"
    fi

    if [ "$attempt" -lt "$max_attempts" ]; then
      local delay="${backoff[$((attempt - 1))]:-5}"
      if [ "$VERBOSE" = true ]; then
        echo "Anchor append attempt $attempt/$max_attempts failed ($ANCHOR_LAST_ERROR); retrying in ${delay}s..." >&2
      fi
      sleep "$delay"
    fi
    attempt=$((attempt + 1))
  done

  return 1
}

usage() {
  cat <<'EOF'
Usage: update-skills.sh [OPTIONS]

Options:
  --dry, -n           Check and report updates only; make no changes
  --verbose, -v       Show detailed git output and sync actions
  --force, -f         Force resync skills into destination even if up to date
  --prune             Remove non-allowlisted skills from destination (keeps git repos intact)
  --policy=FILE       Path to skills allowlist file (default: skills-policy.conf next to script)
  --ignore-policy     Bypass skills allowlist and sync all discovered skills
  --reset-diverged    Reset clean diverged external repos to origin/<branch>
                      (refuses dirty trees and always excludes homelab-scripts)
  --no-anchor         Skip updating Anchor memory even if skills are updated
  --no-memory         Alias for --no-anchor
  --repos-dir=PATH    Directory containing skill repos (default: /root/antigravity)
  --dest-dir=PATH     Target skills directory (default: ~/.gemini/config/skills)
  -h, --help          Show this help message
EOF
  exit 0
}

# Handle leading throwaway $0 if present
if [ $# -gt 0 ] && [ "$1" = "_" ]; then
  shift
fi

while [ $# -gt 0 ]; do
  case "$1" in
    --dry|-n)
      DRY_RUN=true
      shift
      ;;
    --verbose|-v)
      VERBOSE=true
      shift
      ;;
    --force|-f)
      FORCE=true
      shift
      ;;
    --prune)
      PRUNE=true
      shift
      ;;
    --policy=*)
      POLICY_FILE="${1#*=}"
      shift
      ;;
    --ignore-policy)
      IGNORE_POLICY=true
      shift
      ;;
    --reset-diverged)
      RESET_DIVERGED=true
      shift
      ;;
    --no-anchor|--no-memory)
      UPDATE_ANCHOR=false
      shift
      ;;
    --repos-dir=*)
      REPOS_DIR="${1#*=}"
      shift
      ;;
    --dest-dir=*)
      DEST_DIR="${1#*=}"
      shift
      ;;
    --help|-h)
      usage
      ;;
    *)
      echo "Unknown option: $1" >&2
      usage
      ;;
  esac
done

# -----------------------------------------------------------------------------
# Terminal Presentation
# -----------------------------------------------------------------------------
START_TIME=$(date +%s)
TIMESTAMP=$(date +"%Y-%m-%d %H:%M:%S")

if [ -t 1 ]; then
  clear 2>/dev/null || true
fi

if [ "$DRY_RUN" = true ]; then
  echo "=== Antigravity Skills Update (DRY RUN) — $TIMESTAMP ==="
else
  echo "=== Antigravity Skills Update — $TIMESTAMP ==="
fi
echo ""

# -----------------------------------------------------------------------------
# Skill Allowlist Policy (optional; keeps repos intact for on-demand reads)
# -----------------------------------------------------------------------------
POLICY_ACTIVE=false
declare -A ALLOWED_SKILLS=()
POLICY_COUNT=0

if [ "$IGNORE_POLICY" = false ] && [ -f "$POLICY_FILE" ]; then
  POLICY_ACTIVE=true
  while IFS= read -r raw_line || [ -n "$raw_line" ]; do
    line="${raw_line%%#*}"
    line="$(printf '%s' "$line" | tr -d '\r' | sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//')"
    [ -z "$line" ] && continue
    if [ -z "${ALLOWED_SKILLS[$line]+x}" ]; then
      ALLOWED_SKILLS["$line"]=1
      POLICY_COUNT=$((POLICY_COUNT + 1))
    fi
  done < "$POLICY_FILE"
fi

skill_allowed() {
  local sname="$1"
  if [ "$POLICY_ACTIVE" = false ]; then
    return 0
  fi
  [ -n "${ALLOWED_SKILLS[$sname]+x}" ]
}

# -----------------------------------------------------------------------------
# Repository Processing
# -----------------------------------------------------------------------------
if [ ! -d "$REPOS_DIR" ]; then
  echo "Error: Repositories directory not found: $REPOS_DIR" >&2
  exit 1
fi

mkdir -p "$DEST_DIR"

if [ "$POLICY_ACTIVE" = true ]; then
  echo "Policy: $POLICY_FILE ($POLICY_COUNT allowlisted skills)"
  echo ""
fi

discover_skills_in_repo() {
  local rpath="$1"
  find -L "$rpath" -type f -name "SKILL.md" -not -path "*/.*/*" -exec dirname {} + 2>/dev/null | while read -r d; do
    [ "$(basename "$d")" = "skills" ] || echo "$d"
  done | sort -u
}

skill_installed_for_repo() {
  local sname="$1"
  local repo_real="$2"
  local repos_real
  repos_real=$(realpath -m "$REPOS_DIR" 2>/dev/null || echo "$REPOS_DIR")

  local check_path target
  for check_path in "$DEST_DIR/$sname" "/root/home/.agents/skills/$sname"; do
    if [ -L "$check_path" ]; then
      target=$(realpath -m "$check_path" 2>/dev/null || true)
      case "$target" in
        "$repo_real"/*) return 0 ;;
        "$repos_real"/*) return 1 ;;
      esac
    elif [ -e "$check_path" ]; then
      return 0
    fi
  done
  return 1
}

sync_repo_skills() {
  local repo_name="$1"
  local repo_path="$2"
  local repo_real="$3"

  local -a rskills=()
  local sdir sname should_sync target_sdir wdir
  while IFS= read -r sdir; do
    [ -n "$sdir" ] && rskills+=("$sdir")
  done < <(discover_skills_in_repo "$repo_path")

  SYNCED_TOTAL=${#rskills[@]}
  SYNCED_COUNT=0

  for sdir in "${rskills[@]}"; do
    sname=$(basename "$sdir")
    should_sync=false

    if ! skill_allowed "$sname"; then
      should_sync=false
    elif [ "$repo_name" = "artcraft-skills" ] || [ "$repo_name" = "homelab-scripts" ]; then
      should_sync=true
    elif skill_installed_for_repo "$sname" "$repo_real"; then
      should_sync=true
    elif [ "$POLICY_ACTIVE" = true ]; then
      # Explicitly allowlisted skill from an external repo: ensure it is installed
      should_sync=true
    fi

    if [ "$should_sync" = true ]; then
      target_sdir=$(realpath "$sdir")

      if [ "$repo_name" = "homelab-scripts" ]; then
        # In-house skills: always symlink directly to canonical repo to eliminate drift
        rm -rf "$DEST_DIR/$sname"
        ln -sfn "$target_sdir" "$DEST_DIR/$sname"
      elif [ -L "$DEST_DIR/$sname" ]; then
        # Preserve symlink; refresh target link without overwriting with copied folder
        ln -sfn "$sdir" "$DEST_DIR/$sname"
      else
        rm -rf "$DEST_DIR/$sname"
        cp -R "$sdir" "$DEST_DIR/$sname"
      fi
      SYNCED_COUNT=$((SYNCED_COUNT + 1))

      # Also sync to workspace ~/.agents/skills and /root/home/.agents/skills
      for wdir in "/root/home/.agents/skills" "${HOME:-/root}/.agents/skills"; do
        [ -d "$wdir" ] || continue
        if [ "$repo_name" = "homelab-scripts" ]; then
          # In-house skills: workspace directory points directly to git repo
          rm -rf "$wdir/$sname"
          ln -sfn "$target_sdir" "$wdir/$sname"
        elif [ -L "$wdir/$sname" ]; then
          ln -sfn "$sdir" "$wdir/$sname"
        elif [ -d "$wdir/$sname" ]; then
          rm -rf "$wdir/$sname"
          cp -R "$sdir" "$wdir/$sname"
        fi
      done
    fi
  done
}

declare -a ROWS=()
ANY_UPDATED=false
HAS_ERRORS=false
UPDATED_DETAILS=()
UPDATED_REPOS=()
NOTES=()

for repo_path in "$REPOS_DIR"/*; do
  [ -d "$repo_path/.git" ] || continue
  repo_name=$(basename "$repo_path")
  repo_real=$(realpath -m "$repo_path" 2>/dev/null || echo "$repo_path")

  if [ -t 1 ] && [ "$VERBOSE" = false ]; then
    printf "\r\033[KChecking %s..." "$repo_name"
  elif [ "$VERBOSE" = true ]; then
    echo "Checking repository: $repo_name..."
  fi

  # Determine current branch
  branch=$(git -C "$repo_path" rev-parse --abbrev-ref HEAD 2>/dev/null || echo "main")

  # Versions before fetch (used for fallback rows on fetch failure)
  ver_before=$(git -C "$repo_path" describe --tags --abbrev=0 HEAD 2>/dev/null || git -C "$repo_path" rev-parse --short HEAD 2>/dev/null || echo "unknown")

  # Discover skills before update for installed counts
  skill_dirs=()
  while IFS= read -r sdir; do
    [ -n "$sdir" ] && skill_dirs+=("$sdir")
  done < <(discover_skills_in_repo "$repo_path")
  total_repo_skills=${#skill_dirs[@]}

  installed_count=0
  for sdir in "${skill_dirs[@]}"; do
    sname=$(basename "$sdir")
    if skill_installed_for_repo "$sname" "$repo_real"; then
      installed_count=$((installed_count + 1))
    fi
  done

  # Fetch upstream without aborting the entire run on failure
  fetch_ok=true
  fetch_err=""
  if [ "$VERBOSE" = true ]; then
    if ! git -C "$repo_path" fetch origin "$branch" --tags --force; then
      fetch_ok=false
    fi
  else
    if ! fetch_err=$(git -C "$repo_path" fetch origin "$branch" --tags --force --quiet 2>&1); then
      fetch_ok=false
    fi
  fi

  if [ "$fetch_ok" = false ]; then
    status="fetch-failed"
    HAS_ERRORS=true
    fetch_err_line=$(printf '%s' "$fetch_err" | tr '\n' ' ' | sed 's/  */ /g; s/^ //; s/ $//')
    if [ -n "$fetch_err_line" ]; then
      NOTES+=("$repo_name: git fetch failed ($fetch_err_line). Inspect with: git -C $repo_path remote -v")
    else
      NOTES+=("$repo_name: git fetch failed for origin/$branch. Inspect with: git -C $repo_path remote -v")
    fi
    ROWS+=("$repo_name|$ver_before|unknown|0|$installed_count/$total_repo_skills|$status")
    continue
  fi

  upstream="origin/$branch"
  if ! git -C "$repo_path" rev-parse --verify "$upstream" >/dev/null 2>&1; then
    upstream=$(git -C "$repo_path" rev-parse --abbrev-ref '@{u}' 2>/dev/null || echo "origin/main")
  fi

  ver_remote=$(git -C "$repo_path" describe --tags --abbrev=0 "$upstream" 2>/dev/null || git -C "$repo_path" rev-parse --short "$upstream" 2>/dev/null || echo "$ver_before")

  counts=$(git -C "$repo_path" rev-list --left-right --count "HEAD...$upstream" 2>/dev/null || echo "0 0")
  read -r ahead_count behind_count <<< "$counts"
  ahead_count="${ahead_count:-0}"
  behind_count="${behind_count:-0}"

  skills_synced=0
  status="up-to-date"
  ver_after="$ver_before"
  report_skills="$installed_count/$total_repo_skills"

  if [ "$ahead_count" -gt 0 ] && [ "$behind_count" -gt 0 ]; then
    # Diverged branch: never auto-reset or silently pull/resync
    if [ "$RESET_DIVERGED" = true ]; then
      if [ "$repo_name" = "homelab-scripts" ]; then
        status="diverged-protected (+${ahead_count}/-${behind_count})"
        HAS_ERRORS=true
        NOTES+=("$repo_name: protected repository; refusing --reset-diverged. Resolve manually in $repo_path.")
      elif [ -n "$(git -C "$repo_path" status --porcelain 2>/dev/null || true)" ]; then
        status="diverged-dirty (+${ahead_count}/-${behind_count})"
        HAS_ERRORS=true
        NOTES+=("$repo_name: working tree has uncommitted or untracked changes; refusing --reset-diverged. Inspect with: git -C $repo_path status")
      elif [ "$DRY_RUN" = true ]; then
        status="would-reset (+${ahead_count}/-${behind_count})"
        NOTES+=("$repo_name: diverged (dry run); would reset clean tree from $ver_before to $upstream ($ver_remote).")
      else
        old_head=$(git -C "$repo_path" rev-parse --short HEAD 2>/dev/null || echo "unknown")
        reset_ok=true
        reset_err=""
        if [ "$VERBOSE" = true ]; then
          if ! git -C "$repo_path" reset --hard "$upstream"; then
            reset_ok=false
          fi
        else
          if ! reset_err=$(git -C "$repo_path" reset --hard "$upstream" 2>&1); then
            reset_ok=false
          fi
        fi

        if [ "$reset_ok" = false ]; then
          status="reset-failed (+${ahead_count}/-${behind_count})"
          HAS_ERRORS=true
          reset_err_line=$(printf '%s' "$reset_err" | tr '\n' ' ' | sed 's/  */ /g; s/^ //; s/ $//')
          if [ -n "$reset_err_line" ]; then
            NOTES+=("$repo_name: git reset --hard $upstream failed ($reset_err_line).")
          else
            NOTES+=("$repo_name: git reset --hard $upstream failed in $repo_path.")
          fi
        else
          ver_after=$(git -C "$repo_path" describe --tags --abbrev=0 HEAD 2>/dev/null || git -C "$repo_path" rev-parse --short HEAD 2>/dev/null || echo "unknown")
          sync_repo_skills "$repo_name" "$repo_path" "$repo_real"
          skills_synced=$SYNCED_COUNT
          total_repo_skills=$SYNCED_TOTAL

          status="reset-updated"
          ANY_UPDATED=true
          report_skills="$skills_synced/$total_repo_skills"
          UPDATED_DETAILS+=("$repo_name ($ver_after, $skills_synced skills, reset from $old_head)")
          UPDATED_REPOS+=("$repo_name|$repo_path|$ver_after")
          NOTES+=("$repo_name: reset from previous HEAD $old_head to $upstream ($ver_after). Recover old commits via: git -C $repo_path reflog")
        fi
      fi
    else
      status="diverged (+${ahead_count}/-${behind_count})"
      HAS_ERRORS=true
      if [ "$repo_name" = "homelab-scripts" ]; then
        NOTES+=("$repo_name: diverged (+${ahead_count}/-${behind_count}); protected repository — resolve manually in $repo_path.")
      else
        NOTES+=("$repo_name: diverged (+${ahead_count}/-${behind_count}); skipped. Inspect with: git -C $repo_path log --oneline --left-right HEAD...$upstream | To align: re-run with --reset-diverged or run: git -C $repo_path reset --hard $upstream")
      fi
    fi
  elif [ "$behind_count" -gt 0 ] || [ "$FORCE" = true ]; then
    if [ "$DRY_RUN" = true ]; then
      status="needs-update"
      if [ "$FORCE" = true ] && [ "$behind_count" -eq 0 ]; then
        status="forced-dry"
      fi
    else
      pull_ok=true
      pull_err=""
      if [ "$behind_count" -gt 0 ]; then
        if [ "$VERBOSE" = true ]; then
          if ! git -C "$repo_path" pull --ff-only origin "$branch" --tags --force; then
            pull_ok=false
          fi
        else
          if ! pull_err=$(git -C "$repo_path" pull --ff-only origin "$branch" --tags --force --quiet 2>&1); then
            pull_ok=false
          fi
        fi
      fi

      if [ "$pull_ok" = false ]; then
        status="pull-failed"
        HAS_ERRORS=true
        pull_err_line=$(printf '%s' "$pull_err" | tr '\n' ' ' | sed 's/  */ /g; s/^ //; s/ $//')
        if [ -n "$pull_err_line" ]; then
          NOTES+=("$repo_name: git pull --ff-only failed ($pull_err_line). Inspect with: git -C $repo_path status")
        else
          NOTES+=("$repo_name: git pull --ff-only origin $branch failed in $repo_path. Inspect with: git -C $repo_path status")
        fi
      else
        ver_after=$(git -C "$repo_path" describe --tags --abbrev=0 HEAD 2>/dev/null || git -C "$repo_path" rev-parse --short HEAD 2>/dev/null || echo "unknown")
        sync_repo_skills "$repo_name" "$repo_path" "$repo_real"
        skills_synced=$SYNCED_COUNT
        total_repo_skills=$SYNCED_TOTAL

        status="updated"
        if [ "$FORCE" = true ] && [ "$behind_count" -eq 0 ]; then
          status="reinstalled"
        fi

        ANY_UPDATED=true
        report_skills="$skills_synced/$total_repo_skills"
        UPDATED_DETAILS+=("$repo_name ($ver_after, $skills_synced skills)")
        UPDATED_REPOS+=("$repo_name|$repo_path|$ver_after")
      fi
    fi
  elif [ "$ahead_count" -gt 0 ]; then
    status="ahead (+${ahead_count})"
  fi

  ROWS+=("$repo_name|$ver_before|$ver_remote|$behind_count|$report_skills|$status")
done

if [ -t 1 ] && [ "$VERBOSE" = false ]; then
  printf "\r\033[K"
fi

# -----------------------------------------------------------------------------
# Prune Non-Allowlisted Skills (only with --prune when policy is active)
# -----------------------------------------------------------------------------
PRUNED_COUNT=0
PRUNED_LIST=()
if [ "$PRUNE" = true ]; then
  if [ "$POLICY_ACTIVE" = false ]; then
    NOTES+=("--prune requested but no active policy file found ($POLICY_FILE); skipping prune.")
  else
    for entry in "$DEST_DIR"/*; do
      [ -e "$entry" ] || [ -L "$entry" ] || continue
      ename=$(basename "$entry")
      if ! skill_allowed "$ename"; then
        if [ "$DRY_RUN" = true ]; then
          PRUNED_LIST+=("$ename")
          PRUNED_COUNT=$((PRUNED_COUNT + 1))
        else
          rm -rf "$entry"
          PRUNED_LIST+=("$ename")
          PRUNED_COUNT=$((PRUNED_COUNT + 1))
        fi
      fi
    done
    if [ "$PRUNED_COUNT" -gt 0 ]; then
      if [ "$DRY_RUN" = true ]; then
        NOTES+=("Policy dry run: would prune $PRUNED_COUNT non-allowlisted skills from $DEST_DIR (repos in $REPOS_DIR untouched).")
      else
        NOTES+=("Policy pruned $PRUNED_COUNT non-allowlisted skills from $DEST_DIR (repos in $REPOS_DIR untouched).")
      fi
    fi
  fi
fi

# -----------------------------------------------------------------------------
# Anchor Memory Update (if updates applied)
# -----------------------------------------------------------------------------
anchor_status="skipped"
if [ "$ANY_UPDATED" = true ] && [ "$UPDATE_ANCHOR" = true ] && [ "$DRY_RUN" = false ]; then
  if [ -f "$ANCHOR_PY" ] && command -v python3 >/dev/null 2>&1; then
    if [ "$VERBOSE" = true ]; then
      echo "Updating Anchor memory note: $ANCHOR_NOTE..."
    fi

    timestamp=$(date -u +"%Y-%m-%d %H:%M:%S UTC")
    mem_batch=""
    for repo_entry in "${UPDATED_REPOS[@]}"; do
      IFS='|' read -r rname rpath rver <<< "$repo_entry"

      # Discover active installed skills for this repo
      rpath_real=$(realpath -m "$rpath" 2>/dev/null || echo "$rpath")
      repo_active=()
      while IFS= read -r sk; do
        [ -z "$sk" ] && continue
        sn=$(basename "$sk")
        if skill_installed_for_repo "$sn" "$rpath_real"; then
          repo_active+=("$sn")
        fi
      done < <(discover_skills_in_repo "$rpath")
      active_count=${#repo_active[@]}
      active_list=$(IFS=', '; echo "${repo_active[*]}")

      mem_entry="- [$timestamp] Skills from $rname ($rver) updated in $rpath. Active in $DEST_DIR ($active_count skills): $active_list."
      if [ -n "$mem_batch" ]; then
        mem_batch="${mem_batch}"$'\n'"${mem_entry}"
      else
        mem_batch="$mem_entry"
      fi
    done

    if [ -n "$mem_batch" ]; then
      if anchor_append_with_retry "$ANCHOR_NOTE_ID" "$ANCHOR_NOTE" "$mem_batch"; then
        anchor_status="updated"
      else
        anchor_status="append-failed"
      fi
    fi
  else
    anchor_status="anchor-cli-not-found"
  fi
fi

# -----------------------------------------------------------------------------
# Summary Table Rendering
# -----------------------------------------------------------------------------
hdr_col0="Repository"
hdr_col1="Current"
hdr_col2="Upstream"
hdr_col3="Behind"
hdr_col4="Skills"
hdr_col5="Status"

w0=${#hdr_col0}
w1=${#hdr_col1}
w2=${#hdr_col2}
w3=${#hdr_col3}
w4=${#hdr_col4}
w5=${#hdr_col5}

for row in "${ROWS[@]}"; do
  IFS='|' read -r c0 c1 c2 c3 c4 c5 <<< "$row"
  [ ${#c0} -gt $w0 ] && w0=${#c0}
  [ ${#c1} -gt $w1 ] && w1=${#c1}
  [ ${#c2} -gt $w2 ] && w2=${#c2}
  [ ${#c3} -gt $w3 ] && w3=${#c3}
  [ ${#c4} -gt $w4 ] && w4=${#c4}
  [ ${#c5} -gt $w5 ] && w5=${#c5}
done

w0=$((w0 + 2))
w1=$((w1 + 2))
w2=$((w2 + 2))
w3=$((w3 + 2))
w4=$((w4 + 2))
w5=$((w5 + 2))

make_border() {
  local char="$1"
  printf "+%s+%s+%s+%s+%s+%s+\n" \
    "$(printf "%${w0}s" "" | tr ' ' "$char")" \
    "$(printf "%${w1}s" "" | tr ' ' "$char")" \
    "$(printf "%${w2}s" "" | tr ' ' "$char")" \
    "$(printf "%${w3}s" "" | tr ' ' "$char")" \
    "$(printf "%${w4}s" "" | tr ' ' "$char")" \
    "$(printf "%${w5}s" "" | tr ' ' "$char")"
}

echo "Summary"
make_border "="
printf "| %-*s | %-*s | %-*s | %*s | %*s | %-*s |\n" \
  $((w0 - 2)) "$hdr_col0" \
  $((w1 - 2)) "$hdr_col1" \
  $((w2 - 2)) "$hdr_col2" \
  $((w3 - 2)) "$hdr_col3" \
  $((w4 - 2)) "$hdr_col4" \
  $((w5 - 2)) "$hdr_col5"
make_border "="

for row in "${ROWS[@]}"; do
  IFS='|' read -r c0 c1 c2 c3 c4 c5 <<< "$row"
  printf "| %-*s | %-*s | %-*s | %*s | %*s | %-*s |\n" \
    $((w0 - 2)) "$c0" \
    $((w1 - 2)) "$c1" \
    $((w2 - 2)) "$c2" \
    $((w3 - 2)) "$c3" \
    $((w4 - 2)) "$c4" \
    $((w5 - 2)) "$c5"
  make_border "-"
done

END_TIME=$(date +%s)
ELAPSED=$((END_TIME - START_TIME))

echo ""
if [ "${#NOTES[@]}" -gt 0 ]; then
  echo "Notes:"
  for note in "${NOTES[@]}"; do
    echo "  - $note"
  done
  echo ""
fi

if [ "$ANY_UPDATED" = true ]; then
  echo "Result: Skills successfully updated: $(IFS='; '; echo "${UPDATED_DETAILS[*]}")"
  if [ "$HAS_ERRORS" = true ]; then
    echo "Warnings: One or more repositories failed or were skipped due to divergence."
  fi
  if [ "$UPDATE_ANCHOR" = true ]; then
    echo "Anchor: $anchor_status (Note: $ANCHOR_NOTE)"
    if [ "$anchor_status" = "append-failed" ] && [ -n "$ANCHOR_LAST_ERROR" ]; then
      echo "Anchor error: $ANCHOR_LAST_ERROR"
    fi
  fi
elif [ "$HAS_ERRORS" = true ]; then
  echo "Result: Completed with errors or diverged repositories. See Notes above."
else
  if [ "$DRY_RUN" = true ]; then
    echo "Result: Dry run complete. No modifications made."
  else
    echo "Result: All repositories are already up to date."
  fi
fi
echo "Elapsed: ${ELAPSED}s"

if [ "$HAS_ERRORS" = true ]; then
  exit 1
fi
