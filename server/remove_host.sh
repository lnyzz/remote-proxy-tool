#!/usr/bin/env bash
# Wrapper de compatibilidade: delega para remote-proxy.sh remove.
# Uso: ./remove_host.sh (como root) ou ./remove_host.sh <hostname|usuário>
set -euo pipefail
DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
exec "$DIR/remote-proxy.sh" remove "$@"
