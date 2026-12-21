#!/usr/bin/env bash
#
# remote-proxy.sh
#
# Ferramenta tudo-em-um do lado servidor:
#   - configura o sshd (snippet restrito, valida, recarrega/inicia, firewall)
#   - provisiona/remove/lista maquinas Windows com usuario SSH exclusivo
#
# Uso:
#   sudo ./remote-proxy.sh                # == setup
#   sudo ./remote-proxy.sh setup
#   sudo ./remote-proxy.sh add <hostname> [porta|auto|-] [arquivo.pub|-]
#   ./remote-proxy.sh list
#   sudo ./remote-proxy.sh remove <hostname|usuario>
#
# Observacao: o setup tambem instala este script em /usr/local/bin/remote-proxy
# para que voce possa usar apenas "sudo remote-proxy add ..." depois.
#
set -euo pipefail

REPO_RAW_BASE="${REMOTE_PROXY_REPO_BASE:-https://raw.githubusercontent.com/lnyzz/remote-proxy-tool/main}"
REGISTRY_DIR="/etc/tunnel-tool/hosts"
TUNNEL_GROUP="tunnelusers"
DEFAULT_PORT_START=10001
SSHD_CONFIG_PATH="${REMOTE_PROXY_SSHD_CONFIG:-/etc/ssh/sshd_config}"
MANAGED_BEGIN="# BEGIN remote-proxy-tool (gerenciado automaticamente; nao edite)"
MANAGED_END="# END remote-proxy-tool"

say()  { printf '%s\n' "$*"; }
warn() { printf 'AVISO: %s\n' "$*" >&2; }
die()  { printf 'ERRO: %s\n' "$*" >&2; exit 1; }

require_root() {
    if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
        die "execute como root (use sudo ou pkexec)."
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

    say "OpenSSH Server nao encontrado; tentando instalar..."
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
        die "OpenSSH Server nao instalado e nenhum gerenciador de pacotes conhecido encontrado."
    fi

    find_sshd >/dev/null 2>&1 || die "nao foi possivel encontrar o sshd apos a instalacao."
    command -v ssh-keygen >/dev/null 2>&1 || die "nao foi possivel encontrar o ssh-keygen."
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
    local nologin_path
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
$MANAGED_END
EOF
}

strip_managed_block() {
    local src="$1" dst="$2"
    awk -v b="$MANAGED_BEGIN" -v e="$MANAGED_END" '
        index($0, b) == 1 { skip = 1; next }
        skip && index($0, e) == 1 { skip = 0; next }
        !skip { print }
    ' "$src" > "$dst"
}

install_sshd_config() {
    local sshd_bin ssh_keygen config tmp backup
    sshd_bin="$(find_sshd)"
    ssh_keygen="$(command -v ssh-keygen)"

    [[ -f "$SSHD_CONFIG_PATH" ]] || die "arquivo de configuracao nao encontrado: $SSHD_CONFIG_PATH"

    # Gera chaves de host que estiverem faltando (nao sobrescreve existentes).
    "$ssh_keygen" -A >/dev/null 2>&1 || warn "ssh-keygen -A retornou erro; seguindo mesmo assim."

    tmp="$(mktemp)"
    strip_managed_block "$SSHD_CONFIG_PATH" "$tmp"

    if grep -qE '^[[:space:]]*Match[[:space:]]+Group[[:space:]]+tunnelusers' "$tmp"; then
        rm -f "$tmp"
        die "ja existe um bloco 'Match Group tunnelusers' manual em $SSHD_CONFIG_PATH. Remova-o antes de rodar o setup."
    fi

    # Garante que o arquivo termine com quebra de linha antes de anexar.
    if [[ -s "$tmp" ]] && [[ "$(tail -c 1 "$tmp" | wc -l)" -eq 0 ]]; then
        printf '\n' >> "$tmp"
    fi
    build_managed_block >> "$tmp"

    if ! "$sshd_bin" -t -f "$tmp" 2>/tmp/remote-proxy-sshd-test.err; then
        local err
        err="$(cat /tmp/remote-proxy-sshd-test.err 2>/dev/null || true)"
        rm -f "$tmp" /tmp/remote-proxy-sshd-test.err
        die "configuracao gerada e invalida (sshd -t falhou): ${err:-erro desconhecido}"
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
    say "sshd_config atualizado (backup: $backup)"
}

reload_sshd_service() {
    local unit
    if [[ -d /run/systemd/system ]] && command -v systemctl >/dev/null 2>&1; then
        unit="$(detect_service_unit)" || die "nao encontrei a unit systemd do sshd (ssh.service/sshd.service)."
        systemctl enable "$unit" >/dev/null 2>&1 || warn "nao foi possivel habilitar $unit no boot."
        if systemctl is-active --quiet "$unit"; then
            if ! systemctl reload "$unit" >/dev/null 2>&1; then
                systemctl restart "$unit"
            fi
        else
            systemctl start "$unit"
        fi
        if systemctl is-active --quiet "$unit"; then
            say "Servico $unit ativo e habilitado."
        else
            die "o servico $unit nao subiu. Veja: systemctl status $unit"
        fi
    else
        warn "systemd nao esta rodando neste ambiente; pulei enable/start do sshd."
        if command -v service >/dev/null 2>&1; then
            service ssh reload >/dev/null 2>&1 || service sshd reload >/dev/null 2>&1 || \
                warn "nao consegui recarregar via 'service'; reinicie o sshd manualmente."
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
    local port="$1"
    if [[ ! -d /run/systemd/system ]]; then
        return 0
    fi
    if command -v ufw >/dev/null 2>&1; then
        if ufw status 2>/dev/null | grep -qi 'Status: active'; then
            ufw allow "${port}/tcp" >/dev/null 2>&1 || warn "ufw: falha ao liberar ${port}/tcp"
            say "Firewall ufw: porta ${port}/tcp liberada."
        fi
    fi
    if command -v firewall-cmd >/dev/null 2>&1; then
        if firewall-cmd --state >/dev/null 2>&1; then
            firewall-cmd --permanent --add-port="${port}/tcp" >/dev/null 2>&1 || warn "firewalld: falha ao liberar ${port}/tcp"
            firewall-cmd --reload >/dev/null 2>&1 || true
            say "Firewall firewalld: porta ${port}/tcp liberada."
        fi
    fi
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
        cp -f "$src" "$target" || { warn "nao foi possivel instalar $target"; return 0; }
        chmod 755 "$target"
    elif [[ ! -f "$target" ]]; then
        if command -v curl >/dev/null 2>&1; then
            if curl -fsSL "$REPO_RAW_BASE/server/remote-proxy.sh" -o "${target}.tmp" 2>/dev/null; then
                mv "${target}.tmp" "$target"
                chmod 755 "$target"
            else
                rm -f "${target}.tmp"
                warn "nao foi possivel baixar o script para $target"
                return 0
            fi
        else
            warn "curl nao encontrado; $target nao foi instalado"
            return 0
        fi
    else
        # ja esta instalado no destino
        chmod 755 "$target" 2>/dev/null || true
    fi
}

cmd_setup() {
    require_root
    ensure_openssh
    ensure_group
    install_sshd_config
    reload_sshd_service
    open_firewall "$(detect_ssh_port)"
    install_self

    local port ips cli_status="nao instalada (use o caminho deste script)"
    port="$(detect_ssh_port)"
    ips="$(detect_local_ip)"
    if [[ -x /usr/local/bin/remote-proxy ]]; then
        cli_status="/usr/local/bin/remote-proxy"
    fi

    cat <<EOF

============================================================
 Servidor configurado com sucesso!
------------------------------------------------------------
 Porta SSH          : $port
 Config sshd        : $SSHD_CONFIG_PATH
 CLI instalada      : $cli_status
 Firewall           : liberado automaticamente quando detectado
 IP local detectado : ${ips:-nao detectado}
============================================================

Proximos passos:
 1. No Windows, rode o setup do cliente:
      iex (irm $REPO_RAW_BASE/windows/setup.ps1)

 2. O cliente gera a chave e mostra o comando exato para registrar no
    servidor. Aqui no servidor, rode (com a chave publica entre aspas):
      sudo remote-proxy add <hostname> [porta|auto] '<chave-publica>'
    (se voce baixou o script em vez de instalar, use:
      sudo bash $0 add <hostname> [porta|auto] '<chave-publica>')

 3. O cliente ja foi iniciado em modo de reconexao automatica: assim que
    a chave for cadastrada aqui, ele conecta sozinho em poucos segundos.

 Gerenciar maquinas:
      sudo remote-proxy list
      sudo remote-proxy remove <hostname>
============================================================
EOF
}

# ---------------------------------------------------------------------------
# Provisionamento de hosts
# ---------------------------------------------------------------------------

read_pubkey() {
    local arg="${1:-}" content=""
    if [[ -n "$arg" && "$arg" != "-" ]]; then
        [[ -f "$arg" ]] || die "chave publica nao encontrada em $arg"
        content="$(tr -d '\r' < "$arg" | head -n 1)"
    elif [[ "$arg" == "-" || ! -t 0 ]]; then
        content="$(tr -d '\r' | head -n 1)"
    else
        printf 'Cole a chave publica da maquina Windows (linha ssh-ed25519 ...):\n> ' >&2
        IFS= read -r content || true
    fi

    # Remove espacos nas pontas
    content="$(printf '%s' "$content" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
    [[ -n "$content" ]] || die "nenhuma chave publica informada."
    if ! [[ "$content" =~ ^(ssh-(ed25519|rsa)|ecdsa-sha2-nistp(256|384|521)|sk-(ssh-ed25519|ecdsa-sha2-nistp256)@openssh\.com)[[:space:]]+[A-Za-z0-9+/=]+([[:space:]].*)?$ ]]; then
        die "formato de chave publica invalido (esperado: ssh-ed25519 AAAA... comentario)."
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
        die "hostname invalido (use letras, numeros, ponto, hifen e underscore; ate 63 chars)."
    fi

    local sanitized username
    sanitized="$(printf '%s' "$hostname_arg" | tr -cd 'a-zA-Z0-9_' | tr 'A-Z' 'a-z')"
    [[ -n "$sanitized" ]] || die "hostname nao gera nome de usuario valido."
    username="tun_${sanitized}"
    (( ${#username} <= 32 )) || die "hostname longo demais: o usuario SSH ficaria com mais de 32 caracteres. Use um nome com ate 28 caracteres."

    mkdir -p "$REGISTRY_DIR"
    local registry_file="$REGISTRY_DIR/${username}.conf"

    if [[ -f "$registry_file" ]]; then
        local existing_host
        existing_host="$(awk -F= '$1 == "HOSTNAME" { print $2; exit }' "$registry_file")"
        if [[ "$existing_host" != "$hostname_arg" ]]; then
            die "colisao: o usuario $username ja esta registrado para o hostname '$existing_host'. Escolha outro hostname."
        fi
    fi

    local port_arg="${2:-auto}"
    local remote_port=""
    if [[ -z "$port_arg" || "$port_arg" == "auto" || "$port_arg" == "-" ]]; then
        if [[ -f "$registry_file" ]]; then
            remote_port="$(awk -F= '$1 == "REMOTE_PORT" { print $2; exit }' "$registry_file")"
        fi
        if [[ -z "$remote_port" ]]; then
            remote_port="$(next_free_port)" || die "nao ha portas livres na faixa 1024-65535."
        fi
    else
        remote_port="$port_arg"
    fi
    if ! [[ "$remote_port" =~ ^[0-9]+$ ]] || (( remote_port < 1024 || remote_port > 65535 )); then
        die "porta remota invalida (use um numero entre 1024 e 65535)."
    fi
    if port_in_registry "$remote_port" "$registry_file"; then
        die "a porta $remote_port ja esta registrada para outro host."
    fi

    local pubkey_content
    pubkey_content="$(read_pubkey "${3:-}")"
    local pubkey_blob
    pubkey_blob="$(awk '{print $2}' <<< "$pubkey_content")"

    # Nao permite reutilizar a mesma chave publica em outra maquina.
    shopt -s nullglob
    local f other_user other_auth
    for f in "$REGISTRY_DIR"/*.conf; do
        [[ "$f" == "$registry_file" ]] && continue
        other_user="$(awk -F= '$1 == "USERNAME" { print $2; exit }' "$f")"
        [[ -n "$other_user" ]] || continue
        other_auth="/home/${other_user}/.ssh/authorized_keys"
        if [[ -f "$other_auth" ]] && grep -qF -- "$pubkey_blob" "$other_auth" 2>/dev/null; then
            shopt -u nullglob
            die "esta chave publica ja esta em uso pela maquina $other_user. Gere uma chave exclusiva para cada maquina."
        fi
    done
    shopt -u nullglob

    local nologin_path
    nologin_path="$(find_nologin)"

    if id "$username" >/dev/null 2>&1; then
        say "Aviso: usuario $username ja existe; reaproveitando." >&2
    else
        useradd --system --shell "$nologin_path" --create-home \
            --home-dir "/home/$username" --gid "$TUNNEL_GROUP" "$username"
        say "Usuario $username criado."
    fi

    local home_dir="/home/$username"
    local ssh_dir="$home_dir/.ssh"
    mkdir -p "$home_dir" "$ssh_dir"
    chmod 700 "$home_dir" "$ssh_dir"
    chown "$username:$TUNNEL_GROUP" "$home_dir" "$ssh_dir"

    local authorized_keys="$ssh_dir/authorized_keys"
    local key_line
    key_line="restrict,port-forwarding,permitlisten=\"localhost:${remote_port}\" ${pubkey_content}"

    local tmp
    tmp="$(mktemp)"
    if [[ -f "$authorized_keys" ]]; then
        grep -vF -- "$pubkey_blob" "$authorized_keys" > "$tmp" 2>/dev/null || true
    fi
    printf '%s\n' "$key_line" >> "$tmp"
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

    cat <<EOF

============================================================
 Host provisionado com sucesso
------------------------------------------------------------
 Hostname logico : $hostname_arg
 Usuario SSH     : $username
 Porta remota    : $remote_port
 Proxy SOCKS5    : 127.0.0.1:$remote_port  (no servidor)
============================================================
Teste rapido (no servidor, com o tunel ativo):
  curl --socks5-hostname 127.0.0.1:$remote_port https://ifconfig.me

No cliente Windows, se ainda nao rodou o setup:
  iex (irm $REPO_RAW_BASE/windows/setup.ps1)
============================================================
EOF
}

# ---------------------------------------------------------------------------
# Listagem e remocao
# ---------------------------------------------------------------------------

cmd_list() {
    if [[ ! -d "$REGISTRY_DIR" ]]; then
        echo "Nenhum host provisionado ainda."
        return 0
    fi

    local found=0
    shopt -s nullglob
    local files=("$REGISTRY_DIR"/*.conf)
    shopt -u nullglob
    (( ${#files[@]} > 0 )) || { echo "Nenhum host provisionado ainda."; return 0; }

    printf "%-20s %-20s %-8s %-8s %-10s\n" "HOSTNAME" "USUARIO" "PORTA" "SOCKS" "STATUS"
    printf -- "----------------------------------------------------------------------------\n"

    local conf HOSTNAME USERNAME REMOTE_PORT status
    for conf in "${files[@]}"; do
        HOSTNAME=""; USERNAME=""; REMOTE_PORT=""
        # shellcheck disable=SC1090
        source "$conf" 2>/dev/null || continue
        [[ -n "${REMOTE_PORT:-}" ]] || continue
        status="offline"
        if command -v ss >/dev/null 2>&1; then
            if ss -ltnH "sport = :${REMOTE_PORT}" 2>/dev/null | grep -qE "(127\.0\.0\.1|\[::1\]):${REMOTE_PORT}\b"; then
                status="ATIVO"
            fi
        fi
        printf "%-20s %-20s %-8s %-8s %-10s\n" \
            "$HOSTNAME" "$USERNAME" "$REMOTE_PORT" "127.0.0.1:${REMOTE_PORT}" "$status"
        found=1
    done

    (( found )) || echo "Nenhum host provisionado ainda."
}

cmd_remove() {
    require_root
    local target="${1:-}"
    [[ -n "$target" ]] || die "uso: remote-proxy remove <hostname|usuario>"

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
        # Pode ser que o registro ja tenha sido apagado, mas o usuario exista.
        local candidate="tun_$(printf '%s' "$target" | tr -cd 'a-zA-Z0-9_' | tr 'A-Z' 'a-z')"
        if [[ "$candidate" =~ ^tun_[a-z0-9_]+$ ]] && id "$candidate" >/dev/null 2>&1; then
            USERNAME="$candidate"
        else
            die "host nao encontrado no registro: $target"
        fi
    else
        USERNAME="${USERNAME:-}"
        HOSTNAME="${HOSTNAME:-$target}"
    fi

    if [[ -z "${USERNAME:-}" ]] || ! [[ "$USERNAME" =~ ^tun_[a-z0-9_]+$ ]]; then
        die "nome de usuario invalido no registro; abortando por seguranca."
    fi

    # Encerra qualquer processo/tunel ativo desse usuario
    if command -v pkill >/dev/null 2>&1; then
        pkill -u "$USERNAME" >/dev/null 2>&1 || true
    fi

    if id "$USERNAME" >/dev/null 2>&1; then
        userdel -r "$USERNAME" >/dev/null 2>&1 || {
            warn "userdel -r falhou para $USERNAME; tentando sem remover home."
            userdel "$USERNAME" >/dev/null 2>&1 || warn "nao foi possivel remover o usuario $USERNAME."
            rm -rf -- "/home/$USERNAME"
        }
    fi

    [[ -n "$registry_file" ]] && rm -f "$registry_file"
    say "Host removido: ${HOSTNAME:-$target} (usuario $USERNAME)."
}

usage() {
    cat <<EOF
Uso: remote-proxy <comando> [args]

Comandos:
  setup                                      Configura o servidor (sshd, firewall, CLI)
  add <hostname> [porta|auto] [pubkey|-]     Provisiona uma maquina Windows
  list                                       Lista maquinas e status online/offline
  remove <hostname|usuario>                  Remove uma maquina provisionada

Exemplos:
  sudo remote-proxy add notebook-casa auto /tmp/notebook-casa_key.pub
  sudo remote-proxy add pc-trabalho 10002 -
  sudo remote-proxy list
  sudo remote-proxy remove notebook-casa
EOF
}

main() {
    local cmd="${1:-setup}"
    if [[ $# -gt 0 ]]; then shift; fi
    case "$cmd" in
        setup|install) cmd_setup "$@" ;;
        add|provision|provision_host) cmd_add "$@" ;;
        list|ls) cmd_list "$@" ;;
        remove|rm|deprovision) cmd_remove "$@" ;;
        help|-h|--help) usage ;;
        *) usage >&2; die "comando desconhecido: $cmd" ;;
    esac
}

main "$@"
