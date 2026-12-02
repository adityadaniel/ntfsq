#!/bin/sh
# Builds NTFSQ for release with ad-hoc signing:
#   dist/NTFSQ.app   the menu bar app
#   dist/ntfsq-cli   the command-line tool for testing from Terminal
# Needs Xcode and xcodegen. Never asks for a password and never launches the app.
set -eu

repo=$(cd "$(dirname "$0")/.." && pwd -P)
dist="$repo/dist"
derived="$repo/.build/xcode-release"
package="$repo/Packages/NTFSQCore"

cd "$repo"

echo "==> Generating NTFSQ.xcodeproj"
xcodegen generate --spec "$repo/project.yml" --project "$repo"

echo "==> Building NTFSQ.app (Release)"
xcodebuild \
    -project "$repo/NTFSQ.xcodeproj" \
    -scheme NTFSQ \
    -configuration Release \
    -derivedDataPath "$derived" \
    CODE_SIGN_IDENTITY=- \
    build

echo "==> Building ntfsq-cli (release)"
swift build --package-path "$package" -c release --product ntfsq-cli
bin_dir=$(swift build --package-path "$package" -c release --show-bin-path)

echo "==> Copying to dist/"
mkdir -p "$dist"
rm -rf "$dist/NTFSQ.app" "$dist/ntfsq-cli"
ditto "$derived/Build/Products/Release/NTFSQ.app" "$dist/NTFSQ.app"
ditto "$bin_dir/ntfsq-cli" "$dist/ntfsq-cli"

echo "==> Verifying the app's signature"
codesign --verify --deep --strict "$dist/NTFSQ.app"

echo
echo "App: $dist/NTFSQ.app"
echo "CLI: $dist/ntfsq-cli"
