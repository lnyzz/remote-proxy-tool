#!/usr/bin/env bash
# Wrapper de compatibilidade: delega para remote-proxy.sh list.
set -euo pipefail
DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
exec "$DIR/remote-proxy.sh" list "$@"
