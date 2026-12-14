#!/usr/bin/env bash
# Creates the draft GitHub pre-release for one Broiler.Broadplay version.
#
#   eng/release-draft.sh <version> <artifacts-dir>
#
# <artifacts-dir> holds the Publish workflow's artifacts, extracted as
# `gh run download` / actions/download-artifact leave them:
#
#   <artifacts-dir>/broiler-broadplay-win-x64-self-contained-<version>/Broiler.Broadplay.Windows.exe
#   <artifacts-dir>/broiler-broadplay-win-x64-framework-dependent-<version>/Broiler.Broadplay.Windows.exe, *.dll, ...
#   <artifacts-dir>/broiler-broadplay-linux-x64-self-contained-<version>/Broiler.Broadplay.Linux
#   <artifacts-dir>/broiler-broadplay-linux-x64-framework-dependent-<version>/Broiler.Broadplay.Linux, *.dll, ...
#   <artifacts-dir>/broiler-broadplay-web-<version>/Broiler.Broadplay-<version>-browser-wasm.zip
#
# Each desktop artifact is zipped into one release asset,
# Broiler.Broadplay-<version>-<rid>-<variant>.zip: the self-contained one holds the NativeAOT
# executable alone, the framework-dependent one the whole publish folder. The executable is
# recorded as rwxr-xr-x and every other file as rw-r--r--: the workflow artifact drops the
# Linux binary's executable bit, the release zip restores it.
# The WebAssembly package is verified from its web-artifact descriptor and attached as a release asset.
#
# The tag broadplay-v<version> must already exist on the remote; the release is created
# for it as a draft, so nothing is public until someone publishes it. Needs the GitHub
# CLI with GH_TOKEN (or a login) that may write releases, and Python 3.
set -euo pipefail

version=${1:?usage: eng/release-draft.sh <version> <artifacts-dir>}
artifacts=${2:?usage: eng/release-draft.sh <version> <artifacts-dir>}
tag="broadplay-v$version"
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
mkdir "$out/symbols"
: "${PUBLISH_WINDOWS:=true}" "${PUBLISH_LINUX:=true}" "${PUBLISH_WEB:=true}"
if [ "$PUBLISH_WINDOWS$PUBLISH_LINUX$PUBLISH_WEB" = falsefalsefalse ]; then
  echo 'Select at least one publish target.' >&2; exit 1
fi

# Python writes the zip so the Unix mode is recorded explicitly instead of read from the
# file system, which on Windows has no executable bit to read.
asset() {
  local rid=$1 variant=$2 executable=$3
  local source="$artifacts/broiler-broadplay-$rid-$variant-$version"
  local zip="$out/Broiler.Broadplay-$version-$rid-$variant.zip"
  local symbols="$out/symbols/$(basename "${zip%.zip}")-symbols.zip"
  [ -f "$source/$executable" ] || { echo "missing $source/$executable" >&2; exit 1; }
  if [ "$variant" = self-contained ] && [ "$(find "$source" -type f ! -iname '*.pdb' ! -iname '*.dbg' ! -iname '*.xml' | wc -l)" -ne 1 ]; then
    echo "$source should hold $executable alone" >&2; exit 1
  fi
  "$python" - "$source" "$zip" "$symbols" "$executable" <<'PY'
import os, sys, zipfile, time
from pathlib import Path
source, target, symbols, executable = sys.argv[1:5]
stamp = time.localtime()[:6]
with (zipfile.ZipFile(target, 'w', zipfile.ZIP_DEFLATED) as z,
      zipfile.ZipFile(symbols, 'w', zipfile.ZIP_DEFLATED) as debug):
    for root, dirs, files in os.walk(source):
        dirs.sort()
        for name in sorted(files):
            path = os.path.join(root, name)
            if name.lower().endswith(('.pdb', '.dbg')):
                debug.write(path, os.path.relpath(path, source).replace(os.sep, '/'))
                continue
            if name.lower().endswith(('.zip', '.7z', '.rar', '.tar', '.tar.gz', '.tgz', '.apk', '.aab', '.jar', '.nupkg', '.snupkg')):
                raise ValueError(f'Nested archive in publish output: {path}')
            if '-self-contained.zip' in target and name.lower().endswith('.xml'):
                continue
            arcname = os.path.relpath(path, source).replace(os.sep, '/')
            info = zipfile.ZipInfo(arcname, date_time=stamp)
            info.compress_type = zipfile.ZIP_DEFLATED
            info.create_system = 3          # Unix, so external_attr carries a mode
            mode = 0o755 if arcname == executable else 0o644
            info.external_attr = (0o100000 | mode) << 16   # regular file
            with open(path, 'rb') as f:
                z.writestr(info, f.read())
    for license_name in ('LICENSE', 'LICENSE.md', 'LICENSE.txt'):
        if os.path.isfile(license_name):
            if 'LICENSE' not in z.namelist():
                z.write(license_name, 'LICENSE')
            break
    has_symbols = bool(debug.namelist())
if not has_symbols:
    Path(symbols).unlink()
PY
  echo "$zip"
}

python=$(command -v python3 || command -v python) || { echo "needs python3" >&2; exit 1; }

# One assignment per asset: under set -e a failing $(...) stops the script only when it is
# the whole assignment, not one element of an array literal.
desktop_assets=()
for rid in win-x64 linux-x64; do
  if [ "$rid" = win-x64 ] && [ "$PUBLISH_WINDOWS" != true ]; then continue; fi
  if [ "$rid" = linux-x64 ] && [ "$PUBLISH_LINUX" != true ]; then continue; fi
  if [ "$rid" = win-x64 ]; then executable=Broiler.Broadplay.Windows.exe; else executable=Broiler.Broadplay.Linux; fi
  for variant in self-contained framework-dependent; do
    zip=$(asset "$rid" "$variant" "$executable")
    desktop_assets+=("$zip")
  done
done

web_assets=()
if [ "$PUBLISH_WEB" = true ]; then
  web_source="$artifacts/broiler-broadplay-web-$version"
  web_zip="$out/Broiler.Broadplay-$version-browser-wasm.zip"
  web_metadata="$web_source/Broiler.Broadplay-$version-browser-wasm.web-artifact.json"
  web_sums="$web_source/Broiler.Broadplay-$version-browser-wasm.SHA256SUMS.txt"
  "$python" eng/web/artifact.py verify --archive "$web_source/$(basename "$web_zip")" --metadata "$web_metadata" --require-release --product broadplay --version "$version" --tag "$tag" --commit "$(git rev-parse HEAD)" --repository "${GITHUB_REPOSITORY:-Broiler-Platform/Broiler.Broadplay}"
  cp "$web_source/$(basename "$web_zip")" "$web_zip"
  web_assets=("$web_zip" "$web_metadata" "$web_sums")
fi

desktop_rows=''
for path in "${desktop_assets[@]}"; do
  desktop_rows+="| Desktop | \`$(basename "$path")\` | extract the complete ZIP |"$'\n'
done
web_rows=''
if [ "$PUBLISH_WEB" = true ]; then
  web_rows="| WebAssembly | \`Broiler.Broadplay-$version-browser-wasm.zip\` | complete static browser application |"
fi
cat > "$out/notes.md" <<EOF
Broiler Broadplay **$version**, a preview build for evaluation and testing, not for
production use.

## Downloads

| Platform | File | Run |
| --- | --- | --- |
$desktop_rows
$web_rows

The **self-contained** zips hold a single NativeAOT executable: no .NET runtime to install,
nothing else to copy. The **framework-dependent** zips hold the executable together with the
application's assemblies and run on the .NET 10 runtime installed on the machine, so they
pick up its servicing updates. The executables are not code-signed, so Windows SmartScreen
may ask before the first start.
EOF

"$python" eng/write-component-manifest.py --directory "$out" --product broadplay --version "$version" --repository "${GITHUB_REPOSITORY:-Broiler-Platform/Broiler.Broadplay}" --tag "$tag" --commit "$(git rev-parse HEAD)" --self-contained-mode native-aot

shopt -s nullglob
symbol_assets=("$out"/symbols/*-symbols.zip)
gh release create "$tag" "${desktop_assets[@]}" "${web_assets[@]}" "$out/component-release.json" "$out/SHA256SUMS.txt" "${symbol_assets[@]}" \
  --verify-tag \
  --draft \
  --prerelease \
  --title "Broiler Broadplay $version" \
  --notes-file "$out/notes.md" \
  --generate-notes
