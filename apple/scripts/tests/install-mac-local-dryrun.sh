#!/usr/bin/env bash
#
# Dry-run test for scripts/install-mac-local.sh. Runs the REAL verify and install code paths against
# a fixture .app (ad-hoc signed, with a CMS-signed provisioning profile for team EC27UF79GL) and a stub
# build runner that records its argv and "exports" the fixture. HOME is pointed at a temp directory,
# so the real ~/Applications, ~/.local/bin, ~/.africanintellect and ~/.config are never touched.
# Nothing is archived, nothing is installed into /Applications, nothing is registered with
# LaunchServices. Exit 0 when every check passes.
#
set -uo pipefail
SCRIPT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/install-mac-local.sh"
W="$(mktemp -d -t pdj-install-test)"
REAL_HOME="$HOME"
export HOME="$W/home"
mkdir -p "$HOME"
trap 'chmod -R u+w "$W" 2>/dev/null; rm -rf "$W"' EXIT
fails=0
ok()   { echo "ok   $1"; }
bad()  { echo "FAIL $1"; fails=$((fails + 1)); }
check() {   # check "description" "haystack" "needle"
  if printf '%s' "$2" | grep -qF -- "$3"; then ok "$1"; else bad "$1 (expected: $3)"; fi
}

# ---- fixtures -----------------------------------------------------------------------------------
printf 'int main(void){return 0;}\n' > "$W/app.c"
cat > "$W/cli.c" <<'C'
#include <stdio.h>
#include <string.h>
int main(int c, char **v) {
  if (c > 2 && !strcmp(v[1], "version")) { printf("{\"ok\":true}\n"); return 0; }
  return 1;
}
C
cc "$W/app.c" -o "$W/app-bin" && cc "$W/cli.c" -o "$W/cli-bin" || { echo "FAIL cannot compile fixtures"; exit 1; }
cat > "$W/profile.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>TeamIdentifier</key><array><string>EC27UF79GL</string></array>
  <key>ProvisionsAllDevices</key><true/>
</dict></plist>
PLIST
openssl req -x509 -newkey rsa:2048 -nodes -keyout "$W/k.pem" -out "$W/c.pem" -days 1 -subj /CN=pdj-test >/dev/null 2>&1
openssl cms -sign -in "$W/profile.plist" -signer "$W/c.pem" -inkey "$W/k.pem" -nodetach -outform DER \
  -out "$W/profile.mobileprovision" >/dev/null 2>&1 || { echo "FAIL cannot sign the test profile"; exit 1; }
printf 'test\n' > "$W/AuthKey.p8"
# The test profile is decoded with openssl (no default keychain exists under the temp HOME).
cat > "$W/decode-profile.sh" <<DECODE
#!/bin/bash
exec openssl cms -verify -noverify -inform DER -in "\$1"
DECODE
chmod +x "$W/decode-profile.sh"

# make_app DIR VARIANT   (VARIANT: ok | nogroup)
make_app() {
  local d="$1" variant="${2:-ok}" groups
  rm -rf "$d"; mkdir -p "$d/Contents/MacOS" "$d/Contents/Helpers"
  cp "$W/app-bin" "$d/Contents/MacOS/PocketDJ"
  cp "$W/cli-bin" "$d/Contents/Helpers/pocketdj"
  cp "$W/profile.mobileprovision" "$d/Contents/embedded.provisionprofile"
  cat > "$d/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>com.levi.pocketdj</string>
  <key>CFBundleExecutable</key><string>PocketDJ</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
</dict></plist>
PLIST
  groups='<string>group.com.levi.pocketdj</string><string>EC27UF79GL.com.levi.pocketdj.cli</string>'
  [ "$variant" = "nogroup" ] && groups='<string>group.com.levi.pocketdj</string>'
  cat > "$W/app.ent" <<ENT
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>com.apple.security.app-sandbox</key><true/>
  <key>com.apple.security.application-groups</key><array>$groups</array>
  <key>com.apple.developer.icloud-container-environment</key><string>Production</string>
</dict></plist>
ENT
  cat > "$W/cli.ent" <<'ENT'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>com.apple.security.app-sandbox</key><true/>
  <key>com.apple.security.application-groups</key><array><string>EC27UF79GL.com.levi.pocketdj.cli</string></array>
</dict></plist>
ENT
  codesign -s - -f --entitlements "$W/cli.ent" -i com.levi.pocketdj.cli "$d/Contents/Helpers/pocketdj" >/dev/null 2>&1
  codesign -s - -f --entitlements "$W/app.ent" -i com.levi.pocketdj "$d" >/dev/null 2>&1
}

# The stub build runner: records argv, and for -exportArchive copies the fixture app to -exportPath.
cat > "$W/runner.sh" <<'RUNNER'
#!/usr/bin/env bash
W_DIR="$(cd "$(dirname "$0")" && pwd)"
echo "$*" >> "$W_DIR/runner.log"
exp=""; plist=""
while [ $# -gt 0 ]; do
  case "$1" in
    -exportPath) exp="$2"; shift ;;
    -exportOptionsPlist) plist="$2"; shift ;;
  esac
  shift
done
if [ -n "$exp" ]; then
  mkdir -p "$exp"
  rm -rf "$exp/PocketDJ.app"
  ditto "$PDJ_TEST_FIXTURE_APP" "$exp/PocketDJ.app"
  cp "$plist" "$W_DIR/ExportOptions.plist"
fi
exit 0
RUNNER
chmod +x "$W/runner.sh"
mkdir -p "$W/fake.xcarchive"

# run FIXTURE [install args...]  -> sets OUT and RC
run() {
  local fixture="$1"; shift
  OUT="$(env PDJ_BUILD_RUNNER="$W/runner.sh" PDJ_BUILD_DIR="$W/build" PDJ_TEST_FIXTURE_APP="$fixture" \
         PDJ_PROFILE_DECODER="$W/decode-profile.sh" PDJ_SKIP_CLI_RUN_CHECK=1 \
         ASC_KEY_ID=TESTKEY ASC_ISSUER_ID=test-issuer ASC_KEY_PATH="$W/AuthKey.p8" \
         bash "$SCRIPT" --archive "$W/fake.xcarchive" "$@" 2>&1)"
  RC=$?
}

# ---- 1. dry run: verify passes, export options are right, nothing installed ----------------------
make_app "$W/good.app" ok
run "$W/good.app" --dry-run
[ "$RC" -eq 0 ] && ok "dry run exits 0 on a correctly signed fixture" || bad "dry run exit $RC: $OUT"
check "verify reports the app group and identity checks" "$OUT" "verified: signature, sandbox, app groups"
check "dry run says nothing was installed" "$OUT" "nothing installed"
check "runner used for the export" "$(cat "$W/runner.log" 2>/dev/null)" "-exportArchive"
check "export runs with -allowProvisioningUpdates" "$(cat "$W/runner.log" 2>/dev/null)" "-allowProvisioningUpdates"
check "export options: debugging method" "$(cat "$W/ExportOptions.plist" 2>/dev/null)" "<string>debugging</string>"
check "export options: CloudKit Production" "$(cat "$W/ExportOptions.plist" 2>/dev/null)" "<string>Production</string>"
check "export options: team id" "$(cat "$W/ExportOptions.plist" 2>/dev/null)" "<string>EC27UF79GL</string>"
[ -e "$W/home/Applications" ] && bad "dry run created ~/Applications" || ok "dry run created no backup directory"
[ -e "$W/build" ] && bad "build directory not removed" || ok "build directory removed at exit"
[ -f "$W/home/.africanintellect/build-waiting" ] && ok "heartbeat file touched" || bad "heartbeat file not touched"

# ---- 2. verify fails closed on a bundle without the CLI app group -------------------------------
make_app "$W/nogroup.app" nogroup
run "$W/nogroup.app" --dry-run
[ "$RC" -eq 3 ] && ok "missing CLI app group exits 3" || bad "missing CLI app group exit $RC (want 3)"
check "missing CLI app group is named" "$OUT" "app lacks the CLI app group"

# ---- 3. install into a temporary destination: backup, no link, no staging leftovers --------------
make_app "$W/good.app" ok
DEST3="$W/dest3"; mkdir -p "$DEST3/PocketDJ.app/Contents"; echo OLD > "$DEST3/PocketDJ.app/Contents/OLD-MARKER"
run "$W/good.app" --dest "$DEST3" --link-dir "$W/bin3"
[ "$RC" -eq 0 ] && ok "install into a temp dest exits 0" || bad "install exit $RC: $OUT"
[ -f "$DEST3/PocketDJ.app/Contents/Helpers/pocketdj" ] && ok "new app installed at the temp dest" || bad "new app missing at temp dest"
[ -e "$DEST3/PocketDJ.app/Contents/OLD-MARKER" ] && bad "old app still in place" || ok "old app replaced"
backup="$(ls -d "$W/home/Applications"/PocketDJ-backup-*.app 2>/dev/null | head -1)"
[ -n "$backup" ] && [ -f "$backup/Contents/OLD-MARKER" ] && ok "previous app kept in ~/Applications backup" || bad "no backup of the previous app"
[ -e "$W/bin3/pocketdj" ] && bad "temp dest re-linked the CLI without --link" || ok "temp dest did not link the CLI"
check "link skip is printed" "$OUT" "link skipped (temporary destination"
ls -A "$DEST3" | grep -q staging && bad "staging directory left behind" || ok "no staging directory left behind"

# ---- 4. --link forces the link for a temporary destination ------------------------------------
DEST4="$W/dest4"
run "$W/good.app" --dest "$DEST4" --link --link-dir "$W/bin4"
[ "$RC" -eq 0 ] && ok "--link install exits 0" || bad "--link install exit $RC: $OUT"
target="$(readlink "$W/bin4/pocketdj" 2>/dev/null)"
[ "$target" = "$DEST4/PocketDJ.app/Contents/Helpers/pocketdj" ] && ok "--link points the CLI at the forced destination" \
  || bad "--link target is '$target'"

# ---- 5. a foreign CLI link is refused BEFORE anything is installed --------------------------------
DEST5="$W/dest5"; mkdir -p "$DEST5/PocketDJ.app/Contents"; echo OLD > "$DEST5/PocketDJ.app/Contents/OLD-MARKER"
mkdir -p "$W/bin5"; echo "someone else's tool" > "$W/bin5/pocketdj"
backups_before="$(ls -d "$W/home/Applications"/PocketDJ-backup-*.app 2>/dev/null | wc -l | tr -d ' ')"
run "$W/good.app" --dest "$DEST5" --link --link-dir "$W/bin5"
[ "$RC" -eq 2 ] && ok "foreign link refused with exit 2" || bad "foreign link exit $RC (want 2)"
check "foreign link refusal is explained" "$OUT" "is not a PocketDJ link"
[ -f "$DEST5/PocketDJ.app/Contents/OLD-MARKER" ] && ok "refusal left the installed app untouched" || bad "refusal changed the installed app"
[ "$(cat "$W/bin5/pocketdj")" = "someone else's tool" ] && ok "refusal left the foreign file untouched" || bad "foreign file changed"
backups_after="$(ls -d "$W/home/Applications"/PocketDJ-backup-*.app 2>/dev/null | wc -l | tr -d ' ')"
[ "$backups_before" = "$backups_after" ] && ok "refusal made no backup" || bad "refusal made a backup"

# ---- 6. a failed staging copy leaves the installed app in place ---------------------------------
DEST6="$W/dest6"; mkdir -p "$DEST6/PocketDJ.app/Contents"; echo OLD > "$DEST6/PocketDJ.app/Contents/OLD-MARKER"
chmod 555 "$DEST6"
run "$W/good.app" --dest "$DEST6" --no-link
chmod 755 "$DEST6"
[ "$RC" -ne 0 ] && ok "unwritable destination fails (exit $RC)" || bad "unwritable destination succeeded"
[ -f "$DEST6/PocketDJ.app/Contents/OLD-MARKER" ] && ok "failed staging left the old app in place" || bad "failed staging disturbed the old app"

# ---- 7. --enable-cli is refused for a temporary destination -------------------------------------
run "$W/good.app" --dest "$W/dest7" --enable-cli
[ "$RC" -eq 2 ] && ok "--enable-cli refused for a temp dest" || bad "--enable-cli temp dest exit $RC (want 2)"
check "--enable-cli refusal explains the container issue" "$OUT" "only applies to /Applications"

echo
if [ "$fails" -eq 0 ]; then echo "install-mac-local dry run: all checks passed"; else echo "install-mac-local dry run: $fails failed"; fi
exit "$fails"
