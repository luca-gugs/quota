.PHONY: build test generate check install icon

# Build products live under *.noindex folders (skipped by Spotlight) and are unregistered from
# LaunchServices, so only /Applications/Quota.app shows up in the app launcher and widget gallery.
LSREGISTER = /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
DEBUG_APP = build/DerivedData.noindex/Build/Products/Debug/Quota.app

build:
	xcodebuild -project Quota.xcodeproj -scheme Quota -configuration Debug -derivedDataPath build/DerivedData.noindex CODE_SIGNING_ALLOWED=NO build
	$(LSREGISTER) -u $(DEBUG_APP)/Contents/PlugIns/QuotaWidget.appex $(DEBUG_APP) 2>/dev/null || true

test:
	mkdir -p build/tests
	xcrun swiftc -module-cache-path build/ModuleCache Quota/Core/Snapshot.swift Quota/Core/UsageParsing.swift Quota/Core/LimitAlerts.swift Quota/Tests/SnapshotTests.swift -o build/tests/snapshot-tests
	build/tests/snapshot-tests

generate:
	python3 scripts/generate-project.py

check: test build

# Signed with the personal team from Local.xcconfig and installed to /Applications (see scripts/install.sh).
install: test
	scripts/install.sh

# Re-renders Quota/Assets.xcassets/AppIcon.appiconset from scripts/make-icon.swift.
icon:
	mkdir -p build
	xcrun swiftc -parse-as-library -module-cache-path build/ModuleCache scripts/make-icon.swift -o build/make-icon
	build/make-icon
