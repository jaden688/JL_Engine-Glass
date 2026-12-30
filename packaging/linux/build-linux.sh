#!/usr/bin/env bash
# Builds dist/JL-Engine-<version>-linux-x86_64.tar.gz from the last commit, on any x86-64 Linux.
# Like the Windows build, only committed files go in, and the engine brings its own Julia and Python,
# so the person needs nothing installed. Needs git, curl, tar and gzip on the build machine.
#
#   bash packaging/linux/build-linux.sh 0.2.0-beta.4
set -euo pipefail
VERSION="${1:-0.2.0-dev}"
JULIA_URL="https://julialang-s3.julialang.org/bin/linux/x64/1.13/julia-1.13.6-linux-x86_64.tar.gz"
PYTHON_URL="https://github.com/astral-sh/python-build-standalone/releases/download/20261215/cpython-3.12.16%2B20261215-x86_64-unknown-linux-gnu-install_only.tar.gz"
HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$HERE/../.." && pwd)"
DIST="$REPO/dist"; STAGE="$DIST/linux-stage/JL-Engine"; CACHE="$DIST/linux-downloads"
step() { printf '[%(%H:%M:%S)T] %s\n' -1 "$*"; }
# Downloads are kept under their own names, so a new version is fetched instead of the old one being reused.
get() { GOT="$CACHE/${1##*/}"; if [ ! -s "$GOT" ]; then curl -fL --retry 3 -o "$GOT.part" "$1"; mv -f "$GOT.part" "$GOT"; fi; }
mkdir -p "$DIST" "$CACHE"

step 'Engine files from the last commit'
rm -rf "$DIST/linux-stage"; mkdir -p "$STAGE"
git -C "$REPO" archive --format=tar HEAD | tar -x -C "$STAGE"
for extra in .github .claude .agents docs/testing web test tests packaging Dockerfile DOCKER.md compose.yaml requirements.txt \
             requirements.docker.txt install.bat start.bat; do rm -rf "$STAGE/$extra"; done
# The engine runs these two. The other scripts are odd jobs from the machine it was written on.
find "$STAGE/scripts" -mindepth 1 -maxdepth 1 ! -name crush.jl ! -name restart_engine.ps1 -exec rm -rf {} +
grep -Ev '^(Colors|FileIO|ImageIO|Images)[[:space:]]*=' "$STAGE/Project.toml" > "$STAGE/Project.toml.new"
mv "$STAGE/Project.toml.new" "$STAGE/Project.toml"
cp "$REPO/packaging/windows/Manifest.toml" "$STAGE/Manifest.toml"

step 'Julia'
get "$JULIA_URL"
mkdir -p "$STAGE/runtime"; tar -xzf "$GOT" -C "$STAGE/runtime" --strip-components=1
rm -rf "$STAGE/runtime/include" "$STAGE/runtime/share/doc" "$STAGE/runtime/share/man"
# Keep testhelpers: Julia rebuilds REPL from FakePTYs.jl if a PC turns the shipped cache down.
find "$STAGE/runtime/share/julia/test" -mindepth 1 -maxdepth 1 ! -name testhelpers -exec rm -rf {} +

step 'Python and its packages'
get "$PYTHON_URL"
mkdir -p "$STAGE/python"; tar -xzf "$GOT" -C "$STAGE/python" --strip-components=1
PY="$STAGE/python/bin/python3"
[ -e "$STAGE/python/bin/python" ] || ln -s python3 "$STAGE/python/bin/python"
"$PY" -I -m pip install --quiet --no-warn-script-location --disable-pip-version-check -r "$REPO/packaging/windows/python-packages.txt"
rm -rf "$STAGE/python/lib/python3.12/test"
find "$STAGE/python" -name __pycache__ -type d -prune -exec rm -rf {} +

step 'Julia packages, compiled for any 64-bit PC (the slow part)'
export JULIA_DEPOT_PATH="$STAGE/depot:"
export JULIA_CPU_TARGET='generic;sandybridge,-xsaveopt,clone_all;haswell,-rdrnd,base(1);x86-64-v4,-rdrnd,base(1)'
export JULIA_CONDAPKG_BACKEND=Null JULIA_PYTHONCALL_EXE="$PY" PYTHONNOUSERSITE=1
"$STAGE/runtime/bin/julia" --startup-file=no "--project=$STAGE" -e 'using Pkg; Pkg.instantiate(); using JLEngine; println("engine loads")'
unset JULIA_DEPOT_PATH JULIA_CPU_TARGET JULIA_CONDAPKG_BACKEND JULIA_PYTHONCALL_EXE
# These two remember the folder they were compiled in, so they must never ship compiled.
remove_tied() { find "$1/depot/compiled" -mindepth 2 -maxdepth 2 -type d \( -name JLEngine -o -name PythonCall \) -exec rm -rf {} +; }
remove_tied "$STAGE"
find "$STAGE/depot/packages" -mindepth 3 -maxdepth 3 -type d \( -name docs -o -name .github -o -name benchmark -o -name benchmarks \) -exec rm -rf {} +
rm -rf "$STAGE/depot/registries" "$STAGE/depot/logs" "$STAGE/depot/clones"

step 'Launcher and installer'
install -m 755 "$HERE/jl-engine" "$STAGE/jl-engine"
install -m 755 "$HERE/install.sh" "$STAGE/install.sh"
cp "$REPO/BYTE/src/icon-512.png" "$STAGE/jl-engine.png"

step 'Does it still work when this build folder is gone?'
MOVED="$DIST/linux-moved-check"; rm -rf "$MOVED"; mv "$STAGE" "$MOVED"
CHECK_HOME="$(mktemp -d)"
if ! env -i HOME="$CHECK_HOME" PATH=/usr/bin:/bin "$MOVED/jl-engine" --prepare; then
  tail -n 30 "$CHECK_HOME/.local/share/jl-engine/engine.log" || true
  echo 'It only works in the folder it was built in.' >&2; exit 1
fi
rm -rf "$CHECK_HOME"; remove_tied "$MOVED"; mv "$MOVED" "$STAGE"

step 'Archive'
OUT="$DIST/JL-Engine-$VERSION-linux-x86_64.tar.gz"
tar -C "$DIST/linux-stage" -czf "$OUT" JL-Engine
step "DONE $OUT ($(du -m "$OUT" | cut -f1) MB)"
