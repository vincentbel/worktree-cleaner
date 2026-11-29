#!/bin/bash

set -euo pipefail

readonly script_directory="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly repository_root="$(cd "$script_directory/.." && pwd)"
readonly demo_root="${WORKTREE_DEMO_ROOT:-/tmp/worktree-cleaner-demo}"
readonly demo_language="${WORKTREE_DEMO_LANGUAGE:-en}"
readonly demo_scenario="${WORKTREE_DEMO_SCENARIO:-cleanup}"
readonly demo_marker="$demo_root/.generated-by-worktree-cleaner"
if [[ "$demo_scenario" == "diff-review" ]]; then
  readonly derived_data="/tmp/worktree-cleaner-review-derived"
else
  readonly derived_data="/tmp/worktree-cleaner-demo-derived"
fi
readonly app_path="$derived_data/Build/Products/Debug/WorktreeCleaner.app"

case "$demo_scenario" in
  cleanup|locations|disk-usage|decision|diff-review) ;;
  *) echo "Unknown demo scenario: $demo_scenario" >&2; exit 1 ;;
esac

if [[ -e "$demo_root" && ! -f "$demo_marker" ]]; then
  echo "Refusing to replace $demo_root because it was not created by this script." >&2
  exit 1
fi

if [[ "$demo_scenario" == "locations" ]]; then
  readonly temporary_worktree="/tmp/worktree-cleaner-location-fix"
  readonly temporary_marker="$temporary_worktree.generated-by-worktree-cleaner"
  if [[ -e "$temporary_worktree" && ! -f "$temporary_marker" ]]; then
    echo "Refusing to replace $temporary_worktree because it was not created by this script." >&2
    exit 1
  fi
fi

rm -rf "$demo_root"
mkdir -p "$demo_root/.remotes"
touch "$demo_marker"

git_quiet() {
  if ! git "$@" >/dev/null 2>&1; then
    echo "Git command failed: git $*" >&2
    return 1
  fi
}

configure_repository() {
  local repository="$1"
  git_quiet -C "$repository" config user.name "Demo Developer"
  git_quiet -C "$repository" config user.email "demo@example.com"
  git_quiet -C "$repository" config commit.gpgSign false
}

write_demo_file() {
  local repository="$1"
  local relative_path="$2"
  local contents="$3"
  mkdir -p "$(dirname "$repository/$relative_path")"
  printf '%s\n' "$contents" > "$repository/$relative_path"
}

commit_demo_file() {
  local repository="$1"
  local relative_path="$2"
  local contents="$3"
  local message="$4"
  write_demo_file "$repository" "$relative_path" "$contents"
  git_quiet -C "$repository" add "$relative_path"
  git_quiet -C "$repository" commit -m "$message"
}

create_repository() {
  local name="$1"
  local remote="$demo_root/.remotes/$name.git"
  local repository="${2:-$demo_root/$name}"

  git_quiet init --bare --initial-branch=main "$remote"
  git_quiet clone "$remote" "$repository"
  configure_repository "$repository"
  commit_demo_file \
    "$repository" \
    "README.md" \
    "# ${name//-/ }\n\nA privacy-safe demo repository for Worktree Cleaner." \
    "Create demo project"
  commit_demo_file \
    "$repository" \
    "Sources/App.swift" \
    "struct DemoApp { let isReady = true }" \
    "Add application entry point"
  commit_demo_file \
    "$repository" \
    ".gitignore" \
    "Assets/*.bin" \
    "Ignore generated demo assets"
  git_quiet -C "$repository" push -u origin main
  git_quiet -C "$repository" remote set-head origin main
}

add_clean_merged_worktree() {
  local repository="$1"
  local branch="$2"
  local directory="$3"

  git_quiet -C "$repository" worktree add -b "$branch" "$directory"
  commit_demo_file \
    "$directory" \
    "Sources/CompletedFeature.swift" \
    "struct CompletedFeature { let enabled = true }" \
    "Complete feature"
  git_quiet -C "$repository" merge --no-ff "$branch" -m "Merge $branch"
  git_quiet -C "$repository" push origin main
}

add_clean_unmerged_worktree() {
  local repository="$1"
  local branch="$2"
  local directory="$3"

  git_quiet -C "$repository" worktree add -b "$branch" "$directory"
  commit_demo_file \
    "$directory" \
    "Sources/Experiment.swift" \
    "struct Experiment { let variant = \"B\" }" \
    "Prototype experiment"
}

if [[ "$demo_scenario" == "locations" ]]; then
  readonly demo_scan_root="$demo_root/repos"
  rm -rf "$temporary_worktree"
  touch "$temporary_marker"
  create_repository "aurora-editor" "$demo_scan_root/aurora-editor"
  git_quiet -C "$demo_scan_root/aurora-editor" worktree add \
    -b "agent/preview" "$demo_root/.codex/worktrees/preview"
  git_quiet -C "$demo_scan_root/aurora-editor" worktree add \
    -b "agent/fix" "$temporary_worktree"
  git_quiet -C "$demo_scan_root/aurora-editor" worktree add \
    -b "agent/docs" "$demo_scan_root/aurora-docs"
elif [[ "$demo_scenario" == "disk-usage" ]]; then
  readonly demo_scan_root="$demo_root"
  create_repository "aurora-editor"
  aurora="$demo_root/aurora-editor"
  commit_demo_file \
    "$aurora" \
    ".gitignore" \
    $'node_modules/\n.build/' \
    "Ignore dependencies and build products"
  git_quiet -C "$aurora" push origin main
  git_quiet -C "$aurora" worktree add \
    -b "agent/build" "$demo_root/aurora-build"
  git_quiet -C "$aurora" worktree add \
    -b "agent/preview" "$demo_root/aurora-preview"
  mkdir -p \
    "$aurora/node_modules" \
    "$demo_root/aurora-build/.build" \
    "$demo_root/aurora-preview/node_modules"
  dd if=/dev/zero of="$aurora/node_modules/dependencies.bin" \
    bs=1m count=16 status=none
  dd if=/dev/zero of="$demo_root/aurora-build/.build/products.bin" \
    bs=1m count=384 status=none
  dd if=/dev/zero of="$demo_root/aurora-preview/node_modules/dependencies.bin" \
    bs=1m count=128 status=none
elif [[ "$demo_scenario" == "decision" ]]; then
  readonly demo_scan_root="$demo_root"
  create_repository "aurora-editor"
  aurora="$demo_root/aurora-editor"
  add_clean_merged_worktree \
    "$aurora" "agent/completed" "$demo_root/aurora-completed"
  add_clean_unmerged_worktree \
    "$aurora" "agent/experiment" "$demo_root/aurora-experiment"
  git_quiet -C "$aurora" worktree add \
    -b "agent/in-progress" "$demo_root/aurora-in-progress"
  write_demo_file \
    "$demo_root/aurora-in-progress" \
    "Sources/InProgress.swift" \
    "struct InProgress { let finished = false }"
elif [[ "$demo_scenario" == "diff-review" ]]; then
  readonly demo_scan_root="$demo_root"
  create_repository "aurora-editor"
  aurora="$demo_root/aurora-editor"
  lockfile_path="pnpm-lock.yaml"
  catalog_path="apps/workbench/templates/catalog.json"
  preview_config="apps/workbench/config/preview.json"
  lockfile_contents=$'lockfileVersion: 9\n\nimporters:\n  .:\n    dependencies:\n      preview-kit:\n        specifier: 1.5.0\n        version: 1.5.0\n\npackages:'
  for package in adapter assets catalog clipboard commands config editor icons layout markdown parser preferences preview resources routing search storage theme tokens viewer; do
    lockfile_contents+=$'\n'"  $package@1.0.0: {}"
  done
  lockfile_contents+=$'\n  preview-kit@1.5.0:\n    resolution: {integrity: demo-stable}\n'
  catalog_contents=$'{\n  "packageName": "@aurora/site-templates",\n  "version": "0.1.32",\n  "source": "aurora/site-templates#v0.1.32",\n  "templates": ["song-start", "video-start"]\n}'
  commit_demo_file "$aurora" "$lockfile_path" "$lockfile_contents" "Install preview packages"
  commit_demo_file "$aurora" "$catalog_path" "$catalog_contents" "Register the template catalog"
  commit_demo_file "$aurora" "$preview_config" '{"defaultMode": "image"}' "Configure the preview"

  local_review="$demo_root/aurora-lockfile"
  git_quiet -C "$aurora" worktree add -b "fix/lockfile" "$local_review"
  commit_demo_file "$local_review" "apps/workbench/config/rendering.json" \
    '{"timeoutSeconds": 30}' "Set the preview render timeout"
  git_quiet -C "$aurora" merge --squash fix/lockfile
  git_quiet -C "$aurora" commit -m "Set the preview render timeout (#43)"
  write_demo_file "$local_review" "$lockfile_path" "${lockfile_contents//1.5.0/1.6.0}"
  write_demo_file "$local_review" "Sources/App.swift" "struct DemoApp { let isReady = true; let previewEnabled = true }"
  git_quiet -C "$local_review" add "Sources/App.swift"
  write_demo_file "$local_review" "Sources/App.swift" 'struct DemoApp { let isReady = true; let previewEnabled = true; let theme = "system" }'
  write_demo_file "$local_review" "$preview_config" '{"defaultMode": "video"}'
  write_demo_file "$local_review" "apps/workbench/notes/preview-check.md" $'# Preview check\n\nVerify that the template opens with the new preview package.'

  for version in 0.1.33 0.1.34; do
    template_review="$demo_root/aurora-template-$version"
    git_quiet -C "$aurora" worktree add -b "chore/template-$version" "$template_review"
    commit_demo_file "$template_review" "$catalog_path" "${catalog_contents//0.1.32/$version}" \
      "Enable video template $version"
  done
  git_quiet -C "$aurora" merge --squash chore/template-0.1.34
  git_quiet -C "$aurora" commit -m "Enable video template 0.1.34 (#42)"
  commit_demo_file "$aurora" "$lockfile_path" "${lockfile_contents//1.5.0/1.7.0}" "Upgrade preview dependencies"
  git_quiet -C "$aurora" push origin main
else
  readonly demo_scan_root="$demo_root"
  create_repository "aurora-editor"
  aurora="$demo_root/aurora-editor"

  add_clean_merged_worktree \
    "$aurora" \
    "feature/completed-dashboard" \
    "$demo_root/aurora-completed-dashboard"
  add_clean_unmerged_worktree \
    "$aurora" \
    "feature/live-preview" \
    "$demo_root/aurora-live-preview"

  git_quiet -C "$aurora" worktree add -b "fix/sidebar-spacing" "$demo_root/aurora-sidebar-spacing"
  write_demo_file \
    "$demo_root/aurora-sidebar-spacing" \
    "Sources/Sidebar.swift" \
    "struct Sidebar { let spacing = 12 }"

  git_quiet -C "$aurora" worktree add -b "feature/search-index" "$demo_root/aurora-search-index"
  write_demo_file \
    "$demo_root/aurora-search-index" \
    "Sources/SearchIndex.swift" \
    "struct SearchIndex { let batchSize = 100 }"
  git_quiet -C "$demo_root/aurora-search-index" add "Sources/SearchIndex.swift"

  git_quiet -C "$aurora" worktree add -b "release/2.4" "$demo_root/aurora-release-2.4"
  git_quiet -C "$aurora" worktree lock \
    --reason "Kept for the upcoming release" \
    "$demo_root/aurora-release-2.4"

  git_quiet -C "$aurora" worktree add --detach "$demo_root/aurora-detached-experiment"
  commit_demo_file \
    "$demo_root/aurora-detached-experiment" \
    "Sources/DetachedExperiment.swift" \
    "struct DetachedExperiment { let score = 0.98 }" \
    "Try detached experiment"

  git_quiet -C "$aurora" worktree add -b "chore/retired-assets" "$demo_root/aurora-retired-assets"
  rm -rf "$demo_root/aurora-retired-assets"

  create_repository "nebula-api"
  add_clean_merged_worktree \
    "$demo_root/nebula-api" \
    "feature/request-tracing" \
    "$demo_root/nebula-request-tracing"
  add_clean_unmerged_worktree \
    "$demo_root/nebula-api" \
    "feature/rate-limits" \
    "$demo_root/nebula-rate-limits"

  create_repository "pixel-dashboard"
  add_clean_merged_worktree \
    "$demo_root/pixel-dashboard" \
    "feature/chart-legend" \
    "$demo_root/pixel-chart-legend"

  create_repository "atlas-cli"
  create_repository "comet-design-system"
  create_repository "harbor-docs"
  create_repository "lumen-mobile"
  create_repository "orbit-analytics"
  create_repository "quartz-scheduler"

  mkdir -p \
    "$aurora/Assets" \
    "$demo_root/aurora-completed-dashboard/Assets" \
    "$demo_root/aurora-live-preview/Assets"
  dd if=/dev/zero of="$aurora/Assets/demo-video.bin" bs=1m count=12 status=none
  dd if=/dev/zero \
    of="$demo_root/aurora-completed-dashboard/Assets/demo-archive.bin" \
    bs=1m \
    count=8 \
    status=none
  dd if=/dev/zero \
    of="$demo_root/aurora-live-preview/Assets/demo-preview.bin" \
    bs=1m \
    count=5 \
    status=none
fi

demo_bundle_identifier=dev.worktreecleaner.app
if [[ "$demo_scenario" == "diff-review" ]]; then
  demo_bundle_identifier=dev.worktreecleaner.review-prototype
fi

xcodebuild \
  -quiet \
  -project "$repository_root/WorktreeCleaner.xcodeproj" \
  -scheme WorktreeCleaner \
  -configuration Debug \
  -derivedDataPath "$derived_data" \
  CODE_SIGNING_ALLOWED=NO \
  PRODUCT_BUNDLE_IDENTIFIER="$demo_bundle_identifier" \
  build

demo_arguments=(-AppleLanguages "($demo_language)" --demo-directory "$demo_scan_root")
if [[ "$demo_scenario" == "diff-review" ]]; then
  demo_arguments+=(--demo-review)
fi
open -n "$app_path" --args "${demo_arguments[@]}"

echo "Demo app opened with data from $demo_scan_root"
