# Sendit — native macOS menubar NDI microphone sender
#
# Common entry points. xcodegen generates the .xcodeproj from project.yml.

SHELL := /bin/bash
.SHELLFLAGS := -eu -o pipefail -c
# macOS still ships GNU Make 3.81, which does not honor .SHELLFLAGS. Start
# every multi-command recipe explicitly with this as well.
FAIL_FAST := set -eu -o pipefail

PROJECT       := Sendit.xcodeproj
# App to build/run/install/sign: Sendit (default) or Monitorit, e.g.
#   make run SCHEME=Monitorit
# make dist and make publish always handle every app in APPS.
SCHEME        ?= Sendit
APPS          := Sendit Monitorit
# Lowercase app name: each app's archive is <prefix>-v<X.Y.Z>.zip, the name
# its updater (UpdateConfiguration.assetPrefix) looks for in a release.
APP_PREFIX    := $(shell printf '%s' '$(SCHEME)' | tr '[:upper:]' '[:lower:]')
CONFIGURATION ?= Debug
DESTINATION   := platform=macOS
INSTALL_DIR   ?= $(HOME)/Applications

# --- Release signing / notarization -----------------------------------------
# Keep credentials and machine-specific Xcode selection outside this file:
#   TEAM_ID=ABCDE12345 NOTARY_PROFILE=SENDIT_NOTARY make dist
TEAM_ID             ?=
NOTARY_PROFILE      ?= SENDIT_NOTARY
# GitHub repository the in-app updater reads (UpdateController.repository).
RELEASE_REPO        ?= habovh/ndi-sendit-monitorit
# Git remote and branch of RELEASE_REPO: make publish tags the built commit,
# which must already be on this branch, and pushes the tag to this remote.
RELEASE_REMOTE      ?= origin
RELEASE_BRANCH      ?= main
SIGN_IDENTITY       ?= Developer ID Application
# Every build copies the NDI runtime from this SDK into the apps
# (scripts/embed-ndi-runtime.sh reads the same variable).
NDI_SDK_DIR         ?= /Library/NDI SDK for Apple
export NDI_SDK_DIR
# Team that signs libndi.dylib in the NDI SDK (NewTek, Inc.). The bundled
# copy must keep that signature: the SDK license forbids modifying it.
NDI_TEAM_ID         := W8U66ET244
# The NDI SDK license requires a release to use an SDK less than 30 days old
# when a newer one exists. Set to 1 when an older SDK is still the latest.
NDI_SDK_IS_LATEST   ?= 0
DIST_DIR            := dist
RELEASE_DERIVED_DATA ?= build/ReleaseDerivedData-$(SCHEME)
SIGNED_APP          := $(RELEASE_DERIVED_DATA)/Build/Products/Release/$(SCHEME).app

# project.yml is the version source of truth. Command-line/environment VERSION
# overrides are intentionally ignored so artifact names cannot drift from the
# app metadata being built.
# Both apps share one version, set in the project-wide settings block at the
# top of project.yml; read it from there.
override VERSION := $(strip $(shell awk '$$0 == "settings:" { inside=1; next } inside && /^[^[:space:]]/ { inside=0 } inside && /^[[:space:]]*MARKETING_VERSION:[[:space:]]*/ { value=$$2; gsub(/["'\'']/, "", value); print value; exit }' project.yml 2>/dev/null))
override BUILD_NUMBER := $(strip $(shell awk '$$0 == "settings:" { inside=1; next } inside && /^[^[:space:]]/ { inside=0 } inside && /^[[:space:]]*CURRENT_PROJECT_VERSION:[[:space:]]*/ { value=$$2; gsub(/["'\'']/, "", value); print value; exit }' project.yml 2>/dev/null))
VERSION_IS_VALID := $(shell printf '%s\n' '$(VERSION)' | grep -Eq '^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$$' && printf yes)
BUILD_IS_VALID := $(shell printf '%s\n' '$(BUILD_NUMBER)' | grep -Eq '^[1-9][0-9]*$$' && printf yes)

ifeq ($(VERSION_IS_VALID),)
$(error project.yml MARKETING_VERSION in the top-level settings block is missing or invalid; expected X.Y.Z)
endif
ifeq ($(BUILD_IS_VALID),)
$(error project.yml CURRENT_PROJECT_VERSION in the top-level settings block is missing or invalid; expected a positive integer)
endif

# One tag and one GitHub release per version, carrying every app's archive.
RELEASE_TAG   := v$(VERSION)
RELEASE_TITLE := Sendit & Monitorit $(VERSION)
# Hand-written release notes, used by `make publish` when the file exists;
# GitHub's generated notes otherwise.
RELEASE_NOTES ?= docs/release-notes/$(RELEASE_TAG).md
ZIP_NAME      := $(APP_PREFIX)-v$(VERSION).zip
CHECKSUM_NAME := $(ZIP_NAME).sha256
ZIP_PATH      := $(DIST_DIR)/$(ZIP_NAME)
CHECKSUM_PATH := $(DIST_DIR)/$(CHECKSUM_NAME)
# Commit the release was built from, written by make sign and copied next to
# the archive by make dist. Not uploaded; make publish tags this commit.
BUILD_COMMIT_NAME := $(APP_PREFIX)-v$(VERSION).commit

# Per-app release gate (make sign). Hardened-runtime builds silently lose
# device access without the entitlement, and TCC kills an app that touches
# a protected resource without its usage description.
ifeq ($(SCHEME),Sendit)
RELEASE_CHECKS_KNOWN   := yes
REQUIRED_ENTITLEMENTS  := com.apple.security.device.audio-input
FORBIDDEN_ENTITLEMENTS := com.apple.security.device.camera
REQUIRED_USAGE_KEYS    := NSMicrophoneUsageDescription
else ifeq ($(SCHEME),Monitorit)
RELEASE_CHECKS_KNOWN   := yes
REQUIRED_ENTITLEMENTS  :=
FORBIDDEN_ENTITLEMENTS := com.apple.security.device.camera com.apple.security.device.audio-input
REQUIRED_USAGE_KEYS    := NSLocalNetworkUsageDescription
endif

.PHONY: help icon gen open build release test strict-concurrency clean run kill install uninstall reset-tcc sign dist dist-app notary-login reset-dist publish _release-path-gate

help:
	@echo "make gen                - generate $(PROJECT) from project.yml"
	@echo "make icon               - redraw both apps' icon sets and README images (docs/)"
	@echo "make open               - open the generated project in Xcode"
	@echo "make build              - xcodebuild Debug (no release credentials)"
	@echo "make release            - xcodebuild Release, ad-hoc signed"
	@echo "make test               - run unit tests"
	@echo "make strict-concurrency - build with complete Swift concurrency checks"
	@echo "make run                - build Debug and launch the app (extra launch arguments: RUN_ARGS=\"...\")"
	@echo "make kill               - terminate any running $(SCHEME) process"
	@echo "make install            - build Release and copy the app to $(INSTALL_DIR)"
	@echo "make uninstall          - remove the app from $(INSTALL_DIR)"
	@echo "  add SCHEME=Monitorit to build, run, test, install or kill Monitorit"
	@echo "make reset-tcc          - clear stale local-development microphone grants"
	@echo "make clean              - xcodebuild clean"
	@echo ""
	@echo "Distribution (requires Apple Developer Program credentials):"
	@echo "  TEAM_ID=ABCDE12345 make notary-login - store notary credentials once"
	@echo "  TEAM_ID=ABCDE12345 make sign         - clean Developer-ID build + verify of one app (SCHEME=...)"
	@echo "  TEAM_ID=ABCDE12345 make dist         - sign, notarize, staple, zip, checksum both apps ($(APPS))"
	@echo "  make publish                         - tag the built commit $(RELEASE_TAG), push the tag, upload $(DIST_DIR)/ as one DRAFT release on $(RELEASE_REPO)"
	@echo "  output: $(DIST_DIR)/<app>-v$(VERSION).zip and .zip.sha256 for each app"

icon:
	swift scripts/render-app-icon.swift sendit Sendit/Assets.xcassets/AppIcon.appiconset docs/sendit-icon.png
	swift scripts/render-app-icon.swift monitorit Monitorit/Assets.xcassets/AppIcon.appiconset docs/monitorit-icon.png

gen:
	@command -v xcodegen >/dev/null 2>&1 || { echo 'error: xcodegen missing — install it with brew install xcodegen' >&2; exit 1; }
	xcodegen generate

open: gen
	open "$(PROJECT)"

build: gen
	@$(FAIL_FAST); \
	if command -v xcbeautify >/dev/null 2>&1; then \
		xcodebuild -project "$(PROJECT)" -scheme "$(SCHEME)" \
			-configuration "$(CONFIGURATION)" -destination '$(DESTINATION)' build | xcbeautify; \
	else \
		xcodebuild -project "$(PROJECT)" -scheme "$(SCHEME)" \
			-configuration "$(CONFIGURATION)" -destination '$(DESTINATION)' build; \
	fi

release: CONFIGURATION := Release
release: build

test: gen
	@$(FAIL_FAST); \
	if command -v xcbeautify >/dev/null 2>&1; then \
		xcodebuild -project "$(PROJECT)" -scheme "$(SCHEME)" \
			-destination '$(DESTINATION)' test | xcbeautify; \
	else \
		xcodebuild -project "$(PROJECT)" -scheme "$(SCHEME)" \
			-destination '$(DESTINATION)' test; \
	fi

strict-concurrency: gen
	@$(FAIL_FAST); \
	if command -v xcbeautify >/dev/null 2>&1; then \
		xcodebuild -project "$(PROJECT)" -scheme "$(SCHEME)" \
			-configuration Debug -destination '$(DESTINATION)' \
			SWIFT_STRICT_CONCURRENCY=complete build | xcbeautify; \
	else \
		xcodebuild -project "$(PROJECT)" -scheme "$(SCHEME)" \
			-configuration Debug -destination '$(DESTINATION)' \
			SWIFT_STRICT_CONCURRENCY=complete build; \
	fi

clean:
	xcodebuild -project "$(PROJECT)" -scheme "$(SCHEME)" -destination '$(DESTINATION)' clean

run: build
	@$(FAIL_FAST); \
	APP_PATH=$$(xcodebuild -project "$(PROJECT)" -scheme "$(SCHEME)" -configuration "$(CONFIGURATION)" -showBuildSettings 2>/dev/null | awk -F' = ' '/ BUILT_PRODUCTS_DIR / { print $$2; exit }')/$(SCHEME).app; \
	test -d "$$APP_PATH"; \
	echo "Launching $$APP_PATH $(RUN_ARGS)"; \
	open -n "$$APP_PATH" --args $(RUN_ARGS)

kill:
	@pkill -x "$(SCHEME)" 2>/dev/null && echo "Sendit terminated" || echo "Sendit not running"

install: gen
	@xcodebuild -project "$(PROJECT)" -scheme "$(SCHEME)" -configuration Release -destination '$(DESTINATION)' build
	@$(FAIL_FAST); \
	APP_PATH=$$(xcodebuild -project "$(PROJECT)" -scheme "$(SCHEME)" -configuration Release -showBuildSettings 2>/dev/null | awk -F' = ' '/ BUILT_PRODUCTS_DIR / { print $$2; exit }')/$(SCHEME).app; \
	test -d "$$APP_PATH"; \
	mkdir -p "$(INSTALL_DIR)"; \
	pkill -x "$(SCHEME)" 2>/dev/null || true; \
	sleep 0.3; \
	rm -rf "$(INSTALL_DIR)/$(SCHEME).app"; \
	cp -R "$$APP_PATH" "$(INSTALL_DIR)/$(SCHEME).app"; \
	echo "Installed to $(INSTALL_DIR)/$(SCHEME).app"; \
	if [[ "$(SCHEME)" == "Sendit" ]]; then \
		echo "Resetting TCC so the fresh cdhash gets a clean microphone grant…"; \
		tccutil reset Microphone io.becker.ndi-sendit >/dev/null 2>&1 || true; \
	fi; \
	open "$(INSTALL_DIR)/$(SCHEME).app"; \
	if [[ "$(SCHEME)" == "Sendit" ]]; then \
		echo ""; \
		echo "Click the menubar icon → Share Audio Source → Allow when macOS prompts."; \
	fi

uninstall:
	@$(FAIL_FAST); \
	pkill -x "$(SCHEME)" 2>/dev/null || true; \
	sleep 0.3; \
	rm -rf "$(INSTALL_DIR)/$(SCHEME).app"; \
	echo "Removed $(INSTALL_DIR)/$(SCHEME).app"

# Clears local ad-hoc-signature grants only. Distribution never invokes this.
reset-tcc:
	@pkill -x "$(SCHEME)" 2>/dev/null || true
	@sleep 0.3
	tccutil reset Microphone io.becker.ndi-sendit
	@echo "Relaunch Sendit and allow microphone access when macOS prompts."

# One-time interactive storage of notarytool credentials in the login keychain.
notary-login:
	@$(FAIL_FAST); \
	command -v xcrun >/dev/null 2>&1 || { echo 'error: xcrun is required' >&2; exit 1; }; \
	xcrun --find notarytool >/dev/null; \
	if [[ -z "$(TEAM_ID)" ]]; then \
		echo 'error: TEAM_ID is required. Usage: TEAM_ID=ABCDE12345 make notary-login' >&2; \
		exit 1; \
	fi; \
	if [[ ! "$(TEAM_ID)" =~ ^[A-Z0-9]{10}$$ ]]; then \
		echo 'error: TEAM_ID must be a 10-character Apple Developer Team ID' >&2; \
		exit 1; \
	fi; \
	if [[ -z "$(NOTARY_PROFILE)" ]]; then \
		echo 'error: NOTARY_PROFILE must be nonempty' >&2; \
		exit 1; \
	fi; \
	echo "Store notarization credentials as keychain profile '$(NOTARY_PROFILE)'."; \
	echo 'Create an app-specific password at https://appleid.apple.com first.'; \
	read -r -p 'Apple ID email: ' APPLE_ID; \
	read -r -s -p 'App-specific password: ' APP_PASS; \
	echo; \
	if [[ -z "$$APPLE_ID" || -z "$$APP_PASS" ]]; then \
		echo 'error: Apple ID and app-specific password are required' >&2; \
		exit 1; \
	fi; \
	xcrun notarytool store-credentials "$(NOTARY_PROFILE)" \
		--apple-id "$$APPLE_ID" --team-id "$(TEAM_ID)" --password "$$APP_PASS"; \
	unset APP_PASS; \
	echo "Stored profile '$(NOTARY_PROFILE)'."

reset-dist:
	rm -rf "$(DIST_DIR)"
	mkdir -p "$(DIST_DIR)"

# Fail-closed privacy gate for the exact executable supplied by the signing
# recipe. Raw scanning covers the complete fat binary; nm is run separately
# for every required architecture so one universal slice cannot be skipped.
_release-path-gate:
	@$(FAIL_FAST); \
	EXECUTABLE=$${RELEASE_EXECUTABLE:-}; \
	[[ -n "$$EXECUTABLE" && -f "$$EXECUTABLE" ]] || { echo 'error: RELEASE_EXECUTABLE must name the signed executable' >&2; exit 1; }; \
	GREP_TOOL=$${PATH_GATE_GREP:-/usr/bin/grep}; \
	NM_TOOL=$${PATH_GATE_NM:-/usr/bin/nm}; \
	for TOOL in lipo mktemp "$$NM_TOOL" "$$GREP_TOOL"; do \
		command -v "$$TOOL" >/dev/null 2>&1 || { echo "error: required path-gate tool missing: $$TOOL" >&2; exit 1; }; \
	done; \
	[[ -n "$${HOME:-}" ]] || { echo 'error: HOME must be a nonempty directory path' >&2; exit 1; }; \
	if REPO_PATH=$$(pwd -P); then :; else \
		echo 'error: could not canonicalize the repository path' >&2; \
		exit 1; \
	fi; \
	if HOME_PATH=$$(cd -- "$$HOME" && pwd -P); then :; else \
		echo 'error: could not canonicalize HOME' >&2; \
		exit 1; \
	fi; \
	for LOCAL_PATH in "$$REPO_PATH" "$$HOME_PATH"; do \
		[[ -n "$$LOCAL_PATH" && "$$LOCAL_PATH" == /* && "$$LOCAL_PATH" != / ]] || { \
			echo 'error: refusing unsafe empty, relative, or root local-path pattern' >&2; \
			exit 1; \
		}; \
	done; \
	reject_local_path() { \
		local INPUT=$$1 LABEL=$$2 NEEDLE=$$3 SCAN_STATUS; \
		if LC_ALL=C "$$GREP_TOOL" -aFq -- "$$NEEDLE" "$$INPUT"; then \
			echo "error: $$LABEL contains a local build path" >&2; \
			return 1; \
		else \
			SCAN_STATUS=$$?; \
		fi; \
		if [[ $$SCAN_STATUS -eq 1 ]]; then \
			return 0; \
		fi; \
		echo "error: local-path scanner failed for $$LABEL (grep status $$SCAN_STATUS)" >&2; \
		return 1; \
	}; \
	for NEEDLE in "$$REPO_PATH" "$$HOME_PATH/"; do \
		reject_local_path "$$EXECUTABLE" 'release executable' "$$NEEDLE" || exit 1; \
	done; \
	if ARCHS=$$(lipo -archs "$$EXECUTABLE"); then :; else \
		echo 'error: lipo could not inspect release executable architectures' >&2; \
		exit 1; \
	fi; \
	VERIFY_DIR=$$(mktemp -d "$${TMPDIR:-/tmp}/sendit-path-gate.XXXXXX"); \
	trap 'rm -rf "$$VERIFY_DIR"' EXIT; \
	for ARCH in arm64 x86_64; do \
		[[ " $$ARCHS " == *" $$ARCH "* ]] || { echo "error: required architecture missing from release executable: $$ARCH" >&2; exit 1; }; \
		NM_OUTPUT="$$VERIFY_DIR/nm-$$ARCH.txt"; \
		if "$$NM_TOOL" -arch "$$ARCH" -a "$$EXECUTABLE" > "$$NM_OUTPUT"; then :; else \
			echo "error: nm failed for release executable architecture $$ARCH" >&2; \
			exit 1; \
		fi; \
		for NEEDLE in "$$REPO_PATH" "$$HOME_PATH/"; do \
			reject_local_path "$$NM_OUTPUT" "release executable $$ARCH symbol table" "$$NEEDLE" || exit 1; \
		done; \
	done

# Clean universal Developer-ID build. The exact certificate SHA-1 is resolved
# from the requested team, and ambiguous certificate sets fail rather than
# allowing Xcode to choose nondeterministically.
sign: gen
	@$(FAIL_FAST); \
	[[ "$(RELEASE_CHECKS_KNOWN)" == yes ]] || { echo 'error: no release checks defined for SCHEME=$(SCHEME); add them near REQUIRED_ENTITLEMENTS in the Makefile' >&2; exit 1; }; \
	if [[ -z "$(TEAM_ID)" ]]; then \
		echo 'error: TEAM_ID is required. Usage: TEAM_ID=ABCDE12345 make sign' >&2; \
		exit 1; \
	fi; \
	if [[ ! "$(TEAM_ID)" =~ ^[A-Z0-9]{10}$$ ]]; then \
		echo 'error: TEAM_ID must be a 10-character Apple Developer Team ID' >&2; \
		exit 1; \
	fi; \
	for TOOL in xcodebuild security codesign xcrun lipo mktemp git cmp; do \
		command -v "$$TOOL" >/dev/null 2>&1 || { echo "error: required tool missing: $$TOOL" >&2; exit 1; }; \
	done; \
	NDI_SDK_LIB="$(NDI_SDK_DIR)/lib/macOS/libndi.dylib"; \
	test -f "$$NDI_SDK_LIB" || { echo "error: NDI SDK for Apple not found at $(NDI_SDK_DIR); install it from https://ndi.video/sdk" >&2; exit 1; }; \
	NDI_SDK_VERSION=$$(head -n 1 "$(NDI_SDK_DIR)/Version.txt"); \
	NDI_SDK_DATE=$$(printf '%s\n' "$$NDI_SDK_VERSION" | grep -Eo '[0-9]{4}-[0-9]{2}-[0-9]{2}' | head -n 1); \
	[[ -n "$$NDI_SDK_DATE" ]] || { echo "error: no release date in $(NDI_SDK_DIR)/Version.txt: $$NDI_SDK_VERSION" >&2; exit 1; }; \
	NDI_SDK_AGE=$$(( ($$(date +%s) - $$(date -j -f '%Y-%m-%d %H:%M:%S' "$$NDI_SDK_DATE 00:00:00" +%s)) / 86400 )); \
	if [[ $$NDI_SDK_AGE -ge 30 && "$(NDI_SDK_IS_LATEST)" != 1 ]]; then \
		echo "error: $$NDI_SDK_VERSION is $$NDI_SDK_AGE days old. The NDI SDK license requires a release to use an SDK less than 30 days old if one exists." >&2; \
		echo '       Install the latest NDI SDK for Apple from https://ndi.video/sdk, or rerun with NDI_SDK_IS_LATEST=1 if this is still the latest.' >&2; \
		exit 1; \
	fi; \
	echo "==> Bundling $$NDI_SDK_VERSION ($$NDI_SDK_AGE days old)"; \
	if [[ -n "$$(git status --porcelain)" ]]; then \
		echo 'error: the working tree has uncommitted or untracked files; commit or stash them so the release matches a commit' >&2; \
		git status --short >&2; \
		exit 1; \
	fi; \
	BUILD_COMMIT=$$(git rev-parse HEAD); \
	IDENTITIES=$$(security find-identity -v -p codesigning | awk -v team="$(TEAM_ID)" -v kind="$(SIGN_IDENTITY)" 'index($$0, "\"" kind ":") && index($$0, "(" team ")\"") { print $$2 }'); \
	set -- $$IDENTITIES; \
	if [[ $$# -ne 1 ]]; then \
		echo "error: expected exactly one '$(SIGN_IDENTITY)' identity for Team $(TEAM_ID); found $$#" >&2; \
		exit 1; \
	fi; \
	CERT_SHA=$$1; \
	echo "==> Clean Release build of $(SCHEME) v$(VERSION) ($(BUILD_NUMBER)) at $$BUILD_COMMIT for Team $(TEAM_ID)"; \
	rm -rf "$(RELEASE_DERIVED_DATA)"; \
	if command -v xcbeautify >/dev/null 2>&1; then \
		xcodebuild -project "$(PROJECT)" -scheme "$(SCHEME)" -configuration Release \
			-destination '$(DESTINATION)' -derivedDataPath "$(RELEASE_DERIVED_DATA)" \
			ARCHS='arm64 x86_64' ONLY_ACTIVE_ARCH=NO CODE_SIGN_STYLE=Manual \
			DEVELOPMENT_TEAM="$(TEAM_ID)" CODE_SIGN_IDENTITY="$$CERT_SHA" \
			OTHER_CODE_SIGN_FLAGS='--timestamp' ENABLE_HARDENED_RUNTIME=YES build | xcbeautify; \
	else \
		xcodebuild -project "$(PROJECT)" -scheme "$(SCHEME)" -configuration Release \
			-destination '$(DESTINATION)' -derivedDataPath "$(RELEASE_DERIVED_DATA)" \
			ARCHS='arm64 x86_64' ONLY_ACTIVE_ARCH=NO CODE_SIGN_STYLE=Manual \
			DEVELOPMENT_TEAM="$(TEAM_ID)" CODE_SIGN_IDENTITY="$$CERT_SHA" \
			OTHER_CODE_SIGN_FLAGS='--timestamp' ENABLE_HARDENED_RUNTIME=YES build; \
	fi; \
	APP="$(SIGNED_APP)"; \
	test -d "$$APP" || { echo "error: signed app not found at $$APP" >&2; exit 1; }; \
	EXECUTABLE="$$APP/Contents/MacOS/$(SCHEME)"; \
	test -f "$$EXECUTABLE" || { echo "error: release executable not found" >&2; exit 1; }; \
	PATH_GATE_GREP=/usr/bin/grep PATH_GATE_NM=/usr/bin/nm RELEASE_EXECUTABLE="$$EXECUTABLE" \
		$(MAKE) --no-print-directory _release-path-gate; \
	VERIFY_DIR=$$(mktemp -d "$${TMPDIR:-/tmp}/sendit-verify.XXXXXX"); \
	trap 'rm -rf "$$VERIFY_DIR"' EXIT; \
	ENTITLEMENTS_PLIST="$$VERIFY_DIR/entitlements.plist"; \
	codesign -d --entitlements :- "$$APP" > "$$ENTITLEMENTS_PLIST" 2>/dev/null; \
	/usr/bin/plutil -lint "$$ENTITLEMENTS_PLIST" >/dev/null; \
	GET_TASK_ALLOW=$$(/usr/libexec/PlistBuddy -c 'Print :com.apple.security.get-task-allow' "$$ENTITLEMENTS_PLIST" 2>/dev/null || true); \
	[[ "$$GET_TASK_ALLOW" != 'true' ]] || { echo 'error: distribution app contains com.apple.security.get-task-allow=true' >&2; exit 1; }; \
	DISABLE_LIBRARY_VALIDATION=$$(/usr/libexec/PlistBuddy -c 'Print :com.apple.security.cs.disable-library-validation' "$$ENTITLEMENTS_PLIST" 2>/dev/null || true); \
	[[ "$$DISABLE_LIBRARY_VALIDATION" == 'true' ]] || { echo 'error: distribution app must contain com.apple.security.cs.disable-library-validation=true because the bundled libndi keeps the NDI signature' >&2; exit 1; }; \
	for ENTITLEMENT in $(REQUIRED_ENTITLEMENTS); do \
		VALUE=$$(/usr/libexec/PlistBuddy -c "Print :$$ENTITLEMENT" "$$ENTITLEMENTS_PLIST" 2>/dev/null || true); \
		[[ "$$VALUE" == 'true' ]] || { echo "error: $(SCHEME) must contain $$ENTITLEMENT=true (hardened runtime denies the device silently otherwise)" >&2; exit 1; }; \
	done; \
	for ENTITLEMENT in $(FORBIDDEN_ENTITLEMENTS); do \
		VALUE=$$(/usr/libexec/PlistBuddy -c "Print :$$ENTITLEMENT" "$$ENTITLEMENTS_PLIST" 2>/dev/null || true); \
		[[ "$$VALUE" != 'true' ]] || { echo "error: $(SCHEME) must not request $$ENTITLEMENT" >&2; exit 1; }; \
	done; \
	for USAGE_KEY in $(REQUIRED_USAGE_KEYS); do \
		/usr/libexec/PlistBuddy -c "Print :$$USAGE_KEY" "$$APP/Contents/Info.plist" >/dev/null 2>&1 \
			|| { echo "error: Info.plist is missing $$USAGE_KEY" >&2; exit 1; }; \
	done; \
	ACTUAL_VERSION=$$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$$APP/Contents/Info.plist"); \
	ACTUAL_BUILD=$$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$$APP/Contents/Info.plist"); \
	[[ "$$ACTUAL_VERSION" == "$(VERSION)" ]] || { echo "error: app version $$ACTUAL_VERSION != $(VERSION)" >&2; exit 1; }; \
	[[ "$$ACTUAL_BUILD" == "$(BUILD_NUMBER)" ]] || { echo "error: app build $$ACTUAL_BUILD != $(BUILD_NUMBER)" >&2; exit 1; }; \
	ARCHS=$$(lipo -archs "$$APP/Contents/MacOS/$(SCHEME)"); \
	[[ " $$ARCHS " == *' arm64 '* && " $$ARCHS " == *' x86_64 '* ]] || { echo "error: expected universal arm64+x86_64 app; found: $$ARCHS" >&2; exit 1; }; \
	SIGNING_DETAILS=$$(codesign -d --verbose=4 "$$APP" 2>&1); \
	ACTUAL_TEAM=$$(printf '%s\n' "$$SIGNING_DETAILS" | awk -F= '/^TeamIdentifier=/ { print $$2; exit }'); \
	[[ "$$ACTUAL_TEAM" == "$(TEAM_ID)" ]] || { echo "error: signed TeamIdentifier $$ACTUAL_TEAM != $(TEAM_ID)" >&2; exit 1; }; \
	printf '%s\n' "$$SIGNING_DETAILS" | grep -Eq '^CodeDirectory .*flags=.*\([^)]*runtime[^)]*\)' || { echo 'error: distribution app is not signed with hardened runtime' >&2; exit 1; }; \
	codesign --verify --deep --strict --verbose=2 "$$APP"; \
	NDI_LIB="$$APP/Contents/Frameworks/libndi.dylib"; \
	NDI_NOTICES="$$APP/Contents/Resources/NDI"; \
	test -f "$$NDI_LIB" || { echo 'error: libndi.dylib is not bundled in Contents/Frameworks' >&2; exit 1; }; \
	cmp -s "$$NDI_LIB" "$$NDI_SDK_LIB" || { echo "error: the bundled libndi.dylib differs from $$NDI_SDK_LIB; it must be an unmodified copy" >&2; exit 1; }; \
	codesign --verify --strict "$$NDI_LIB"; \
	NDI_LIB_TEAM=$$(codesign -dv "$$NDI_LIB" 2>&1 | awk -F= '/^TeamIdentifier=/ { print $$2; exit }'); \
	[[ "$$NDI_LIB_TEAM" == "$(NDI_TEAM_ID)" ]] || { echo "error: bundled libndi.dylib is signed by team $$NDI_LIB_TEAM, expected NDI team $(NDI_TEAM_ID)" >&2; exit 1; }; \
	NDI_ARCHS=$$(lipo -archs "$$NDI_LIB"); \
	[[ " $$NDI_ARCHS " == *' arm64 '* && " $$NDI_ARCHS " == *' x86_64 '* ]] || { echo "error: bundled libndi.dylib is not universal: $$NDI_ARCHS" >&2; exit 1; }; \
	for NOTICE in libndi_licenses.txt Version.txt LICENSE-NDI-RUNTIME.txt; do \
		test -s "$$NDI_NOTICES/$$NOTICE" || { echo "error: $$NOTICE is missing from Contents/Resources/NDI" >&2; exit 1; }; \
	done; \
	cmp -s "$$NDI_NOTICES/LICENSE-NDI-RUNTIME.txt" LICENSE-NDI-RUNTIME.txt || { echo 'error: bundled LICENSE-NDI-RUNTIME.txt differs from the repository copy' >&2; exit 1; }; \
	if /usr/bin/find "$$APP" -iname '*libndi*' ! -path "$$NDI_LIB" ! -path "$$NDI_NOTICES/libndi_licenses.txt" -print | /usr/bin/grep .; then \
		echo 'error: unexpected NDI files in the app (above); only Contents/Frameworks/libndi.dylib is bundled' >&2; \
		exit 1; \
	fi; \
	[[ "$$(git rev-parse HEAD)" == "$$BUILD_COMMIT" && -z "$$(git status --porcelain)" ]] || { echo 'error: the working tree changed during the build; run make sign again' >&2; exit 1; }; \
	printf '%s\n' "$$BUILD_COMMIT" > "$(RELEASE_DERIVED_DATA)/$(BUILD_COMMIT_NAME)"; \
	echo "==> Verified signed universal app: $$APP"

# Builds, notarizes and archives every app in APPS for one release. Each app
# must be built from the same commit (make sign refuses a dirty tree).
dist:
	@$(FAIL_FAST); \
	rm -rf "$(DIST_DIR)"; \
	for APP in $(APPS); do \
		$(MAKE) --no-print-directory dist-app SCHEME="$$APP"; \
	done; \
	COMMITS=$$(cat "$(DIST_DIR)"/*.commit | sort -u); \
	[[ $$(printf '%s\n' "$$COMMITS" | wc -l | tr -d ' ') == 1 ]] || { echo "error: the apps were built from different commits:" >&2; printf '%s\n' "$$COMMITS" >&2; exit 1; }; \
	echo "==> $(RELEASE_TAG) ready in $(DIST_DIR)/ (commit $$COMMITS):"; \
	ls -1 "$(DIST_DIR)"

# One app: notarizes a temporary archive, staples and validates the app, then
# creates the final downloadable ZIP from that stapled app and a basename
# checksum. Use make dist, which runs this for every app.
dist-app: sign
	@$(FAIL_FAST); \
	for TOOL in xcrun ditto shasum codesign spctl mktemp; do \
		command -v "$$TOOL" >/dev/null 2>&1 || { echo "error: required tool missing: $$TOOL" >&2; exit 1; }; \
	done; \
	if [[ -z "$(NOTARY_PROFILE)" ]]; then \
		echo 'error: NOTARY_PROFILE must be nonempty' >&2; \
		exit 1; \
	fi; \
	xcrun --find notarytool >/dev/null; \
	xcrun --find stapler >/dev/null; \
	echo "==> Validating notary profile '$(NOTARY_PROFILE)'"; \
	if ! xcrun notarytool history --keychain-profile "$(NOTARY_PROFILE)" >/dev/null; then \
		echo "error: notary profile '$(NOTARY_PROFILE)' is unavailable or invalid; run TEAM_ID=$(TEAM_ID) make notary-login" >&2; \
		exit 1; \
	fi; \
	mkdir -p "$(DIST_DIR)"; \
	rm -f "$(ZIP_PATH)" "$(CHECKSUM_PATH)" "$(DIST_DIR)/$(BUILD_COMMIT_NAME)"; \
	TMP_DIR=$$(mktemp -d "$${TMPDIR:-/tmp}/sendit-dist.XXXXXX"); \
	trap 'rm -rf "$$TMP_DIR"' EXIT; \
	SUBMISSION_ZIP="$$TMP_DIR/$(ZIP_NAME)"; \
	NOTARY_JSON="$$TMP_DIR/notary-result.json"; \
	echo '==> Creating temporary notarization archive'; \
	ditto -c -k --sequesterRsrc --keepParent "$(SIGNED_APP)" "$$SUBMISSION_ZIP"; \
	echo '==> Submitting to Apple notary service'; \
	xcrun notarytool submit "$$SUBMISSION_ZIP" --keychain-profile "$(NOTARY_PROFILE)" --wait --output-format json > "$$NOTARY_JSON"; \
	NOTARY_STATUS=$$(/usr/bin/plutil -extract status raw -o - "$$NOTARY_JSON"); \
	if [[ "$$NOTARY_STATUS" != 'Accepted' ]]; then \
		echo "error: notarization status is $$NOTARY_STATUS, expected Accepted" >&2; \
		/usr/bin/plutil -p "$$NOTARY_JSON" >&2; \
		exit 1; \
	fi; \
	echo '==> Stapling and validating notarization ticket'; \
	xcrun stapler staple "$(SIGNED_APP)"; \
	xcrun stapler validate "$(SIGNED_APP)"; \
	codesign --verify --deep --strict --verbose=2 "$(SIGNED_APP)"; \
	spctl --assess --type execute --verbose=4 "$(SIGNED_APP)"; \
	echo "==> Creating final stapled archive $(ZIP_PATH)"; \
	ditto -c -k --sequesterRsrc --keepParent "$(SIGNED_APP)" "$(ZIP_PATH)"; \
	(cd "$(DIST_DIR)" && shasum -a 256 "$(ZIP_NAME)" > "$(CHECKSUM_NAME)" && shasum -a 256 -c "$(CHECKSUM_NAME)"); \
	cp "$(RELEASE_DERIVED_DATA)/$(BUILD_COMMIT_NAME)" "$(DIST_DIR)/$(BUILD_COMMIT_NAME)"; \
	echo "Release artifact: $(ZIP_PATH)"; \
	echo "Checksum:        $(CHECKSUM_PATH)"

# Tags the commit `make dist` built as v<X.Y.Z>, pushes the tag, then uploads
# every app's archive and checksum as one DRAFT release on that tag. The
# commit must already be on $(RELEASE_REMOTE)/$(RELEASE_BRANCH). Safe to rerun
# after a failure: an existing tag on the same commit is reused.
# Each app's updater reads the repository's release list, takes v<X.Y.Z> tags
# of published, non-prerelease releases and downloads its own
# <app>-v<X.Y.Z>.zip, so nothing reaches users until the draft is published
# by hand on GitHub. Tag and asset names must keep that pattern.
publish:
	@$(FAIL_FAST); \
	command -v gh >/dev/null 2>&1 || { echo 'error: GitHub CLI missing — install it with brew install gh' >&2; exit 1; }; \
	BUILD_COMMIT=''; \
	ASSETS=(); \
	for APP in $(APPS); do \
		PREFIX=$$(printf '%s' "$$APP" | tr '[:upper:]' '[:lower:]'); \
		ZIP="$$PREFIX-v$(VERSION).zip"; \
		[[ -f "$(DIST_DIR)/$$ZIP" && -f "$(DIST_DIR)/$$ZIP.sha256" && -f "$(DIST_DIR)/$$PREFIX-v$(VERSION).commit" ]] \
			|| { echo "error: $$APP release artifacts not found in $(DIST_DIR); run TEAM_ID=... make dist first" >&2; exit 1; }; \
		(cd "$(DIST_DIR)" && shasum -a 256 -c "$$ZIP.sha256"); \
		BUNDLED_VERSION=$$(unzip -p "$(DIST_DIR)/$$ZIP" "$$APP.app/Contents/Info.plist" | plutil -extract CFBundleShortVersionString raw -o - -); \
		[[ "$$BUNDLED_VERSION" == "$(VERSION)" ]] || { echo "error: $$ZIP contains version $$BUNDLED_VERSION, project.yml says $(VERSION)" >&2; exit 1; }; \
		APP_COMMIT=$$(cat "$(DIST_DIR)/$$PREFIX-v$(VERSION).commit"); \
		[[ "$$APP_COMMIT" =~ ^[0-9a-f]{40}$$ ]] || { echo "error: $(DIST_DIR)/$$PREFIX-v$(VERSION).commit does not hold a commit hash" >&2; exit 1; }; \
		[[ -z "$$BUILD_COMMIT" || "$$APP_COMMIT" == "$$BUILD_COMMIT" ]] || { echo "error: $$APP was built from $$APP_COMMIT, not $$BUILD_COMMIT; run make dist again" >&2; exit 1; }; \
		BUILD_COMMIT="$$APP_COMMIT"; \
		ASSETS+=("$(DIST_DIR)/$$ZIP" "$(DIST_DIR)/$$ZIP.sha256"); \
	done; \
	REMOTE_URL=$$(git remote get-url "$(RELEASE_REMOTE)"); \
	[[ "$$REMOTE_URL" == *"$(RELEASE_REPO)"* ]] || { echo "error: remote $(RELEASE_REMOTE) is $$REMOTE_URL, not $(RELEASE_REPO)" >&2; exit 1; }; \
	if gh release view "$(RELEASE_TAG)" --repo "$(RELEASE_REPO)" >/dev/null 2>&1; then \
		echo "error: a release for $(RELEASE_TAG) already exists on $(RELEASE_REPO); delete it or bump the version" >&2; \
		exit 1; \
	fi; \
	echo "==> Checking that $$BUILD_COMMIT is on $(RELEASE_REMOTE)/$(RELEASE_BRANCH)"; \
	git fetch --quiet "$(RELEASE_REMOTE)" "$(RELEASE_BRANCH)"; \
	git merge-base --is-ancestor "$$BUILD_COMMIT" "$(RELEASE_REMOTE)/$(RELEASE_BRANCH)" \
		|| { echo "error: built commit $$BUILD_COMMIT is not on $(RELEASE_REMOTE)/$(RELEASE_BRANCH); push it first" >&2; exit 1; }; \
	if LOCAL_TAG_COMMIT=$$(git rev-parse -q --verify "refs/tags/$(RELEASE_TAG)^{commit}"); then \
		[[ "$$LOCAL_TAG_COMMIT" == "$$BUILD_COMMIT" ]] || { echo "error: local tag $(RELEASE_TAG) points at $$LOCAL_TAG_COMMIT, not the built commit $$BUILD_COMMIT" >&2; exit 1; }; \
	else \
		echo "==> Tagging $$BUILD_COMMIT as $(RELEASE_TAG)"; \
		git tag -a "$(RELEASE_TAG)" -m "$(RELEASE_TITLE)" "$$BUILD_COMMIT"; \
	fi; \
	REMOTE_TAGS=$$(git ls-remote --tags "$(RELEASE_REMOTE)" "refs/tags/$(RELEASE_TAG)" "refs/tags/$(RELEASE_TAG)^{}"); \
	if [[ -z "$$REMOTE_TAGS" ]]; then \
		echo "==> Pushing tag $(RELEASE_TAG) to $(RELEASE_REMOTE)"; \
		git push --quiet "$(RELEASE_REMOTE)" "refs/tags/$(RELEASE_TAG)"; \
	else \
		REMOTE_TAG_COMMIT=$$(printf '%s\n' "$$REMOTE_TAGS" | awk '$$2 ~ /\^\{\}$$/ { peeled=$$1 } { plain=$$1 } END { print (peeled != "" ? peeled : plain) }'); \
		[[ "$$REMOTE_TAG_COMMIT" == "$$BUILD_COMMIT" ]] || { echo "error: tag $(RELEASE_TAG) on $(RELEASE_REMOTE) points at $$REMOTE_TAG_COMMIT, not the built commit $$BUILD_COMMIT" >&2; exit 1; }; \
		echo "==> Tag $(RELEASE_TAG) already on $(RELEASE_REMOTE)"; \
	fi; \
	if [[ -f "$(RELEASE_NOTES)" ]]; then \
		echo "==> Using release notes from $(RELEASE_NOTES)"; \
		NOTES_ARGS=(--notes-file "$(RELEASE_NOTES)"); \
	else \
		echo "==> No $(RELEASE_NOTES); using GitHub's generated notes"; \
		NOTES_ARGS=(--generate-notes); \
	fi; \
	gh release create "$(RELEASE_TAG)" "$${ASSETS[@]}" \
		--repo "$(RELEASE_REPO)" --verify-tag --title "$(RELEASE_TITLE)" "$${NOTES_ARGS[@]}" --draft; \
	echo "Draft release $(RELEASE_TAG) created on $(RELEASE_REPO). Review and publish it on GitHub."
