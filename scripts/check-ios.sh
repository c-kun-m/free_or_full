#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../apps/ios"
command -v xcodegen >/dev/null || { echo "Install XcodeGen on this Mac first: brew install xcodegen"; exit 1; }
xcodebuild -version
xcodegen generate
device_id=$(python3 -c 'import os,runpy; print(runpy.run_path("../../scripts/check-ios-loopback.py")["first_iphone"](os.environ.get("PA_IOS_SIMULATOR")))')
xcodebuild test -project PhoneAssistant.xcodeproj -scheme PhoneAssistant \
  -destination "platform=iOS Simulator,id=$device_id" \
  -derivedDataPath build/DerivedData -resultBundlePath "build/Tests-$(date +%s).xcresult" \
  -parallel-testing-enabled NO CODE_SIGNING_ALLOWED=NO
