#!/usr/bin/env bash
# Wrapper de compatibilidade: delega para remote-proxy.sh remove.
# Uso: sudo ./remove_host.sh <hostname|usuario>
set -euo pipefail
DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
exec "$DIR/remote-proxy.sh" remove "$@"
