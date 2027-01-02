#!/bin/bash
# Export Xcode-bundled agent skills into a project directory and track them in
# a .xcode-skills-manifest file so removed/renamed Xcode skills can be pruned
# safely without touching project-owned skills.
set -euo pipefail

MANIFEST_NAME=".xcode-skills-manifest"
PROJECT_DIR="$(pwd)"
TARGET_DIR_ARG=""
EXISTING_ONLY=0
DRY_RUN=0
FILTER_SKILLS=()

usage() {
  cat <<'EOF'
Usage: sync.sh [options]
  --project <path>   Project root directory (default: current directory)
  --dir <path>       Target skills directory (absolute or relative to project root;
                     auto-detected when omitted)
  --skill <name>     Sync only the named Xcode skill (repeatable; skips pruning)
  --existing-only    Update only Xcode skills already present in the target dir
  --dry-run          Show planned changes without modifying files
  -h, --help         Show this help
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --project)
      [ $# -ge 2 ] || { echo "error: --project requires a path" >&2; exit 2; }
      PROJECT_DIR="$2"
      shift 2
      ;;
    --dir)
      [ $# -ge 2 ] || { echo "error: --dir requires a path" >&2; exit 2; }
      TARGET_DIR_ARG="$2"
      shift 2
      ;;
    --skill)
      [ $# -ge 2 ] || { echo "error: --skill requires a name" >&2; exit 2; }
      FILTER_SKILLS+=("$2")
      shift 2
      ;;
    --existing-only)
      EXISTING_ONLY=1
      shift
      ;;
    --dry-run)
      DRY_RUN=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "error: unknown option: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

if [ "${#FILTER_SKILLS[@]}" -gt 0 ] && [ "$EXISTING_ONLY" -eq 1 ]; then
  echo "error: --skill and --existing-only cannot be used together" >&2
  exit 2
fi

if [ ! -d "$PROJECT_DIR" ]; then
  echo "error: project directory does not exist: $PROJECT_DIR" >&2
  exit 2
fi
PROJECT_DIR="$(cd "$PROJECT_DIR" && pwd)"

if ! xcrun agent skills export --help >/dev/null 2>&1; then
  echo "error: 'xcrun agent skills export' is unavailable (requires Xcode 27+)." >&2
  echo "active developer dir: $(xcode-select -p 2>/dev/null || echo 'unknown')" >&2
  xcodebuild -version 2>/dev/null >&2 || true
  exit 1
fi

XCODE_VER_RAW="$(xcodebuild -version 2>/dev/null || true)"
XCODE_VER="$(printf '%s\n' "$XCODE_VER_RAW" | awk 'NR==1{print $2}')"
XCODE_BUILD="$(printf '%s\n' "$XCODE_VER_RAW" | awk 'NR==2{print $3}')"
XCODE_LABEL="Xcode ${XCODE_VER:-unknown} (${XCODE_BUILD:-unknown})"

resolve_path() {
  local base="$1"
  local rel="$2"
  local full
  case "$rel" in
    /*) full="$rel" ;;
    *)  full="$base/$rel" ;;
  esac
  # Normalize without requiring the leaf directory to exist yet.
  local parent leaf
  parent="$(dirname "$full")"
  leaf="$(basename "$full")"
  if [ -d "$full" ]; then
    (cd "$full" && pwd)
  elif [ -d "$parent" ]; then
    printf '%s/%s\n' "$(cd "$parent" && pwd)" "$leaf"
  else
    printf '%s\n' "$full"
  fi
}

if [ -n "$TARGET_DIR_ARG" ]; then
  TARGET_DIR="$(resolve_path "$PROJECT_DIR" "$TARGET_DIR_ARG")"
elif [ -f "$PROJECT_DIR/.agents/skills/$MANIFEST_NAME" ]; then
  TARGET_DIR="$PROJECT_DIR/.agents/skills"
elif [ -f "$PROJECT_DIR/.claude/skills/$MANIFEST_NAME" ]; then
  TARGET_DIR="$PROJECT_DIR/.claude/skills"
elif [ -d "$PROJECT_DIR/.agents/skills" ]; then
  TARGET_DIR="$PROJECT_DIR/.agents/skills"
elif [ -d "$PROJECT_DIR/.claude/skills" ]; then
  TARGET_DIR="$PROJECT_DIR/.claude/skills"
else
  TARGET_DIR="$PROJECT_DIR/.agents/skills"
fi

MANIFEST_PATH="$TARGET_DIR/$MANIFEST_NAME"

in_list() {
  local needle="$1"
  shift
  local item
  for item in "$@"; do
    if [ "$item" = "$needle" ]; then
      return 0
    fi
  done
  return 1
}

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

xcrun agent skills export --output-dir "$TMP_DIR" >/dev/null

AVAILABLE_SKILLS=()
while IFS= read -r name; do
  [ -n "$name" ] && AVAILABLE_SKILLS+=("$name")
done < <(
  find "$TMP_DIR" -mindepth 1 -maxdepth 1 -type d -exec test -f "{}/SKILL.md" \; -print \
    | sed 's|.*/||' \
    | LC_ALL=C sort
)

if [ "${#AVAILABLE_SKILLS[@]}" -eq 0 ]; then
  echo "error: xcrun agent skills export produced no skills" >&2
  exit 1
fi

HAS_MANIFEST=0
PREV_MANIFEST=()
if [ -f "$MANIFEST_PATH" ]; then
  HAS_MANIFEST=1
  while IFS= read -r line; do
    case "$line" in
      ""|\#*) continue ;;
      *) PREV_MANIFEST+=("$line") ;;
    esac
  done < "$MANIFEST_PATH"
fi

SELECTED_SKILLS=()
if [ "${#FILTER_SKILLS[@]}" -gt 0 ]; then
  for req in "${FILTER_SKILLS[@]}"; do
    if ! in_list "$req" "${AVAILABLE_SKILLS[@]}"; then
      echo "error: skill '$req' is not in $XCODE_LABEL export" >&2
      echo "available: ${AVAILABLE_SKILLS[*]}" >&2
      exit 2
    fi
  done
  while IFS= read -r name; do
    [ -n "$name" ] && SELECTED_SKILLS+=("$name")
  done < <(printf '%s\n' "${FILTER_SKILLS[@]}" | LC_ALL=C sort -u)
elif [ "$EXISTING_ONLY" -eq 1 ]; then
  for s in "${AVAILABLE_SKILLS[@]}"; do
    if [ -d "$TARGET_DIR/$s" ]; then
      SELECTED_SKILLS+=("$s")
    fi
  done
  if [ "${#SELECTED_SKILLS[@]}" -eq 0 ]; then
    echo "error: no existing Xcode skills found in $TARGET_DIR (omit --existing-only for initial export)" >&2
    exit 1
  fi
else
  SELECTED_SKILLS=("${AVAILABLE_SKILLS[@]}")
fi

ADDED=()
UPDATED=()
UNCHANGED=()
for s in "${SELECTED_SKILLS[@]}"; do
  if [ ! -d "$TARGET_DIR/$s" ]; then
    ADDED+=("$s")
  elif diff -qr "$TMP_DIR/$s" "$TARGET_DIR/$s" >/dev/null 2>&1; then
    UNCHANGED+=("$s")
  else
    UPDATED+=("$s")
  fi
done

REMOVED=()
if [ "$HAS_MANIFEST" -eq 1 ] && [ "${#FILTER_SKILLS[@]}" -eq 0 ]; then
  for old in "${PREV_MANIFEST[@]}"; do
    if ! in_list "$old" "${AVAILABLE_SKILLS[@]}"; then
      if [ -d "$TARGET_DIR/$old" ] || [ -L "$TARGET_DIR/$old" ]; then
        REMOVED+=("$old")
      fi
    fi
  done
fi

PRESERVED=()
UNTRACKED=()
if [ -d "$TARGET_DIR" ]; then
  while IFS= read -r existing; do
    [ -n "$existing" ] || continue
    if [ "$HAS_MANIFEST" -eq 1 ]; then
      if ! in_list "$existing" "${PREV_MANIFEST[@]+"${PREV_MANIFEST[@]}"}" \
        && ! in_list "$existing" "${SELECTED_SKILLS[@]}"; then
        PRESERVED+=("$existing")
      fi
    else
      if ! in_list "$existing" "${AVAILABLE_SKILLS[@]}"; then
        UNTRACKED+=("$existing")
      fi
    fi
  done < <(
    find "$TARGET_DIR" -mindepth 1 -maxdepth 1 \( -type d -o -type l \) ! -name '.*' -print \
      | sed 's|.*/||' \
      | LC_ALL=C sort
  )
fi

# Detect whether .claude/skills already symlinks into .agents/skills.
CLAUDE_SKILLS_DIR="$PROJECT_DIR/.claude/skills"
SYNC_CLAUDE_LINKS=0
if [ "$TARGET_DIR" = "$PROJECT_DIR/.agents/skills" ] && [ -d "$CLAUDE_SKILLS_DIR" ]; then
  while IFS= read -r link; do
    [ -n "$link" ] || continue
    dest="$(readlink "$link" || true)"
    case "$dest" in
      ../../.agents/skills/*|"$TARGET_DIR"/*)
        SYNC_CLAUDE_LINKS=1
        break
        ;;
    esac
  done < <(find "$CLAUDE_SKILLS_DIR" -mindepth 1 -maxdepth 1 -type l -print)
fi

# Compute next manifest entries.
NEXT_MANIFEST=()
if [ "${#FILTER_SKILLS[@]}" -gt 0 ]; then
  COMBINED=()
  for old in "${PREV_MANIFEST[@]+"${PREV_MANIFEST[@]}"}"; do
    if [ -d "$TARGET_DIR/$old" ]; then
      COMBINED+=("$old")
    fi
  done
  for s in "${SELECTED_SKILLS[@]}"; do
    COMBINED+=("$s")
  done
  while IFS= read -r name; do
    [ -n "$name" ] && NEXT_MANIFEST+=("$name")
  done < <(printf '%s\n' "${COMBINED[@]}" | LC_ALL=C sort -u)
else
  NEXT_MANIFEST=("${SELECTED_SKILLS[@]}")
fi

if [ "$DRY_RUN" -eq 0 ]; then
  mkdir -p "$TARGET_DIR"

  for s in "${ADDED[@]+"${ADDED[@]}"}" "${UPDATED[@]+"${UPDATED[@]}"}"; do
    [ -n "$s" ] || continue
    rm -rf "$TARGET_DIR/$s"
    cp -R "$TMP_DIR/$s" "$TARGET_DIR/$s"
  done

  for old in "${REMOVED[@]+"${REMOVED[@]}"}"; do
    [ -n "$old" ] || continue
    rm -rf "$TARGET_DIR/$old"
    if [ "$SYNC_CLAUDE_LINKS" -eq 1 ] && [ -L "$CLAUDE_SKILLS_DIR/$old" ]; then
      dest="$(readlink "$CLAUDE_SKILLS_DIR/$old" || true)"
      case "$dest" in
        ../../.agents/skills/"$old"|"$TARGET_DIR/$old")
          rm -f "$CLAUDE_SKILLS_DIR/$old"
          ;;
      esac
    fi
  done

  if [ "$SYNC_CLAUDE_LINKS" -eq 1 ]; then
    for s in "${SELECTED_SKILLS[@]}"; do
      if [ ! -e "$CLAUDE_SKILLS_DIR/$s" ] && [ ! -L "$CLAUDE_SKILLS_DIR/$s" ]; then
        ln -s "../../.agents/skills/$s" "$CLAUDE_SKILLS_DIR/$s"
      fi
    done
  fi

  {
    echo "# Managed by update-xcode-skills"
    echo "# $XCODE_LABEL"
    printf '%s\n' "${NEXT_MANIFEST[@]}"
  } > "$MANIFEST_PATH"

  for s in "${NEXT_MANIFEST[@]}"; do
    if [ ! -f "$TARGET_DIR/$s/SKILL.md" ]; then
      echo "error: verification failed, missing $TARGET_DIR/$s/SKILL.md" >&2
      exit 1
    fi
  done
fi

print_section() {
  local label="$1"
  shift
  local count="$#"
  echo "$label ($count):"
  if [ "$count" -eq 0 ]; then
    echo "  (none)"
  else
    local item
    for item in "$@"; do
      echo "  - $item"
    done
  fi
}

echo "Xcode: $XCODE_LABEL"
echo "Target: $TARGET_DIR"
if [ "$DRY_RUN" -eq 1 ]; then
  echo "Mode: dry-run (no files modified)"
else
  echo "Mode: applied"
fi
if [ "$SYNC_CLAUDE_LINKS" -eq 1 ]; then
  echo "Claude symlinks: synced ($CLAUDE_SKILLS_DIR)"
fi

print_section "Added" "${ADDED[@]+"${ADDED[@]}"}"
print_section "Updated" "${UPDATED[@]+"${UPDATED[@]}"}"
print_section "Unchanged" "${UNCHANGED[@]+"${UNCHANGED[@]}"}"
print_section "Removed" "${REMOVED[@]+"${REMOVED[@]}"}"
if [ "${#PRESERVED[@]}" -gt 0 ]; then
  print_section "Preserved (non-Xcode)" "${PRESERVED[@]}"
fi
if [ "${#UNTRACKED[@]}" -gt 0 ]; then
  print_section "Untracked (review before deleting)" "${UNTRACKED[@]}"
fi
