# release.mk — shared Make include for Jorvik Software project releases.
#
# Each Jorvik project's Makefile sets project-identity variables and
# `include`s this file. The `release` target then handles build → version
# stamp → sign → notarise → staple → package end-to-end. Driven by
# Release Manager (which exports VERSION/BUILD_NUMBER/SIGN_ID/etc as env
# vars) or by hand from the terminal during development.
#
# See README.md in the same directory for the full project-Makefile contract.

# ── Make hygiene ──────────────────────────────────────────────────────────────
SHELL := /bin/bash
.SHELLFLAGS := -eu -o pipefail -c
.DELETE_ON_ERROR:
.ONESHELL:
.DEFAULT_GOAL := release

# ── Required variables (set by project Makefile) ──────────────────────────────
# BUNDLE_NAME           short name (no extension)             e.g. Reverie
# BUNDLE_TYPE           app | saver                           e.g. saver
# PRODUCT_NAME          on-disk bundle name                   e.g. Reverie.saver
# BUNDLE_ID             reverse-DNS identifier                e.g. cc.jorviksoftware.Reverie
# BUILD_SYSTEM          xcode | spm | swiftc                  e.g. swiftc

# ── Required for swiftc builds ────────────────────────────────────────────────
# SWIFT_FRAMEWORKS      space-separated framework list        e.g. Cocoa ScreenSaver CoreGraphics
# SWIFT_SOURCES         project Swift files (top-level)       e.g. ReverieView.swift ReverieEngine.swift ...

# ── Required for xcode builds ─────────────────────────────────────────────────
# XCODE_PROJECT         project file                          e.g. ASCIISaver.xcodeproj
# XCODE_SCHEME          scheme to build                       e.g. ASCIISaver

# ── Required for spm builds ───────────────────────────────────────────────────
# SPM_PRODUCT           Package.swift product name            e.g. ClipMan

# ── Optional ──────────────────────────────────────────────────────────────────
# INSTALL_NAME          display name (defaults to PRODUCT_NAME)   e.g. "Jorvik Release Manager.app"
# PACKAGE_TYPE          zip | pkg                                  default: zip
# ALSO_SHIP_PKG         true | false (zip-primary only; pkg-primary
#                       always ships both)                        default: false
# EMBEDDED_FRAMEWORKS   space-separated, embedded into bundle      e.g. Sparkle
# ENTITLEMENTS          path to MAIN bundle's .entitlements file   e.g. Reverie.entitlements
# ICON_FILE             AppIcon.icns or other                      default: AppIcon.icns
# DISTRIBUTION_XML      multi-component productbuild definition    e.g. Installer/Distribution.xml
# PKG_RESOURCES         dir of Welcome.html/Conclusion.html etc    e.g. Installer
# PKG_MAIN_IDENTIFIER   component-pkg identifier for main target   e.g. com.jorviksoftware.ASCIISaver.saver
# PKG_MAIN_FILENAME     component-pkg filename, matches Dist.xml   e.g. ASCIISaver-saver.pkg
# PKG_MAIN_SCRIPTS      per-main-component scripts dir             e.g. Installer/scripts
# NESTED_ENTITLEMENTS   space-sep records <bundle-relative-path>=<entitlements>
#                       Entitlements for a bundle NESTED INSIDE the main one,
#                       which pass 1 of `sign` would otherwise sign with none.
#                       e.g. Contents/XPCServices/PDFService.xpc=PDFService/PDFService.entitlements
#                       A nested XPC service signed without entitlements gets NO
#                       sandbox, so for a helper whose whole purpose is to be
#                       more confined than its parent, omitting this is worse
#                       than not having the helper. A record naming a file that
#                       does not exist is a hard error, not a silent fallback.
# HELPER_TARGETS        space-sep colon-records (multi-target).
#                       Each: <xcodeTarget>:<productName>:<entitlements>:<pkgIdentifier>:<pkgFilename>
#                       e.g. ASCIISaverCameraAgent:ASCIISaverCameraAgent.app:CameraAgent/ASCIISaverCameraAgent.entitlements:com.jorviksoftware.ASCIISaver.agent:ASCIISaver-agent.pkg

# ── Defaults ──────────────────────────────────────────────────────────────────
INSTALL_NAME ?= $(PRODUCT_NAME)
PACKAGE_TYPE ?= zip
ALSO_SHIP_PKG ?= false
ICON_FILE ?= AppIcon.icns
# Path to the project's Info.plist. Most apps keep it at project root;
# SPM apps that put it under Resources/ override this (e.g. ClipMan).
INFO_PLIST ?= Info.plist

# ── Variables expected from environment (RM passes these) ─────────────────────
# VERSION             marketing version             e.g. 1.0.0
# BUILD_NUMBER        timestamp build number        e.g. 20260506061500
# SIGN_ID             Developer ID Application      "Developer ID Application: Jonthan Hollin (EG86BCGUE7)"
# INSTALLER_SIGN_ID   Developer ID Installer
# NOTARY_PROFILE      keychain profile name         "JorvikNotary"
# OUT_DIR             absolute path for outputs     RM's buildOutputDir
# JORVIK_RELEASE_MK   path to this file (already resolved by `include`)
#
# When run from terminal without RM, sensible fallbacks let `make release`
# work locally (will use ad-hoc signing if SIGN_ID isn't set).

OUT_DIR ?= $(CURDIR)/.build
SIGN_ID ?= -
INSTALLER_SIGN_ID ?=
NOTARY_PROFILE ?= JorvikNotary
VERSION ?= 0.0.0

# `?=` creates a *recursively expanded* variable, so every `$(BUILD_NUMBER)`
# reference re-runs `date` and can return a different answer. Observed in one
# JorvikReleaseManager 2.0.36 run: the bundle was stamped 20260809194105 while
# the closing line reported 20260809194215 — 70 seconds apart.
#
# The disagreeing echo is only cosmetic. The defect that matters is in `stamp`,
# which stamps the main bundle on one line and then each helper bundle on a
# later one. A multi-target app could therefore ship helpers whose
# CFBundleVersion differs from the app containing them — and CFBundleVersion is
# exactly the field Sparkle compares. No app declares HELPER_TARGETS today, so
# this has never fired; it would have gone off the first time one did.
#
# The second line freezes whatever the first resolved to. Overrides still work
# both ways: a command-line `BUILD_NUMBER=…` beats any makefile assignment, and
# an environment or RM-exported value is preserved by the `?=` above.
BUILD_NUMBER ?= $(shell date "+%Y%m%d%H%M%S")
BUILD_NUMBER := $(BUILD_NUMBER)

# Resolve the helpers directory relative to this file. `lastword MAKEFILE_LIST`
# is "this file's path" while it's being parsed, even when included.
JORVIK_RELEASE_DIR := $(dir $(lastword $(MAKEFILE_LIST)))
HELPERS_DIR := $(JORVIK_RELEASE_DIR)helpers

# ── Derived paths ─────────────────────────────────────────────────────────────
BUILT_BUNDLE := $(OUT_DIR)/$(PRODUCT_NAME)
INSTALLED_BUNDLE := $(OUT_DIR)/$(INSTALL_NAME)
ZIP_PATH := $(OUT_DIR)/$(BUNDLE_NAME).zip
PKG_PATH := $(OUT_DIR)/$(BUNDLE_NAME).pkg
NOTARIZE_ZIP := $(OUT_DIR)/$(BUNDLE_NAME)-notarize.zip

# LaunchServices registration tool. Used to deregister the staged app bundle in
# OUT_DIR so it never lingers as a duplicate "Allow in the Menu Bar" entry
# beside the real /Applications install (LaunchServices indexes any .app it
# sees, including this build artifact). The shipping copy installs from the
# signed .pkg; the staged bundle is only an intermediate / RM-verify input.
LSREGISTER := /System/Library/Frameworks/CoreServices.framework/Versions/A/Frameworks/LaunchServices.framework/Versions/A/Support/lsregister

# Install root depends on bundle type.
ifeq ($(BUNDLE_TYPE),saver)
INSTALL_ROOT := /Library/Screen Savers
else
INSTALL_ROOT := /Applications
endif

# Build Mach-O architecture flags. Universal is the DEFAULT and stays non-negotiable for anything
# that could plausibly run on an Intel Mac — but `?=` so a target whose requirements genuinely
# exclude them can say so in its own Makefile and have the build honour it. Citadel is the first:
# it is a Metal-heavy real-time game tuned to a 16.7 ms budget on Apple silicon, and shipping an
# x86_64 slice that has never been executed is worse than not shipping one, because the failure
# mode is a black screen rather than a refusal to launch. Set it BEFORE including this file.
ARCH_LIST ?= arm64 x86_64

# Platform target. macOS 14 minimum across the suite.
MACOS_TARGET := 14.0
SDK := $(shell xcrun --sdk macosx --show-sdk-path)

# ── Top-level targets ─────────────────────────────────────────────────────────
# All targets are .PHONY because Make cannot have a file-target whose path
# contains a space (e.g. "/Users/jonathanhollin/Desktop/Jorvik Software/...").
# Inside recipes, paths are quoted so the shell handles spaces correctly.

.PHONY: release build build-impl stamp sign notarise staple package package-zip package-pkg publish verify clean _deregister-staged _assert-bundle-icon

release: package
	@$(MAKE) --no-print-directory _deregister-staged
	@echo "✅ release: $(BUNDLE_NAME) $(VERSION) ($(BUILD_NUMBER))"

# ── build: whichever BUILD_SYSTEM applies, then deregister ───────────────────
# The three `build-impl` recipes below are per build system and only one is ever
# defined. This wrapper is the public target, and it exists so that a bare
# `gmake build` cleans up after itself the way `release` already does.
#
# Why it matters. Staging a .app anywhere Spotlight indexes registers it with
# LaunchServices, and it then shows up beside the real /Applications install:
# a second hit in Spotlight, a second entry in "Allow in the Menu Bar", and a
# way to launch the wrong binary by accident. `release` has deregistered its
# staged bundle for a long time; `build` did not, and `gmake build` is the
# canonical compile-check, so the duplicates accumulated silently. Found on
# MenuTidy 2026-09-21 after ten verification builds in a day left the artefact
# registered and Spotlight offering two MenuTidys.
#
# Deregistering does not delete anything and is best-effort, so it cannot fail a
# build. The bundle re-registers by itself if it is ever launched.
build: build-impl
	@$(MAKE) --no-print-directory _deregister-staged
	@$(MAKE) --no-print-directory _assert-bundle-icon

# ── icon assertion ────────────────────────────────────────────────────────────
# A bundle that declares CFBundleIconFile but ships no icon gets a generic
# app icon, and nothing in the build complains. Lookout 1.3.3 shipped an
# icon-less release on 2026-12-19: its AppIcon.icns was gitignored and
# generated outside the pipeline, the fresh clone never had it, and the
# root-icon copy skipped silently (KB conventions/gitignored-icon-silent-
# no-icon-release). Fail loudly instead. Scoped: only bundles that DECLARE
# CFBundleIconFile. Icon-name-only bundles (actool Assets.car) and savers do
# not declare it, so they are untouched.
_assert-bundle-icon:
	@PLIST="$(BUILT_BUNDLE)/Contents/Info.plist"; \
	ICON_KEY=$$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIconFile' "$$PLIST" 2>/dev/null || true); \
	if [[ "$$ICON_KEY" != "" && "$$ICON_KEY" != "Does not exist" ]]; then \
	  if [[ ! -e "$(BUILT_BUNDLE)/Contents/Resources/$$ICON_KEY" ]] \
	     && ! ls "$(BUILT_BUNDLE)/Contents/Resources/"*.icns >/dev/null 2>&1 \
	     && [[ ! -e "$(BUILT_BUNDLE)/Contents/Resources/Assets.car" ]]; then \
	    echo "❌ $(PRODUCT_NAME) declares CFBundleIconFile=$$ICON_KEY but the bundle has no icon:" >&2; \
	    echo "   no $(ICON_KEY), no .icns and no Assets.car under Contents/Resources." >&2; \
	    echo "   Generate or place the icon (e.g. 'make icon') and build again." >&2; \
	    exit 1; \
	  fi; \
	fi

# ── verify: check a released build, then put LaunchServices back ─────────────
#
# `xcrun stapler validate` REGISTERS the bundle it validates. Measured
# 2026-09-23 on MenuTidy as a single variable: deregister → clean, stapler
# validate → registered, deregister → clean. `codesign --verify` and
# `spctl --assess` leave it alone; stapler is the only one that does this.
#
# That is why duplicates kept coming back after ea60840 taught `build` and
# `release` to clean up after themselves. The verification pass that follows a
# release re-created exactly what the release had just removed, so nine releases
# in a day left nine build-tree bundles registered beside the real installs.
#
# The checks therefore live here, with the deregister after them, rather than
# being typed by hand each time and remembered. Same reasoning as `publish`
# creating the tag: a step you can forget is not a fix.
verify:
	@if [[ ! -d "$(INSTALLED_BUNDLE)" ]]; then
	  echo "✗ nothing to verify at $(INSTALLED_BUNDLE) — run 'gmake release' first" >&2
	  exit 1
	fi
	echo "→ verify $(BUNDLE_NAME)"
	PLIST="$(INSTALLED_BUNDLE)/Contents/Info.plist"
	echo "   version:   $$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$$PLIST")"
	echo "   build:     $$(/usr/libexec/PlistBuddy -c 'Print CFBundleVersion' "$$PLIST")"
	codesign --verify --deep --strict "$(INSTALLED_BUNDLE)"
	echo "   codesign:  ok"
	# -vv or spctl prints nothing at all on success.
	echo "   app:       $$(spctl --assess -vv --type execute "$(INSTALLED_BUNDLE)" 2>&1 | sed -n '2p')"
	xcrun stapler validate "$(INSTALLED_BUNDLE)" >/dev/null
	echo "   stapled:   ok"
	if [[ -f "$(PKG_PATH)" ]]; then
	  echo "   pkg:       $$(spctl --assess -vv --type install "$(PKG_PATH)" 2>&1 | sed -n '2p')"
	  xcrun stapler validate "$(PKG_PATH)" >/dev/null
	  echo "   pkg staple: ok"
	fi
	@$(MAKE) --no-print-directory _deregister-staged

# ── publish: the headless counterpart to Release Manager's release stage ──────
# `release` stops at a signed, notarised, stapled package on disk. Getting that
# onto GitHub is RM's job — and RM has created the tag locally as well as
# remotely since 2026-04-11 (JorvikReleaseManager aa199c3), so RM-cut releases
# stay consistent.
#
# A headless release has no such step. Hand-running `gh release create` makes
# the tag on GitHub ONLY, and the local clone silently falls a tag behind
# forever, because nothing fetches tags afterwards. Jorvik Dashboard then reads
# the stale local tag and reports an already-shipped app as "ready to release".
# Four repos had drifted this way by 2026-08-09 — ASCII Saver, Lookout,
# QuitProtect and JorvikDashboard itself.
#
# So this target does both halves in one command that cannot be half-remembered:
#
#   gmake release VERSION=1.0.4 BUILD_NUMBER=... SIGN_ID=... INSTALLER_SIGN_ID=...
#   gmake publish VERSION=1.0.4 RELEASE_NOTES=notes.md
#
# GITHUB_REPO is derived from origin so no project Makefile has to declare it.
GITHUB_REPO ?= $(shell git remote get-url origin 2>/dev/null | sed -E 's#^(git@github\.com:|https://github\.com/)##; s#\.git$$##')
DISPLAY_NAME ?= $(shell printf '%s' '$(INSTALL_NAME)' | sed -E 's/\.(app|saver)$$//')
RELEASE_NOTES ?=

publish:
	@if [[ "$(VERSION)" == "0.0.0" || -z "$(VERSION)" ]]; then
		echo "✗ publish needs an explicit VERSION (e.g. VERSION=1.0.4)" >&2; exit 1
	fi
	if [[ -z "$(GITHUB_REPO)" ]]; then
		echo "✗ could not derive GITHUB_REPO from origin — pass GITHUB_REPO=owner/name" >&2; exit 1
	fi
	# The release must point at a commit origin already has, or the tag names
	# something nobody else can fetch.
	AHEAD=$$(git rev-list --count origin/main..HEAD 2>/dev/null || echo 0)
	if [[ "$$AHEAD" != "0" ]]; then
		echo "✗ HEAD is $$AHEAD commit(s) ahead of origin/main — push before publishing" >&2; exit 1
	fi
	# Collect whatever the package stage actually produced.
	ASSETS=()
	for A in "$(ZIP_PATH)" "$(PKG_PATH)"; do
		[[ -f "$$A" ]] && ASSETS+=("$$A")
	done
	if (( $${#ASSETS[@]} == 0 )); then
		echo "✗ no assets in $(OUT_DIR) — run 'gmake release' first" >&2; exit 1
	fi
	echo "→ publish $(DISPLAY_NAME) v$(VERSION) to $(GITHUB_REPO)"
	NOTES_ARG=(--notes "Release $(VERSION)")
	if [[ -n "$(RELEASE_NOTES)" ]]; then
		if [[ ! -f "$(RELEASE_NOTES)" ]]; then
			echo "✗ RELEASE_NOTES file not found: $(RELEASE_NOTES)" >&2; exit 1
		fi
		NOTES_ARG=(--notes-file "$(RELEASE_NOTES)")
	fi
	# `< /dev/null` is intentional — see RM's PipelineEngine for the history:
	# gh can deadlock on a progress-bar pipe buffer during a multi-MB upload
	# unless stdin proves the run is non-interactive.
	gh release create "v$(VERSION)" "$${ASSETS[@]}" \
		--repo "$(GITHUB_REPO)" \
		--title "$(DISPLAY_NAME) v$(VERSION)" \
		"$${NOTES_ARG[@]}" \
		--latest < /dev/null
	# The half that kept getting forgotten. -f so re-cutting a version that was
	# deleted and rebuilt moves the local tag rather than failing.
	git tag -f "v$(VERSION)" HEAD
	echo "✅ published $(GITHUB_REPO) v$(VERSION) — local tag created"

# Pipeline order: build → stamp (pre-sign) → sign → notarise → staple → package.
# Make's prerequisite chain enforces order.

stamp: build
	@echo "→ stamp $(VERSION) ($(BUILD_NUMBER))"
	bash $(HELPERS_DIR)/stamp-version.sh "$(BUILT_BUNDLE)" "$(VERSION)" "$(BUILD_NUMBER)"
	# Multi-target: stamp each helper bundle too.
	for HELPER in $(HELPER_TARGETS); do
		HELPER_PRODUCT=$$(echo "$$HELPER" | cut -d: -f2)
		bash $(HELPERS_DIR)/stamp-version.sh "$(OUT_DIR)/$$HELPER_PRODUCT" "$(VERSION)" "$(BUILD_NUMBER)"
	done

sign: stamp
	@echo "→ sign $(PRODUCT_NAME)"
	# An embedded Sparkle must be complete, or the release installs but can never
	# install a later update ("Cannot retrieve path for auxiliary tool: Updater.app").
	# The repos' `*.app` gitignore also matches Sparkle's Updater.app, so a fresh
	# clone can carry a framework without it, and the build succeeds regardless.
	SPARKLE="$(BUILT_BUNDLE)/Contents/Frameworks/Sparkle.framework/Versions/B"
	if [[ -d "$$SPARKLE" ]]; then
		for PART in Updater.app/Contents/MacOS/Updater Autoupdate \
		            XPCServices/Installer.xpc XPCServices/Downloader.xpc; do
			if [[ ! -e "$$SPARKLE/$$PART" ]]; then
				echo "❌ Sparkle.framework in the build has no $$PART. The vendored copy"
				echo "   in this repo is incomplete. Copy a complete one in (jorvik-kb"
				echo "   tools/studio-sparkle.sh) and build again. Nothing was signed."
				exit 1
			fi
		done
	fi
	xattr -cr "$(BUILT_BUNDLE)"
	# Recursively sign every embedded framework (leaves first).
	for FW in $(EMBEDDED_FRAMEWORKS); do
		bash $(HELPERS_DIR)/sign-framework.sh "$(BUILT_BUNDLE)/Contents/Frameworks/$$FW.framework" "$(SIGN_ID)"
	done
	# Pre-sign nested signable items inside the bundle, deepest-first.
	# Two passes: bundle-style nested code, then bare Mach-O binaries.
	#
	# Pass 1 — nested .app/.xpc/.appex bundles. Covers:
	#   Contents/Library/LoginItems/<helper>.app  — ASCII Saver, MenuTidy LoginItem
	#   Contents/Helpers/<helper>.app             — ActiveSpace MouseCatcher
	#   Contents/PlugIns/<extension>.appex        — extensions, when added
	#   Contents/XPCServices/<service>.xpc        — rare; usually inside frameworks
	# Items inside *.framework/ are skipped (sign-framework.sh handled those).
	while IFS= read -r -d '' NESTED; do
		case "$$NESTED" in
			"$(BUILT_BUNDLE)") continue ;;
			*/*.framework/*) continue ;;
		esac
		# A nested bundle may need its own entitlements. Signing an XPC
		# service with none leaves it UNSANDBOXED, which for a helper that
		# exists to be more confined than its parent is worse than not
		# having the helper at all.
		NESTED_REL="$${NESTED#$(BUILT_BUNDLE)/}"
		NESTED_ENT=""
		for REC in $(NESTED_ENTITLEMENTS); do
			if [[ "$${REC%%=*}" == "$$NESTED_REL" ]]; then
				NESTED_ENT="$${REC#*=}"
			fi
		done
		if [[ -n "$$NESTED_ENT" ]]; then
			# Declared but absent is a hard failure. Falling back to an
			# unentitled signature would produce a build that looks fine,
			# passes notarisation, and quietly has no sandbox where one
			# was asked for.
			if [[ ! -f "$$NESTED_ENT" ]]; then
				echo "✗ NESTED_ENTITLEMENTS names $$NESTED_ENT for $$NESTED_REL, which does not exist" >&2
				exit 1
			fi
			echo "→ sign nested $$NESTED_REL (entitlements: $$NESTED_ENT)"
			codesign --force --sign "$(SIGN_ID)" --options runtime --timestamp \
				--entitlements "$$NESTED_ENT" "$$NESTED"
		else
			codesign --force --sign "$(SIGN_ID)" --options runtime --timestamp "$$NESTED"
		fi
	done < <(find "$(BUILT_BUNDLE)" -d \( -name '*.app' -o -name '*.xpc' -o -name '*.appex' \) -print0)
	# Pass 2 — bare Mach-O binaries placed at non-standard locations
	# (e.g. ActiveSpace's Contents/Resources/switch_helper). codesign on
	# the outer bundle treats these as opaque resources, NOT as nested
	# code, so notarisation rejects them with "binary not signed with a
	# valid Developer ID certificate". Pre-signing them here means the
	# outer seal hashes a properly-signed file.
	#
	# Skip the main executable (codesign on the bundle covers it) and
	# anything inside an already-signed sub-bundle. file(1) detection
	# avoids signing ordinary resources that happen to have +x set.
	MAIN_EXEC="$(BUILT_BUNDLE)/Contents/MacOS/$(BUNDLE_NAME)"
	while IFS= read -r -d '' BIN; do
		[[ "$$BIN" == "$$MAIN_EXEC" ]] && continue
		REL="$${BIN#$(BUILT_BUNDLE)/}"
		case "$$REL" in
			*.framework/*|*/*.framework/*) continue ;;
			*.app/*|*/*.app/*) continue ;;
			*.xpc/*|*/*.xpc/*) continue ;;
			*.appex/*|*/*.appex/*) continue ;;
		esac
		if file -b "$$BIN" 2>/dev/null | grep -q "Mach-O"; then
			codesign --force --sign "$(SIGN_ID)" --options runtime --timestamp "$$BIN"
		fi
	done < <(find "$(BUILT_BUNDLE)" -type f -print0)
	# Seal the main bundle. Entitlements file passed if set.
	if [[ -n "$(ENTITLEMENTS)" && -f "$(ENTITLEMENTS)" ]]; then
		codesign --force --sign "$(SIGN_ID)" --options runtime --timestamp \
			--entitlements "$(ENTITLEMENTS)" "$(BUILT_BUNDLE)"
	else
		codesign --force --sign "$(SIGN_ID)" --options runtime --timestamp "$(BUILT_BUNDLE)"
	fi
	# Multi-target: sign each helper bundle (no nested-helper recursion;
	# helper bundles are leaves in the suite. Add framework recursion
	# here if a future app embeds Sparkle inside a helper).
	for HELPER in $(HELPER_TARGETS); do
		HELPER_PRODUCT=$$(echo "$$HELPER" | cut -d: -f2)
		HELPER_ENT=$$(echo "$$HELPER" | cut -d: -f3)
		echo "→ sign helper $$HELPER_PRODUCT"
		xattr -cr "$(OUT_DIR)/$$HELPER_PRODUCT"
		if [[ -n "$$HELPER_ENT" && -f "$$HELPER_ENT" ]]; then
			codesign --force --sign "$(SIGN_ID)" --options runtime --timestamp \
				--entitlements "$$HELPER_ENT" "$(OUT_DIR)/$$HELPER_PRODUCT"
		else
			codesign --force --sign "$(SIGN_ID)" --options runtime --timestamp \
				"$(OUT_DIR)/$$HELPER_PRODUCT"
		fi
	done

notarise: sign
	@echo "→ notarise $(PRODUCT_NAME)"
	# Skip notarisation entirely when ad-hoc signing (no SIGN_ID set
	# meaningfully). Useful for local development; real releases pass
	# SIGN_ID through env.
	if [[ "$(SIGN_ID)" == "-" ]]; then
		echo "  (skipped: ad-hoc signed, not notarising)"
	else
		ditto -c -k --keepParent "$(BUILT_BUNDLE)" "$(NOTARIZE_ZIP)"
		xcrun notarytool submit "$(NOTARIZE_ZIP)" \
			--keychain-profile "$(NOTARY_PROFILE)" --wait --timeout 1800
		rm -f "$(NOTARIZE_ZIP)"
		# Multi-target: notarise each helper bundle too. RM's downstream
		# Verify Notarisation stage walks every target listed in the
		# catalogue and runs `stapler validate` on each, so each must
		# carry its own ticket.
		for HELPER in $(HELPER_TARGETS); do
			HELPER_PRODUCT=$$(echo "$$HELPER" | cut -d: -f2)
			HELPER_ZIP="$(OUT_DIR)/$$HELPER_PRODUCT-notarize.zip"
			echo "→ notarise helper $$HELPER_PRODUCT"
			ditto -c -k --keepParent "$(OUT_DIR)/$$HELPER_PRODUCT" "$$HELPER_ZIP"
			xcrun notarytool submit "$$HELPER_ZIP" \
				--keychain-profile "$(NOTARY_PROFILE)" --wait --timeout 1800
			rm -f "$$HELPER_ZIP"
		done
	fi

staple: notarise
	@echo "→ staple $(PRODUCT_NAME)"
	if [[ "$(SIGN_ID)" == "-" ]]; then
		echo "  (skipped: ad-hoc signed)"
	else
		xcrun stapler staple "$(BUILT_BUNDLE)"
		for HELPER in $(HELPER_TARGETS); do
			HELPER_PRODUCT=$$(echo "$$HELPER" | cut -d: -f2)
			echo "→ staple helper $$HELPER_PRODUCT"
			xcrun stapler staple "$(OUT_DIR)/$$HELPER_PRODUCT"
		done
	fi

# `package` is the dispatcher — fans out based on PACKAGE_TYPE and ALSO_SHIP_PKG.
#
# The pkg-primary branch ships BOTH assets unconditionally, and there is no
# ALSO_SHIP_ZIP to forget. For a whole release it emitted a pkg and nothing
# else, while RM's GUI path (PipelineEngine's .pkg branch) zipped the bundle
# as well — so the two release paths disagreed about what the same app ships,
# and only the GUI one was right. This branch existing at all is why the bug
# survived: nobody reads a branch they are not in.
#
# It bit Reverie 1.0.8 (2026-08-27). Its Homebrew cask fetches Reverie.zip and
# it is the one Jorvik cask without `auto_updates true`, so brew genuinely owns
# its updates. A pkg-only release would have pointed every Homebrew user at a
# 404 as soon as the tap's daily refresh regenerated the cask. It was caught by
# running `ls` on the OUT_DIR, not by anything the pipeline said: `publish`
# uploads whatever the package stage produced and is silent about what it did
# not.
#
# Unconditional rather than a per-app flag, deliberately. A flag would have to
# be set correctly in every pkg-primary Makefile, which is the same
# forget-shaped failure as the bug, and the same one `publish` was created to
# end (see the publish target's comment). The two paths agreeing by
# construction is the property worth having; the cost is that a pkg-primary app
# always carries a zip it might not strictly need, which is a few MB on a
# release page.
#
# Order is pkg then zip on purpose: `package-pkg` stages its own copy under
# _pkg_staging and leaves the stapled bundle in place, so the zip cut
# afterwards still carries a valid notarisation ticket.
package: staple
ifeq ($(PACKAGE_TYPE),pkg)
	$(MAKE) package-pkg
	$(MAKE) package-zip
else
	$(MAKE) package-zip
ifeq ($(ALSO_SHIP_PKG),true)
	$(MAKE) package-pkg
endif
endif

package-zip:
	@echo "→ package-zip $(BUNDLE_NAME).zip"
	# When INSTALL_NAME differs from PRODUCT_NAME, *copy* the bundle to
	# the install-name location rather than renaming. Two reasons:
	# (a) the .zip needs to contain the install-name bundle so users see
	#     a friendly name on extract;
	# (b) RM's downstream Verify Build / Verify Signing / Verify
	#     Notarisation stages still expect the bundle at PRODUCT_NAME
	#     (because that's what the catalogue's target.productName says).
	# Cost is a few MB of extra disk during the build, which gets cleaned
	# at the end of the pipeline anyway.
	if [[ "$(INSTALL_NAME)" != "$(PRODUCT_NAME)" ]]; then
		rm -rf "$(INSTALLED_BUNDLE)"
		cp -R "$(BUILT_BUNDLE)" "$(INSTALLED_BUNDLE)"
	fi
	rm -f "$(ZIP_PATH)"
	cd "$(OUT_DIR)" && ditto -c -k --keepParent "$(INSTALL_NAME)" "$(BUNDLE_NAME).zip"
	# Verify the zip's signature survives a roundtrip extract.
	rm -rf "$(OUT_DIR)/_verify"
	mkdir -p "$(OUT_DIR)/_verify"
	ditto -x -k "$(ZIP_PATH)" "$(OUT_DIR)/_verify"
	codesign -v "$(OUT_DIR)/_verify/$(INSTALL_NAME)"
	rm -rf "$(OUT_DIR)/_verify"

package-pkg:
	@echo "→ package-pkg $(BUNDLE_NAME).pkg"
	rm -f "$(PKG_PATH)"
	# Materialise the postinstall script with substitutions, then build the pkg.
	rm -rf "$(OUT_DIR)/_pkg_scripts"
	mkdir -p "$(OUT_DIR)/_pkg_scripts"
	sed \
		-e 's|{{INSTALL_ROOT}}|$(INSTALL_ROOT)|g' \
		-e 's|{{PRODUCT_NAME}}|$(PRODUCT_NAME)|g' \
		-e 's|{{INSTALL_NAME}}|$(INSTALL_NAME)|g' \
		"$(HELPERS_DIR)/pkg-postinstall.sh.template" > "$(OUT_DIR)/_pkg_scripts/postinstall"
	chmod +x "$(OUT_DIR)/_pkg_scripts/postinstall"
ifdef DISTRIBUTION_XML
	# Multi-component installer (ASCII Saver pattern). Build a component
	# pkg for the main bundle and each helper, then productbuild combines
	# them via Distribution.xml. The package-id and filename of each
	# component must match the <pkg-ref> entries in Distribution.xml.
	#
	# Main component pkg.
	if [[ -z "$(PKG_MAIN_IDENTIFIER)" ]]; then
		echo "ERROR: PKG_MAIN_IDENTIFIER required when DISTRIBUTION_XML is set"
		exit 1
	fi
	if [[ -z "$(PKG_MAIN_FILENAME)" ]]; then
		echo "ERROR: PKG_MAIN_FILENAME required when DISTRIBUTION_XML is set"
		exit 1
	fi
	echo "→ pkgbuild main $(PKG_MAIN_FILENAME) ($(PKG_MAIN_IDENTIFIER))"
	rm -f "$(OUT_DIR)/$(PKG_MAIN_FILENAME)"
	# Same staging pattern as the single-component branch below: `pkgbuild
	# --component` defaults to BundleIsRelocatable=YES, and the Installer
	# then searches the volumes for a bundle carrying the same ID and
	# installs over THAT instead of --install-location. Stage the bundle
	# into a clean dir, generate a component plist via --analyze, force
	# BundleIsRelocatable=NO, and build with --root.
	MAIN_STAGING="$(OUT_DIR)/_pkg_staging_main"
	MAIN_COMPONENT_PLIST="$(OUT_DIR)/_pkg_component_main.plist"
	rm -rf "$$MAIN_STAGING" "$$MAIN_COMPONENT_PLIST"
	mkdir -p "$$MAIN_STAGING"
	cp -R "$(BUILT_BUNDLE)" "$$MAIN_STAGING/"
	pkgbuild --analyze --root "$$MAIN_STAGING" "$$MAIN_COMPONENT_PLIST"
	plutil -replace 0.BundleIsRelocatable -bool NO "$$MAIN_COMPONENT_PLIST"
	if [[ -n "$(PKG_MAIN_SCRIPTS)" && -d "$(PKG_MAIN_SCRIPTS)" ]]; then
		pkgbuild --root "$$MAIN_STAGING" \
			--component-plist "$$MAIN_COMPONENT_PLIST" \
			--identifier "$(PKG_MAIN_IDENTIFIER)" \
			--version "$(VERSION)" \
			--install-location "$(INSTALL_ROOT)" \
			--scripts "$(PKG_MAIN_SCRIPTS)" \
			"$(OUT_DIR)/$(PKG_MAIN_FILENAME)"
	else
		pkgbuild --root "$$MAIN_STAGING" \
			--component-plist "$$MAIN_COMPONENT_PLIST" \
			--identifier "$(PKG_MAIN_IDENTIFIER)" \
			--version "$(VERSION)" \
			--install-location "$(INSTALL_ROOT)" \
			"$(OUT_DIR)/$(PKG_MAIN_FILENAME)"
	fi
	rm -rf "$$MAIN_STAGING" "$$MAIN_COMPONENT_PLIST"
	# Helper component pkgs. Same staging pattern per helper.
	for HELPER in $(HELPER_TARGETS); do
		HELPER_PRODUCT=$$(echo "$$HELPER" | cut -d: -f2)
		HELPER_PKG_ID=$$(echo "$$HELPER" | cut -d: -f4)
		HELPER_PKG_FILE=$$(echo "$$HELPER" | cut -d: -f5)
		case "$$HELPER_PRODUCT" in
			*.saver) HELPER_INSTALL_ROOT="/Library/Screen Savers" ;;
			*) HELPER_INSTALL_ROOT="/Applications" ;;
		esac
		echo "→ pkgbuild helper $$HELPER_PKG_FILE ($$HELPER_PKG_ID)"
		rm -f "$(OUT_DIR)/$$HELPER_PKG_FILE"
		HELPER_STAGING="$(OUT_DIR)/_pkg_staging_helper"
		HELPER_COMPONENT_PLIST="$(OUT_DIR)/_pkg_component_helper.plist"
		rm -rf "$$HELPER_STAGING" "$$HELPER_COMPONENT_PLIST"
		mkdir -p "$$HELPER_STAGING"
		cp -R "$(OUT_DIR)/$$HELPER_PRODUCT" "$$HELPER_STAGING/"
		pkgbuild --analyze --root "$$HELPER_STAGING" "$$HELPER_COMPONENT_PLIST"
		plutil -replace 0.BundleIsRelocatable -bool NO "$$HELPER_COMPONENT_PLIST"
		pkgbuild --root "$$HELPER_STAGING" \
			--component-plist "$$HELPER_COMPONENT_PLIST" \
			--identifier "$$HELPER_PKG_ID" \
			--version "$(VERSION)" \
			--install-location "$$HELPER_INSTALL_ROOT" \
			"$(OUT_DIR)/$$HELPER_PKG_FILE"
		rm -rf "$$HELPER_STAGING" "$$HELPER_COMPONENT_PLIST"
	done
	# Combine via productbuild. --resources points at Welcome.html etc.
	PB_RESOURCES_FLAG=""
	if [[ -n "$(PKG_RESOURCES)" && -d "$(PKG_RESOURCES)" ]]; then
		PB_RESOURCES_FLAG="--resources $(PKG_RESOURCES)"
	elif [[ -n "$(dir $(DISTRIBUTION_XML))" && -d "$(dir $(DISTRIBUTION_XML))" ]]; then
		PB_RESOURCES_FLAG="--resources $(dir $(DISTRIBUTION_XML))"
	fi
	productbuild --distribution "$(DISTRIBUTION_XML)" \
		--package-path "$(OUT_DIR)" \
		$$PB_RESOURCES_FLAG \
		"$(PKG_PATH).unsigned"
	# Strip the now-redundant component pkgs so RM's release-stage glob
	# only finds the outer .pkg as a release asset.
	rm -f "$(OUT_DIR)/$(PKG_MAIN_FILENAME)"
	for HELPER in $(HELPER_TARGETS); do
		HELPER_PKG_FILE=$$(echo "$$HELPER" | cut -d: -f5)
		rm -f "$(OUT_DIR)/$$HELPER_PKG_FILE"
	done
else
	# Single-component pkg, non-relocatable.
	#
	# `pkgbuild --component <bundle>` defaults to BundleIsRelocatable=YES.
	# At install time the macOS Installer then searches the user's
	# volumes (via LaunchServices/Spotlight) for any existing bundle
	# carrying our bundle ID and installs over THAT location instead
	# of --install-location. For an app the user has only ever built
	# locally on their Desktop, that means the .pkg silently installs
	# into the dev tree — /Applications stays empty, Spotlight finds
	# the wrong copy, and the macOS Installer also throws a TCC
	# prompt for Desktop access during the volume search.
	#
	# Stage the bundle into a clean dir, generate a component plist
	# via --analyze, force BundleIsRelocatable=NO, and build with
	# --root. The pkg now lands exactly where INSTALL_ROOT says.
	# The multi-component / DISTRIBUTION_XML branch above uses the same
	# pattern for its main and helper components (open-follow-ups §14,
	# fixed 2026-12-19).
	BUNDLE_FOR_PKG="$(BUILT_BUNDLE)"
	if [[ -d "$(INSTALLED_BUNDLE)" && "$(INSTALL_NAME)" != "$(PRODUCT_NAME)" ]]; then
		BUNDLE_FOR_PKG="$(INSTALLED_BUNDLE)"
	fi
	PKG_STAGING="$(OUT_DIR)/_pkg_staging"
	PKG_COMPONENT_PLIST="$(OUT_DIR)/_pkg_component.plist"
	rm -rf "$$PKG_STAGING" "$$PKG_COMPONENT_PLIST"
	mkdir -p "$$PKG_STAGING"
	cp -R "$$BUNDLE_FOR_PKG" "$$PKG_STAGING/"
	pkgbuild --analyze --root "$$PKG_STAGING" "$$PKG_COMPONENT_PLIST"
	plutil -replace 0.BundleIsRelocatable -bool NO "$$PKG_COMPONENT_PLIST"
	pkgbuild --root "$$PKG_STAGING" \
		--component-plist "$$PKG_COMPONENT_PLIST" \
		--identifier "$(BUNDLE_ID)" \
		--version "$(VERSION)" \
		--install-location "$(INSTALL_ROOT)" \
		--scripts "$(OUT_DIR)/_pkg_scripts" \
		"$(PKG_PATH).unsigned"
	rm -rf "$$PKG_STAGING" "$$PKG_COMPONENT_PLIST"
endif
	# productsign with Developer ID Installer.
	if [[ -n "$(INSTALLER_SIGN_ID)" ]]; then
		productsign --sign "$(INSTALLER_SIGN_ID)" "$(PKG_PATH).unsigned" "$(PKG_PATH)"
		rm -f "$(PKG_PATH).unsigned"
	else
		mv "$(PKG_PATH).unsigned" "$(PKG_PATH)"
	fi
	# Notarise + staple the .pkg itself (separate submission from the bundle).
	if [[ "$(SIGN_ID)" == "-" || -z "$(INSTALLER_SIGN_ID)" ]]; then
		echo "  (pkg notarisation skipped: not signed for distribution)"
	else
		xcrun notarytool submit "$(PKG_PATH)" \
			--keychain-profile "$(NOTARY_PROFILE)" --wait --timeout 1800
		xcrun stapler staple "$(PKG_PATH)"
	fi
	rm -rf "$(OUT_DIR)/_pkg_scripts"

# Deregister the staged app bundle(s) from LaunchServices so the build artifact
# doesn't linger as a duplicate "Allow in the Menu Bar" entry beside the real
# /Applications install. Best-effort — never fails the build. Invoked at the end
# of `release` (deregister only: RM's post-build Verify stages still read the
# staged bundle, so we must NOT delete it there) and as a `clean` prerequisite
# (deregister first, then clean deletes the files — so no phantom registration
# is left behind, unlike a bare rm).
_deregister-staged:
	@if [ -x "$(LSREGISTER)" ]; then
	  for b in "$(BUILT_BUNDLE)" "$(INSTALLED_BUNDLE)"; do
	    if [ -d "$$b" ]; then "$(LSREGISTER)" -u "$$b" >/dev/null 2>&1 || true; fi
	  done
	  for HELPER in $(HELPER_TARGETS); do
	    HP=$$(echo "$$HELPER" | cut -d: -f2)
	    if [ -d "$(OUT_DIR)/$$HP" ]; then "$(LSREGISTER)" -u "$(OUT_DIR)/$$HP" >/dev/null 2>&1 || true; fi
	  done
	  # Nested .apps too. An embedded Sparkle carries Updater.app inside its
	  # framework, and that registers in its own right: deregistering only the
	  # outer bundle leaves a stray "Updater" behind. Found 2026-09-23 with
	  # twenty of them across the estate, one per Sparkle-using repo.
	  for b in "$(BUILT_BUNDLE)" "$(INSTALLED_BUNDLE)" "$(CURDIR)"; do
	    if [ -d "$$b" ]; then
	      while IFS= read -r nested; do
	        [ -n "$$nested" ] && "$(LSREGISTER)" -u "$$nested" >/dev/null 2>&1 || true
	      done < <(find "$$b" -name '*.app' -path '*.framework/*' -maxdepth 8 2>/dev/null)
	    fi
	  done
	  echo "→ deregistered staged bundle(s) from LaunchServices"
	fi

clean: _deregister-staged
	rm -rf "$(OUT_DIR)/$(PRODUCT_NAME)" "$(OUT_DIR)/$(INSTALL_NAME)" \
		"$(ZIP_PATH)" "$(PKG_PATH)" "$(NOTARIZE_ZIP)" \
		"$(OUT_DIR)/_pkg_scripts" "$(OUT_DIR)/_pkg_staging" \
		"$(OUT_DIR)/_pkg_component.plist" "$(OUT_DIR)/_verify"
	# Multi-target detritus.
	if [[ -n "$(PKG_MAIN_FILENAME)" ]]; then
		rm -f "$(OUT_DIR)/$(PKG_MAIN_FILENAME)"
	fi
	for HELPER in $(HELPER_TARGETS); do
		HELPER_PRODUCT=$$(echo "$$HELPER" | cut -d: -f2)
		HELPER_PKG_FILE=$$(echo "$$HELPER" | cut -d: -f5)
		rm -rf "$(OUT_DIR)/$$HELPER_PRODUCT" \
			"$(OUT_DIR)/$$HELPER_PRODUCT-notarize.zip" \
			"$(OUT_DIR)/$$HELPER_PKG_FILE"
	done

# ── Build dispatch ────────────────────────────────────────────────────────────
# The actual `build` target dispatches by BUILD_SYSTEM. swiftc gets the most
# elaborate handling because it has the most variation (frameworks, embedded
# frameworks, JorvikKit, multi-arch lipo). xcode/spm are thinner shells over
# the underlying tools.

ifeq ($(BUILD_SYSTEM),swiftc)

# Source list: project sources + JorvikKit auto-glob (load-bearing — see
# SpaceMan v1.0.0 incident in PipelineEngine.swift comments). Filter out
# generate_icon.swift which is a build-time tool, never compiled in.
SWIFT_ALL_SOURCES := $(filter-out generate_icon.swift, $(SWIFT_SOURCES))
JORVIKKIT_SOURCES := $(wildcard JorvikKit/*.swift)

# Framework flags: standard frameworks + embedded.
FRAMEWORK_FLAGS := $(foreach fw,$(SWIFT_FRAMEWORKS),-framework $(fw))
ifneq ($(strip $(EMBEDDED_FRAMEWORKS)),)
FRAMEWORK_FLAGS += $(foreach fw,$(EMBEDDED_FRAMEWORKS),-framework $(fw)) \
                   -F "$(CURDIR)" -Xlinker -rpath -Xlinker '@executable_path/../Frameworks'
endif

# Saver bundles need -emit-library; .app bundles default to executable.
ifeq ($(BUNDLE_TYPE),saver)
SWIFTC_OUTPUT_FLAGS := -emit-library -module-name $(BUNDLE_NAME)
else
SWIFTC_OUTPUT_FLAGS :=
endif

# Compile-time defines present in local / ad-hoc dev builds but STRIPPED from
# signed release builds. An app opts in by listing define names in DEV_ONLY_DEFINES
# (empty by default → no effect for apps that don't set it). The ad-hoc SIGN_ID "-"
# is the reliable "this is not a signed release" signal (the same test the sign
# step uses), so this keeps e.g. test-harness entry points out of shipped binaries.
ifeq ($(SIGN_ID),-)
DEV_DEFINE_FLAGS := $(foreach d,$(DEV_ONLY_DEFINES),-D $(d))
else
DEV_DEFINE_FLAGS :=
endif

build-impl:
	@echo "→ build $(PRODUCT_NAME) (swiftc, universal)"
	@mkdir -p "$(BUILT_BUNDLE)/Contents/MacOS" "$(BUILT_BUNDLE)/Contents/Resources"
	# Per-arch compile, then lipo. arm64 first, x86_64 second, then merge.
	for ARCH in $(ARCH_LIST); do
		swiftc -O -target $$ARCH-apple-macos$(MACOS_TARGET) \
			$(SWIFTC_OUTPUT_FLAGS) $(DEV_DEFINE_FLAGS) \
			-o "$(BUILT_BUNDLE)/Contents/MacOS/$(BUNDLE_NAME)_$$ARCH" \
			$(SWIFT_ALL_SOURCES) $(JORVIKKIT_SOURCES) \
			$(FRAMEWORK_FLAGS)
	done
	# Merge whatever ARCH_LIST actually built, rather than naming the two slices: a single-arch
	# target used to reach here and fail on a missing x86_64 file. `lipo -create` with one input
	# writes a thin binary, which is exactly right for an Apple-silicon-only target.
	lipo -create $(foreach A,$(ARCH_LIST),"$(BUILT_BUNDLE)/Contents/MacOS/$(BUNDLE_NAME)_$(A)") \
		-output "$(BUILT_BUNDLE)/Contents/MacOS/$(BUNDLE_NAME)"
	rm -f $(foreach A,$(ARCH_LIST),"$(BUILT_BUNDLE)/Contents/MacOS/$(BUNDLE_NAME)_$(A)")
	# Info.plist: project's Info.plist is the source of truth for everything
	# except CFBundleShortVersionString and CFBundleVersion (which `stamp`
	# overwrites pre-sign). Path is configurable via INFO_PLIST.
	cp "$(INFO_PLIST)" "$(BUILT_BUNDLE)/Contents/Info.plist"
	# Resources: copy everything from Resources/ if it exists (Daily News
	# broke without this). Excludes the .iconset intermediate dir.
	if [[ -d Resources ]]; then
		# Mirror each top-level Resources item into the bundle, removing the bundle's
		# copy FIRST so a renamed or deleted asset can't linger from an earlier build
		# (a stale sample once caused an intermittent missing sound). Generated files
		# like the icon and Assets.car live outside Resources/ and are left untouched.
		find Resources -mindepth 1 -maxdepth 1 ! -name "*.iconset" -print0 | while IFS= read -r -d '' item; do
			dest="$(BUILT_BUNDLE)/Contents/Resources/$$(basename "$$item")"
			rm -rf "$$dest"
			cp -R "$$item" "$$dest"
		done
	fi
	# Two project layouts exist for the icon:
	#   (a) icon under Resources/ (Reverie, Daily News) — handled above
	#   (b) icon at project root (MenuTidy and most other public apps)
	# This handles (b) — copy root-level ICON_FILE if not already in place.
	# Copy when absent OR when it has changed. "Only if absent" was a real trap:
	# once any icon was in the bundle, editing the source icon and rebuilding
	# silently shipped the OLD one, with a clean build log and no warning.
	if [[ -f "$(ICON_FILE)" ]] && ! cmp -s "$(ICON_FILE)" "$(BUILT_BUNDLE)/Contents/Resources/$(ICON_FILE)"; then
		cp "$(ICON_FILE)" "$(BUILT_BUNDLE)/Contents/Resources/$(ICON_FILE)"
	fi
	# Embed frameworks.
	for FW in $(EMBEDDED_FRAMEWORKS); do
		mkdir -p "$(BUILT_BUNDLE)/Contents/Frameworks"
		# Remove any previous copy first. `cp -R` onto an existing framework mixes
		# stale files with fresh ones, and fails outright when the layout changed
		# between versions (Sparkle 2.9.1 → 2.11.0: SUUpdatePermissionPrompt.nib
		# went from a directory to a file, so the copy died "Is a directory").
		rm -rf "$(BUILT_BUNDLE)/Contents/Frameworks/$$FW.framework"
		cp -R "$$FW.framework" "$(BUILT_BUNDLE)/Contents/Frameworks/"
	done

endif  # swiftc

ifeq ($(BUILD_SYSTEM),xcode)

build-impl:
	@echo "→ build $(PRODUCT_NAME) (xcodebuild, universal)"
	# Strip stray com.apple.quarantine xattrs from vendored frameworks
	# (Safari downloads attach this; it silently corrupts signatures).
	# Errors suppressed because the recursion hits read-only .git/objects/
	# entries; we only care about the source tree's actual files.
	xattr -cr "$(CURDIR)" 2>/dev/null || true
	# xcodebuild's stricter sandbox in Xcode 26+ flags artefacts in any
	# previously-used CONFIGURATION_BUILD_DIR that isn't part of the
	# current build's outputs as "Stale file outside allowed root paths".
	# Pre-build cleanup handles the cases under our control:
	#
	#   (a) other project-root build dirs (the legacy `_BuildOutput/` from
	#       before we moved to `.build/`, or a project-local `.build/`
	#       left behind by a `gmake build` when RM is now invoking with a
	#       temp OUT_DIR);
	#   (b) the project's `~/Library/Developer/Xcode/DerivedData/<name>-*`
	#       manifest, which xcodebuild uses to remember past output
	#       locations across invocations.
	#
	# That leaves a separate residual class of warnings: xcodebuild tracks
	# at least one prior CONFIGURATION_BUILD_DIR in some path we have not
	# been able to identify (not LS, not DerivedData, not /Library, not
	# any service we can find — verified empirically while debugging the
	# ASCII Saver helper-target build). Killing services, sweeping LS,
	# and wiping DerivedData all leave the warnings intact. They are
	# cosmetic — every documented build output lands at the current
	# OUT_DIR — so the build target filters this warning class out of
	# xcodebuild's stdout/stderr below. It ALSO drops the unrelated
	# "iOSSimulator … SimServiceContext … CoreSimulator is out of date …
	# Simulator device support disabled" line xcodebuild emits when the
	# on-disk CoreSimulator is older than the active Xcode/CLT — harmless
	# for our macOS-only builds (clears at the source on reboot / after an
	# Xcode update finishes installing components). All other warnings and
	# errors pass through unchanged, and `.SHELLFLAGS … -o pipefail` keeps
	# xcodebuild's real exit code intact through the awk filter.
	#
	# Cost of the cleanup itself: this xcode build can't reuse incremental
	# caching — full rebuild every time. For the six Jorvik xcode projects
	# that's seconds, not minutes.
	for STALE_DIR in "$(CURDIR)/_BuildOutput" "$(CURDIR)/.build"; do
		if [[ -d "$$STALE_DIR" && "$(OUT_DIR)" != "$$STALE_DIR" ]]; then
			rm -rf "$$STALE_DIR"
		fi
	done
	rm -rf "$(HOME)/Library/Developer/Xcode/DerivedData/$(basename $(notdir $(XCODE_PROJECT)))-"*
	rm -rf "$(OUT_DIR)"
	mkdir -p "$(OUT_DIR)"
	xcodebuild -project "$(XCODE_PROJECT)" \
		-scheme "$(XCODE_SCHEME)" \
		-configuration Release \
		CONFIGURATION_BUILD_DIR="$(OUT_DIR)" \
		CODE_SIGNING_ALLOWED=NO \
		ARCHS='arm64 x86_64' \
		ONLY_ACTIVE_ARCH=NO \
		build 2>&1 | awk '!/warning: Stale file .* is located outside of the allowed root paths\./ && !/SimServiceContext sharedServiceContextForDeveloperDir/'
	# Multi-target build: also compile each helper target into the same
	# output dir. Helper records are colon-delimited; field 1 is the
	# Xcode target name, field 2 is the productName for verification.
	for HELPER in $(HELPER_TARGETS); do
		HELPER_TARGET=$$(echo "$$HELPER" | cut -d: -f1)
		HELPER_PRODUCT=$$(echo "$$HELPER" | cut -d: -f2)
		echo "→ build helper $$HELPER_PRODUCT (xcodebuild target $$HELPER_TARGET)"
		xcodebuild -project "$(XCODE_PROJECT)" \
			-target "$$HELPER_TARGET" \
			-configuration Release \
			CONFIGURATION_BUILD_DIR="$(OUT_DIR)" \
			CODE_SIGNING_ALLOWED=NO \
			ARCHS='arm64 x86_64' \
			ONLY_ACTIVE_ARCH=NO \
			build 2>&1 | awk '!/warning: Stale file .* is located outside of the allowed root paths\./ && !/SimServiceContext sharedServiceContextForDeveloperDir/'
		if [[ ! -d "$(OUT_DIR)/$$HELPER_PRODUCT" ]]; then
			echo "ERROR: helper build did not produce $$HELPER_PRODUCT in $(OUT_DIR)"
			exit 1
		fi
	done
	# Strip xcodebuild detritus.
	rm -rf "$(OUT_DIR)"/*.swiftmodule "$(OUT_DIR)"/*.dSYM

endif  # xcode

ifeq ($(BUILD_SYSTEM),spm)

# When the project vendors any framework under EMBEDDED_FRAMEWORKS (Sparkle
# is the only current case), forward search-path + rpath flags to BOTH
# swiftc and ld so `import <Name>` resolves at compile time and ld can
# find <Name>.framework on disk at link time. The actual `-framework <Name>`
# linker directive is contributed automatically by Swift's auto-link
# mechanism — explicit `-framework` flags here would be redundant and
# made ld fail "framework not found" before auto-link's own flags ran.
ifneq ($(strip $(EMBEDDED_FRAMEWORKS)),)
SPM_EMBED_FLAGS := -Xswiftc -F -Xswiftc "$(CURDIR)" \
                   -Xlinker -F -Xlinker "$(CURDIR)" \
                   -Xlinker -rpath -Xlinker @executable_path/../Frameworks
else
SPM_EMBED_FLAGS :=
endif

build-impl:
	@echo "→ build $(PRODUCT_NAME) (swift build, universal)"
	swift build -c release --arch arm64 --arch x86_64 \
		--product "$(SPM_PRODUCT)" $(SPM_EMBED_FLAGS)
	mkdir -p "$(BUILT_BUNDLE)/Contents/MacOS" "$(BUILT_BUNDLE)/Contents/Resources"
	# Universal binary at .build/apple/...; fall back to single-arch path
	# if SPM hasn't laid out the universal directory for some reason.
	if [[ -f ".build/apple/Products/Release/$(SPM_PRODUCT)" ]]; then
		cp ".build/apple/Products/Release/$(SPM_PRODUCT)" \
			"$(BUILT_BUNDLE)/Contents/MacOS/$(BUNDLE_NAME)"
	else
		cp ".build/release/$(SPM_PRODUCT)" \
			"$(BUILT_BUNDLE)/Contents/MacOS/$(BUNDLE_NAME)"
	fi
	cp "$(INFO_PLIST)" "$(BUILT_BUNDLE)/Contents/Info.plist"
	if [[ -d Resources ]]; then
		# Mirror each Resources item, pruning the bundle's stale copy first (see the
		# swiftc build path above for the rationale). Generated files are left alone.
		find Resources -mindepth 1 -maxdepth 1 ! -name "*.iconset" ! -name "Info.plist" -print0 | while IFS= read -r -d '' item; do
			dest="$(BUILT_BUNDLE)/Contents/Resources/$$(basename "$$item")"
			rm -rf "$$dest"
			cp -R "$$item" "$$dest"
		done
	fi
	# Project-root icon fallback (see swiftc block for rationale).
	# Copy when absent OR when it has changed. "Only if absent" was a real trap:
	# once any icon was in the bundle, editing the source icon and rebuilding
	# silently shipped the OLD one, with a clean build log and no warning.
	if [[ -f "$(ICON_FILE)" ]] && ! cmp -s "$(ICON_FILE)" "$(BUILT_BUNDLE)/Contents/Resources/$(ICON_FILE)"; then
		cp "$(ICON_FILE)" "$(BUILT_BUNDLE)/Contents/Resources/$(ICON_FILE)"
	fi
	for FW in $(EMBEDDED_FRAMEWORKS); do
		mkdir -p "$(BUILT_BUNDLE)/Contents/Frameworks"
		# Remove any previous copy first, same reason as the swiftc path above.
		rm -rf "$(BUILT_BUNDLE)/Contents/Frameworks/$$FW.framework"
		cp -R "$$FW.framework" "$(BUILT_BUNDLE)/Contents/Frameworks/"
	done

endif  # spm
