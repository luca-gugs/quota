#!/bin/bash
# Builds Quota signed with the owner's personal team and installs it to /Applications.
#
# Signing safeguards:
# - The team comes only from the ignored Quota/Configuration/Local.xcconfig (DEVELOPMENT_TEAM).
#   Teams listed in QUOTA_NEVER_SIGN_WITH there are refused.
# - The certificate is chosen by the team ID inside it, never by its display name, and must be
#   the only valid identity for that team. Signing uses its SHA-1 fingerprint.
# - Manual signing only: no automatic provisioning, nothing registered with Apple.
# - The built app and widget must be signed by that team with matching App Group entitlements
#   before anything in /Applications is touched.
set -euo pipefail
cd "$(dirname "$0")/.."

LOCAL=Quota/Configuration/Local.xcconfig
APP_ID=com.luca.Quota
DEST=/Applications/Quota.app
BUILT=build/Signed.noindex/Build/Products/Release/Quota.app
LSREGISTER=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister

fail() { echo "install: $*" >&2; exit 1; }
setting() { [ -f "$LOCAL" ] && sed -nE "s/^[[:space:]]*$1[[:space:]]*=[[:space:]]*([^[:space:]/]*).*/\1/p" "$LOCAL" | tail -1; }

TEAM=$(setting DEVELOPMENT_TEAM)
[[ "$TEAM" =~ ^[A-Z0-9]{10}$ ]] || fail "set DEVELOPMENT_TEAM to your personal team ID in $LOCAL"
for never in $(setting QUOTA_NEVER_SIGN_WITH | tr ',' ' '); do
    [ "$TEAM" != "$never" ] || fail "team $TEAM is listed in QUOTA_NEVER_SIGN_WITH; refusing to sign"
done

# Map every valid code-signing identity to the team inside its certificate.
IDENTITY=$(TEAM="$TEAM" python3 - <<'EOF'
import os, re, subprocess, sys
team = os.environ["TEAM"]
valid = set(re.findall(r"\b([0-9A-F]{40})\b", subprocess.run(
    ["security", "find-identity", "-v", "-p", "codesigning"], capture_output=True, text=True).stdout))
dump = subprocess.run(["security", "find-certificate", "-a", "-Z", "-p"], capture_output=True, text=True).stdout
matches = []
for sha1, pem in re.findall(r"SHA-1 hash: ([0-9A-F]{40}).*?(-----BEGIN CERTIFICATE-----.*?-----END CERTIFICATE-----)", dump, re.S):
    if sha1 not in valid:
        continue
    subject = subprocess.run(["openssl", "x509", "-noout", "-subject", "-nameopt", "multiline"],
                             input=pem, capture_output=True, text=True).stdout
    unit = re.search(r"organizationalUnitName\s*=\s*(\S+)", subject)
    org = re.search(r"organizationName\s*=\s*(.+)", subject)
    if unit and unit.group(1) == team:
        matches.append((sha1, org.group(1).strip() if org else "?"))
matches = sorted(set(matches))
if len(matches) != 1:
    sys.exit(f"install: expected exactly one valid signing identity for team {team}, found {len(matches)}")
print(f"{matches[0][0]} {matches[0][1]}")
EOF
) || exit 1
HASH=${IDENTITY%% *}
echo "Signing with team $TEAM (${IDENTITY#* }), certificate ${HASH:0:8}…"

xcodebuild -project Quota.xcodeproj -scheme Quota -configuration Release -derivedDataPath build/Signed.noindex \
    CODE_SIGNING_ALLOWED=YES CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM="$TEAM" CODE_SIGN_IDENTITY="$HASH" \
    PROVISIONING_PROFILE_SPECIFIER= build -quiet

GROUP="$TEAM.com.luca.Quota.shared"
for bundle in "$BUILT" "$BUILT/Contents/PlugIns/QuotaWidget.appex"; do
    codesign --verify --strict "$bundle" || fail "signature check failed for $bundle"
    signed_team=$(codesign -dv "$bundle" 2>&1 | sed -n 's/^TeamIdentifier=//p')
    [ "$signed_team" = "$TEAM" ] || fail "$bundle is signed by '$signed_team', expected $TEAM"
    codesign -d --entitlements - --xml "$bundle" 2>/dev/null | grep -q "<string>$GROUP</string>" \
        || fail "$bundle lacks the $GROUP App Group entitlement"
done
codesign -d --entitlements - --xml "$BUILT/Contents/PlugIns/QuotaWidget.appex" 2>/dev/null \
    | python3 -c 'import plistlib, sys; sys.exit(0 if plistlib.loads(sys.stdin.buffer.read()).get("com.apple.security.app-sandbox") is True else 1)' \
    || fail "widget is not sandboxed"
echo "Verified: app and widget signed by $TEAM with App Group $GROUP"

# Only ever replace a previous Quota install.
if [ -e "$DEST" ]; then
    [ "$(defaults read "$DEST/Contents/Info" CFBundleIdentifier 2>/dev/null)" = "$APP_ID" ] \
        || fail "$DEST exists but isn't Quota; not replacing it"
fi
pkill -f "Quota.app/Contents/MacOS/Quota" || true
for _ in $(seq 1 20); do pgrep -f "Quota.app/Contents/MacOS/Quota" >/dev/null || break; sleep 0.5; done
rm -rf "$DEST"
ditto "$BUILT" "$DEST"
open "$DEST"
# The build product is a second copy of Quota; keep it out of the app launcher and widget gallery.
"$LSREGISTER" -u "$BUILT/Contents/PlugIns/QuotaWidget.appex" "$BUILT" 2>/dev/null || true
echo "Installed and launched $DEST"
