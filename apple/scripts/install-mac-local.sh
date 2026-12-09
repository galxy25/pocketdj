#!/usr/bin/env bash
#
# install-mac-local.sh — build PocketDJ (Release, Apple Development / "debugging" export) on THIS Mac,
# verify it, and install it to a destination (default /Applications). Self-deploy for a Mac that is
# not shipping through TestFlight. Sibling of testflight-macos.sh (which uploads; this never does).
#
# WHY THE DEVELOPMENT EXPORT, AND WHAT IT COSTS
#   - `debugging` (Xcode 27's name for development) embeds a development provisioning profile, which
#     carries MusicKit and the app groups on this Mac. CloudKit is forced to Production below, so the
#     installed app shares Levi's real synced data (a Development CloudKit would split it in two).
#   - macOS ties the Apple Music permission to the app's code requirement. Moving from Apple
#     Distribution signing (TestFlight) to Apple Development signing changes that requirement, so
#     Apple Music may need ONE more Allow click at the Mac after a self-deploy. This script says so.
#
# CONFIG
#   ~/.config/pocketdj/asc.env   ASC_KEY_ID, ASC_ISSUER_ID (sourced; never echoed)
#   ~/.appstoreconnect/private_keys/AuthKey_${ASC_KEY_ID}.p8 (or ASC_KEY_PATH)
#   PDJ_BUILD_RUNNER             default: ~/forges/levi/fin/scripts/dev/one-at-a-time.sh
#   PDJ_BUILD_DIR                default: apple/build-local (tests point it at a temp dir)
#   PDJ_PROFILE_DECODER          test seam: executable that prints a profile as plist (default: security cms -D)
#   PDJ_SKIP_CLI_RUN_CHECK=1     test seam: skip running Helpers/pocketdj (ad-hoc fixtures cannot run sandboxed)
#
# USAGE
#   apple/scripts/install-mac-local.sh --print-plan                         # print the steps, run nothing
#   apple/scripts/install-mac-local.sh --dry-run                            # archive, export, verify; no install
#   apple/scripts/install-mac-local.sh --yes                                # install into /Applications
#   apple/scripts/install-mac-local.sh --dest "$(mktemp -d)"               # install into a temp dir (no CLI link)
#   apple/scripts/install-mac-local.sh --enable-cli --yes                   # ... and turn the CLI on
#
# FLAGS
#   --dest DIR        install destination directory (default /Applications; that needs --yes)
#   --link-dir DIR    where the `pocketdj` link goes (default ~/.local/bin)
#   --link            (re)link the CLI even when --dest is not /Applications (default: only /Applications links)
#   --no-link         never link the CLI
#   --enable-cli      after install, run the consent flag (--pocketdj-enable-cli) and show `pocketdj setup`.
#                     Only for /Applications: enabling a temporary copy would enable the real app's container.
#   --dry-run         stop after verification (nothing installed, nothing linked)
#   --print-plan      print the steps for these flags and exit 0 (no build, no network, no writes)
#   --archive PATH    reuse an existing .xcarchive (skips the archive step; export is redone)
#   --keep-build      keep the build directory (default: delete it at the end)
#   --yes             acknowledge that the destination may be /Applications
#
# SAFETY ON INSTALL
#   The new copy is staged inside DEST and verified BEFORE anything is moved. The previous app is then
#   moved to ~/Applications/PocketDJ-backup-<ts>.app and the staged copy is renamed into place. If the
#   final rename fails, the previous app is moved back (a rollback runs on any failure after the swap
#   begins).
#
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
APPLE_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
TEAM_ID="EC27UF79GL"
SCHEME="PocketDJ"
APP_NAME="PocketDJ.app"
CLI_IDENTIFIER="com.levi.pocketdj.cli"
CLI_GROUP="EC27UF79GL.com.levi.pocketdj.cli"
APP_GROUP="group.com.levi.pocketdj"
BUILD_RUNNER="${PDJ_BUILD_RUNNER:-$HOME/forges/levi/fin/scripts/dev/one-at-a-time.sh}"
BUILD_DIR="${PDJ_BUILD_DIR:-$APPLE_DIR/build-local}"
HEARTBEAT_FILE="$HOME/.africanintellect/build-waiting"

DEST="/Applications"
LINK_DIR="$HOME/.local/bin"
DO_LINK=1
LINK_FORCE=0
ENABLE_CLI=0
DRY_RUN=0
PRINT_PLAN=0
ARCHIVE_IN=""
KEEP_BUILD=0
YES=0

die() { echo "error: $*" >&2; exit 2; }

while [ $# -gt 0 ]; do
  case "$1" in
    --dest) [ $# -ge 2 ] || die "--dest needs a directory"; DEST="$2"; shift 2 ;;
    --link-dir) [ $# -ge 2 ] || die "--link-dir needs a directory"; LINK_DIR="$2"; shift 2 ;;
    --link) LINK_FORCE=1; shift ;;
    --no-link) DO_LINK=0; shift ;;
    --enable-cli) ENABLE_CLI=1; shift ;;
    --dry-run) DRY_RUN=1; shift ;;
    --print-plan) PRINT_PLAN=1; shift ;;
    --archive) [ $# -ge 2 ] || die "--archive needs a path"; ARCHIVE_IN="$2"; shift 2 ;;
    --keep-build) KEEP_BUILD=1; shift ;;
    --yes) YES=1; shift ;;
    -h|--help) sed -n '2,46p' "$0"; exit 0 ;;
    *) die "unknown option: $1" ;;
  esac
done

# Normalise: no trailing slash, absolute paths for anything we print or link.
DEST="${DEST%/}"
LINK_DIR="${LINK_DIR%/}"
case "$DEST" in /*) ;; *) DEST="$PWD/$DEST" ;; esac
TARGET_APP="$DEST/$APP_NAME"
TIMESTAMP="$(date +%Y%m%d-%H%M%S)"
BACKUP_APP="$HOME/Applications/PocketDJ-backup-$TIMESTAMP.app"
IS_APPLICATIONS=0
[ "$DEST" = "/Applications" ] && IS_APPLICATIONS=1

# The CLI link follows the app only for the real install. A temporary destination never replaces the
# user's link (it would point into a user-writable copy that disappears with its directory) unless
# --link says so explicitly.
LINK_SKIP_REASON=""
if [ "$DO_LINK" -eq 1 ] && [ "$IS_APPLICATIONS" -eq 0 ] && [ "$LINK_FORCE" -eq 0 ]; then
  DO_LINK=0
  LINK_SKIP_REASON="temporary destination $DEST; pass --link to force"
fi
if [ "$DO_LINK" -eq 0 ] && [ -z "$LINK_SKIP_REASON" ]; then
  LINK_SKIP_REASON="--no-link"
fi

# A temporary destination must never be registered with LaunchServices: AgentLauncher's bundle-id
# fallback could pick the copy up instead of the installed app.
LSREGISTER_STEP="lsregister -f <dest>/PocketDJ.app (LaunchServices registration)"
if [ "$IS_APPLICATIONS" -eq 0 ]; then
  LSREGISTER_STEP="lsregister: skipped (temporary destination $DEST must never be registered)"
fi

if [ "$IS_APPLICATIONS" -eq 1 ] && [ "$YES" -eq 0 ] && [ "$DRY_RUN" -eq 0 ]; then
  if [ "$PRINT_PLAN" -eq 1 ]; then
    echo "refused: installing into /Applications needs --yes" >&2
    exit 2
  fi
  die "installing into /Applications needs --yes (use --dry-run or --dest DIR to test first)"
fi
if [ "$ENABLE_CLI" -eq 1 ] && [ "$IS_APPLICATIONS" -eq 0 ] && [ "$DRY_RUN" -eq 0 ]; then
  die "--enable-cli only applies to /Applications: enabling a temporary copy would enable the real app's container"
fi

print_plan() {
  cat <<PLAN
PocketDJ self-deploy plan (Mac, Release, debugging export)
  1. load ~/.config/pocketdj/asc.env (values never printed); unlock pocketdj-ci keychain
  2. heartbeat: touch $HEARTBEAT_FILE every 15 s until exit
  3. xcodegen generate; every xcodebuild runs through: $BUILD_RUNNER (retry on exit 75)
  4. archive: Release, generic/platform=macOS, -allowProvisioningUpdates -allowProvisioningDeviceRegistration
       -archivePath $BUILD_DIR/PocketDJ-local.xcarchive  CURRENT_PROJECT_VERSION=<unix time>
  5. export: method=debugging, destination=export, signingStyle=automatic, teamID=$TEAM_ID,
       iCloudContainerEnvironment=Production  -> $BUILD_DIR/export/$APP_NAME
  6. verify: codesign --verify --deep --strict; entitlements (app-sandbox, both app groups,
       icloud-container-environment=Production); embedded.provisionprofile (team $TEAM_ID, this Mac's
       Provisioning UDID in ProvisionedDevices or ProvisionsAllDevices); Helpers/pocketdj identifier
       $CLI_IDENTIFIER with exactly sandbox + group $CLI_GROUP; Helpers/pocketdj version --json runs
  7. stop here with --dry-run
  8. refuse if a PocketDJ process runs from $TARGET_APP
     stage a verified copy in $DEST (a failed copy leaves the installed app untouched)
     move existing app -> $BACKUP_APP (if present); rename the staged copy into $TARGET_APP
       (rollback moves the backup back if the swap fails)
     $LSREGISTER_STEP
  9. link: $LINK_DIR/pocketdj -> $TARGET_APP/Contents/Helpers/pocketdj $([ "$DO_LINK" -eq 1 ] && echo "(refuses a foreign file, checked before install)" || echo "(skipped: $LINK_SKIP_REASON)")
 10. $([ "$ENABLE_CLI" -eq 1 ] && echo "enable CLI: $TARGET_APP/Contents/MacOS/PocketDJ --pocketdj-enable-cli, then pocketdj setup" || echo "enable CLI: skipped (pass --enable-cli)")
     WARNING: Apple Music may ask once more (Distribution -> Development changes the code requirement).
 11. delete $BUILD_DIR $([ "$KEEP_BUILD" -eq 1 ] && echo "(kept: --keep-build)")
PLAN
}

if [ "$PRINT_PLAN" -eq 1 ]; then
  print_plan
  exit 0
fi

# ---------------------------------------------------------------------------------------------
# From here on something runs. Preflight.
# ---------------------------------------------------------------------------------------------
if [ -f "$HOME/.config/pocketdj/asc.env" ] && [ -z "${ASC_KEY_ID:-}" ]; then
  # shellcheck disable=SC1091
  . "$HOME/.config/pocketdj/asc.env"
fi
if [ -f "$HOME/.config/pocketdj/ci-keychain-pass" ]; then
  security unlock-keychain -p "$(cat "$HOME/.config/pocketdj/ci-keychain-pass")" pocketdj-ci.keychain-db 2>/dev/null || true
fi
: "${ASC_KEY_ID:?set ASC_KEY_ID in ~/.config/pocketdj/asc.env}"
: "${ASC_ISSUER_ID:?set ASC_ISSUER_ID in ~/.config/pocketdj/asc.env}"
ASC_KEY_PATH="${ASC_KEY_PATH:-$HOME/.appstoreconnect/private_keys/AuthKey_${ASC_KEY_ID}.p8}"
[ -f "$ASC_KEY_PATH" ] || die "ASC key not found at $ASC_KEY_PATH"
[ -x "$BUILD_RUNNER" ] || [ -n "${PDJ_BUILD_RUNNER:-}" ] || die "build runner not found: $BUILD_RUNNER"
xcodebuild -version >/dev/null 2>&1 || die "xcodebuild is not pointing at Xcode"

# Refuse a foreign CLI link BEFORE anything is installed, so a refusal leaves the Mac untouched.
LINK="$LINK_DIR/pocketdj"
if [ "$DO_LINK" -eq 1 ] && { [ -e "$LINK" ] || [ -L "$LINK" ]; }; then
  case "$(readlink "$LINK" 2>/dev/null || true)" in
    */Contents/Helpers/pocketdj) ;;
    *) die "refusing: $LINK exists and is not a PocketDJ link (nothing was built or installed)" ;;
  esac
fi

# Heartbeat for the shared iMac build queue; killed on every exit path.
mkdir -p "$HOME/.africanintellect"
( while :; do touch "$HEARTBEAT_FILE"; sleep 15; done ) &
HEARTBEAT_PID=$!
STAGED=""
SWAP_PENDING=0
cleanup() {
  local rc=$?
  if [ "$rc" -ne 0 ] && [ "$SWAP_PENDING" -eq 1 ] && [ ! -e "$TARGET_APP" ] && [ -e "$BACKUP_APP" ]; then
    if mv "$BACKUP_APP" "$TARGET_APP"; then
      echo "rolled back: previous app restored at $TARGET_APP" >&2
    else
      echo "ROLLBACK FAILED: previous app is at $BACKUP_APP" >&2
    fi
  fi
  [ -n "$STAGED" ] && rm -rf "$STAGED"
  # Stop the heartbeat loop AND its pending `sleep` (killing only the loop leaves the sleep to run out).
  pkill -P "$HEARTBEAT_PID" 2>/dev/null || true
  kill "$HEARTBEAT_PID" 2>/dev/null || true
  if [ "$KEEP_BUILD" -eq 0 ]; then
    rm -rf "$BUILD_DIR"
  fi
}
trap cleanup EXIT

# Every xcodebuild goes through the runner; exit 75 means "busy, try again".
run_xcodebuild() {
  local rc=75
  while [ "$rc" -eq 75 ]; do
    set +e
    "$BUILD_RUNNER" xcodebuild "$@"
    rc=$?
    set -e
    [ "$rc" -eq 75 ] && { echo "build runner busy (75); retrying in 30 s" >&2; sleep 30; }
  done
  return "$rc"
}

cd "$APPLE_DIR"
mkdir -p "$BUILD_DIR"
EXPORT_DIR="$BUILD_DIR/export"
ARCHIVE="$BUILD_DIR/PocketDJ-local.xcarchive"

if [ -n "$ARCHIVE_IN" ]; then
  ARCHIVE="$ARCHIVE_IN"
  [ -d "$ARCHIVE" ] || die "archive not found: $ARCHIVE"
  echo "==> reusing archive $ARCHIVE"
else
  echo "==> xcodegen generate"
  xcodegen generate >/dev/null
  echo "==> archive (Release, build $(date +%s))"
  rm -rf "$ARCHIVE"
  run_xcodebuild -project PocketDJ.xcodeproj -scheme "$SCHEME" \
    -configuration Release -destination 'generic/platform=macOS' \
    -archivePath "$ARCHIVE" -derivedDataPath "$BUILD_DIR/DerivedData" \
    CURRENT_PROJECT_VERSION="$(date +%s)" \
    -authenticationKeyPath "$ASC_KEY_PATH" -authenticationKeyID "$ASC_KEY_ID" \
    -authenticationKeyIssuerID "$ASC_ISSUER_ID" \
    -allowProvisioningUpdates -allowProvisioningDeviceRegistration \
    archive
fi

echo "==> export (method debugging, CloudKit Production)"
EXPORT_PLIST="$BUILD_DIR/ExportOptions.plist"
cat > "$EXPORT_PLIST" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>method</key><string>debugging</string>
  <key>destination</key><string>export</string>
  <key>signingStyle</key><string>automatic</string>
  <key>teamID</key><string>$TEAM_ID</string>
  <key>iCloudContainerEnvironment</key><string>Production</string>
</dict>
</plist>
PLIST
rm -rf "$EXPORT_DIR"
run_xcodebuild -exportArchive -archivePath "$ARCHIVE" -exportPath "$EXPORT_DIR" \
  -exportOptionsPlist "$EXPORT_PLIST" \
  -authenticationKeyPath "$ASC_KEY_PATH" -authenticationKeyID "$ASC_KEY_ID" \
  -authenticationKeyIssuerID "$ASC_ISSUER_ID" -allowProvisioningUpdates

BUILT_APP="$EXPORT_DIR/$APP_NAME"
[ -d "$BUILT_APP" ] || die "export produced no $APP_NAME"

# ---------------------------------------------------------------------------------------------
# Verify. Every check fails the script on a miss. (Shell variables are upper-case and never named
# after bash specials such as GROUPS, which silently ignores assignment.)
# ---------------------------------------------------------------------------------------------
echo "==> verify"
fail_verify() { echo "verify FAILED: $*" >&2; exit 3; }

codesign --verify --deep --strict "$BUILT_APP" || fail_verify "codesign --verify --deep --strict"

APP_ENT="$(mktemp -t pdj-app-ent).plist"
codesign -d --entitlements - --xml "$BUILT_APP" > "$APP_ENT" 2>/dev/null || fail_verify "no app entitlements"
[ "$(/usr/libexec/PlistBuddy -c 'Print :com.apple.security.app-sandbox' "$APP_ENT" 2>/dev/null)" = "true" ] \
  || fail_verify "app is not sandboxed"
APP_GROUPS_OUT="$(/usr/libexec/PlistBuddy -c 'Print :com.apple.security.application-groups' "$APP_ENT" 2>/dev/null || true)"
printf '%s\n' "$APP_GROUPS_OUT" | grep -qF "$CLI_GROUP" || fail_verify "app lacks the CLI app group $CLI_GROUP"
printf '%s\n' "$APP_GROUPS_OUT" | grep -qF "$APP_GROUP" || fail_verify "app lacks the $APP_GROUP app group"
ENV_VALUE="$(/usr/libexec/PlistBuddy -c 'Print :com.apple.developer.icloud-container-environment' "$APP_ENT" 2>/dev/null || true)"
[ "$ENV_VALUE" = "Production" ] || fail_verify "CloudKit container environment is '${ENV_VALUE:-unset}', must be Production"

PROFILE="$BUILT_APP/Contents/embedded.provisionprofile"
[ -f "$PROFILE" ] || fail_verify "no embedded.provisionprofile (a development build needs one)"
PROFILE_PLIST="$(mktemp -t pdj-profile).plist"
decode_profile() {   # the profile's content is read here; macOS authenticates the signature at launch
  if [ -n "${PDJ_PROFILE_DECODER:-}" ]; then "$PDJ_PROFILE_DECODER" "$1"; else security cms -D -i "$1"; fi
}
decode_profile "$PROFILE" > "$PROFILE_PLIST" || fail_verify "cannot decode the provisioning profile"
PROFILE_TEAM="$(/usr/libexec/PlistBuddy -c 'Print :TeamIdentifier:0' "$PROFILE_PLIST" 2>/dev/null || true)"
[ "$PROFILE_TEAM" = "$TEAM_ID" ] || fail_verify "profile team is '$PROFILE_TEAM', expected $TEAM_ID"
if /usr/libexec/PlistBuddy -c 'Print :ProvisionsAllDevices' "$PROFILE_PLIST" 2>/dev/null | grep -q true; then
  echo "    profile provisions all devices"
else
  MAC_UDID="$(system_profiler SPHardwareDataType 2>/dev/null | awk -F': ' '/Provisioning UDID/ {print $2}' | tr -d ' ')"
  [ -n "$MAC_UDID" ] || fail_verify "this Mac's Provisioning UDID is unknown (system_profiler)"
  /usr/libexec/PlistBuddy -c 'Print :ProvisionedDevices' "$PROFILE_PLIST" 2>/dev/null | grep -qF "$MAC_UDID" \
    || fail_verify "this Mac ($MAC_UDID) is not in the profile's ProvisionedDevices (allowProvisioningDeviceRegistration should have added it)"
fi

CLI_TOOL="$BUILT_APP/Contents/Helpers/pocketdj"
[ -x "$CLI_TOOL" ] || fail_verify "no embedded Helpers/pocketdj"
CLI_INFO="$(codesign -d -vvv "$CLI_TOOL" 2>&1)"
printf '%s\n' "$CLI_INFO" | grep -qF "Identifier=$CLI_IDENTIFIER" || fail_verify "CLI identifier is not $CLI_IDENTIFIER"
CLI_ENT="$(mktemp -t pdj-cli-ent).plist"
codesign -d --entitlements - --xml "$CLI_TOOL" > "$CLI_ENT" 2>/dev/null || fail_verify "no CLI entitlements"
CLI_KEYS="$(/usr/libexec/PlistBuddy -c 'Print' "$CLI_ENT" 2>/dev/null | grep -E '^[[:space:]]+[a-z].*=' | sed -E 's/^[[:space:]]+//; s/ =.*//' | sort | tr '\n' ' ')"
[ "$CLI_KEYS" = "com.apple.security.app-sandbox com.apple.security.application-groups " ] \
  || fail_verify "CLI entitlements must be exactly sandbox + the CLI group (found: $CLI_KEYS)"
if [ "${PDJ_SKIP_CLI_RUN_CHECK:-0}" != "1" ]; then   # test seam: ad-hoc fixtures cannot run sandboxed
  "$CLI_TOOL" version --json >/dev/null || fail_verify "Helpers/pocketdj version --json does not run"
fi
echo "    verified: signature, sandbox, app groups, CloudKit Production, profile for team $TEAM_ID, CLI identity"
rm -f "$APP_ENT" "$PROFILE_PLIST" "$CLI_ENT"

if [ "$DRY_RUN" -eq 1 ]; then
  echo "==> dry run: built and verified $BUILT_APP; nothing installed"
  exit 0
fi

# ---------------------------------------------------------------------------------------------
# Install: stage, swap, link.
# ---------------------------------------------------------------------------------------------
echo "==> install into $DEST"
if pgrep -f "$TARGET_APP/Contents/MacOS/PocketDJ" >/dev/null 2>&1; then
  die "PocketDJ is running from $TARGET_APP; quit it first (pocketdj app quit --force, or Quit in the menu)"
fi
mkdir -p "$DEST"
STAGED="$DEST/.PocketDJ.app.staging-$TIMESTAMP"
rm -rf "$STAGED"
ditto "$BUILT_APP" "$STAGED"
codesign --verify --deep --strict "$STAGED" || die "staged copy failed signature verification; installed app untouched"

mkdir -p "$HOME/Applications"
if [ -e "$TARGET_APP" ]; then
  SWAP_PENDING=1
  mv "$TARGET_APP" "$BACKUP_APP"
  echo "    previous app kept at $BACKUP_APP"
fi
mv "$STAGED" "$TARGET_APP"
STAGED=""
SWAP_PENDING=0

if [ "$IS_APPLICATIONS" -eq 1 ]; then
  LSREG="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
  [ -x "$LSREG" ] && "$LSREG" -f "$TARGET_APP" >/dev/null 2>&1 || true
fi

if [ "$DO_LINK" -eq 1 ]; then
  echo "==> link $LINK"
  mkdir -p "$LINK_DIR"
  ln -sfn "$TARGET_APP/Contents/Helpers/pocketdj" "$LINK"
else
  echo "==> link skipped ($LINK_SKIP_REASON)"
fi

if [ "$ENABLE_CLI" -eq 1 ]; then
  echo "==> enable command-line control (consent flag, no UI)"
  "$TARGET_APP/Contents/MacOS/PocketDJ" --pocketdj-enable-cli || die "enabling was refused (see the JSON above)"
  echo "==> pocketdj status"
  "$TARGET_APP/Contents/Helpers/pocketdj" status --json 2>/dev/null | head -c 4000 || true
  echo
  echo "==> pocketdj setup (what is still pending)"
  "$TARGET_APP/Contents/Helpers/pocketdj" setup 2>/dev/null || true
fi

echo "WARNING: this build is signed with Apple Development, not Apple Distribution. macOS keys the Apple"
echo "         Music permission to the code signature, so Apple Music may ask once more. Someone at the"
echo "         Mac must click Allow (pocketdj app authorize-music raises the prompt from a console session)."
echo "==> done: $TARGET_APP"
