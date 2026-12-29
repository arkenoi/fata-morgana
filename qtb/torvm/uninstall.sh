#!/bin/sh
# Removes what install.sh installed; takes the same --mode and --root.
set -eu
exec sh "$(dirname "$0")/install.sh" --uninstall "$@"
