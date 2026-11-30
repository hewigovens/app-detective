set shell := ["bash", "-lc"]
set export

default:
	@just --list

PROJECT := "AppDetective/AppDetective.xcodeproj"
SCHEME := "AppDetective"
CLI_SCHEME := "appdetective-cli"
APP_BUNDLE := "AppDetective.app"
RUN_DERIVED_DATA := "build/DerivedData"
ARCHIVE_DIR := "build/archive"
EXPORT_DIR := "build/export"
DIST_DIR := "build/dist"
# CI runners launch the unsigned UI test runner; a local Mac kills it, so local tests sign with the development team.
TEST_SIGNING := if env("CI", "") == "true" { "CODE_SIGNING_ALLOWED=NO" } else { "-allowProvisioningUpdates" }

# Build the project (Debug) using xcbeautify
build:
	set -o pipefail && xcodebuild -project {{PROJECT}} -scheme {{SCHEME}} build CODE_SIGNING_ALLOWED=NO | xcbeautify

# Run tests using xcbeautify
test:
	set -o pipefail && xcodebuild -project {{PROJECT}} -scheme {{SCHEME}} test {{TEST_SIGNING}} | xcbeautify

# Clean build artifacts
clean:
	set -o pipefail && xcodebuild -project {{PROJECT}} -scheme {{SCHEME}} clean CODE_SIGNING_ALLOWED=NO | xcbeautify

# Build the CLI (`appdetective`) into build/DerivedData.
build-cli:
	set -o pipefail && xcodebuild \
	  -project {{PROJECT}} \
	  -scheme {{CLI_SCHEME}} \
	  -configuration Debug \
	  -derivedDataPath {{RUN_DERIVED_DATA}} \
	  build CODE_SIGNING_ALLOWED=NO | xcbeautify
	@echo "Built: {{RUN_DERIVED_DATA}}/Build/Products/Debug/appdetective"

# Run the CLI against a single .app bundle: `just detect /Applications/Safari.app`.
detect app_path:
	#!/usr/bin/env bash
	set -euo pipefail
	just build-cli
	"{{RUN_DERIVED_DATA}}/Build/Products/Debug/appdetective" "{{app_path}}"

# Build and launch the macOS app from the CLI.
run:
	#!/usr/bin/env bash
	set -euxo pipefail
	rm -rf {{RUN_DERIVED_DATA}}
	xcodebuild \
	  -project {{PROJECT}} \
	  -scheme {{SCHEME}} \
	  -configuration Debug \
	  -derivedDataPath {{RUN_DERIVED_DATA}} \
	  build CODE_SIGNING_ALLOWED=NO | xcbeautify
	open "{{RUN_DERIVED_DATA}}/Build/Products/Debug/{{APP_BUNDLE}}"

# Archive the app for distribution.
archive version:
	#!/usr/bin/env bash
	set -euxo pipefail
	mkdir -p {{ARCHIVE_DIR}}
	xcodebuild \
	  -project {{PROJECT}} \
	  -scheme {{SCHEME}} \
	  -configuration Release \
	  -archivePath {{ARCHIVE_DIR}}/AppDetective-{{version}}.xcarchive \
	  archive | xcbeautify

# Export the .app bundle from the archive into build/export.
export version:
	#!/usr/bin/env bash
	set -euxo pipefail
	rm -rf "{{EXPORT_DIR}}/AppDetective-{{version}}"
	mkdir -p "{{EXPORT_DIR}}/AppDetective-{{version}}"
	# Export with proper signing using exportOptions.plist
	xcodebuild -exportArchive \
	  -archivePath "{{ARCHIVE_DIR}}/AppDetective-{{version}}.xcarchive" \
	  -exportPath "{{EXPORT_DIR}}/AppDetective-{{version}}" \
	  -exportOptionsPlist config/exportOptions.plist | xcbeautify

# Create a zip from the exported .app bundle.
zip version:
	#!/usr/bin/env bash
	set -euxo pipefail
	zip_path="{{DIST_DIR}}/AppDetective-{{version}}.zip"
	bash scripts/package-release-zip.sh "{{EXPORT_DIR}}/AppDetective-{{version}}/{{APP_BUNDLE}}" "$zip_path"
	bash scripts/verify-release-archive.sh "$zip_path" notarized

# Create a GitHub draft release from releases/<version>.md.
create-release version:
	#!/usr/bin/env bash
	set -euo pipefail
	notes_path="releases/{{version}}.md"
	if gh release view {{version}} &>/dev/null; then
		echo "Release {{version}} already exists"
	else
		echo "Creating release {{version}} from $notes_path"
		gh release create {{version}} --draft --title "{{version}}" --notes-file "$notes_path"
	fi

# Notarize the exported app bundle (NOTARY_PROFILE env overrides keychain profile, default: notarytool).
notarize version:
	#!/usr/bin/env bash
	set -euxo pipefail
	notary_profile="${NOTARY_PROFILE:-notarytool}"
	app_path="{{EXPORT_DIR}}/AppDetective-{{version}}/{{APP_BUNDLE}}"
	if [ ! -d "$app_path" ]; then
		echo "App bundle not found at $app_path" >&2
		exit 1
	fi
	# Create a temporary zip for notarization
	temp_dir="$(mktemp -d)"
	trap 'rm -rf "$temp_dir"' EXIT
	temp_zip="$temp_dir/AppDetective.zip"
	echo "Creating temporary zip for notarization..."
	bash scripts/package-release-zip.sh "$app_path" "$temp_zip"
	echo "Submitting app for notarization with profile ${notary_profile}..."
	xcrun notarytool submit "$temp_zip" --keychain-profile "$notary_profile" --wait
	echo "Stapling notarization ticket to app..."
	xcrun stapler staple "$app_path"
	xcrun stapler validate "$app_path"

# Upload the zip to the GitHub release.
upload-release version:
	#!/usr/bin/env bash
	set -euxo pipefail
	zip_path="{{DIST_DIR}}/AppDetective-{{version}}.zip"
	if [ ! -f "$zip_path" ]; then
		echo "Zip file not found at $zip_path" >&2
		exit 1
	fi
	echo "Uploading $zip_path to release {{version}}"
	gh release upload {{version}} "$zip_path" --clobber

# Generate Sparkle ED25519 signature and update the appcast.
update-appcast version:
	#!/usr/bin/env bash
	set -euxo pipefail
	zip_path="{{DIST_DIR}}/AppDetective-{{version}}.zip"
	if [ ! -f "$zip_path" ]; then
		echo "Zip file not found at $zip_path" >&2
		exit 1
	fi
	info=$(unzip -p "$zip_path" "{{APP_BUNDLE}}/Contents/Info.plist" | plutil -convert json -o - -)
	build_number=$(jq -er '.CFBundleVersion' <<< "$info")
	minimum_system_version=$(jq -er '.LSMinimumSystemVersion' <<< "$info")
	jq -e --arg version "{{version}}" '.CFBundleShortVersionString == $version' <<< "$info" >/dev/null
	sparkle_bin="${SPARKLE_SIGN_UPDATE:-}"
	if [ -z "$sparkle_bin" ]; then
		# Newest first, so a stale Sparkle from another project's DerivedData isn't picked.
		sparkle_bin=$(ls -t ~/Library/Developer/Xcode/DerivedData/*/SourcePackages/artifacts/sparkle/Sparkle/bin/sign_update 2>/dev/null | head -1)
	fi
	if [ -z "$sparkle_bin" ] || [ ! -x "$sparkle_bin" ]; then
		echo "Could not locate Sparkle sign_update. Set SPARKLE_SIGN_UPDATE or run 'just build' first." >&2
		exit 1
	fi
	sign_output=$("$sparkle_bin" "$zip_path" 2>&1) || {
		echo "Error: Sparkle sign_update failed: $sign_output" >&2
		exit 1
	}
	sig=$(printf '%s' "$sign_output" | grep -o 'sparkle:edSignature="[^"]*"' | cut -d'"' -f2 || true)
	if [ -z "$sig" ]; then
		echo "Error: no Sparkle edSignature in sign_update output: $sign_output" >&2
		exit 1
	fi
	python3 scripts/update-appcast.py "{{version}}" "$build_number" "$zip_path" "docs/appcast.xml" "$sig" "$minimum_system_version"

# Build a Release .app locally with ad-hoc signing and produce a zip + sha256.
# No notarization, no network calls — sanity-check a release candidate.
release-dry-run version:
	#!/usr/bin/env bash
	set -euxo pipefail
	rm -rf {{RUN_DERIVED_DATA}}
	xcodebuild \
	  -project {{PROJECT}} \
	  -scheme {{SCHEME}} \
	  -configuration Release \
	  -derivedDataPath {{RUN_DERIVED_DATA}} \
	  CODE_SIGNING_ALLOWED=NO \
	  build | xcbeautify
	app_path="{{RUN_DERIVED_DATA}}/Build/Products/Release/{{APP_BUNDLE}}"
	codesign --force --deep --sign - "$app_path"
	codesign --verify --deep --strict --verbose=2 "$app_path"
	# Verify the bundled CLI is present and runnable.
	"$app_path/Contents/Resources/appdetective" --help >/dev/null
	mkdir -p {{DIST_DIR}}
	zip_path="{{DIST_DIR}}/AppDetective-{{version}}-dryrun.zip"
	rm -f "$zip_path" "$zip_path.sha256"
	bash scripts/package-release-zip.sh "$app_path" "$zip_path"
	bash scripts/verify-release-archive.sh "$zip_path" signed
	shasum -a 256 "$zip_path" | tee "$zip_path.sha256"
	echo "Dry-run artifact: $zip_path"

# Check the effective Release version and its release notes.
check-release version:
	#!/usr/bin/env bash
	set -euo pipefail
	version=$(xcodebuild -project {{PROJECT}} -target {{SCHEME}} -configuration Release -showBuildSettings -json | jq -er '.[0].buildSettings.MARKETING_VERSION')
	[[ "$version" == "{{version}}" ]] || { echo "Expected {{version}}, but the app target specifies $version" >&2; exit 1; }
	[ -f "releases/{{version}}.md" ] || { echo "Write releases/{{version}}.md first" >&2; exit 1; }

# Convenience recipe to run the full release pipeline.
release version:
	just check-release {{version}}
	just create-release {{version}}
	just archive {{version}}
	just export {{version}}
	just notarize {{version}}
	just zip {{version}}
	just update-appcast {{version}}
	just upload-release {{version}}
	just update-cask {{version}}

# Update the Homebrew cask with the new version and SHA.
update-cask version:
	#!/usr/bin/env bash
	set -euxo pipefail
	zip_path="{{DIST_DIR}}/AppDetective-{{version}}.zip"
	if [ ! -f "$zip_path" ]; then
		echo "Expected archive at $zip_path. Run 'just zip {{version}}' first." >&2
		exit 1
	fi
	sha256=$(shasum -a 256 "$zip_path" | cut -d' ' -f1)
	cask_path="${TAP_DIR:-../tap}/Casks/app-detective.rb"
	if [ ! -f "$cask_path" ]; then
		echo "Cask not found at $cask_path. Set TAP_DIR to the tap checkout." >&2
		exit 1
	fi
	sed -i '' \
	  -e 's/version "[^"]*"/version "{{version}}"/' \
	  -e "s/sha256 \"[^\"]*\"/sha256 \"$sha256\"/" \
	  "$cask_path"
