#!/usr/bin/env bash
#
# remote-proxy.sh
#
# Ferramenta tudo-em-um do lado servidor:
#   - configura o sshd (snippet restrito, valida, recarrega/inicia, firewall)
#   - provisiona/remove/lista máquinas hospedeiras (Windows e Linux) com usuário SSH exclusivo
#
# Uso:
#   ./remote-proxy.sh                     # comandos de Windows/Linux, uso do proxy e maquinas
#   ./remote-proxy.sh setup
#   ./remote-proxy.sh windows             # so o comando PowerShell
#   ./remote-proxy.sh linux               # so o comando bash
#   ./remote-proxy.sh invite [--rotate]   # mostra/rotaciona o convite
#   ./remote-proxy.sh add <hostname> [porta|auto|-] [arquivo.pub|-]
#   ./remote-proxy.sh list
#   ./remote-proxy.sh remove <hostname|usuário>
#
# Observacao: o setup tambem instala este script em /usr/local/bin/remote-proxy
# para que você possa usar "remote-proxy add ...".
#
set -euo pipefail

REPO_RAW_BASE="${REMOTE_PROXY_REPO_BASE:-https://raw.githubusercontent.com/lnyzz/remote-proxy-tool/main}"
REGISTRY_DIR="/etc/tunnel-tool/hosts"
TUNNEL_GROUP="tunnelusers"
DEFAULT_PORT_START=10001
SSHD_CONFIG_PATH="${REMOTE_PROXY_SSHD_CONFIG:-/etc/ssh/sshd_config}"
MANAGED_BEGIN="# BEGIN remote-proxy-tool (gerenciado automaticamente; não edite)"
MANAGED_END="# END remote-proxy-tool"
ENROLL_DIR="/etc/tunnel-tool/enroll"
ENROLL_ENV="$ENROLL_DIR/enroll.env"
ENROLL_LIB_DIR="/usr/local/lib/remote-proxy"
ENROLL_SERVER_PY="$ENROLL_LIB_DIR/enroll_server.py"
ENROLL_SERVICE_NAME="remote-proxy-enroll.service"
DEFAULT_ENROLL_PORT=8443
DEFAULT_MAX_HOSTS=10
MAX_HOSTS_CAP=1000
ENROLL_SSH_USER="rpenroll"
ENROLL_SSH_KEY="$ENROLL_DIR/enroll_ssh_key"
ENROLL_SSH_PUB="$ENROLL_DIR/enroll_ssh_key.pub"
IROH_BIN="/usr/local/bin/iroh-ssh"
IROH_VERSION="0.2.12"
IROH_SERVICE_NAME="remote-proxy-iroh.service"
IROH_USER="rptiroh"
IROH_KEY_DIR="/etc/tunnel-tool/iroh"
IROH_HOME_DIR="/var/lib/remote-proxy-iroh"
IROH_RELEASE_BASE="https://github.com/rustonbsd/iroh-ssh/releases/download/$IROH_VERSION"
IROH_SHA256_X86_64="6e39a6b22f14d683598600350ca642d3b67fd0b0a2f2a7b29928ad6cdf032826"
IROH_SHA256_AARCH64="4eb2855c0e4cdb07662f9a215dc623b8fc0b7837f6014b16ae6d2445187ae4e6"
IROH_ENDPOINT_ID=""

# Saida minimalista: sem cores nem simbolos; so os comandos para copiar ganham cor (em terminal).
if [[ -t 1 && -z "${NO_COLOR:-}" && "${TERM:-}" != "dumb" ]]; then
    C_CMD=$'\033[33m'; C_RESET=$'\033[0m'
else
    C_CMD=""; C_RESET=""
fi

say()     { printf '%s\n' "$*"; }
header()  { printf '\n%s\n' "$*"; }
step()    { printf '%s\n' "$*"; }
detail()  { [[ "${REMOTE_PROXY_VERBOSE:-0}" == "1" ]] && printf '  %s\n' "$*" || true; }
success() { printf '%s\n' "$*"; }
hint()    { printf 'dica: %s\n' "$*" >&2; }
warn()    { printf 'aviso: %s\n' "$*" >&2; }
die()     { printf 'erro: %s\n' "$1" >&2; if [[ -n "${2:-}" ]]; then hint "$2"; fi; exit 1; }

require_root() {
    if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
        die "Execute este comando como root." "use sudo remote-proxy ..."
    fi
}

find_sshd() {
    if command -v sshd >/dev/null 2>&1; then
        command -v sshd
    elif [[ -x /usr/sbin/sshd ]]; then
        echo /usr/sbin/sshd
    else
        return 1
    fi
}

find_nologin() {
    if command -v nologin >/dev/null 2>&1; then
        command -v nologin
    elif [[ -x /usr/sbin/nologin ]]; then
        echo /usr/sbin/nologin
    else
        echo /bin/false
    fi
}

ensure_openssh() {
    if find_sshd >/dev/null 2>&1 && command -v ssh-keygen >/dev/null 2>&1; then
        return 0
    fi

    step "OpenSSH Server ausente. Instalando dependência..."
    if command -v apt-get >/dev/null 2>&1; then
        DEBIAN_FRONTEND=noninteractive apt-get update -qq
        DEBIAN_FRONTEND=noninteractive apt-get install -y -qq openssh-server openssh-client iproute2
    elif command -v pacman >/dev/null 2>&1; then
        pacman -Sy --noconfirm --needed openssh iproute2
    elif command -v dnf >/dev/null 2>&1; then
        dnf install -y openssh-server openssh-clients iproute
    elif command -v yum >/dev/null 2>&1; then
        yum install -y openssh-server openssh-clients iproute
    elif command -v zypper >/dev/null 2>&1; then
        zypper --non-interactive install openssh-server openssh-clients iproute2
    elif command -v apk >/dev/null 2>&1; then
        apk add --no-cache openssh openssh-keygen iproute2
    else
        die "OpenSSH Server não instalado e nenhum gerenciador de pacotes conhecido encontrado."
    fi

    find_sshd >/dev/null 2>&1 || die "OpenSSH Server não foi localizado apos a instalação."
    command -v ssh-keygen >/dev/null 2>&1 || die "ssh-keygen não foi localizado apos a instalação."
}

ensure_python3() {
    if command -v python3 >/dev/null 2>&1; then
        return 0
    fi
    step "Python 3 ausente. Instalando dependência do serviço de inscrição..."
    if command -v apt-get >/dev/null 2>&1; then
        DEBIAN_FRONTEND=noninteractive apt-get update -qq
        DEBIAN_FRONTEND=noninteractive apt-get install -y -qq python3
    elif command -v pacman >/dev/null 2>&1; then
        pacman -Sy --noconfirm --needed python
    elif command -v dnf >/dev/null 2>&1; then
        dnf install -y python3
    elif command -v yum >/dev/null 2>&1; then
        yum install -y python3
    elif command -v zypper >/dev/null 2>&1; then
        zypper --non-interactive install python3
    elif command -v apk >/dev/null 2>&1; then
        apk add --no-cache python3
    else
        die "Python 3 não esta instalado e nenhum gerenciador de pacotes conhecido foi encontrado."
    fi
    command -v python3 >/dev/null 2>&1 || die "não foi possível instalar Python 3."
}

ensure_openssl_cli() {
    if command -v openssl >/dev/null 2>&1; then
        return 0
    fi
    step "OpenSSL ausente. Instalando dependência..."
    if command -v apt-get >/dev/null 2>&1; then
        DEBIAN_FRONTEND=noninteractive apt-get update -qq
        DEBIAN_FRONTEND=noninteractive apt-get install -y -qq openssl
    elif command -v pacman >/dev/null 2>&1; then
        pacman -Sy --noconfirm --needed openssl
    elif command -v dnf >/dev/null 2>&1; then
        dnf install -y openssl
    elif command -v yum >/dev/null 2>&1; then
        yum install -y openssl
    elif command -v zypper >/dev/null 2>&1; then
        zypper --non-interactive install openssl
    elif command -v apk >/dev/null 2>&1; then
        apk add --no-cache openssl
    else
        die "openssl não esta instalado e nenhum gerenciador de pacotes conhecido foi encontrado."
    fi
    command -v openssl >/dev/null 2>&1 || die "não foi possível instalar openssl."
}

download_url() {
    local url="$1" out="$2"
    if command -v curl >/dev/null 2>&1; then
        curl -fsSL --connect-timeout 15 --max-time 180 -o "$out" "$url"
    elif command -v wget >/dev/null 2>&1; then
        wget -q -T 30 -O "$out" "$url"
    elif command -v python3 >/dev/null 2>&1; then
        python3 -c 'import sys, urllib.request
with urllib.request.urlopen(sys.argv[1], timeout=120) as r, open(sys.argv[2], "wb") as f:
    f.write(r.read())' "$url" "$out"
    else
        return 127
    fi
}

file_sha256() {
    local file="$1"
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$file" | awk '{ print $1 }'
    elif command -v openssl >/dev/null 2>&1; then
        openssl dgst -sha256 "$file" | awk '{ print $NF }'
    else
        return 1
    fi
}

iroh_asset_for_arch() {
    local arch
    arch="$(uname -m 2>/dev/null || echo unknown)"
    case "$arch" in
        x86_64|amd64) echo "iroh-ssh.linux $IROH_SHA256_X86_64" ;;
        aarch64|arm64) echo "iroh-ssh.linux-aarch64 $IROH_SHA256_AARCH64" ;;
        *) return 1 ;;
    esac
}

ensure_iroh_binary() {
    local asset="$1" want_sha="$2" url current tmp got
    url="$IROH_RELEASE_BASE/$asset"
    if [[ -x "$IROH_BIN" ]]; then
        current="$(file_sha256 "$IROH_BIN" 2>/dev/null || true)"
        if [[ "$current" == "$want_sha" ]]; then
            return 0
        fi
    fi
    if ! command -v curl >/dev/null 2>&1 && ! command -v wget >/dev/null 2>&1 && ! command -v python3 >/dev/null 2>&1; then
        warn "sem curl/wget/python3 para baixar iroh-ssh ($url)."
        return 1
    fi
    step "Baixando iroh-ssh $IROH_VERSION ($asset)..."
    tmp="$(mktemp)"
    if ! download_url "$url" "$tmp"; then
        rm -f "$tmp"
        warn "falha ao baixar iroh-ssh de $url."
        return 1
    fi
    got="$(file_sha256 "$tmp" 2>/dev/null || true)"
    if [[ "$got" != "$want_sha" ]]; then
        rm -f "$tmp"
        warn "checksum do iroh-ssh não confere (esperado $want_sha, obtido ${got:-vazio}); abortando instalação do iroh-ssh."
        return 1
    fi
    mkdir -p "$(dirname "$IROH_BIN")"
    cp -f "$tmp" "$IROH_BIN"
    chmod 755 "$IROH_BIN"
    rm -f "$tmp"
    return 0
}

ensure_iroh_user() {
    local nologin
    nologin="$(find_nologin)"
    if ! id "$IROH_USER" >/dev/null 2>&1; then
        useradd --system --no-create-home --home-dir "$IROH_HOME_DIR" --shell "$nologin" "$IROH_USER" \
            || { warn "não foi possível criar o usuário $IROH_USER."; return 1; }
    fi
    mkdir -p "$IROH_HOME_DIR"
    chown "$IROH_USER:$IROH_USER" "$IROH_HOME_DIR" 2>/dev/null || true
    chmod 700 "$IROH_HOME_DIR" 2>/dev/null || true
    return 0
}

init_iroh_identity() {
    local ssh_port="$1" keydir="$IROH_KEY_DIR" pid i
    mkdir -p "$keydir"
    chmod 700 "$keydir"
    if [[ ! -s "$keydir/irohssh_ed25519" || ! -s "$keydir/irohssh_ed25519.pub" ]]; then
        "$IROH_BIN" server --persist --key-dir "$keydir" --ssh-port "$ssh_port" >/dev/null 2>&1 &
        pid=$!
        for i in $(seq 1 60); do
            if [[ -s "$keydir/irohssh_ed25519" && -s "$keydir/irohssh_ed25519.pub" ]]; then
                break
            fi
            kill -0 "$pid" 2>/dev/null || break
            sleep 0.1
        done
        kill "$pid" 2>/dev/null || true
        wait "$pid" 2>/dev/null || true
    fi
    if [[ ! -s "$keydir/irohssh_ed25519" || ! -s "$keydir/irohssh_ed25519.pub" ]]; then
        warn "não foi possível gerar a identidade persistente do iroh-ssh em $keydir."
        return 1
    fi
    chmod 600 "$keydir/irohssh_ed25519" "$keydir/irohssh_ed25519.pub" 2>/dev/null || true
    chmod 700 "$keydir" 2>/dev/null || true
    chown -R "$IROH_USER:$IROH_USER" "$keydir" 2>/dev/null || true
    return 0
}

get_iroh_endpoint_id() {
    local keydir="${1:-$IROH_KEY_DIR}" id
    id="$("$IROH_BIN" info --key-dir "$keydir" 2>/dev/null | grep -oE '[0-9a-f]{64}' | head -n 1 || true)"
    if [[ "$id" =~ ^[0-9a-f]{64}$ ]]; then
        printf '%s' "$id"
        return 0
    fi
    return 1
}

install_iroh_service() {
    local ssh_port="$1" unit="/etc/systemd/system/$IROH_SERVICE_NAME"
    cat > "$unit" <<EOF
[Unit]
Description=remote-proxy-tool Iroh P2P SSH endpoint
Wants=network-online.target
After=network-online.target

[Service]
Type=simple
User=$IROH_USER
Group=$IROH_USER
Environment=HOME=$IROH_HOME_DIR
ExecStart=$IROH_BIN server --persist --key-dir $IROH_KEY_DIR --ssh-port $ssh_port
Restart=always
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF
    chmod 644 "$unit"
    if [[ -d /run/systemd/system ]] && command -v systemctl >/dev/null 2>&1; then
        systemctl daemon-reload >/dev/null 2>&1 || true
        systemctl enable "$IROH_SERVICE_NAME" >/dev/null 2>&1 || warn "não foi possível habilitar $IROH_SERVICE_NAME."
        if systemctl restart "$IROH_SERVICE_NAME" >/dev/null 2>&1 && systemctl is-active --quiet "$IROH_SERVICE_NAME"; then
            detail "Serviço P2P Iroh ativo (systemd: $IROH_SERVICE_NAME)."
        else
            { warn "o serviço $IROH_SERVICE_NAME não subiu."; hint "journalctl -u $IROH_SERVICE_NAME"; }
            return 1
        fi
    else
        warn "systemd não esta rodando; serviço Iroh ($IROH_SERVICE_NAME) não foi iniciado."
    fi
    return 0
}

install_iroh() {
    local ssh_port="$1" asset_info asset want id
    IROH_ENDPOINT_ID=""
    asset_info="$(iroh_asset_for_arch)" || {
        warn "arquitetura $(uname -m) sem binario iroh-ssh suportado; usando modo HTTPS direto."
        return 1
    }
    asset="${asset_info%% *}"
    want="${asset_info##* }"
    if ! ensure_iroh_binary "$asset" "$want"; then
        return 1
    fi
    if ! ensure_iroh_user; then
        return 1
    fi
    if ! init_iroh_identity "$ssh_port"; then
        return 1
    fi
    if ! id="$(get_iroh_endpoint_id)"; then
        warn "não foi possível ler o Endpoint ID do iroh-ssh."
        return 1
    fi
    if ! install_iroh_service "$ssh_port"; then
        return 1
    fi
    IROH_ENDPOINT_ID="$id"
    return 0
}

ensure_group() {
    if ! getent group "$TUNNEL_GROUP" >/dev/null 2>&1; then
        groupadd "$TUNNEL_GROUP"
    fi
}

# ---------------------------------------------------------------------------
# Setup do servidor
# ---------------------------------------------------------------------------

detect_service_unit() {
    if [[ -n "${REMOTE_PROXY_SSH_SERVICE:-}" ]]; then
        echo "$REMOTE_PROXY_SSH_SERVICE"
        return 0
    fi
    if ! command -v systemctl >/dev/null 2>&1; then
        return 1
    fi

    local units u
    units="$(systemctl list-unit-files --type=service --no-legend 2>/dev/null | awk '{print $1}' || true)"
    for u in ssh.service sshd.service; do
        if grep -qx "$u" <<< "$units"; then
            echo "$u"
            return 0
        fi
    done
    # Fallback: qualquer unit que esteja ativa com nome ssh/sshd
    for u in $(systemctl list-units --type=service --state=running --no-legend 2>/dev/null | awk '{print $1}'); do
        case "$u" in
            ssh.service|sshd.service) echo "$u"; return 0 ;;
        esac
    done
    return 1
}

build_managed_block() {
    local nologin_path enroll_port="${1:-$DEFAULT_ENROLL_PORT}"
    nologin_path="$(find_nologin)"
    cat <<EOF
$MANAGED_BEGIN
# Este bloco e inserido no fim do sshd_config. O "Match all" devolve o
# contexto global antes do Match Group (obrigatorio no OpenSSH).
Match all
    GatewayPorts no
Match Group $TUNNEL_GROUP
    ForceCommand $nologin_path
    PermitTTY no
    X11Forwarding no
    AllowAgentForwarding no
    AllowTcpForwarding remote
    PermitOpen none
Match User $ENROLL_SSH_USER
    ForceCommand $nologin_path
    PermitTTY no
    X11Forwarding no
    AllowAgentForwarding no
    AllowTcpForwarding local
    PermitOpen 127.0.0.1:$enroll_port
$MANAGED_END
EOF
}

strip_managed_block() {
    local src="$1" dst="$2"
    # Os marcadores antigos podem ter pequenas diferenças de texto (acentos,
    # comentários). A identidade do bloco é o prefixo estável, não a frase.
    awk '
        /^# BEGIN remote-proxy-tool([[:space:]]|$)/ { skip = 1; found = 1; next }
        skip && /^# END remote-proxy-tool([[:space:]]|$)/ { skip = 0; next }
        !skip { print }
        END {
            if (skip) {
                print "remote-proxy: marcador BEGIN sem END no sshd_config" > "/dev/stderr"
                exit 2
            }
        }
    ' "$src" > "$dst"
}

install_sshd_config() {
    local enroll_port="${1:-$DEFAULT_ENROLL_PORT}"
    local sshd_bin ssh_keygen config tmp backup
    sshd_bin="$(find_sshd)"
    ssh_keygen="$(command -v ssh-keygen)"

    [[ -f "$SSHD_CONFIG_PATH" ]] || die "arquivo de configuração não encontrado: $SSHD_CONFIG_PATH"

    # Gera chaves de host que estiverem faltando (não sobrescreve existentes).
    "$ssh_keygen" -A >/dev/null 2>&1 || warn "ssh-keygen -A retornou erro; seguindo mesmo assim."

    tmp="$(mktemp)"
    strip_managed_block "$SSHD_CONFIG_PATH" "$tmp"

    if grep -qE '^[[:space:]]*Match[[:space:]]+Group[[:space:]]+tunnelusers' "$tmp"; then
        rm -f "$tmp"
        die "já existe um bloco 'Match Group tunnelusers' manual em $SSHD_CONFIG_PATH. Remova-o antes de rodar o setup."
    fi

    # Garante que o arquivo termine com quebra de linha antes de anexar.
    if [[ -s "$tmp" ]] && [[ "$(tail -c 1 "$tmp" | wc -l)" -eq 0 ]]; then
        printf '\n' >> "$tmp"
    fi
    build_managed_block "$enroll_port" >> "$tmp"

    if ! "$sshd_bin" -t -f "$tmp" 2>/tmp/remote-proxy-sshd-test.err; then
        local err
        err="$(cat /tmp/remote-proxy-sshd-test.err 2>/dev/null || true)"
        rm -f "$tmp" /tmp/remote-proxy-sshd-test.err
        die "configuração gerada e invalida (sshd -t falhou): ${err:-erro desconhecido}"
    fi
    rm -f /tmp/remote-proxy-sshd-test.err

    backup="${SSHD_CONFIG_PATH}.bak.remote-proxy.$(date +%Y%m%d%H%M%S)"
    cp -p "$SSHD_CONFIG_PATH" "$backup"
    cat "$tmp" > "$SSHD_CONFIG_PATH"
    rm -f "$tmp"

    # Revalida no caminho final
    if ! "$sshd_bin" -t -f "$SSHD_CONFIG_PATH" >/dev/null 2>&1; then
        cp -p "$backup" "$SSHD_CONFIG_PATH"
        die "sshd -t falhou apos aplicar; backup restaurado de $backup"
    fi
    detail "sshd_config atualizado (backup: $backup)"
}

reload_sshd_service() {
    local unit
    if [[ -d /run/systemd/system ]] && command -v systemctl >/dev/null 2>&1; then
        unit="$(detect_service_unit)" || die "não encontrei a unit systemd do sshd (ssh.service/sshd.service)."
        systemctl enable "$unit" >/dev/null 2>&1 || warn "não foi possível habilitar $unit no boot."
        if systemctl is-active --quiet "$unit"; then
            if ! systemctl reload "$unit" >/dev/null 2>&1; then
                systemctl restart "$unit"
            fi
        else
            systemctl start "$unit"
        fi
        if systemctl is-active --quiet "$unit"; then
            detail "Serviço $unit ativo e habilitado."
        else
            die "o serviço $unit não subiu." "systemctl status $unit"
        fi
    else
        warn "systemd não esta rodando neste ambiente; pulei enable/start do sshd."
        if command -v service >/dev/null 2>&1; then
            service ssh reload >/dev/null 2>&1 || service sshd reload >/dev/null 2>&1 || \
                warn "não consegui recarregar via 'service'; reinicie o sshd manualmente."
        fi
    fi
}

detect_ssh_port() {
    local sshd_bin port
    sshd_bin="$(find_sshd)"
    port="$("$sshd_bin" -T -f "$SSHD_CONFIG_PATH" 2>/dev/null | awk '$1 == "port" { print $2; exit }' || true)"
    if [[ -z "$port" ]]; then
        port="$(awk 'tolower($1) == "port" { print $2; exit }' "$SSHD_CONFIG_PATH" 2>/dev/null || true)"
    fi
    echo "${port:-22}"
}

open_firewall() {
    local port
    if [[ ! -d /run/systemd/system ]]; then
        return 0
    fi
    for port in "$@"; do
        [[ -n "$port" ]] || continue
        if command -v ufw >/dev/null 2>&1; then
            if ufw status 2>/dev/null | grep -qi 'Status: active'; then
                ufw allow "${port}/tcp" >/dev/null 2>&1 || warn "ufw: falha ao liberar ${port}/tcp"
                detail "Firewall ufw: porta ${port}/tcp liberada."
            fi
        fi
        if command -v firewall-cmd >/dev/null 2>&1; then
            if firewall-cmd --state >/dev/null 2>&1; then
                firewall-cmd --permanent --add-port="${port}/tcp" >/dev/null 2>&1 || warn "firewalld: falha ao liberar ${port}/tcp"
                firewall-cmd --reload >/dev/null 2>&1 || true
                detail "Firewall firewalld: porta ${port}/tcp liberada."
            fi
        fi
    done
}

detect_local_ip() {
    local ip_addr=""
    ip_addr="$(hostname -I 2>/dev/null | awk '{print $1}' || true)"
    if [[ -z "$ip_addr" ]] && command -v ip >/dev/null 2>&1; then
        ip_addr="$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{ for (i = 1; i <= NF; i++) if ($i == "src") { print $(i + 1); exit } }' || true)"
    fi
    if [[ -z "$ip_addr" ]] && command -v ip >/dev/null 2>&1; then
        ip_addr="$(ip -4 -o addr show scope global 2>/dev/null | awk '{ split($4, a, "/"); print a[1]; exit }' || true)"
    fi
    echo "${ip_addr:-}"
}

install_self() {
    local target="/usr/local/bin/remote-proxy"
    mkdir -p /usr/local/bin

    local src=""
    if [[ -f "$0" ]]; then
        src="$(readlink -f "$0" 2>/dev/null || echo "$0")"
    fi
    if [[ -n "$src" && "$src" != "$(readlink -f "$target" 2>/dev/null || echo "$target")" ]]; then
        cp -f "$src" "$target" || { warn "não foi possível instalar $target"; return 0; }
        chmod 755 "$target"
    elif [[ ! -f "$target" ]]; then
        if command -v curl >/dev/null 2>&1; then
            if curl -fsSL "$REPO_RAW_BASE/server/remote-proxy.sh" -o "${target}.tmp" 2>/dev/null; then
                mv "${target}.tmp" "$target"
                chmod 755 "$target"
            else
                rm -f "${target}.tmp"
                warn "não foi possível baixar o script para $target"
                return 0
            fi
        else
            warn "curl não encontrado; $target não foi instalado"
            return 0
        fi
    else
        # já esta instalado no destino
        chmod 755 "$target" 2>/dev/null || true
    fi
}

# ---------------------------------------------------------------------------
# Serviço de inscrição automática (HTTPS com token + certificado fixado)
# ---------------------------------------------------------------------------

set_env_value() {
    local file="$1" key="$2" value="$3" tmp
    mkdir -p "$(dirname "$file")"
    tmp="$(mktemp)"
    if [[ -f "$file" ]]; then
        grep -v "^${key}=" "$file" > "$tmp" || true
    fi
    printf '%s=%s\n' "$key" "$value" >> "$tmp"
    cat "$tmp" > "$file"
    rm -f "$tmp"
    chmod 600 "$file"
}

get_env_value() {
    local file="$1" key="$2"
    [[ -f "$file" ]] || return 0
    awk -F= -v k="$key" '$1 == k { sub(/^[^=]*=/, ""); print; exit }' "$file"
}

normalize_enroll_host() {
    local h="$1"
    h="${h#https://}"
    h="${h#http://}"
    h="${h%%/*}"
    if [[ "$h" =~ ^[A-Za-z0-9._-]+$ ]]; then
        printf '%s' "$h"
        return 0
    fi
    if [[ "$h" =~ ^\[[0-9A-Fa-f:]+\]$ ]]; then
        printf '%s' "$h"
        return 0
    fi
    return 1
}

generate_enroll_token() {
    python3 -c 'import secrets; print(secrets.token_urlsafe(32))'
}

cert_fingerprint() {
    openssl x509 -in "$1" -noout -fingerprint -sha256 2>/dev/null \
        | sed 's/^.*=//' | tr -d ':[:space:]\r\n' | tr 'A-F' 'a-f'
}

write_enroll_server() {
    mkdir -p "$ENROLL_LIB_DIR"
    cat > "$ENROLL_SERVER_PY" <<'PYEOF'
#!/usr/bin/env python3
import hashlib
import hmac
import json
import os
import re
import ssl
import subprocess
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

ENROLL_PORT = int(os.environ.get("ENROLL_PORT", "8443"))
ENROLL_BIND = os.environ.get("ENROLL_BIND", "127.0.0.1")
try:
    ENROLL_MAX_HOSTS = int(os.environ.get("ENROLL_MAX_HOSTS", "10"))
except ValueError:
    ENROLL_MAX_HOSTS = 10
if ENROLL_MAX_HOSTS < 1:
    ENROLL_MAX_HOSTS = 1
ENROLL_TOKEN = os.environ.get("ENROLL_TOKEN", "")
ENROLL_CERT = os.environ.get("ENROLL_CERT", "/etc/tunnel-tool/enroll/cert.pem")
ENROLL_KEY = os.environ.get("ENROLL_KEY", "/etc/tunnel-tool/enroll/key.pem")
ENROLL_REGISTRY_DIR = os.environ.get("ENROLL_REGISTRY_DIR", "/etc/tunnel-tool/hosts")
ENROLL_CLI = os.environ.get("ENROLL_CLI", "/usr/local/bin/remote-proxy")
ENROLL_SSH_PORT = os.environ.get("ENROLL_SSH_PORT", "22")

MAX_BODY = 8192
KEY_RE = re.compile(
    r"^(ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp(?:256|384|521)|"
    r"sk-ssh-ed25519@openssh\.com|sk-ecdsa-sha2-nistp256@openssh\.com)"
    r"[ \t]+[A-Za-z0-9+/=]+([ \t]+[^\r\n]*)?$"
)
CLIENT_RE = re.compile(r"^[a-f0-9]{16,64}$")

_provision_lock = threading.Lock()
_fail_lock = threading.Lock()
_fail_counts = {}
FAIL_WINDOW = 300
FAIL_MAX = 20


def username_for(hostname):
    return "tun_" + hostname


def sanitize_hostname(raw):
    base = re.sub(r"[^A-Za-z0-9_]", "", str(raw or "").lower())
    if not base:
        base = "pc"
    return base[:28]


def read_conf(path):
    conf = {}
    try:
        with open(path, "r", encoding="utf-8", errors="replace") as fh:
            for line in fh:
                line = line.rstrip("\r\n")
                if "=" not in line:
                    continue
                k, v = line.split("=", 1)
                conf[k] = v
    except OSError:
        return None
    return conf


def registry_host_count():
    try:
        return sum(
            1
            for name in os.listdir(ENROLL_REGISTRY_DIR)
            if name.startswith("tun_") and name.endswith(".conf")
        )
    except OSError:
        return 0


def choose_hostname(base, client_id, pubkey_blob):
    candidate = base
    for i in range(1, 200):
        if i > 1:
            suffix = "_" + str(i)
            candidate = base[: 28 - len(suffix)] + suffix
        uname = username_for(candidate)
        path = os.path.join(ENROLL_REGISTRY_DIR, uname + ".conf")
        if not os.path.exists(path):
            return candidate
        conf = read_conf(path)
        if not conf:
            continue
        existing_cid = conf.get("CLIENT_ID", "")
        if existing_cid and hmac.compare_digest(existing_cid, client_id):
            return conf.get("HOSTNAME", candidate)
        if not existing_cid:
            auth = os.path.join("/home", uname, ".ssh", "authorized_keys")
            try:
                with open(auth, "r", encoding="utf-8", errors="replace") as fh:
                    if pubkey_blob and pubkey_blob in fh.read():
                        return conf.get("HOSTNAME", candidate)
            except OSError:
                pass
    raise RuntimeError("muitas máquinas com o mesmo nome base; escolha outro nome de computador")


def run_add(hostname, pubkey):
    try:
        proc = subprocess.run(
            [ENROLL_CLI, "add", hostname, "auto", "-"],
            input=pubkey + "\n",
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            timeout=60,
        )
    except subprocess.TimeoutExpired:
        raise RuntimeError("tempo esgotado ao provisionar a máquina no servidor")
    out = proc.stdout or ""
    if proc.returncode != 0:
        msg = ""
        for line in out.splitlines():
            if line.startswith("erro:"):
                msg = line[5:].strip()
                break
        if not msg:
            lines = [ln.strip() for ln in out.splitlines() if ln.strip()]
            msg = lines[-1] if lines else "falha ao provisionar a máquina no servidor"
        raise RuntimeError(msg)
    m_user = re.search(r"Usu[aá]rio SSH\s*:?\s+(\S+)", out)
    m_port = re.search(r"Porta remota\s*:?\s+(\d+)", out)
    if not m_user or not m_port:
        raise RuntimeError("resposta inesperada do servidor ao provisionar")
    return m_user.group(1), int(m_port.group(1))


def write_client_id(username, client_id):
    path = os.path.join(ENROLL_REGISTRY_DIR, username + ".conf")
    try:
        with open(path, "r", encoding="utf-8", errors="replace") as fh:
            lines = fh.readlines()
    except OSError:
        lines = []
    out = []
    found = False
    for line in lines:
        if line.startswith("CLIENT_ID="):
            out.append("CLIENT_ID=" + client_id + "\n")
            found = True
        else:
            out.append(line if line.endswith("\n") else line + "\n")
    if not found:
        out.append("CLIENT_ID=" + client_id + "\n")
    tmp = path + ".tmp." + str(os.getpid())
    with open(tmp, "w", encoding="utf-8") as fh:
        fh.writelines(out)
    os.chmod(tmp, 0o644)
    os.replace(tmp, path)


def is_rate_limited(ip):
    now = time.time()
    with _fail_lock:
        count, reset_at = _fail_counts.get(ip, (0, 0))
        if reset_at and now >= reset_at:
            _fail_counts.pop(ip, None)
            return False
        return count >= FAIL_MAX


def record_failure(ip):
    now = time.time()
    with _fail_lock:
        count, reset_at = _fail_counts.get(ip, (0, now + FAIL_WINDOW))
        if now >= reset_at:
            count, reset_at = 0, now + FAIL_WINDOW
        count += 1
        _fail_counts[ip] = (count, reset_at)
        if len(_fail_counts) > 2048:
            cutoff = now - FAIL_WINDOW
            for k in [k for k, v in _fail_counts.items() if v[1] < cutoff]:
                _fail_counts.pop(k, None)


class EnrollHandler(BaseHTTPRequestHandler):
    server_version = "remote-proxy-enroll"
    sys_version = ""

    def log_message(self, fmt, *args):
        sys.stderr.write("[%s] %s %s\n" % (self.log_date_time_string(), self.address_string(), fmt % args))
        sys.stderr.flush()

    def _send_json(self, status, obj):
        body = json.dumps(obj, ensure_ascii=True).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Cache-Control", "no-store")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        try:
            self.wfile.write(body)
        except OSError:
            pass

    def do_GET(self):
        if self.path == "/health":
            self._send_json(200, {"ok": True, "service": "remote-proxy-enroll"})
        else:
            self._send_json(404, {"ok": False, "error": "não encontrado"})

    def do_POST(self):
        if self.path != "/enroll":
            self._send_json(404, {"ok": False, "error": "não encontrado"})
            return
        ip = self.client_address[0] if self.client_address else "?"
        if is_rate_limited(ip):
            self._send_json(429, {"ok": False, "error": "muitas tentativas invalidas; aguarde alguns minutos"})
            return
        token = self.headers.get("X-Enroll-Token", "")
        if not ENROLL_TOKEN or not hmac.compare_digest(token, ENROLL_TOKEN):
            record_failure(ip)
            self._send_json(403, {"ok": False, "error": "token de inscrição inválido"})
            return
        try:
            length = int(self.headers.get("Content-Length", "0"))
        except ValueError:
            length = 0
        if length <= 0 or length > MAX_BODY:
            self._send_json(413 if length > MAX_BODY else 400, {"ok": False, "error": "corpo da requisicao inválido"})
            return
        try:
            raw = self.rfile.read(length)
            data = json.loads(raw.decode("utf-8"))
        except Exception:
            self._send_json(400, {"ok": False, "error": "JSON inválido"})
            return
        if not isinstance(data, dict):
            self._send_json(400, {"ok": False, "error": "JSON inválido"})
            return

        pubkey = str(data.get("pubkey") or "").strip()
        if (
            not pubkey
            or len(pubkey) > 4096
            or "\n" in pubkey
            or "\r" in pubkey
            or any(ord(ch) < 32 or ord(ch) == 127 for ch in pubkey)
            or not KEY_RE.match(pubkey)
        ):
            self._send_json(400, {"ok": False, "error": "chave pública invalida"})
            return
        key_parts = pubkey.split(None, 2)
        pubkey_blob = key_parts[1]

        client_id = str(data.get("client_id") or "").strip().lower()
        if not CLIENT_RE.match(client_id):
            client_id = hashlib.sha256(pubkey.encode("utf-8")).hexdigest()[:32]

        base = sanitize_hostname(data.get("hostname"))
        try:
            with _provision_lock:
                hostname = choose_hostname(base, client_id, pubkey_blob)
                existing_conf = os.path.join(
                    ENROLL_REGISTRY_DIR, username_for(hostname) + ".conf"
                )
                # O limite vale para novas máquinas; uma máquina já cadastrada
                # (mesmo client_id/chave) continua podendo se re-registrar e
                # rotacionar a propria chave mesmo com o limite atingido.
                if not os.path.exists(existing_conf) and registry_host_count() >= ENROLL_MAX_HOSTS:
                    self._send_json(
                        403,
                        {
                            "ok": False,
                            "error": "limite de máquinas cadastradas atingido (%d)" % ENROLL_MAX_HOSTS,
                        },
                    )
                    return
                username, port = run_add(hostname, pubkey)
                if not re.match(r"^tun_[a-z0-9_]+$", username):
                    raise RuntimeError("nome de usuário retornado pelo servidor e inválido")
                write_client_id(username, client_id)
                conf = read_conf(os.path.join(ENROLL_REGISTRY_DIR, username + ".conf")) or {}
                final_host = conf.get("HOSTNAME", hostname)
                final_port = int(conf.get("REMOTE_PORT", port))
            self._send_json(
                200,
                {
                    "ok": True,
                    "hostname": final_host,
                    "username": username,
                    "remote_port": final_port,
                    "ssh_port": int(ENROLL_SSH_PORT),
                },
            )
        except RuntimeError as exc:
            self._send_json(400, {"ok": False, "error": str(exc)})
        except Exception as exc:
            sys.stderr.write("erro interno no /enroll: %r\n" % (exc,))
            sys.stderr.flush()
            self._send_json(500, {"ok": False, "error": "falha interna no serviço de inscrição"})


class TLSServer(ThreadingHTTPServer):
    daemon_threads = True
    allow_reuse_address = True

    def __init__(self, server_address, handler_class, ssl_context):
        self.ssl_context = ssl_context
        ThreadingHTTPServer.__init__(self, server_address, handler_class)

    def finish_request(self, request, client_address):
        request.settimeout(15)
        try:
            tls_request = self.ssl_context.wrap_socket(request, server_side=True)
        except (ssl.SSLError, OSError):
            try:
                request.close()
            except OSError:
                pass
            return
        try:
            self.RequestHandlerClass(tls_request, client_address, self)
        finally:
            try:
                tls_request.close()
            except OSError:
                pass

    def handle_error(self, request, client_address):
        exc = sys.exc_info()[1]
        sys.stderr.write("erro ao atender %s: %s\n" % (client_address[0] if client_address else "?", exc))
        sys.stderr.flush()


def main():
    if not ENROLL_TOKEN:
        sys.exit("ENROLL_TOKEN vazio; configure o serviço com remote-proxy setup")
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    try:
        ctx.minimum_version = ssl.TLSVersion.TLSv1_2
    except Exception:
        pass
    ctx.load_cert_chain(ENROLL_CERT, ENROLL_KEY)
    server = TLSServer((ENROLL_BIND, ENROLL_PORT), EnrollHandler, ctx)
    sys.stderr.write("remote-proxy enrollment ouvindo em %s:%d\n" % (ENROLL_BIND, ENROLL_PORT))
    sys.stderr.flush()
    try:
        server.serve_forever(poll_interval=0.5)
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()
PYEOF
    chmod 755 "$ENROLL_SERVER_PY"
}

restart_enroll_service() {
    if [[ -d /run/systemd/system ]] && command -v systemctl >/dev/null 2>&1; then
        systemctl restart "$ENROLL_SERVICE_NAME" >/dev/null 2>&1 && systemctl is-active --quiet "$ENROLL_SERVICE_NAME"
        return $?
    fi
    warn "systemd não esta rodando; reinicie manualmente o serviço de inscrição para aplicar a alteracao."
    return 1
}

resolve_enroll_port() {
    local port="${REMOTE_PROXY_ENROLL_PORT:-$(get_env_value "$ENROLL_ENV" ENROLL_PORT || true)}"
    if [[ -z "$port" ]]; then
        port="$DEFAULT_ENROLL_PORT"
    fi
    if ! [[ "$port" =~ ^[0-9]+$ ]] || (( port < 1024 || port > 65535 )); then
        die "porta de inscrição invalida: $port (use um número entre 1024 e 65535)."
    fi
    echo "$port"
}

validate_max_hosts() {
    local value="$1"
    if ! [[ "$value" =~ ^[0-9]+$ ]] || (( value < 1 || value > MAX_HOSTS_CAP )); then
        die "limite de máquinas inválido: $value (use um número entre 1 e $MAX_HOSTS_CAP)."
    fi
    echo "$value"
}

resolve_max_hosts() {
    local value="${REMOTE_PROXY_MAX_HOSTS:-$(get_env_value "$ENROLL_ENV" ENROLL_MAX_HOSTS || true)}"
    if [[ -z "$value" ]]; then
        value="$DEFAULT_MAX_HOSTS"
    fi
    validate_max_hosts "$value"
}

install_enroll_ssh_user() {
    local port="$1" nologin home_dir ssh_dir auth pub_content key_line
    nologin="$(find_nologin)"
    if ! getent group "$ENROLL_SSH_USER" >/dev/null 2>&1; then
        groupadd --system "$ENROLL_SSH_USER" 2>/dev/null || groupadd "$ENROLL_SSH_USER" || {
            warn "não foi possível criar o grupo $ENROLL_SSH_USER."
            return 1
        }
    fi
    if ! id "$ENROLL_SSH_USER" >/dev/null 2>&1; then
        useradd --system --gid "$ENROLL_SSH_USER" --shell "$nologin" --create-home \
            --home-dir "/home/$ENROLL_SSH_USER" "$ENROLL_SSH_USER" || {
            warn "não foi possível criar o usuário $ENROLL_SSH_USER."
            return 1
        }
    else
        usermod -s "$nologin" "$ENROLL_SSH_USER" >/dev/null 2>&1 || true
    fi

    mkdir -p "$ENROLL_DIR"
    chmod 700 "$ENROLL_DIR"
    if [[ ! -s "$ENROLL_SSH_KEY" || ! -s "$ENROLL_SSH_PUB" ]]; then
        rm -f "$ENROLL_SSH_KEY" "$ENROLL_SSH_PUB"
        ssh-keygen -q -t ed25519 -N '' -f "$ENROLL_SSH_KEY" -C "remote-proxy-enroll" >/dev/null 2>&1 || {
            warn "falha ao gerar a chave SSH de inscrição."
            return 1
        }
    fi
    chmod 600 "$ENROLL_SSH_KEY"
    chmod 644 "$ENROLL_SSH_PUB"

    pub_content="$(head -n 1 "$ENROLL_SSH_PUB" | tr -d '\r')"
    [[ -n "$pub_content" ]] || { warn "chave pública de inscrição vazia."; return 1; }

    home_dir="/home/$ENROLL_SSH_USER"
    ssh_dir="$home_dir/.ssh"
    auth="$ssh_dir/authorized_keys"
    mkdir -p "$home_dir" "$ssh_dir"
    chmod 700 "$home_dir" "$ssh_dir"
    chown "$ENROLL_SSH_USER:$ENROLL_SSH_USER" "$home_dir" "$ssh_dir" 2>/dev/null || true

    # Esta chave so pode abrir um encaminhamento local para o HTTPS de
    # inscrição em 127.0.0.1:<porta>. Não da shell e não acessa mais nada.
    key_line="restrict,port-forwarding,permitopen=\"127.0.0.1:${port}\" ${pub_content}"
    printf '%s\n' "$key_line" > "$auth"
    chmod 600 "$auth"
    chown "$ENROLL_SSH_USER:$ENROLL_SSH_USER" "$auth" 2>/dev/null || true
    return 0
}

rotate_enroll_ssh_key() {
    local port="$1"
    if id "$ENROLL_SSH_USER" >/dev/null 2>&1; then
        if command -v pkill >/dev/null 2>&1; then
            pkill -u "$ENROLL_SSH_USER" >/dev/null 2>&1 || true
        fi
    fi
    rm -f "$ENROLL_SSH_KEY" "$ENROLL_SSH_PUB"
    install_enroll_ssh_user "$port"
}

install_enrollment() {
    local ssh_port="$1" port="$2" bind="$3" iroh_id="${4:-}" max_hosts="${5:-$DEFAULT_MAX_HOSTS}"
    local python_bin openssl_bin cert key fp token host orig_host

    validate_max_hosts "$max_hosts" >/dev/null
    if ! [[ "$bind" =~ ^[A-Za-z0-9.:_-]+$ ]]; then
        die "endereço de bind da inscrição inválido: $bind"
    fi
    python_bin="$(command -v python3)"
    openssl_bin="$(command -v openssl)"

    mkdir -p "$ENROLL_DIR"
    chmod 700 "$ENROLL_DIR"
    write_enroll_server

    cert="$ENROLL_DIR/cert.pem"
    key="$ENROLL_DIR/key.pem"
    if [[ ! -s "$cert" || ! -s "$key" ]]; then
        "$openssl_bin" req -x509 -newkey rsa:2048 -sha256 -days 3650 -nodes \
            -keyout "$key" -out "$cert" -subj "/CN=remote-proxy-enroll" >/dev/null 2>&1 \
            || die "falha ao gerar certificado TLS do serviço de inscrição."
        chmod 600 "$key"
        chmod 644 "$cert"
    fi
    fp="$(cert_fingerprint "$cert")"
    [[ "$fp" =~ ^[0-9a-f]{64}$ ]] || die "não foi possível calcular o fingerprint do certificado de inscrição."

    token="$(get_env_value "$ENROLL_ENV" ENROLL_TOKEN || true)"
    if [[ -z "$token" ]]; then
        token="$(generate_enroll_token)"
    fi

    host="${REMOTE_PROXY_ENROLL_HOST:-$(get_env_value "$ENROLL_ENV" ENROLL_HOST || true)}"
    if [[ -z "$host" ]]; then
        host="$(detect_local_ip)"
    fi
    if [[ -z "$host" ]]; then
        host="$(hostname -f 2>/dev/null || hostname 2>/dev/null || echo 127.0.0.1)"
    fi
    orig_host="$host"
    host="$(normalize_enroll_host "$host")" || die "host de inscrição inválido: $orig_host (use hostname/IPv4 ou [IPv6], sem esquema/porta; ou defina REMOTE_PROXY_ENROLL_HOST)."

    install_enroll_ssh_user "$port" || warn "não foi possível preparar o usuário de encaminhamento da inscrição ($ENROLL_SSH_USER); o modo direto HTTPS continua disponivel."

    local tmp
    tmp="$(mktemp)"
    cat > "$tmp" <<EOF
ENROLL_PORT=$port
ENROLL_BIND=$bind
ENROLL_TOKEN=$token
ENROLL_CERT=$cert
ENROLL_KEY=$key
ENROLL_FINGERPRINT=$fp
ENROLL_HOST=$host
ENROLL_SSH_PORT=$ssh_port
ENROLL_REGISTRY_DIR=$REGISTRY_DIR
ENROLL_CLI=/usr/local/bin/remote-proxy
ENROLL_IROH_ID=$iroh_id
ENROLL_MAX_HOSTS=$max_hosts
EOF
    cat "$tmp" > "$ENROLL_ENV"
    rm -f "$tmp"
    chmod 600 "$ENROLL_ENV"
    chown root:root "$ENROLL_ENV" 2>/dev/null || true

    if [[ -d /run/systemd/system ]] && command -v systemctl >/dev/null 2>&1; then
        local unit_path="/etc/systemd/system/$ENROLL_SERVICE_NAME"
        cat > "$unit_path" <<EOF
[Unit]
Description=remote-proxy-tool enrollment HTTPS service
After=network.target

[Service]
Type=simple
EnvironmentFile=$ENROLL_ENV
ExecStart=$python_bin $ENROLL_SERVER_PY
Restart=always
RestartSec=3

[Install]
WantedBy=multi-user.target
EOF
        chmod 644 "$unit_path"
        systemctl daemon-reload >/dev/null 2>&1 || true
        systemctl enable "$ENROLL_SERVICE_NAME" >/dev/null 2>&1 || warn "não foi possível habilitar $ENROLL_SERVICE_NAME."
        if systemctl restart "$ENROLL_SERVICE_NAME" >/dev/null 2>&1 && systemctl is-active --quiet "$ENROLL_SERVICE_NAME"; then
            if [[ "$bind" == "127.0.0.1" ]]; then
                detail "Serviço de inscrição ativo em https://127.0.0.1:$port (systemd: $ENROLL_SERVICE_NAME)."
            else
                detail "Serviço de inscrição ativo em https://$host:$port (systemd: $ENROLL_SERVICE_NAME)."
            fi
        else
            { warn "o serviço $ENROLL_SERVICE_NAME não subiu."; hint "journalctl -u $ENROLL_SERVICE_NAME"; }
        fi
    else
        warn "systemd não esta rodando; serviço de inscrição não foi iniciado (arquivos em $ENROLL_DIR)."
    fi
}

build_invite_string() {
    local host="$1" port="$2" token="$3" fp="$4" ssh_port="$5" iroh_id="${6:-}"
    ENROLL_INV_HOST="$host" ENROLL_INV_PORT="$port" ENROLL_INV_TOKEN="$token" \
    ENROLL_INV_FP="$fp" ENROLL_INV_SSH="$ssh_port" ENROLL_INV_IROH="$iroh_id" \
    ENROLL_INV_KEY_FILE="$ENROLL_SSH_KEY" python3 - <<'PY'
import base64, json, os
host = os.environ["ENROLL_INV_HOST"]
port = os.environ["ENROLL_INV_PORT"]
token = os.environ["ENROLL_INV_TOKEN"]
fp = os.environ["ENROLL_INV_FP"]
ssh_port = int(os.environ["ENROLL_INV_SSH"])
iroh = os.environ.get("ENROLL_INV_IROH", "")
if iroh:
    with open(os.environ["ENROLL_INV_KEY_FILE"], "r", encoding="utf-8") as fh:
        enroll_key = fh.read()
    payload = {
        "v": 2,
        "i": iroh,
        "e": enroll_key,
        "t": token,
        "f": fp,
        "p": ssh_port,
    }
else:
    payload = {
        "v": 1,
        "u": "https://%s:%s/enroll" % (host, port),
        "t": token,
        "f": fp,
        "h": host,
        "p": ssh_port,
    }
raw = json.dumps(payload, separators=(",", ":")).encode("utf-8")
print(base64.urlsafe_b64encode(raw).decode("ascii").rstrip("="))
PY
}

invite_parts() {
    local host_override="${1:-}" port token fp ssh_port host iroh_id invite mode note
    INVITE_VALUE=""
    INVITE_MODE_LABEL=""
    INVITE_NOTE=""
    [[ -s "$ENROLL_ENV" ]] || return 0
    port="$(get_env_value "$ENROLL_ENV" ENROLL_PORT || true)"
    token="$(get_env_value "$ENROLL_ENV" ENROLL_TOKEN || true)"
    fp="$(get_env_value "$ENROLL_ENV" ENROLL_FINGERPRINT || true)"
    ssh_port="$(get_env_value "$ENROLL_ENV" ENROLL_SSH_PORT || true)"
    host="${host_override:-$(get_env_value "$ENROLL_ENV" ENROLL_HOST || true)}"
    iroh_id="$(get_env_value "$ENROLL_ENV" ENROLL_IROH_ID || true)"
    [[ -n "$port" && -n "$token" && -n "$fp" ]] || return 0

    if [[ -n "$iroh_id" && -s "$ENROLL_SSH_KEY" ]]; then
        invite="$(build_invite_string "" "$port" "$token" "$fp" "${ssh_port:-22}" "$iroh_id")"
        mode="P2P via Iroh"
        note="Não precisa de IP público nem de port forwarding."
    else
        [[ -n "$host" ]] || return 0
        invite="$(build_invite_string "$host" "$port" "$token" "$fp" "${ssh_port:-22}" "")"
        mode="HTTPS direto"
        note="O serviço precisa estar acessível em https://$host:$port a partir da máquina hospedeira."
    fi
    INVITE_VALUE="$invite"
    INVITE_MODE_LABEL="$mode"
    INVITE_NOTE="$note"
}

print_windows_line() {
    printf '  %s$env:REMOTE_PROXY_INVITE='\''%s'\''; iex (irm %s/windows/setup.ps1)%s\n' \
        "$C_CMD" "$INVITE_VALUE" "$REPO_RAW_BASE" "$C_RESET"
}

print_linux_line() {
    printf '  %scurl -fsSL %s/linux/setup.sh | REMOTE_PROXY_INVITE='\''%s'\'' bash%s\n' \
        "$C_CMD" "$REPO_RAW_BASE" "$INVITE_VALUE" "$C_RESET"
}

print_invite_block() {
    invite_parts "${1:-}" || return $?
    [[ -n "$INVITE_VALUE" ]] || return 0

    header "Windows e Linux ($INVITE_MODE_LABEL)"
    say "  Execute uma vez, na máquina escolhida como proxy:"
    say ""
    say "  Windows (PowerShell):"
    print_windows_line
    say ""
    say "  Linux (bash):"
    print_linux_line
    say ""
    say "  $INVITE_NOTE"
}

# Porta de exemplo para a secao "Proxy": primeira maquina online, senao a primeira cadastrada.
example_proxy_port() {
    local conf REMOTE_PORT first=""
    shopt -s nullglob
    for conf in "$REGISTRY_DIR"/*.conf; do
        REMOTE_PORT=""
        # shellcheck disable=SC1090
        source "$conf" 2>/dev/null || continue
        [[ -n "${REMOTE_PORT:-}" ]] || continue
        [[ -n "$first" ]] || first="$REMOTE_PORT"
        if port_is_online "$REMOTE_PORT"; then printf '%s' "$REMOTE_PORT"; shopt -u nullglob; return 0; fi
    done
    shopt -u nullglob
    printf '%s' "${first:-<porta>}"
}

port_is_online() {
    command -v ss >/dev/null 2>&1 || return 1
    ss -ltnH "sport = :${1}" 2>/dev/null | grep -qE "(127\.0\.0\.1|\[::1\]):${1}\b"
}

print_proxy_block() {
    local p
    p="$(example_proxy_port)"
    header "Proxy"
    say "  Cada máquina conectada abre um SOCKS5 neste servidor (127.0.0.1:<porta>)."
    say "  O tráfego sai pela internet da máquina hospedeira (Windows ou Linux). Portas: remote-proxy list"
    say ""
    say "  curl --socks5-hostname 127.0.0.1:$p https://ifconfig.me"
    say "  export ALL_PROXY=socks5h://127.0.0.1:$p"
    say ""
    say "  Use socks5h (e --socks5-hostname) para resolver DNS pela máquina hospedeira."
}

print_commands_block() {
    header "Comandos"
    say "  remote-proxy list                 máquinas e status"
    say "  remote-proxy invite --rotate      novo convite (invalida os anteriores)"
    say "  remote-proxy add <nome> [porta]   cadastro manual, sem convite"
    say "  remote-proxy remove <nome>        remove uma máquina"
}

print_overview() {
    [[ -s "$ENROLL_ENV" ]] || die "O servidor ainda não foi configurado." "remote-proxy setup"
    print_invite_block
    print_proxy_block
    print_machines_block
    print_commands_block
}

print_machines_block() {
    local n=0 on=0 conf REMOTE_PORT
    shopt -s nullglob
    for conf in "$REGISTRY_DIR"/*.conf; do
        REMOTE_PORT=""
        # shellcheck disable=SC1090
        source "$conf" 2>/dev/null || continue
        [[ -n "${REMOTE_PORT:-}" ]] || continue
        n=$((n + 1))
        if port_is_online "$REMOTE_PORT"; then on=$((on + 1)); fi
    done
    shopt -u nullglob
    header "Máquinas"
    if (( n == 0 )); then
        say "  Nenhuma ainda. Rode um dos comandos acima (Windows ou Linux)."
    else
        if (( n == 1 )); then say "  1 máquina cadastrada, $on online."; else say "  $n máquinas cadastradas, $on online."; fi
    fi
}


print_windows_command_only() {
    local port token fp ssh_port host iroh_id
    [[ -s "$ENROLL_ENV" ]] || die "O servidor ainda não foi configurado." "remote-proxy setup"

    port="$(get_env_value "$ENROLL_ENV" ENROLL_PORT || true)"
    token="$(get_env_value "$ENROLL_ENV" ENROLL_TOKEN || true)"
    fp="$(get_env_value "$ENROLL_ENV" ENROLL_FINGERPRINT || true)"
    ssh_port="$(get_env_value "$ENROLL_ENV" ENROLL_SSH_PORT || true)"
    host="$(get_env_value "$ENROLL_ENV" ENROLL_HOST || true)"
    iroh_id="$(get_env_value "$ENROLL_ENV" ENROLL_IROH_ID || true)"

    [[ -n "$port" && -n "$token" && -n "$fp" ]] || die "Configuração de inscrição incompleta." "remote-proxy setup"

    if [[ -z "$iroh_id" || ! -s "$ENROLL_SSH_KEY" ]]; then
        [[ -n "$host" ]] || die "Host de inscrição não configurado." "remote-proxy setup"
    fi
    invite_parts
    [[ -n "$INVITE_VALUE" ]] || die "Host de inscrição não configurado." "remote-proxy setup"

    header "Windows ($INVITE_MODE_LABEL)"
    say "  Execute no PowerShell da máquina, uma vez:"
    say ""
    print_windows_line
    say ""
    say "  $INVITE_NOTE"
}

print_linux_command_only() {
    local port token fp ssh_port host iroh_id
    [[ -s "$ENROLL_ENV" ]] || die "O servidor ainda não foi configurado." "remote-proxy setup"

    port="$(get_env_value "$ENROLL_ENV" ENROLL_PORT || true)"
    token="$(get_env_value "$ENROLL_ENV" ENROLL_TOKEN || true)"
    fp="$(get_env_value "$ENROLL_ENV" ENROLL_FINGERPRINT || true)"
    ssh_port="$(get_env_value "$ENROLL_ENV" ENROLL_SSH_PORT || true)"
    host="$(get_env_value "$ENROLL_ENV" ENROLL_HOST || true)"
    iroh_id="$(get_env_value "$ENROLL_ENV" ENROLL_IROH_ID || true)"

    [[ -n "$port" && -n "$token" && -n "$fp" ]] || die "Configuração de inscrição incompleta." "remote-proxy setup"

    if [[ -z "$iroh_id" || ! -s "$ENROLL_SSH_KEY" ]]; then
        [[ -n "$host" ]] || die "Host de inscrição não configurado." "remote-proxy setup"
    fi
    invite_parts
    [[ -n "$INVITE_VALUE" ]] || die "Host de inscrição não configurado." "remote-proxy setup"

    header "Linux ($INVITE_MODE_LABEL)"
    say "  Execute no terminal da máquina, uma vez:"
    say ""
    print_linux_line
    say ""
    say "  $INVITE_NOTE"
}

cmd_windows() {
    require_root
    print_windows_command_only
}

cmd_linux() {
    require_root
    print_linux_command_only
}

cmd_overview() {
    require_root
    print_overview
}

registry_conf_hostname() {
    local file="$1" h
    h="$(awk -F= '$1 == "HOSTNAME" { print substr($0, index($0, "=") + 1); exit }' "$file" 2>/dev/null || true)"
    h="${h%$'\r'}"
    if [[ -z "$h" ]]; then
        h="$(basename "$file" .conf)"
    fi
    printf '%s' "$h"
}

resolve_registry_target() {
    local target="${1:-}" f h u b
    target="${target//[[:space:]]/}"
    [[ -n "$target" ]] || return 1
    [[ -d "$REGISTRY_DIR" ]] || return 1
    shopt -s nullglob
    local files=("$REGISTRY_DIR"/*.conf)
    shopt -u nullglob
    for f in "${files[@]}"; do
        h="$(registry_conf_hostname "$f")"
        u="$(awk -F= '$1 == "USERNAME" { print substr($0, index($0, "=") + 1); exit }' "$f" 2>/dev/null || true)"
        u="${u%$'\r'}"
        b="$(basename "$f" .conf)"
        if [[ "${h,,}" == "${target,,}" || "${u,,}" == "${target,,}" || "${b,,}" == "${target,,}" ]]; then
            printf '%s' "$h"
            return 0
        fi
    done
    return 1
}

list_registry_hostnames() {
    local f
    [[ -d "$REGISTRY_DIR" ]] || return 0
    shopt -s nullglob
    local files=("$REGISTRY_DIR"/*.conf)
    shopt -u nullglob
    for f in "${files[@]}"; do
        registry_conf_hostname "$f"
        printf '\n'
    done
}

cmd_invite() {
    require_root
    local rotate=0 host="" arg max_hosts="" spec part canonical h
    local -a keep_specs=() revoke_specs=() keep_hosts=() revoke_hosts=() all_hosts=() to_remove=() parts=()
    local -A seen_keep=() seen_revoke=() keep_set=()

    while (( $# > 0 )); do
        arg="$1"
        shift
        case "$arg" in
            --rotate|rotate) rotate=1 ;;
            --keep|--manter)
                (( $# > 0 )) || die "faltou a lista de máquinas apos $arg."
                keep_specs+=("$1")
                shift
                ;;
            --keep=*) keep_specs+=("${arg#*=}") ;;
            --revoke|--remover)
                (( $# > 0 )) || die "faltou a lista de máquinas apos $arg."
                revoke_specs+=("$1")
                shift
                ;;
            --revoke=*) revoke_specs+=("${arg#*=}") ;;
            --max-hosts|--limite)
                (( $# > 0 )) || die "faltou o número de máquinas apos $arg."
                max_hosts="$1"
                shift
                ;;
            --max-hosts=*) max_hosts="${arg#*=}" ;;
            -h|--help)
                say "uso: remote-proxy invite [--rotate] [--keep h1,h2 | --revoke h3] [--max-hosts N] [host]"
                return 0
                ;;
            -*)
                die "opcao invalida: $arg"
                ;;
            *)
                if [[ -z "$host" ]]; then
                    host="$arg"
                else
                    die "uso: remote-proxy invite [--rotate] [--keep h1,h2 | --revoke h3] [--max-hosts N] [host]"
                fi
                ;;
        esac
    done

    [[ -s "$ENROLL_ENV" ]] || die "O serviço de inscrição ainda não foi configurado. Execute: remote-proxy setup"
    if (( ${#keep_specs[@]} > 0 && ${#revoke_specs[@]} > 0 )); then
        die "use --keep ou --revoke, não os dois juntos."
    fi
    if (( (${#keep_specs[@]} > 0 || ${#revoke_specs[@]} > 0) && ! rotate )); then
        die "--keep/--revoke devem ser usados junto com --rotate."
    fi
    if [[ -n "$max_hosts" ]]; then
        max_hosts="$(validate_max_hosts "$max_hosts")"
    fi

    # Resolve e valida todas as selecoes ANTES de alterar token/chave/serviço.
    if (( ${#keep_specs[@]} > 0 )); then
        for spec in "${keep_specs[@]}"; do
            parts=()
            IFS=',' read -r -a parts <<< "$spec"
            local found_any=0
            for part in "${parts[@]}"; do
                part="${part//[[:space:]]/}"
                [[ -n "$part" ]] || continue
                found_any=1
                canonical="$(resolve_registry_target "$part")" \
                    || die "máquina não encontrada no registro: $part (nada foi alterado)."
                if [[ -z "${seen_keep[$canonical]+x}" ]]; then
                    seen_keep["$canonical"]=1
                    keep_hosts+=("$canonical")
                fi
            done
            (( found_any )) || die "lista de --keep vazia."
        done
    fi
    if (( ${#revoke_specs[@]} > 0 )); then
        for spec in "${revoke_specs[@]}"; do
            parts=()
            IFS=',' read -r -a parts <<< "$spec"
            local found_any=0
            for part in "${parts[@]}"; do
                part="${part//[[:space:]]/}"
                [[ -n "$part" ]] || continue
                found_any=1
                canonical="$(resolve_registry_target "$part")" \
                    || die "máquina não encontrada no registro: $part (nada foi alterado)."
                if [[ -z "${seen_revoke[$canonical]+x}" ]]; then
                    seen_revoke["$canonical"]=1
                    revoke_hosts+=("$canonical")
                fi
            done
            (( found_any )) || die "lista de --revoke vazia."
        done
    fi

    if (( ${#keep_hosts[@]} > 0 )); then
        for h in "${keep_hosts[@]}"; do
            keep_set["$h"]=1
        done
        while IFS= read -r h; do
            [[ -n "$h" ]] || continue
            all_hosts+=("$h")
        done < <(list_registry_hostnames)
        for h in "${all_hosts[@]}"; do
            if [[ -z "${keep_set[$h]+x}" ]]; then
                to_remove+=("$h")
            fi
        done
    elif (( ${#revoke_hosts[@]} > 0 )); then
        to_remove=("${revoke_hosts[@]}")
    fi

    if (( rotate )); then
        local new_token iroh_id enroll_port
        new_token="$(generate_enroll_token)"
        set_env_value "$ENROLL_ENV" ENROLL_TOKEN "$new_token"
        iroh_id="$(get_env_value "$ENROLL_ENV" ENROLL_IROH_ID || true)"
        if [[ -n "$iroh_id" ]]; then
            enroll_port="$(get_env_value "$ENROLL_ENV" ENROLL_PORT || true)"
            rotate_enroll_ssh_key "${enroll_port:-$DEFAULT_ENROLL_PORT}" \
                || warn "não foi possível rotacionar a chave SSH de inscrição."
        fi
        success "Convite rotacionado. Convites anteriores foram invalidados."
    fi
    if [[ -n "$max_hosts" ]]; then
        set_env_value "$ENROLL_ENV" ENROLL_MAX_HOSTS "$max_hosts"
        detail "Limite de máquinas cadastradas atualizado para $max_hosts."
    fi
    if (( ${#keep_hosts[@]} > 0 )); then
        detail "Máquinas mantidas: ${keep_hosts[*]}"
        if (( ${#to_remove[@]} == 0 )); then
            detail "Nenhuma máquina precisou ser removida."
        fi
    fi
    if (( ${#to_remove[@]} > 0 )); then
        for h in "${to_remove[@]}"; do
            cmd_remove "$h"
        done
    fi
    if (( rotate )) || [[ -n "$max_hosts" ]]; then
        restart_enroll_service || true
    fi
    if [[ -n "$host" ]]; then
        local orig_host="$host"
        host="$(normalize_enroll_host "$host")" || die "host inválido: $orig_host (use hostname/IPv4 ou [IPv6], sem esquema/porta)."
        set_env_value "$ENROLL_ENV" ENROLL_HOST "$host"
    fi
    print_invite_block "$host"
    if [[ -d /run/systemd/system ]] && command -v systemctl >/dev/null 2>&1; then
        if ! systemctl is-active --quiet "$ENROLL_SERVICE_NAME"; then
            { warn "o serviço $ENROLL_SERVICE_NAME não está ativo."; hint "systemctl start $ENROLL_SERVICE_NAME"; }
        fi
    fi
}

cmd_setup() {
    require_root
    ensure_openssh
    ensure_python3
    ensure_openssl_cli
    ensure_group
    install_self

    local port enroll_port max_hosts bind iroh_status cli_status ips fw_note
    enroll_port="$(resolve_enroll_port)"
    max_hosts="$(resolve_max_hosts)"
    install_sshd_config "$enroll_port"
    reload_sshd_service

    port="$(detect_ssh_port)"
    IROH_ENDPOINT_ID=""
    if install_iroh "$port"; then
        iroh_status="ativo"
    else
        iroh_status="indisponivel; usando HTTPS direto"
    fi

    if [[ -n "${REMOTE_PROXY_ENROLL_BIND:-}" ]]; then
        bind="$REMOTE_PROXY_ENROLL_BIND"
    elif [[ -n "$IROH_ENDPOINT_ID" ]]; then
        bind="127.0.0.1"
    else
        bind="0.0.0.0"
    fi
    install_enrollment "$port" "$enroll_port" "$bind" "${IROH_ENDPOINT_ID:-}" "$max_hosts"

    fw_note="SSH ${port}/tcp"
    if [[ "$bind" == "127.0.0.1" ]]; then
        open_firewall "$port"
    else
        open_firewall "$port" "$enroll_port"
        fw_note="$fw_note + inscrição ${enroll_port}/tcp"
    fi

    ips="$(detect_local_ip)"
    if [[ -x /usr/local/bin/remote-proxy ]]; then
        cli_status="/usr/local/bin/remote-proxy"
    else
        cli_status="não instalada (use o caminho deste script)"
    fi

    header "Servidor configurado"
    printf '  SSH         porta %s\n' "$port"
    printf '  Iroh P2P    %s\n' "$iroh_status"
    printf '  Inscrição   %s:%s\n' "$bind" "$enroll_port"
    print_overview
}

# ---------------------------------------------------------------------------
# Provisionamento de hosts
# ---------------------------------------------------------------------------

read_pubkey() {
    local arg="${1:-}" content=""
    if [[ -n "$arg" && "$arg" != "-" ]]; then
        [[ -f "$arg" ]] || die "chave pública não encontrada em $arg"
        content="$(tr -d '\r' < "$arg" | head -n 1)"
    elif [[ "$arg" == "-" || ! -t 0 ]]; then
        content="$(tr -d '\r' | head -n 1)"
    else
        printf 'Cole a chave pública da máquina hospedeira (linha ssh-ed25519 ...):\n> ' >&2
        IFS= read -r content || true
    fi

    # Remove espacos nas pontas
    content="$(printf '%s' "$content" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
    [[ -n "$content" ]] || die "nenhuma chave pública informada."
    if ! [[ "$content" =~ ^(ssh-(ed25519|rsa)|ecdsa-sha2-nistp(256|384|521)|sk-(ssh-ed25519|ecdsa-sha2-nistp256)@openssh\.com)[[:space:]]+[A-Za-z0-9+/=]+([[:space:]].*)?$ ]]; then
        die "formato de chave pública inválido (esperado: ssh-ed25519 AAAA... comentario)."
    fi
    printf '%s' "$content"
}

port_in_registry() {
    local port="$1" exclude_file="${2:-}" f
    shopt -s nullglob
    for f in "$REGISTRY_DIR"/*.conf; do
        [[ "$f" == "$exclude_file" ]] && continue
        if grep -qE "^REMOTE_PORT=${port}$" "$f" 2>/dev/null; then
            shopt -u nullglob
            return 0
        fi
    done
    shopt -u nullglob
    return 1
}

next_free_port() {
    local max="$DEFAULT_PORT_START" f p
    shopt -s nullglob
    for f in "$REGISTRY_DIR"/*.conf; do
        p="$(awk -F= '$1 == "REMOTE_PORT" { print $2; exit }' "$f" 2>/dev/null || true)"
        if [[ "$p" =~ ^[0-9]+$ ]] && (( p >= max )); then
            max=$((p + 1))
        fi
    done
    shopt -u nullglob
    (( max <= 65535 )) || return 1
    echo "$max"
}

cmd_add() {
    require_root
    ensure_openssh
    ensure_group

    local hostname_arg="${1:-}"
    [[ -n "$hostname_arg" ]] || die "uso: remote-proxy add <hostname> [porta|auto] [arquivo.pub|-]"
    if ! [[ "$hostname_arg" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,62}$ ]]; then
        die "hostname inválido (use letras, números, ponto, hifen e underscore; ate 63 chars)."
    fi

    local sanitized username
    sanitized="$(printf '%s' "$hostname_arg" | tr -cd 'a-zA-Z0-9_' | tr 'A-Z' 'a-z')"
    [[ -n "$sanitized" ]] || die "hostname não gera nome de usuário valido."
    username="tun_${sanitized}"
    (( ${#username} <= 32 )) || die "hostname longo demais: o usuário SSH ficaria com mais de 32 caracteres. Use um nome com ate 28 caracteres."

    mkdir -p "$REGISTRY_DIR"
    local registry_file="$REGISTRY_DIR/${username}.conf"

    if [[ -f "$registry_file" ]]; then
        local existing_host
        existing_host="$(awk -F= '$1 == "HOSTNAME" { print $2; exit }' "$registry_file")"
        if [[ "$existing_host" != "$hostname_arg" ]]; then
            die "colisao: o usuário $username já esta registrado para o hostname '$existing_host'. Escolha outro hostname."
        fi
    fi

    local port_arg="${2:-auto}"
    local remote_port=""
    if [[ -z "$port_arg" || "$port_arg" == "auto" || "$port_arg" == "-" ]]; then
        if [[ -f "$registry_file" ]]; then
            remote_port="$(awk -F= '$1 == "REMOTE_PORT" { print $2; exit }' "$registry_file")"
        fi
        if [[ -z "$remote_port" ]]; then
            remote_port="$(next_free_port)" || die "não ha portas livres na faixa 1024-65535."
        fi
    else
        remote_port="$port_arg"
    fi
    if ! [[ "$remote_port" =~ ^[0-9]+$ ]] || (( remote_port < 1024 || remote_port > 65535 )); then
        die "porta remota invalida (use um número entre 1024 e 65535)."
    fi
    if port_in_registry "$remote_port" "$registry_file"; then
        die "a porta $remote_port já esta registrada para outro host."
    fi

    local pubkey_content
    pubkey_content="$(read_pubkey "${3:-}")"
    local pubkey_blob
    pubkey_blob="$(awk '{print $2}' <<< "$pubkey_content")"

    # Não permite reutilizar a mesma chave pública em outra máquina.
    shopt -s nullglob
    local f other_user other_auth
    for f in "$REGISTRY_DIR"/*.conf; do
        [[ "$f" == "$registry_file" ]] && continue
        other_user="$(awk -F= '$1 == "USERNAME" { print $2; exit }' "$f")"
        [[ -n "$other_user" ]] || continue
        other_auth="/home/${other_user}/.ssh/authorized_keys"
        if [[ -f "$other_auth" ]] && grep -qF -- "$pubkey_blob" "$other_auth" 2>/dev/null; then
            shopt -u nullglob
            die "esta chave pública já esta em uso pela máquina $other_user. Gere uma chave exclusiva para cada máquina."
        fi
    done
    shopt -u nullglob

    local nologin_path
    nologin_path="$(find_nologin)"

    if id "$username" >/dev/null 2>&1; then
        warn "usuário $username já existe; reaproveitando."
    else
        useradd --system --shell "$nologin_path" --create-home \
            --home-dir "/home/$username" --gid "$TUNNEL_GROUP" "$username"
        detail "Usuário $username criado."
    fi

    local home_dir="/home/$username"
    local ssh_dir="$home_dir/.ssh"
    mkdir -p "$home_dir" "$ssh_dir"
    chmod 700 "$home_dir" "$ssh_dir"
    chown "$username:$TUNNEL_GROUP" "$home_dir" "$ssh_dir"

    local authorized_keys="$ssh_dir/authorized_keys"
    local key_line
    key_line="restrict,port-forwarding,permitlisten=\"localhost:${remote_port}\" ${pubkey_content}"

    # Uma unica chave por máquina: ao re-adicionar, a chave antiga e substituida.
    # Se a chave realmente mudou, encerra sessoes antigas desse usuário.
    if [[ -f "$authorized_keys" ]] && [[ -s "$authorized_keys" ]] && ! grep -qF -- "$pubkey_blob" "$authorized_keys" 2>/dev/null; then
        if command -v pkill >/dev/null 2>&1; then
            pkill -u "$username" >/dev/null 2>&1 || true
        fi
    fi

    local tmp
    tmp="$(mktemp)"
    printf '%s\n' "$key_line" > "$tmp"
    cat "$tmp" > "$authorized_keys"
    rm -f "$tmp"
    chmod 600 "$authorized_keys"
    chown "$username:$TUNNEL_GROUP" "$authorized_keys"

    cat > "$registry_file" <<EOF
HOSTNAME=$hostname_arg
USERNAME=$username
REMOTE_PORT=$remote_port
PROVISIONED_AT=$(date -Iseconds)
EOF
    chmod 644 "$registry_file"

    success "Máquina cadastrada: $hostname_arg"
    printf '  Usuário SSH   %s\n  Porta remota  %s\n  SOCKS5        127.0.0.1:%s (neste servidor)\n' \
        "$username" "$remote_port" "$remote_port"
}

# ---------------------------------------------------------------------------
# Listagem e remocao
# ---------------------------------------------------------------------------

cmd_list() {
    if [[ ! -d "$REGISTRY_DIR" ]]; then
        say "Nenhuma máquina cadastrada."
        return 0
    fi

    local found=0 conf HOSTNAME USERNAME REMOTE_PORT status status_label
    shopt -s nullglob
    local files=("$REGISTRY_DIR"/*.conf)
    shopt -u nullglob
    if (( ${#files[@]} == 0 )); then
        say "Nenhuma máquina cadastrada."
        return 0
    fi

    printf '%-20s %-18s %-9s %s\n' "HOSTNAME" "SOCKS5" "STATUS" "USUÁRIO"

    for conf in "${files[@]}"; do
        HOSTNAME=""; USERNAME=""; REMOTE_PORT=""
        # shellcheck disable=SC1090
        source "$conf" 2>/dev/null || continue
        [[ -n "${REMOTE_PORT:-}" ]] || continue

        status="offline"
        if port_is_online "$REMOTE_PORT"; then status="online"; fi

        printf '%-20s %-18s %-9s %s\n' \
            "$HOSTNAME" "127.0.0.1:${REMOTE_PORT}" "$status" "$USERNAME"
        found=1
    done

    (( found )) || say "Nenhuma máquina válida encontrada no registro."
}
cmd_remove() {
    require_root
    local target="${1:-}"
    [[ -n "$target" ]] || die "uso: remote-proxy remove <hostname|usuário>"

    local registry_file=""
    local f HOSTNAME USERNAME REMOTE_PORT
    shopt -s nullglob
    for f in "$REGISTRY_DIR"/*.conf; do
        HOSTNAME=""; USERNAME=""; REMOTE_PORT=""
        # shellcheck disable=SC1090
        source "$f" 2>/dev/null || continue
        if [[ "$HOSTNAME" == "$target" || "$USERNAME" == "$target" || "$(basename "$f" .conf)" == "$target" ]]; then
            registry_file="$f"
            break
        fi
    done
    shopt -u nullglob

    if [[ -z "$registry_file" ]]; then
        # Pode ser que o registro já tenha sido apagado, mas o usuário exista,
        # ou que o alvo tenha sido o nome do usuário/sem sanitizacao.
        local candidate candidate_conf=""
        candidate="tun_$(printf '%s' "$target" | tr -cd 'a-zA-Z0-9_' | tr 'A-Z' 'a-z')"
        if [[ "$candidate" =~ ^tun_[a-z0-9_]+$ ]]; then
            shopt -s nullglob
            for f in "$REGISTRY_DIR"/*.conf; do
                local reg_user reg_base
                reg_user="$(awk -F= '$1 == "USERNAME" { print $2; exit }' "$f" 2>/dev/null || true)"
                if [[ "$reg_user" == "$candidate" || "$(basename "$f" .conf)" == "$candidate" ]]; then
                    candidate_conf="$f"
                    break
                fi
            done
            shopt -u nullglob
        fi
        if id "$candidate" >/dev/null 2>&1 || [[ -n "$candidate_conf" ]]; then
            USERNAME="$candidate"
            if [[ -n "$candidate_conf" ]]; then
                registry_file="$candidate_conf"
                HOSTNAME="$(awk -F= '$1 == "HOSTNAME" { print $2; exit }' "$registry_file" 2>/dev/null || true)"
            fi
        else
            die "máquina não encontrada no registro: $target"
        fi
    else
        USERNAME="${USERNAME:-}"
        HOSTNAME="${HOSTNAME:-$target}"
    fi

    if [[ -z "${USERNAME:-}" ]] || ! [[ "$USERNAME" =~ ^tun_[a-z0-9_]+$ ]]; then
        die "nome de usuário inválido no registro; abortando por seguranca."
    fi

    # Encerra qualquer processo/túnel ativo desse usuário
    if command -v pkill >/dev/null 2>&1; then
        pkill -u "$USERNAME" >/dev/null 2>&1 || true
    fi

    if id "$USERNAME" >/dev/null 2>&1; then
        userdel -r "$USERNAME" >/dev/null 2>&1 || {
            warn "userdel -r falhou para $USERNAME; tentando sem remover home."
            userdel "$USERNAME" >/dev/null 2>&1 || warn "não foi possível remover o usuário $USERNAME."
            rm -rf -- "/home/$USERNAME"
        }
    fi

    [[ -n "$registry_file" ]] && rm -f "$registry_file"
    success "Máquina removida: ${HOSTNAME:-$target}."
}

usage() {
    cat <<EOF
Uso: remote-proxy [comando] [args]

Sem argumentos: mostra os comandos (Windows e Linux), como usar o proxy e as máquinas.

Comandos:
  setup                                      Configura o servidor (sshd, firewall, CLI, Iroh P2P, inscrição HTTPS)
  windows                                    Mostra só o comando PowerShell para conectar uma máquina Windows
  linux                                      Mostra só o comando bash para conectar uma máquina Linux
  invite [--rotate] [--keep h1,h2 | --revoke h3] [--max-hosts N] [host]
                                             Mostra/rotaciona o convite e gerencia máquinas mantidas/revogadas
  add <hostname> [porta|auto] [pubkey|-]     Provisiona uma máquina (Windows ou Linux) manualmente (fallback sem inscrição)
  list                                       Lista máquinas e status online/offline
  remove <hostname|usuário>                  Remove uma máquina provisionada

Exemplos:
  remote-proxy
  remote-proxy setup
  remote-proxy invite
  remote-proxy invite --rotate
  remote-proxy invite --rotate --keep notebook-casa,pc-trabalho
  remote-proxy invite --rotate --revoke pc-antigo
  remote-proxy invite --max-hosts 20
  remote-proxy add notebook-casa auto /tmp/notebook-casa_key.pub
  remote-proxy add pc-trabalho 10002 -
  remote-proxy list
  remote-proxy remove notebook-casa
EOF
}

main() {
    local cmd="${1:-overview}"
    if [[ $# -gt 0 ]]; then shift; fi
    case "$cmd" in
        setup|install) cmd_setup "$@" ;;
        overview|status) cmd_overview "$@" ;;
        windows|powershell|ps) cmd_windows "$@" ;;
        linux|bash|sh) cmd_linux "$@" ;;
        invite|convite|enroll-invite) cmd_invite "$@" ;;
        add|provision|provision_host) cmd_add "$@" ;;
        list|ls) cmd_list "$@" ;;
        remove|rm|deprovision) cmd_remove "$@" ;;
        help|-h|--help) usage ;;
        *) usage >&2; die "comando desconhecido: $cmd" ;;
    esac
}

main "$@"
