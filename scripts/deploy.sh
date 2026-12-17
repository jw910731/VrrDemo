#!/bin/zsh
# Build VrrDemo, copy it to another Mac over SSH and launch it there.
#
# Usage:
#   scripts/deploy.sh user@test-mac            # build, copy, launch
#   scripts/deploy.sh user@test-mac --logs     # ...and stream the app's logs afterwards
#
# Requirements on the target Mac:
#   - Remote Login enabled (System Settings ▸ General ▸ Sharing), ideally with SSH key auth.
#   - The same user logged in at the console (GUI apps launch into that session).
#   - macOS at or above the app's deployment target.

set -euo pipefail

if [[ $# -lt 1 ]]; then
    echo "usage: $0 user@host [--logs]" >&2
    exit 1
fi

HOST="$1"
STREAM_LOGS="${2:-}"
SCRIPT_DIR="${0:A:h}"
PROJECT_DIR="${SCRIPT_DIR:h}"
BUILD_DIR="$PROJECT_DIR/build/deploy"
REMOTE_DIR="Applications/VrrDemo-dev"   # relative to the remote home directory

echo "==> Building (Release, universal)"
xcodebuild \
    -project "$PROJECT_DIR/VrrDemo.xcodeproj" \
    -scheme VrrDemo \
    -configuration Release \
    -destination 'generic/platform=macOS' \
    -derivedDataPath "$BUILD_DIR" \
    ONLY_ACTIVE_ARCH=NO \
    build -quiet

APP="$BUILD_DIR/Build/Products/Release/VrrDemo.app"
[[ -d "$APP" ]] || { echo "Build product not found at $APP" >&2; exit 1; }

echo "==> Stopping any running copy on $HOST"
ssh "$HOST" 'pkill -x VrrDemo || true'

echo "==> Copying to $HOST:~/$REMOTE_DIR"
ssh "$HOST" "mkdir -p ~/$REMOTE_DIR"
# rsync preserves the code signature and does not add a quarantine flag, so Gatekeeper won't block it.
rsync -a --delete "$APP" "$HOST:$REMOTE_DIR/"

echo "==> Launching"
ssh "$HOST" "open ~/$REMOTE_DIR/VrrDemo.app"

if [[ "$STREAM_LOGS" == "--logs" ]]; then
    echo "==> Streaming logs (Ctrl-C to stop)"
    ssh -t "$HOST" "log stream --style compact --predicate 'process == \"VrrDemo\"'"
fi
