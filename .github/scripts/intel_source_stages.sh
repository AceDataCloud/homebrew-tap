#!/usr/bin/env bash
set -euo pipefail

case "${1:-}" in
  reuse|prepare|build|restore) ;;
  *) printf 'Use reuse, prepare, build or restore\n' >&2; exit 2 ;;
esac

operation=$1

if [[ "$operation" == reuse ]]; then
  formula=${2:?formula required}
  artifact_dir=${3:?artifact directory required}
  llvm_sha=${4:-}
  seed_file=.github/intel-source-seeds.json
  if [[ ! -f "$seed_file" ]]; then
    exit 0
  fi
  seed=$(jq -c --arg formula "$formula" '.[$formula] // empty' "$seed_file")
  if [[ -z "$seed" ]] || ! jq -e --arg llvm_sha "$llvm_sha" '(.llvm_sha256 // "") == $llvm_sha' <<< "$seed" >/dev/null; then
    exit 0
  fi
  artifact_id=$(jq -r '.id' <<< "$seed")
  run_id=$(jq -r '.run' <<< "$seed")
  archive_name=$(jq -r '.name' <<< "$seed")
  expected_sha=$(jq -r '.sha256' <<< "$seed")
  # The diagnostic artifacts expire. Build normally when no matching seed remains.
  if ! gh api "repos/$GITHUB_REPOSITORY/actions/artifacts/$artifact_id" | jq -e --argjson seed "$seed" '
      .id == $seed.id and .workflow_run.id == $seed.run and .workflow_run.head_sha == $seed.head and
      .name == $seed.name and .digest == $seed.digest and .expired == false' >/dev/null; then
    exit 0
  fi
  gh run download "$run_id" -R "$GITHUB_REPOSITORY" --name "$archive_name" --dir "$artifact_dir"
  printf '%s  %s\n' "$expected_sha" "$artifact_dir/$formula.tar.gz" | shasum --check --algorithm 256
  printf 'sha256=%s\n' "$expected_sha" >> "$GITHUB_OUTPUT"
  exit
fi

# These are the official recipes and Homebrew revision from PR #4's last Intel run.
brew_revision=17fbd1a26be5a232c38ce78383adb3dd67c6eb13
core_revision=30bce65b78ae617bda06a56e356c85daed228c5d
core_remote=https://github.com/Homebrew/homebrew-core.git
export HOMEBREW_NO_AUTO_UPDATE=1 HOMEBREW_NO_INSTALL_FROM_API=1 HOMEBREW_NO_INSTALL_CLEANUP=1

[[ $(uname -s) == Darwin && $(uname -m) == x86_64 ]]
[[ $(sysctl -in sysctl.proc_translated) != 1 ]]
[[ $(sw_vers -productVersion) == 15.* && $(brew --prefix) == /usr/local ]]
repository=$(brew --repository)
core_dir="$repository/Library/Taps/homebrew/homebrew-core"

if [[ "$operation" == prepare ]]; then
  git -C "$repository" fetch --depth=1 https://github.com/Homebrew/brew.git "$brew_revision"
  git -C "$repository" checkout --detach FETCH_HEAD
  # The hosted image can modify its core recipes, so keep that checkout intact.
  if [[ -e "$core_dir" || -L "$core_dir" ]]; then
    mv "$core_dir" "$RUNNER_TEMP/preinstalled-homebrew-core"
  fi
  mkdir -p "$core_dir"
  git -C "$core_dir" -c init.defaultBranch=main init --quiet
  git -C "$core_dir" remote add origin "$core_remote"
  git -C "$core_dir" fetch --depth=1 origin "$core_revision"
  git -C "$core_dir" checkout --detach FETCH_HEAD
  printf '%s\n' 'HOMEBREW_NO_AUTO_UPDATE=1' 'HOMEBREW_NO_INSTALL_FROM_API=1' \
    'HOMEBREW_NO_INSTALL_CLEANUP=1' >> "$GITHUB_ENV"
  brew config
  exit
fi

formula=${2:?formula required}
case "$formula" in
  llvm) version=23.1.6; formula_path=Formula/l/llvm.rb; executable=llvm-config ;;
  rust) version=1.100.1; formula_path=Formula/r/rust.rb; executable=rustc ;;
  *) printf 'Unexpected stage formula %s\n' "$formula" >&2; exit 2 ;;
esac
artifact_dir=${3:?artifact directory required}
cellar=$(brew --cellar)
keg="$cellar/$formula/$version"
opt="$(brew --prefix)/opt/$formula"
archive="$artifact_dir/$formula.tar.gz"

platform_stamp() {
  local macos_version sdk_version xcode_version
  macos_version=$(sw_vers -productVersion)
  sdk_version=$(xcrun --sdk macosx --show-sdk-version)
  xcode_version=$(xcodebuild -version)
  printf '%s\n' "$(uname -m)" "$macos_version" "$sdk_version" "$xcode_version" \
    "$(brew --prefix)" "$cellar" \
    "$brew_revision" "$core_revision" "$formula" "$version"
  shasum -a 256 < "$core_dir/$formula_path"
}

verify_keg() {
  # Homebrew strips the bottle block when saving the recipe in the keg.
  ruby -e 'print File.read(ARGV.fetch(0)).gsub(/  bottle do.+?end\n\n?/m, "")' "$core_dir/$formula_path" \
    | diff -u "$keg/.brew/$formula.rb" -
  jq -e '.poured_from_bottle == false' "$keg/INSTALL_RECEIPT.json" >/dev/null
  test "$(lipo -archs "$keg/bin/$executable")" = x86_64
  "$opt/bin/$executable" --version
  brew linkage --test "$formula"
}

[[ $(git -C "$repository" rev-parse HEAD) == "$brew_revision" ]]
[[ $(git -C "$core_dir" rev-parse HEAD) == "$core_revision" ]]

if [[ "$operation" == build ]]; then
  # --build-bottle triggers extra PGO/LTO builds in these upstream recipes.
  # This is a source-built keg for the same runner image, not a public bottle.
  if [[ -d "$keg" ]]; then
    brew reinstall --build-from-source --verbose "$formula"
  else
    brew install --build-from-source --verbose "$formula"
  fi
  verify_keg
  mkdir -p "$artifact_dir"
  platform_stamp > "$artifact_dir/platform.txt"
  tar -C "$cellar" -cf - "$formula/$version" | gzip -1 > "$archive"
  digest=$(shasum -a 256 < "$archive")
  printf 'sha256=%s\n' "${digest%% *}" >> "$GITHUB_OUTPUT"
else
  platform_stamp | diff -u "$artifact_dir/platform.txt" -
  expected_sha=${4:?upstream checksum required}
  [[ "$expected_sha" =~ ^[0-9a-f]{64}$ ]]
  printf '%s  %s\n' "$expected_sha" "$archive" | shasum --check --algorithm 256
  test ! -e "$keg"

  # Use the verified build's pinned-core runtime dependencies. Install them
  # together so a source build cannot consume the dependency list on stdin.
  dependency_lines=$(tar -xOzf "$archive" "$formula/$version/INSTALL_RECEIPT.json" \
    | jq -er '.runtime_dependencies | map(.full_name // error("missing dependency name")) | join("\n")')
  if [[ -n "$dependency_lines" ]]; then
    dependencies=()
    while IFS= read -r dependency; do
      dependencies+=("$dependency")
    done <<< "$dependency_lines"
    printf 'Runtime dependencies from %s receipt: %s\n' "$formula" "${dependencies[*]}"
    brew install --formula "${dependencies[@]}" </dev/null
  fi
  if brew list --versions "$formula" >/dev/null; then
    brew unlink "$formula"
  fi
  tar -C "$cellar" -xzf "$archive"
  if [[ "$formula" == llvm ]]; then
    # The normal keg-only install creates this opt link and no global links.
    ln -sfn "../Cellar/$formula/$version" "$opt"
  else
    brew link --overwrite "$formula"
  fi
  verify_keg
fi
