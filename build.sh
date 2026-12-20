#!/bin/zsh
set -euo pipefail
cd "${0:A:h}"
swift build -c release -Xswiftc -DAPP_BUNDLE
bundle_path="$PWD/dist/Audio Recorder.app"
mkdir -p "$bundle_path/Contents/MacOS" "$bundle_path/Contents/Resources"
cp .build/release/CallRecorder "$bundle_path/Contents/MacOS/CallRecorder"
cp Resources/Info.plist "$bundle_path/Contents/Info.plist"
cp LICENSE "$bundle_path/Contents/Resources/LICENSE"
cp Scripts/transcribe_recording.py "$bundle_path/Contents/Resources/transcribe_recording.py"
signing_identity="${CALL_RECORDER_SIGN_IDENTITY:--}"
codesign --force --sign "$signing_identity" --identifier ai.exique.call-recorder "$bundle_path"
printf 'Built: %s\n' "$bundle_path"
