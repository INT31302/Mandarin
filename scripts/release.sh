#!/usr/bin/env bash
set -euo pipefail

# Mandarin release automation script
# Builds Release .app, creates compressed .dmg + .sha256, updates CHANGELOG.md,
# and optionally tags, pushes, and publishes a GitHub Release.

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
APP_NAME="Mandarin"
PROJECT_NAME="Mandarin.xcodeproj"
SCHEME_NAME="Mandarin"
DEFAULT_GH_USER="INT31302"

usage() {
  cat <<'EOF'
Usage: ./scripts/release.sh <version> [options]

Arguments:
  <version>             Semantic version (e.g. 1.0.0 or v1.0.0)

Options:
  --publish             Create/push git tag and publish GitHub Release with DMG
  --notes-only          Skip Xcode build and DMG creation (changelog/release notes only)
  --draft               Publish GitHub Release as draft (requires --publish)
  --skip-changelog      Do not modify CHANGELOG.md automatically
  --gh-user <user>      GitHub CLI user for GH_TOKEN lookup (default: INT31302)
  -h, --help            Show this help message
EOF
}

fail() {
  printf '[release] error: %s\n' "$1" >&2
  exit 1
}

log() {
  printf '[release] %s\n' "$1"
}

RAW_VERSION=""
PUBLISH=0
NOTES_ONLY=0
DRAFT=0
SKIP_CHANGELOG=0
GH_USER="$DEFAULT_GH_USER"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --publish) PUBLISH=1; shift ;;
    --notes-only) NOTES_ONLY=1; shift ;;
    --draft) DRAFT=1; shift ;;
    --skip-changelog) SKIP_CHANGELOG=1; shift ;;
    --gh-user)
      [[ $# -ge 2 ]] || fail "--gh-user requires a value"
      GH_USER="$2"
      shift 2
      ;;
    -h|--help) usage; exit 0 ;;
    -*)
      fail "unknown option: $1"
      ;;
    *)
      [[ -z "$RAW_VERSION" ]] || fail "unexpected extra argument: $1"
      RAW_VERSION="$1"
      shift
      ;;
  esac
done

[[ -n "$RAW_VERSION" ]] || { usage; exit 1; }

VERSION="${RAW_VERSION#v}"
[[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+([-.][0-9A-Za-z.]+)?$ ]] \
  || fail "invalid semantic version: $RAW_VERSION (expected e.g. 1.0.0)"
TAG="v${VERSION}"

DIST_DIR="$ROOT/dist"
mkdir -p "$DIST_DIR"

DMG_NAME="${APP_NAME}-${TAG}-macos.dmg"
DMG_PATH="$DIST_DIR/$DMG_NAME"
SHA_PATH="${DMG_PATH}.sha256"
NOTES_PATH="$DIST_DIR/release-notes-${TAG}.md"
STAGE_DIR=""

cleanup() {
  if [[ -n "$STAGE_DIR" && -d "$STAGE_DIR" ]]; then
    rm -rf "$STAGE_DIR"
  fi
}
trap cleanup EXIT

cd "$ROOT"

# 1. Extract or generate CHANGELOG section for this version
log "Preparing changelog & release notes for ${TAG}..."
python3 - "$ROOT" "$VERSION" "$TAG" "$NOTES_PATH" "$SKIP_CHANGELOG" <<'PY'
import datetime
import re
import subprocess
import sys
from pathlib import Path

root = Path(sys.argv[1])
version = sys.argv[2]
tag = sys.argv[3]
notes_path = Path(sys.argv[4])
skip_changelog = sys.argv[5] == "1"
changelog_path = root / "CHANGELOG.md"

def git(*args):
    res = subprocess.run(["git", *args], cwd=root, capture_output=True, text=True)
    return res.stdout.strip() if res.returncode == 0 else ""

def extract_section(text: str, ver: str):
    pattern = re.compile(
        rf"^## \[{re.escape(ver)}\][^\n]*\n(.*?)(?=^## \[|\Z)",
        re.MULTILINE | re.DOTALL,
    )
    m = pattern.search(text)
    return m.group(1).strip() if m else None

def generate_section_from_git():
    tags = [t for t in git("tag", "--sort=-version:refname").splitlines() if t and t != tag]
    prev_tag = tags[0] if tags else ""
    rev_range = f"{prev_tag}..HEAD" if prev_tag else "HEAD"
    raw = git("log", rev_range, "--no-merges", "--pretty=format:%h\t%s")
    groups = {
        "Added": [],
        "Fixed": [],
        "Changed": [],
        "Documentation": [],
        "Maintenance": [],
    }
    for line in raw.splitlines():
        if "\t" not in line:
            continue
        sha, subject = line.split("\t", 1)
        lower = subject.lower()
        entry = f"- {subject} ({sha})"
        if re.match(r"^feat(\([^)]+\))?:", lower):
            groups["Added"].append(entry)
        elif re.match(r"^fix(\([^)]+\))?:", lower):
            groups["Fixed"].append(entry)
        elif re.match(r"^(refactor|perf|style)(\([^)]+\))?:", lower):
            groups["Changed"].append(entry)
        elif re.match(r"^docs(\([^)]+\))?:", lower):
            groups["Documentation"].append(entry)
        else:
            groups["Maintenance"].append(entry)

    parts = []
    for heading in ("Added", "Fixed", "Changed", "Documentation", "Maintenance"):
        if groups[heading]:
            parts.append(f"### {heading}\n" + "\n".join(groups[heading]))
    return "\n\n".join(parts) if parts else "### Changed\n- 릴리즈 업데이트"

existing_text = changelog_path.read_text(encoding="utf-8") if changelog_path.exists() else ""
section_body = extract_section(existing_text, version)

if section_body is None:
    section_body = generate_section_from_git()
    today = datetime.date.today().isoformat()
    new_block = f"## [{version}] - {today}\n\n{section_body}\n"
    if not skip_changelog:
        if existing_text:
            unreleased_re = re.compile(r"(^## \[Unreleased\]\s*\n)", re.MULTILINE)
            if unreleased_re.search(existing_text):
                updated = unreleased_re.sub(rf"\1\n{new_block}\n", existing_text, count=1)
            else:
                updated = f"{new_block}\n{existing_text}"
        else:
            updated = (
                "# Changelog\n\n"
                "## [Unreleased]\n\n"
                f"{new_block}"
            )
        changelog_path.write_text(updated, encoding="utf-8")

notes_path.write_text(f"## {tag} 변경사항\n\n{section_body}\n", encoding="utf-8")
PY

# 2. Build Release .app and package .dmg
if [[ "$NOTES_ONLY" -eq 0 ]]; then
  command -v xcodebuild >/dev/null || fail "xcodebuild is required"
  command -v hdiutil >/dev/null || fail "hdiutil is required"
  command -v ditto >/dev/null || fail "ditto is required"

  DERIVED_DATA="$ROOT/Build/ReleaseDerivedData"
  SIGN_ID="${CODE_SIGN_IDENTITY:--}"
  BUILD_ARGS=(
    -project "$ROOT/$PROJECT_NAME"
    -scheme "$SCHEME_NAME"
    -configuration Release
    -destination "platform=macOS"
    -derivedDataPath "$DERIVED_DATA"
    "CODE_SIGN_IDENTITY=${SIGN_ID}"
    CODE_SIGNING_ALLOWED=YES
    CODE_SIGNING_REQUIRED=NO
    "MARKETING_VERSION=${VERSION}"
  )

  log "Building ${APP_NAME}.app (Release, version ${VERSION})..."
  xcodebuild "${BUILD_ARGS[@]}" build >/dev/null

  BUILD_SETTINGS="$(xcodebuild "${BUILD_ARGS[@]}" -showBuildSettings 2>/dev/null)"
  TARGET_BUILD_DIR="$(printf '%s\n' "$BUILD_SETTINGS" | awk -F' = ' '$1 ~ /^[[:space:]]*TARGET_BUILD_DIR$/ { print $2; exit }')"
  WRAPPER_NAME="$(printf '%s\n' "$BUILD_SETTINGS" | awk -F' = ' '$1 ~ /^[[:space:]]*WRAPPER_NAME$/ { print $2; exit }')"
  APP_PATH="${TARGET_BUILD_DIR}/${WRAPPER_NAME}"

  [[ -d "$APP_PATH" ]] || fail "built app bundle not found at: $APP_PATH"
  codesign --verify --deep --strict "$APP_PATH"

  log "Creating ${DMG_NAME}..."
  STAGE_DIR="$(mktemp -d "${TMPDIR:-/tmp}/${APP_NAME}-dmg.XXXXXX")"
  ditto "$APP_PATH" "$STAGE_DIR/${APP_NAME}.app"
  ln -s /Applications "$STAGE_DIR/Applications"

  rm -f "$DMG_PATH" "$SHA_PATH"
  hdiutil create \
    -volname "${APP_NAME} ${VERSION}" \
    -srcfolder "$STAGE_DIR" \
    -ov \
    -format UDZO \
    -imagekey zlib-level=9 \
    "$DMG_PATH" >/dev/null

  hdiutil verify "$DMG_PATH" >/dev/null
  (cd "$DIST_DIR" && shasum -a 256 "$DMG_NAME" > "$(basename "$SHA_PATH")")
  SHA256_VALUE="$(awk '{print $1}' "$SHA_PATH")"

  cat >> "$NOTES_PATH" <<EOF

### 설치 방법 (macOS)
1. \`${DMG_NAME}\` 파일을 다운로드해 마운트한 뒤 \`${APP_NAME}.app\`을 **Applications** 폴더로 드래그합니다.
2. 별도 Apple 공증(Notarization) 없이 로컬 서명된 빌드이므로 첫 실행 시 macOS 보안 경고가 표시되면 **시스템 설정 → 개인정보 보호 및 보안 → 확인 없이 열기**를 선택하거나 터미널에서 아래 명령을 실행하세요.

\`\`\`sh
xattr -cr /Applications/${APP_NAME}.app
\`\`\`

### SHA-256 체크섬
\`\`\`
${SHA256_VALUE}  ${DMG_NAME}
\`\`\`
EOF

  log "Created DMG: $DMG_PATH"
  log "SHA-256: $SHA256_VALUE"
fi

# 3. Publish tag & GitHub Release if requested
if [[ "$PUBLISH" -eq 1 ]]; then
  command -v gh >/dev/null || fail "gh CLI is required for --publish"

  if [[ -z "${GH_TOKEN:-}" ]] && [[ -n "$GH_USER" ]]; then
    if USER_TOKEN="$(gh auth token --user "$GH_USER" 2>/dev/null)"; then
      export GH_TOKEN="$USER_TOKEN"
    fi
  fi

  if ! git rev-parse -q --verify "refs/tags/${TAG}" >/dev/null; then
    log "Creating annotated tag ${TAG}..."
    git tag -a "$TAG" -m "Release ${TAG}"
  else
    log "Tag ${TAG} already exists locally."
  fi

  log "Pushing tag ${TAG} to origin..."
  git push origin "$TAG"

  ASSETS=()
  if [[ "$NOTES_ONLY" -eq 0 ]]; then
    ASSETS+=("$DMG_PATH" "$SHA_PATH")
  fi

  if gh release view "$TAG" >/dev/null 2>&1; then
    log "Updating existing GitHub Release ${TAG}..."
    gh release edit "$TAG" --title "${APP_NAME} ${TAG}" --notes-file "$NOTES_PATH"
    if [[ ${#ASSETS[@]} -gt 0 ]]; then
      gh release upload "$TAG" "${ASSETS[@]}" --clobber
    fi
  else
    log "Creating GitHub Release ${TAG}..."
    CREATE_ARGS=(
      release create "$TAG"
      --title "${APP_NAME} ${TAG}"
      --notes-file "$NOTES_PATH"
    )
    if [[ "$DRAFT" -eq 1 ]]; then
      CREATE_ARGS+=(--draft)
    fi
    if [[ ${#ASSETS[@]} -gt 0 ]]; then
      CREATE_ARGS+=("${ASSETS[@]}")
    fi
    gh "${CREATE_ARGS[@]}"
  fi

  log "Published release ${TAG}!"
else
  log "Dry run complete (no tag/push). Use --publish to publish ${TAG}."
fi
