#!/usr/bin/env bash
# Per-platform release packaging for the ime branch CI.
#
# Usage: ime-ci-release.sh <platform>   (x86_64-linux | aarch64-macos | x86_64-windows)
#
# Expects:
#   - a fetch-depth 0 checkout of the ime branch as the working directory,
#   - a bins-<platform> artifact directory (download-artifact output) beside it.
# Produces:
#   - dist/<archive> (+ dist/*.rpm on x86_64-linux) and dist/SHA256SUMS-<platform>,
#   - the ci-ime-<sha> tag pushed to origin,
#   - CI_TAG / CI_SHORT_SHA / RELEASE_BODY exported via GITHUB_ENV for the
#     svenstaro/upload-release-action step that follows in the job.
#
# Runs identically in each per-platform release job; the changelog is built
# deterministically from git state (the artifact list is static) so concurrent
# per-platform jobs overwriting the release body write the same content.
set -euo pipefail

platform="$1"
case "$platform" in
  x86_64-linux | aarch64-macos | x86_64-windows) ;;
  *) echo "usage: $0 <x86_64-linux|aarch64-macos|x86_64-windows>" >&2; exit 2 ;;
esac

short_sha="${GITHUB_SHA::10}"
tag="ci-ime-${short_sha}"

exe=""
if [[ "$platform" =~ windows ]]; then
  exe=".exe"
fi

# ---- Package -------------------------------------------------------------
source_dir="$(pwd)"
pkg_dir="$(mktemp -d)"
cd "$pkg_dir"
mv "$source_dir"/bins-"$platform" .

mkdir dist
pkgname="mitos-$tag-$platform"
mkdir -p "$pkgname"
cp "$source_dir/LICENSE" "$source_dir/README.md" "$pkgname"
mkdir "$pkgname/contrib"
cp -r "$source_dir/contrib/completion" "$pkgname/contrib"
mv "bins-$platform/runtime" "$pkgname/"
mv "bins-$platform/ms$exe" "$pkgname"
chmod +x "$pkgname/ms$exe"

if [[ "$platform" = "x86_64-linux" ]]; then
  mv "bins-$platform"/*.rpm dist/
fi

if [ "$exe" = "" ]; then
  tar cJf "dist/$pkgname.tar.xz" "$pkgname"
else
  7z a -r "dist/$pkgname.zip" "$pkgname"
fi
mv dist "$source_dir/"
cd "$source_dir"

# ---- Checksums -----------------------------------------------------------
(
  cd dist
  sha256sum -- * > "SHA256SUMS-$platform"
)

# ---- Changelog -----------------------------------------------------------
# Redundant with the fetch-depth: 0 checkout (which already fetches every tag
# via its +refs/tags/*:refs/tags/* refspec); kept as a guard in case
# fetch-depth is ever lowered.
git fetch --tags --force origin

# Closest previously released CI tag reachable from this commit.
prev_tag="$(git describe --tags --abbrev=0 --match 'ci-ime-*' HEAD 2>/dev/null || true)"
# On re-runs of the same commit the current tag already points at HEAD; step
# over it so the changelog covers everything since the previous release.
if [ -n "$prev_tag" ] && [ "$(git rev-parse "${prev_tag}^{commit}")" = "$GITHUB_SHA" ]; then
  prev_tag="$(git describe --tags --abbrev=0 --match 'ci-ime-*' "${prev_tag}^" 2>/dev/null || true)"
fi

# On the very first run fall back to the fork point with main.
base="${prev_tag}"
if [ -z "$base" ]; then
  base="$(git merge-base HEAD origin/main 2>/dev/null || true)"
fi

if [ -n "$base" ]; then
  log_args=("${base}..HEAD")
  shortstat="$(git diff --shortstat "$base" "$GITHUB_SHA")"
  dirstat="$(git diff --dirstat=files,0 "$base" "$GITHUB_SHA")"
else
  log_args=(-n 50)
  shortstat=""
  dirstat=""
fi
# Strip backticks from subjects so they cannot unbalance the code span around
# the hash, then (re)add that span in sed.
commits="$(git log --no-merges --format='%h %s' "${log_args[@]}" \
  | tr -d '\140' | sed -e 's/^\([0-9a-f]\{7,\}\) /- `\1` /')"
[ -n "$commits" ] || commits='- （与上一版本之间没有新提交）'

repo_url="${GITHUB_SERVER_URL}/${GITHUB_REPOSITORY}"
run_url="${repo_url}/actions/runs/${GITHUB_RUN_ID}"
compare_line="首次持续集成发布（还没有历史 CI 标签）。"
if [ -n "$prev_tag" ]; then
  compare_line="与上一版本比较：[\`${prev_tag}...${tag}\`](${repo_url}/compare/${prev_tag}...${tag})"
fi

# Keep markdown table cells from breaking on pipes or unbalanced backticks in
# commit metadata.
subject="$(git log -1 --format=%s HEAD | tr '|' '/')"
subject="${subject//\`/\'}"
branch="${GITHUB_REF_NAME//\`/\'}"
author="$(git log -1 --format='%an' HEAD | tr '|' '/')"

{
  echo "## 持续集成构建（IME 分支）"
  echo
  echo "| 项目 | 内容 |"
  echo "| --- | --- |"
  echo "| 分支 | \`${branch}\` |"
  echo "| 提交 | \`${short_sha}\` ${subject} |"
  echo "| 作者 | ${author} |"
  echo "| 运行 | [#${GITHUB_RUN_NUMBER}](${run_url}) |"
  echo "| 标签 | \`${tag}\`（预发布，不会标记为 latest） |"
  echo
  echo "### 📦 制品"
  echo
  echo "各平台独立归档：某平台的 job 本次未成功时其制品缺失，由该平台下次成功的运行补上。"
  echo
  echo "- \`mitos-$tag-x86_64-linux.tar.xz\` 与 \`mitos-ci-ime-$short_sha-x86_64-linux.rpm\`（x86_64-linux）"
  echo "- \`mitos-$tag-aarch64-macos.tar.xz\`（aarch64-macos）"
  echo "- \`mitos-$tag-x86_64-windows.zip\`（x86_64-windows）"
  echo "- 每个平台各有一份 \`SHA256SUMS-<平台>\` 校验和"
  echo
  echo "### 📝 变更清单"
  echo
  echo "${compare_line}"
  echo
  echo "${commits}"
  if [ -n "$shortstat" ]; then
    echo
    echo "### 📊 变更统计"
    echo
    echo "\`${shortstat}\`"
    echo
    echo '```'
    echo "${dirstat}"
    echo '```'
  fi
} | tee changelog.md >> "${GITHUB_STEP_SUMMARY:-/dev/null}"

{
  echo "CI_TAG=${tag}"
  echo "CI_SHORT_SHA=${short_sha}"
} >> "$GITHUB_ENV"

# svenstaro/upload-release-action has no body_path input at this pin, so the
# changelog travels through a multiline env var instead.
{
  echo "RELEASE_BODY<<CHANGELOG_EOF"
  cat changelog.md
  echo "CHANGELOG_EOF"
} >> "$GITHUB_ENV"

# ---- Tag -----------------------------------------------------------------
# The three per-platform release jobs push the same tag; force-pushing the
# identical ref is idempotent, so the race is harmless.
git tag -f "$tag" "$GITHUB_SHA"
git push --force origin "refs/tags/$tag"
