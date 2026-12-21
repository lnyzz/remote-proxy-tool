#!/usr/bin/env bash
# Wrapper de compatibilidade: delega para remote-proxy.sh add.
# Uso: ./provision_host.sh (como root) ou ./provision_host.sh <hostname> [porta|auto] [arquivo.pub|-]
set -euo pipefail
DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
exec "$DIR/remote-proxy.sh" add "$@"
