SWIFT_SOURCES := Amanuensis Tests AmanuensisTests Package.swift
DERIVED_DATA ?= DerivedData
SWIFT_TEST_FLAGS ?=
IOS_DESTINATION ?=

.DEFAULT_GOAL := help
.PHONY: help format lint test-core test-ios check-fast check icon

help:
	@echo "Available targets:"
	@echo "  make format      Format Swift sources in place with swift format"
	@echo "  make lint        Run strict swift format lint across all Swift sources"
	@echo "  make test-core   Run AmanuensisCore SwiftPM tests"
	@echo "  make test-ios    Build and run iOS UIKit integration tests on a simulator"
	@echo "  make check-fast  Run lint and core tests"
	@echo "  make check       Run lint, core tests, and iOS tests"
	@echo "  make icon        Re-export AppIcon.png from Artwork/AppIcon.svg"

format:
	swift format format --in-place --recursive $(SWIFT_SOURCES)

lint:
	swift format lint --strict --recursive $(SWIFT_SOURCES)

test-core:
	swift test -Xswiftc -warnings-as-errors $(SWIFT_TEST_FLAGS)

test-ios:
	@DEST="$(IOS_DESTINATION)"; \
	if [ -z "$$DEST" ]; then \
		SIM_ID=$$(python3 -c 'import json, re, subprocess, sys; \
			data = json.loads(subprocess.check_output(["xcrun", "simctl", "list", "devices", "available", "-j"])); \
			cands = sorted([ \
				( \
					d.get("state") == "Booted", \
					ver, \
					int(m.group(1)) if (m := re.search(r"iPhone-(\d+)", dt)) else -1, \
					dt, \
					d["udid"], \
				) \
				for rt, devs in data.get("devices", {}).items() if "iOS" in rt \
				for ver in [tuple(int(x) for x in re.findall(r"\d+", rt)[:2])] if ver and ver[0] >= 18 \
				for d in devs \
				for dt in [d.get("deviceTypeIdentifier", "")] \
				if d.get("isAvailable") and "SimDeviceType.iPhone" in dt \
			], reverse=True); \
			sys.exit(1) if not cands else print(cands[0][4])'); \
		if [ -z "$$SIM_ID" ]; then \
			echo "Error: no available iPhone simulator found. Set IOS_DESTINATION explicitly." >&2; \
			exit 1; \
		fi; \
		DEST="platform=iOS Simulator,id=$$SIM_ID"; \
	fi; \
	echo "Running iOS tests on $$DEST"; \
	xcodebuild test \
		-project Amanuensis.xcodeproj \
		-scheme Amanuensis \
		-destination "$$DEST" \
		-derivedDataPath "$(DERIVED_DATA)" \
		CODE_SIGNING_ALLOWED=NO \
		SWIFT_TREAT_WARNINGS_AS_ERRORS=YES

check-fast: lint test-core

check: lint test-core test-ios

icon:
	rsvg-convert Artwork/AppIcon.svg -o Amanuensis/Assets.xcassets/AppIcon.appiconset/AppIcon.png
