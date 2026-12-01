#!/usr/bin/env bash
set -euo pipefail

brew tap acedatacloud/tap https://github.com/AceDataCloud/homebrew-tap
tap_dir=$(brew --repository acedatacloud/tap)
git -C "$tap_dir" fetch origin "$GITHUB_SHA"
git -C "$tap_dir" checkout --detach FETCH_HEAD

formulae=(
  acedatacloud/tap/coding-bridge
  acedatacloud/tap/acedatacloud-cli
  acedatacloud/tap/happyhorse-cli
  acedatacloud/tap/wan-cli
  acedatacloud/tap/midjourney-cli
)

brew install --build-from-source --verbose "${formulae[@]}"
coding-bridge --help
coding-bridge status
coding-bridge service --help

for formula in "${formulae[@]}"; do
  brew test "$formula"
done
brew audit --strict "${formulae[@]:1}"

python3 "$tap_dir/.github/scripts/test_adc_media.py" "$(brew --prefix acedatacloud/tap/acedatacloud-cli)/bin/adc"
python3 "$tap_dir/.github/scripts/test_standalone_media.py" \
  "$(brew --prefix acedatacloud/tap/happyhorse-cli)/bin/happyhorse-cli" \
  "$(brew --prefix acedatacloud/tap/wan-cli)/bin/wan-cli"

python3 "$tap_dir/.github/scripts/test_midjourney_cli.py" "$(brew --prefix acedatacloud/tap/midjourney-cli)/bin/midjourney"

# Check registration without starting the service, which needs a paired node.
brew services list | grep -i coding-bridge
