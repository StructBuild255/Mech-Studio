#!/bin/sh
# ==============================================================================
# MECH STUDIO // NATIVE DLANG BUILD ENTRYPOINT (build.sh)
# Links mech_studio_server with -L--export-dynamic (-L-E) so dynamically loaded
# Function Block .so modules resolve all export extern(C) SDK symbols cleanly.
# ==============================================================================
set -eu
cd "$(dirname "$0")"
exec ./build_mech_dlang.sh "$@"
