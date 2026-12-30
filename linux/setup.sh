#!/usr/bin/env bash
#
# setup.sh - setup turnkey do hospedeiro Linux do remote-proxy-tool.
#
# Modo automático (com convite gerado no servidor por "remote-proxy invite"):
#
#   curl -fsSL https://raw.githubusercontent.com/lnyzz/remote-proxy-tool/main/linux/setup.sh \
#     | REMOTE_PROXY_INVITE='<código-do-convite>' bash
#
# O script gera a chave, registra esta máquina sozinho no servidor e inicia o
# túnel (SOCKS5 local + SSH reverso, via P2P Iroh ou HTTPS direto conforme o
# convite). Nada precisa ser executado no servidor por máquina.
#
# Modo manual (sem convite):
#
#   bash <(curl -fsSL https://raw.githubusercontent.com/lnyzz/remote-proxy-tool/main/linux/setup.sh)
#
# Pergunta servidor, usuário, porta SSH e porta remota, inicia o túnel em modo
# de reconexão e mostra o comando "remote-proxy add" para autorizar a chave.
#
# Em ambos os modos:
#   - instala tunnel.sh, socks5.py e (se preciso) iroh-ssh em ~/.tunnel-tool
#   - gera uma chave ed25519 exclusiva em ~/.ssh/tunnel_key (modo 600)
#   - configura autostart via systemd (usuário; ou sistema se rodar como root)
#   - inicia o túnel em segundo plano com reconexão automática
#
set -euo pipefail

REPO_BASE="${REMOTE_PROXY_REPO:-https://raw.githubusercontent.com/lnyzz/remote-proxy-tool/main}"
IROH_VERSION="0.2.12"
IROH_RELEASE_BASE="https://github.com/rustonbsd/iroh-ssh/releases/download/$IROH_VERSION"
IROH_SHA256_X86_64="6e39a6b22f14d683598600350ca642d3b67fd0b0a2f2a7b29928ad6cdf032826"
IROH_SHA256_AARCH64="4eb2855c0e4cdb07662f9a215dc623b8fc0b7837f6014b16ae6d2445187ae4e6"
SERVICE_NAME="remote-proxy-tool.service"

if [[ -t 1 && -z "${NO_COLOR:-}" && "${TERM:-}" != "dumb" ]]; then
    C_CMD=$'\033[33m'
    C_RESET=$'\033[0m'
else
    C_CMD=""
    C_RESET=""
fi

say()    { printf '%s\n' "$*"; }
header() { printf '\n%s\n' "$*"; }
step()   { printf '%s\n' "$*"; }
detail() { [[ "${REMOTE_PROXY_VERBOSE:-0}" == "1" ]] && printf '  %s\n' "$*" || true; }
warn()   { printf 'aviso: %s\n' "$*" >&2; }
die() {
    printf 'erro: %s\n' "$1" >&2
    if [[ -n "${2:-}" ]]; then printf 'dica: %s\n' "$2" >&2; fi
    exit 1
}
print_cmd() {
    printf '  %s%s%s\n' "$C_CMD" "$1" "$C_RESET"
}

pkg_install_cmd() {
    local pkg="$1" name
    if command -v apt-get >/dev/null 2>&1; then
        case "$pkg" in
            openssh) name="openssh-client" ;;
            python3) name="python3" ;;
            *) name="curl" ;;
        esac
        printf 'sudo apt-get update && sudo apt-get install -y %s' "$name"
    elif command -v pacman >/dev/null 2>&1; then
        case "$pkg" in
            openssh) name="openssh" ;;
            python3) name="python" ;;
            *) name="curl" ;;
        esac
        printf 'sudo pacman -S --needed %s' "$name"
    elif command -v dnf >/dev/null 2>&1; then
        case "$pkg" in
            openssh) name="openssh-clients" ;;
            python3) name="python3" ;;
            *) name="curl" ;;
        esac
        printf 'sudo dnf install -y %s' "$name"
    elif command -v yum >/dev/null 2>&1; then
        case "$pkg" in
            openssh) name="openssh-clients" ;;
            python3) name="python3" ;;
            *) name="curl" ;;
        esac
        printf 'sudo yum install -y %s' "$name"
    elif command -v zypper >/dev/null 2>&1; then
        case "$pkg" in
            openssh) name="openssh-clients" ;;
            python3) name="python3" ;;
            *) name="curl" ;;
        esac
        printf 'sudo zypper --non-interactive install %s' "$name"
    elif command -v apk >/dev/null 2>&1; then
        case "$pkg" in
            openssh) name="openssh-client" ;;
            python3) name="python3" ;;
            *) name="curl" ;;
        esac
        printf 'sudo apk add %s' "$name"
    else
        case "$pkg" in
            openssh) printf 'instale o OpenSSH Client (ssh e ssh-keygen)' ;;
            python3) printf 'instale o Python 3' ;;
            *) printf 'instale curl ou wget' ;;
        esac
    fi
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
    elif command -v python3 >/dev/null 2>&1; then
        python3 -c 'import hashlib, sys
h = hashlib.sha256()
with open(sys.argv[1], "rb") as fh:
    for chunk in iter(lambda: fh.read(65536), b""):
        h.update(chunk)
print(h.hexdigest())' "$file"
    else
        return 1
    fi
}

iroh_asset_for_arch() {
    local arch
    arch="$(uname -m 2>/dev/null || echo unknown)"
    case "$arch" in
        x86_64|amd64) printf 'iroh-ssh.linux %s' "$IROH_SHA256_X86_64" ;;
        aarch64|arm64) printf 'iroh-ssh.linux-aarch64 %s' "$IROH_SHA256_AARCH64" ;;
        *) return 1 ;;
    esac
}

get_sanitized_hostname() {
    local raw clean
    raw="$(hostname -s 2>/dev/null || hostname 2>/dev/null || true)"
    if [[ -z "$raw" ]]; then raw="$(uname -n 2>/dev/null || true)"; fi
    if [[ -z "$raw" ]]; then raw="pc"; fi
    clean="$(printf '%s' "$raw" | tr '[:upper:]' '[:lower:]' | tr -cd 'a-z0-9_')"
    clean="${clean:0:28}"
    if [[ -z "$clean" ]]; then clean="pc"; fi
    printf '%s' "$clean"
}

get_client_id() {
    local raw=""
    if [[ -r /etc/machine-id ]]; then
        raw="$(tr -d '[:space:]' < /etc/machine-id 2>/dev/null || true)"
    fi
    if [[ -z "$raw" && -r /var/lib/dbus/machine-id ]]; then
        raw="$(tr -d '[:space:]' < /var/lib/dbus/machine-id 2>/dev/null || true)"
    fi
    if [[ -z "$raw" ]]; then
        raw="$(hostname 2>/dev/null || echo host)|${USER:-$(id -un 2>/dev/null || echo user)}|${HOME:-}"
    fi
    printf '%s' "$raw" | python3 -c 'import hashlib, sys
print(hashlib.sha256(sys.stdin.buffer.read()).hexdigest()[:32])'
}

decode_invite() {
    local out
    INVITE_KEY_TMP="$InstallDir/.enroll_key.$$.tmp"
    rm -f "$INVITE_KEY_TMP" 2>/dev/null || true
    if ! out="$(REMOTE_PROXY_INVITE="$Invite" INVITE_KEY_OUT="$INVITE_KEY_TMP" "$PYTHON_EXE" - <<'PY'
import base64
import json
import os
import re
import shlex
import sys
from urllib.parse import urlsplit


def fail(msg):
    sys.stderr.write("erro: " + msg + "\n")
    sys.exit(1)


inv = os.environ.get("REMOTE_PROXY_INVITE", "").strip()
out_key = os.environ.get("INVITE_KEY_OUT", "")
s = inv.replace("-", "+").replace("_", "/")
pad = (4 - len(s) % 4) % 4
if pad == 1:
    fail("Convite inválido: não foi possível decodificar o código. Copie novamente a linha gerada por 'remote-proxy invite'.")
s += "=" * pad
try:
    data = json.loads(base64.b64decode(s).decode("utf-8"))
except Exception:
    fail("Convite inválido: não foi possível decodificar o código. Copie novamente a linha gerada por 'remote-proxy invite'.")
if not isinstance(data, dict):
    fail("Convite inválido: formato não reconhecido.")
token = str(data.get("t") or "").strip()
fp = str(data.get("f") or "").strip().lower()
if not token:
    fail("Convite inválido: token ausente.")
if not re.match(r"^[0-9a-f]{64}$", fp):
    fail("Convite inválido: fingerprint do certificado inválido.")
ssh_port = 22
raw_p = data.get("p")
if raw_p is not None and str(raw_p).strip() != "":
    try:
        sp = int(str(raw_p))
    except Exception:
        fail("Convite inválido: porta SSH inválida.")
    if sp < 1 or sp > 65535:
        fail("Convite inválido: porta SSH inválida.")
    ssh_port = sp
iroh = str(data.get("i") or "").strip().lower()
enroll_key = str(data.get("e") or "")
url = str(data.get("u") or "").strip()
host = str(data.get("h") or "").strip()
if iroh and enroll_key:
    if not re.match(r"^[0-9a-f]{64}$", iroh):
        fail("Convite inválido: Endpoint ID do Iroh inválido.")
    if "BEGIN OPENSSH PRIVATE KEY" not in enroll_key or "END OPENSSH PRIVATE KEY" not in enroll_key:
        fail("Convite inválido: chave SSH de inscrição ausente ou inválida.")
    if not out_key:
        fail("caminho interno da chave temporária de inscrição ausente.")
    try:
        fd = os.open(out_key, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            fh.write(enroll_key.strip() + "\n")
        os.chmod(out_key, 0o600)
    except OSError as exc:
        fail("não foi possível gravar a chave temporária de inscrição: %s" % exc)
    mode = "iroh"
    server_host = iroh
    enroll_url = ""
else:
    if not url:
        fail("Convite inválido: formato não reconhecido. Gere um novo convite com remote-proxy invite.")
    if not re.match(r"^https://[^/\s]+/enroll$", url):
        fail("Convite inválido: URL de inscrição inesperada (%s)." % url)
    ssh_host = host
    if not ssh_host:
        try:
            ssh_host = urlsplit(url).hostname or ""
        except Exception:
            ssh_host = ""
    if not re.match(r"^[A-Za-z0-9._:\-\[\]]+$", ssh_host):
        fail("Convite inválido: host SSH inválido.")
    mode = "direct"
    server_host = ssh_host
    enroll_url = url


def q(value):
    return shlex.quote(str(value))


print("INV_MODE=" + q(mode))
print("INV_TOKEN=" + q(token))
print("INV_FP=" + q(fp))
print("INV_SSH_PORT=" + str(ssh_port))
print("INV_IROH_ID=" + q(iroh if mode == "iroh" else ""))
print("INV_ENROLL_URL=" + q(enroll_url))
print("INV_SERVER_HOST=" + q(server_host))
PY
    )"; then
        rm -f "$INVITE_KEY_TMP" 2>/dev/null || true
        exit 1
    fi
    eval "$out"
}

# POST /enroll com TLS cujo certificado é validado pelo fingerprint SHA-256
# fixado no convite (não depende de CA pública). Imprime o corpo da resposta.
enroll_post() {
    local url="$1" token="$2" fp="$3" body_file="$4"
    ENROLL_URL="$url" ENROLL_TOKEN="$token" ENROLL_FP="$fp" ENROLL_BODY_FILE="$body_file" "$PYTHON_EXE" - <<'PY'
import hashlib
import os
import socket
import ssl
import sys
from urllib.parse import urlsplit


def fail(msg):
    sys.stderr.write(msg + "\n")
    sys.exit(1)


url = os.environ["ENROLL_URL"]
token = os.environ["ENROLL_TOKEN"]
fp = os.environ["ENROLL_FP"].strip().lower()
body_path = os.environ["ENROLL_BODY_FILE"]
u = urlsplit(url)
if u.scheme != "https" or not u.hostname:
    fail("URL de inscrição inválida.")
host = u.hostname
try:
    port = u.port or 443
except ValueError:
    fail("porta da URL de inscrição inválida.")
path = u.path or "/enroll"
try:
    with open(body_path, "rb") as fh:
        body = fh.read()
except OSError as exc:
    fail("não foi possível ler o corpo da inscrição: %s" % exc)

try:
    raw = socket.create_connection((host, port), timeout=15)
except OSError as exc:
    fail("não foi possível conectar ao serviço de inscrição em %s:%s: %s" % (host, port, exc))

ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
ctx.check_hostname = False
ctx.verify_mode = ssl.CERT_NONE
try:
    raw.settimeout(15)
    try:
        tls = ctx.wrap_socket(raw, server_hostname=host)
    except Exception as exc:
        try:
            raw.close()
        except Exception:
            pass
        fail("falha na conexão TLS com o serviço de inscrição: %s" % exc)
    cert_der = tls.getpeercert(binary_form=True) or b""
    got = hashlib.sha256(cert_der).hexdigest()
    if got != fp:
        fail("fingerprint do certificado de inscrição não confere (esperado %s, obtido %s)." % (fp, got or "vazio"))
    headers = (
        "POST %s HTTP/1.1\r\n"
        "Host: %s:%d\r\n"
        "X-Enroll-Token: %s\r\n"
        "Content-Type: application/json\r\n"
        "Content-Length: %d\r\n"
        "Connection: close\r\n"
        "\r\n"
    ) % (path, host, port, token, len(body))
    tls.sendall(headers.encode("ascii") + body)
    chunks = []
    while True:
        data = tls.recv(4096)
        if not data:
            break
        chunks.append(data)
    try:
        tls.close()
    except Exception:
        pass
except SystemExit:
    raise
except Exception as exc:
    fail("falha ao enviar a inscrição: %s" % exc)

resp = b"".join(chunks)
sep = resp.find(b"\r\n\r\n")
if sep < 0:
    fail("resposta inválida do serviço de inscrição.")
head = resp[:sep].decode("latin1", "replace")
body_bytes = resp[sep + 4:]
first = head.split("\r\n", 1)[0].split()
if len(first) < 2 or not first[1].isdigit():
    fail("resposta inválida do serviço de inscrição.")
if not body_bytes.strip():
    fail("serviço de inscrição respondeu HTTP %s sem corpo." % first[1])
sys.stdout.write(body_bytes.decode("utf-8", "replace"))
PY
}

wait_local_port() {
    local port="$1" pid="${2:-}" tries="${3:-160}" n
    for ((n = 0; n < tries; n++)); do
        if [[ -n "$pid" ]] && ! kill -0 "$pid" 2>/dev/null; then
            return 1
        fi
        if (exec 3<>"/dev/tcp/127.0.0.1/$port") 2>/dev/null; then
            return 0
        fi
        sleep 0.25
    done
    return 1
}

resolve_iroh() {
    local dest="$1" source="${2:-}" info asset want_sha tmp got
    if [[ -n "$source" ]]; then
        [[ -f "$source" ]] || die "iroh-ssh não encontrado em $source (REMOTE_PROXY_IROH_EXE)."
        local src_full dst_full
        src_full="$(readlink -f "$source" 2>/dev/null || echo "$source")"
        dst_full="$(readlink -f "$dest" 2>/dev/null || echo "$dest")"
        if [[ "$src_full" != "$dst_full" ]]; then
            if ! cmp -s "$source" "$dest" 2>/dev/null; then
                cp -f "$source" "$dest" 2>/dev/null || die "Não foi possível instalar/atualizar o iroh-ssh em $dest."
            fi
        fi
        chmod 755 "$dest" 2>/dev/null || true
        return 0
    fi
    if ! info="$(iroh_asset_for_arch)"; then
        die "arquitetura $(uname -m) sem binário iroh-ssh suportado para o modo P2P." "use o modo manual (SSH direto) ou o modo direto HTTPS."
    fi
    asset="${info%% *}"
    want_sha="${info##* }"
    if [[ -x "$dest" ]]; then
        got="$(file_sha256 "$dest" 2>/dev/null || true)"
        if [[ "$got" == "$want_sha" ]]; then
            return 0
        fi
    fi
    step "Baixando iroh-ssh $IROH_VERSION ($asset)..."
    tmp="${dest}.download"
    rm -f "$tmp" 2>/dev/null || true
    if ! download_url "$IROH_RELEASE_BASE/$asset" "$tmp"; then
        rm -f "$tmp" 2>/dev/null || true
        die "falha ao baixar iroh-ssh de $IROH_RELEASE_BASE/$asset"
    fi
    got="$(file_sha256 "$tmp" 2>/dev/null || true)"
    if [[ "$got" != "$want_sha" ]]; then
        rm -f "$tmp" 2>/dev/null || true
        die "Checksum do iroh-ssh não confere (esperado $want_sha, obtido ${got:-vazio}). Download abortado."
    fi
    if ! mv -f "$tmp" "$dest" 2>/dev/null; then
        rm -f "$tmp" 2>/dev/null || true
        die "Não foi possível instalar o iroh-ssh em $dest (feche o túnel e tente novamente)."
    fi
    chmod 755 "$dest" 2>/dev/null || true
    detail "iroh-ssh instalado em $dest"
}

install_client_files() {
    local tunnel_dest="$InstallDir/tunnel.sh" socks_dest="$InstallDir/socks5.py"
    local name src_file dest_file tmp
    mkdir -p "$InstallDir"
    for name in tunnel.sh socks5.py; do
        if [[ "$name" == "tunnel.sh" ]]; then dest_file="$tunnel_dest"; else dest_file="$socks_dest"; fi
        if [[ -n "$SRC_DIR" && -f "$SRC_DIR/$name" ]]; then
            src_file="$SRC_DIR/$name"
            if [[ "$(readlink -f "$src_file" 2>/dev/null || echo "$src_file")" != "$(readlink -f "$dest_file" 2>/dev/null || echo "$dest_file")" ]]; then
                cp -f "$src_file" "$dest_file" 2>/dev/null || die "não foi possível copiar $name para $dest_file"
            fi
            detail "$name instalado a partir do diretório local."
        else
            step "Baixando $name de $RepoBase/linux/$name ..."
            tmp="${dest_file}.download"
            rm -f "$tmp" 2>/dev/null || true
            if ! download_url "$RepoBase/linux/$name" "$tmp"; then
                rm -f "$tmp" 2>/dev/null || true
                die "falha ao baixar $name de $RepoBase/linux/$name"
            fi
            if ! mv -f "$tmp" "$dest_file" 2>/dev/null; then
                rm -f "$tmp" 2>/dev/null || true
                die "não foi possível instalar $name em $dest_file"
            fi
            detail "$name instalado em $dest_file"
        fi
        chmod 755 "$dest_file" 2>/dev/null || true
    done
}

systemd_user_available() {
    command -v systemctl >/dev/null 2>&1 || return 1
    [[ -d /run/systemd/system ]] || return 1
    if [[ -z "${XDG_RUNTIME_DIR:-}" && -d "/run/user/$(id -u)" ]]; then
        export XDG_RUNTIME_DIR="/run/user/$(id -u)"
    fi
    if [[ -z "${DBUS_SESSION_BUS_ADDRESS:-}" && -n "${XDG_RUNTIME_DIR:-}" && -S "$XDG_RUNTIME_DIR/bus" ]]; then
        export DBUS_SESSION_BUS_ADDRESS="unix:path=$XDG_RUNTIME_DIR/bus"
    fi
    systemctl --user show-environment >/dev/null 2>&1
}

write_unit_file() {
    local unit_path="$1" wanted_by="$2" net_deps=""
    mkdir -p "$(dirname "$unit_path")"
    if [[ "$wanted_by" == "multi-user.target" ]]; then
        net_deps=$'Wants=network-online.target\nAfter=network-online.target'
    fi
    cat > "$unit_path" <<EOF
[Unit]
Description=remote-proxy-tool reverse SSH tunnel + SOCKS5
$net_deps

[Service]
Type=simple
Environment="TUNNEL_TOOL_DIR=$InstallDir"
ExecStart="$tunnelDest" --quiet
Restart=on-failure
RestartSec=10

[Install]
WantedBy=$wanted_by
EOF
    chmod 644 "$unit_path" 2>/dev/null || true
}

# Configura autostart. Define SERVICE_SCOPE (user|system|none) e SERVICE_UNIT_PATH.
setup_autostart() {
    SERVICE_SCOPE="none"
    SERVICE_UNIT_PATH=""
    if [[ "$(id -u)" -eq 0 && -d /run/systemd/system ]] && command -v systemctl >/dev/null 2>&1; then
        SERVICE_SCOPE="system"
        SERVICE_UNIT_PATH="/etc/systemd/system/$SERVICE_NAME"
        write_unit_file "$SERVICE_UNIT_PATH" "multi-user.target"
        systemctl daemon-reload >/dev/null 2>&1 || true
        systemctl enable "$SERVICE_NAME" >/dev/null 2>&1 || warn "não foi possível habilitar $SERVICE_NAME."
        detail "Autostart criado (systemd do sistema): $SERVICE_UNIT_PATH"
        return 0
    fi
    if systemd_user_available; then
        SERVICE_SCOPE="user"
        SERVICE_UNIT_PATH="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user/$SERVICE_NAME"
        write_unit_file "$SERVICE_UNIT_PATH" "default.target"
        systemctl --user daemon-reload >/dev/null 2>&1 || true
        systemctl --user enable "$SERVICE_NAME" >/dev/null 2>&1 || warn "não foi possível habilitar $SERVICE_NAME."
        local login_user="${USER:-$(id -un 2>/dev/null || true)}"
        if command -v loginctl >/dev/null 2>&1 && [[ -n "$login_user" ]]; then
            loginctl enable-linger "$login_user" </dev/null >/dev/null 2>&1 \
                || detail "não foi possível habilitar linger para $login_user (o serviço inicia ao abrir a sessão)."
        fi
        detail "Autostart criado (systemd de usuário): $SERVICE_UNIT_PATH"
        return 0
    fi
    warn "systemd indisponível; autostart não configurado (o túnel será iniciado em segundo plano agora)."
    return 1
}

start_tunnel_bg() {
    if [[ "$SERVICE_SCOPE" == "user" ]]; then
        systemctl --user restart "$SERVICE_NAME" >/dev/null 2>&1 || { warn "falha ao iniciar $SERVICE_NAME via systemd --user."; return 1; }
        sleep 0.5
        systemctl --user is-active --quiet "$SERVICE_NAME" || { warn "$SERVICE_NAME não ficou ativo. Veja: journalctl --user -u $SERVICE_NAME"; return 1; }
    elif [[ "$SERVICE_SCOPE" == "system" ]]; then
        systemctl restart "$SERVICE_NAME" >/dev/null 2>&1 || { warn "falha ao iniciar $SERVICE_NAME via systemd."; return 1; }
        sleep 0.5
        systemctl is-active --quiet "$SERVICE_NAME" || { warn "$SERVICE_NAME não ficou ativo. Veja: journalctl -u $SERVICE_NAME"; return 1; }
    else
        local launch=()
        if command -v setsid >/dev/null 2>&1; then launch=(setsid); fi
        "${launch[@]}" "$tunnelDest" --quiet >> "$InstallDir/daemon.log" 2>&1 < /dev/null &
    fi
    return 0
}

do_uninstall() {
    local user_unit="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user/$SERVICE_NAME"
    local sys_unit="/etc/systemd/system/$SERVICE_NAME"
    if [[ -f "$tunnelDest" ]]; then
        bash "$tunnelDest" --stop --quiet >/dev/null 2>&1 || true
    fi
    if [[ -f "$user_unit" ]]; then
        if systemd_user_available; then
            systemctl --user disable --now "$SERVICE_NAME" >/dev/null 2>&1 || true
            rm -f "$user_unit" 2>/dev/null || true
            systemctl --user daemon-reload >/dev/null 2>&1 || true
        else
            rm -f "$user_unit" 2>/dev/null || true
        fi
        say "Serviço systemd de usuário removido."
    fi
    if [[ -f "$sys_unit" && "$(id -u)" -eq 0 ]] && command -v systemctl >/dev/null 2>&1; then
        systemctl disable --now "$SERVICE_NAME" >/dev/null 2>&1 || true
        rm -f "$sys_unit" 2>/dev/null || true
        systemctl daemon-reload >/dev/null 2>&1 || true
        say "Serviço systemd do sistema removido."
    fi
    say "Túnel parado e autostart removido. Arquivos mantidos em $InstallDir (chave em $KeyPath)."
    exit 0
}

test_server_auth() {
    local proxy_cmd="$1" rc=0
    local args=(-o BatchMode=yes -o ConnectTimeout=8 -o StrictHostKeyChecking=accept-new)
    if [[ -n "$proxy_cmd" ]]; then
        args+=(-o "ProxyCommand=$proxy_cmd")
    fi
    args+=(-p "$SshPort" -i "$KeyPath" "${ServerUser}@${ServerHost}" true)
    if "$SSH_EXE" -n "${args[@]}" >/dev/null 2>&1; then
        rc=0
    else
        rc=$?
    fi
    # Exit code 255 = falha de conexão/autenticação do próprio ssh.
    # Códigos diferentes de 0 e 255 (ex.: 1 do ForceCommand nologin) indicam
    # que a autenticação funcionou e o comando remoto foi negado.
    [[ "$rc" -ne 255 ]]
}

is_uint() {
    [[ "${1:-}" =~ ^[0-9]+$ ]]
}

is_valid_host() {
    local h="${1:-}"
    [[ "$h" =~ ^[A-Za-z0-9._:-]+$ ]] || [[ "$h" =~ ^\[[0-9A-Fa-f:.]+\]$ ]]
}

read_value() {
    local prompt="$1" default="${2:-}" required="${3:-0}" label val
    local from_tty=0
    if (( NonInteractive )); then
        if [[ -n "$default" ]]; then printf '%s' "$default"; return 0; fi
        die "Parâmetro obrigatório ausente em modo non-interactive: $prompt"
    fi
    # Quando o script é lido da entrada padrão (curl ... | bash), o stdin é o
    # próprio script; ler do terminal evita consumir as linhas seguintes.
    if [[ -z "${SRC_DIR:-}" && ! -t 0 ]]; then
        if { true < /dev/tty; } 2>/dev/null; then
            from_tty=1
        fi
    fi
    while true; do
        label="$prompt"
        if [[ -n "$default" ]]; then label="$prompt [$default]"; fi
        printf '%s: ' "$label" >&2
        if (( from_tty )); then
            if ! IFS= read -r val < /dev/tty; then
                die "entrada encerrada ao ler: $prompt"
            fi
        elif ! IFS= read -r val; then
            die "entrada encerrada ao ler: $prompt"
        fi
        val="${val#"${val%%[![:space:]]*}"}"
        val="${val%"${val##*[![:space:]]}"}"
        if [[ -z "$val" ]]; then
            if [[ -n "$default" ]]; then printf '%s' "$default"; return 0; fi
            if [[ "$required" == "1" ]]; then
                warn "Valor obrigatório. Tente novamente."
                continue
            fi
            printf '%s' ""
            return 0
        fi
        printf '%s' "$val"
        return 0
    done
}

build_enroll_payload() {
    HOSTNAME_ARG="$1" PUBKEY_ARG="$2" CLIENT_ID_ARG="$3" "$PYTHON_EXE" - <<'PY'
import json
import os
import sys

sys.stdout.write(
    json.dumps(
        {
            "hostname": os.environ["HOSTNAME_ARG"],
            "pubkey": os.environ["PUBKEY_ARG"],
            "client_id": os.environ["CLIENT_ID_ARG"],
        },
        separators=(",", ":"),
    )
)
PY
}

parse_enroll_response() {
    RESP_FILE="$1" "$PYTHON_EXE" - <<'PY'
import json
import os
import shlex
import sys


def fail(msg):
    sys.stderr.write(msg)
    sys.exit(1)


try:
    with open(os.environ["RESP_FILE"], "r", encoding="utf-8") as fh:
        data = json.load(fh)
except Exception:
    fail("resposta inválida do servidor")
if not isinstance(data, dict):
    fail("resposta inválida do servidor")
if not data.get("ok"):
    fail(str(data.get("error") or "resposta inválida do servidor"))
username = str(data.get("username") or "").strip()
port = data.get("remote_port")
hostname = str(data.get("hostname") or "").strip()
if not username or port is None:
    fail("Auto-registro retornou dados incompletos do servidor.")
try:
    port_i = int(port)
except Exception:
    fail("Auto-registro retornou porta remota inválida.")
ssh_port_out = ""
raw_sp = data.get("ssh_port")
if raw_sp is not None and str(raw_sp).strip() != "":
    try:
        sp = int(str(raw_sp))
        if 1 <= sp <= 65535:
            ssh_port_out = str(sp)
    except Exception:
        pass
print("RESP_USERNAME=" + shlex.quote(username))
print("RESP_REMOTE_PORT=" + str(port_i))
print("RESP_HOSTNAME=" + shlex.quote(hostname))
print("RESP_SSH_PORT=" + shlex.quote(ssh_port_out))
PY
}

write_config() {
    local tmp
    tmp="$(mktemp "${TMPDIR:-/tmp}/remote-proxy-config.XXXXXX")"
    {
        printf 'SERVER_HOST=%q\n' "$ServerHost"
        printf 'SERVER_USER=%q\n' "$ServerUser"
        printf 'REMOTE_PORT=%q\n' "$RemotePort"
        printf 'LOCAL_SOCKS_PORT=%q\n' "$LocalSocksPort"
        printf 'SSH_PORT=%q\n' "$SshPort"
        printf 'KEY_PATH=%q\n' "$KeyPath"
        printf 'RETRY_DELAY_SECONDS=%q\n' "10"
        printf 'MAX_RETRIES=%q\n' "0"
        if (( USE_IROH )) && [[ -n "$INV_IROH_ID" && -n "$irohDest" ]]; then
            printf 'IROH_ENDPOINT_ID=%q\n' "$INV_IROH_ID"
            printf 'IROH_EXE_PATH=%q\n' "$irohDest"
        fi
    } > "$tmp"
    cat "$tmp" > "$ConfigDest"
    rm -f "$tmp" 2>/dev/null || true
    chmod 600 "$ConfigDest" 2>/dev/null || true
}

write_cmd() {
    printf '  %-9s' "$1"
    printf '%s%s%s\n' "$C_CMD" "$2" "$C_RESET"
}

print_client_info() {
    header 'Proxy'
    say "  SOCKS5 local      127.0.0.1:$LocalSocksPort (sai pela internet desta máquina)"
    say "  No servidor       127.0.0.1:$RemotePort"
    say ""
    say '  No servidor, o tráfego sai por esta máquina:'
    say "  curl --socks5-hostname 127.0.0.1:$RemotePort https://ifconfig.me"
    say "  export ALL_PROXY=socks5h://127.0.0.1:$RemotePort"
    header 'Gerenciar'
    printf '  %-9s%s\n' 'Logs' "$InstallDir/tunnel.log"
    write_cmd 'Status' "$tunnelDest --status"
    write_cmd 'Parar' "$tunnelDest --stop"
    if [[ "$SERVICE_SCOPE" == "user" ]]; then
        write_cmd 'Serviço' "systemctl --user status $SERVICE_NAME"
    elif [[ "$SERVICE_SCOPE" == "system" ]]; then
        write_cmd 'Serviço' "systemctl status $SERVICE_NAME"
    fi
}

# ---------------------------------------------------------------------------
# Argumentos / defaults
# ---------------------------------------------------------------------------
Invite="${REMOTE_PROXY_INVITE:-}"
ServerHost="${TUNNEL_SERVER_HOST:-}"
ServerUser="${TUNNEL_SERVER_USER:-}"
RemotePort=0
SshPort=0
LocalSocksPort=0
KeyPath=""
InstallDir="${TUNNEL_TOOL_DIR:-}"
RepoBase="$REPO_BASE"
IrohExe="${REMOTE_PROXY_IROH_EXE:-}"
NoStartup=0
NoStart=0
NonInteractive=0
Uninstall=0

while (( $# > 0 )); do
    case "$1" in
        --invite)
            [[ $# -ge 2 ]] || die "faltou o valor de --invite."
            Invite="$2"; shift 2 ;;
        --invite=*) Invite="${1#*=}"; shift ;;
        --server-host)
            [[ $# -ge 2 ]] || die "faltou o valor de --server-host."
            ServerHost="$2"; shift 2 ;;
        --server-host=*) ServerHost="${1#*=}"; shift ;;
        --server-user)
            [[ $# -ge 2 ]] || die "faltou o valor de --server-user."
            ServerUser="$2"; shift 2 ;;
        --server-user=*) ServerUser="${1#*=}"; shift ;;
        --ssh-port)
            [[ $# -ge 2 ]] || die "faltou o valor de --ssh-port."
            SshPort="$2"; shift 2 ;;
        --ssh-port=*) SshPort="${1#*=}"; shift ;;
        --remote-port)
            [[ $# -ge 2 ]] || die "faltou o valor de --remote-port."
            RemotePort="$2"; shift 2 ;;
        --remote-port=*) RemotePort="${1#*=}"; shift ;;
        --local-socks-port)
            [[ $# -ge 2 ]] || die "faltou o valor de --local-socks-port."
            LocalSocksPort="$2"; shift 2 ;;
        --local-socks-port=*) LocalSocksPort="${1#*=}"; shift ;;
        --key-path)
            [[ $# -ge 2 ]] || die "faltou o valor de --key-path."
            KeyPath="$2"; shift 2 ;;
        --key-path=*) KeyPath="${1#*=}"; shift ;;
        --install-dir)
            [[ $# -ge 2 ]] || die "faltou o valor de --install-dir."
            InstallDir="$2"; shift 2 ;;
        --install-dir=*) InstallDir="${1#*=}"; shift ;;
        --repo-base)
            [[ $# -ge 2 ]] || die "faltou o valor de --repo-base."
            RepoBase="$2"; shift 2 ;;
        --repo-base=*) RepoBase="${1#*=}"; shift ;;
        --iroh-exe)
            [[ $# -ge 2 ]] || die "faltou o valor de --iroh-exe."
            IrohExe="$2"; shift 2 ;;
        --iroh-exe=*) IrohExe="${1#*=}"; shift ;;
        --no-startup) NoStartup=1; shift ;;
        --no-start) NoStart=1; shift ;;
        --non-interactive) NonInteractive=1; shift ;;
        --uninstall) Uninstall=1; shift ;;
        -h|--help)
            cat <<'EOF'
Uso: setup.sh [opções]

Opções:
  --invite CODIGO            convite do servidor (auto-registro)
  --server-host HOST         servidor SSH (modo manual)
  --server-user USUARIO      usuário SSH desta máquina (padrão tun_<hostname>)
  --ssh-port PORTA           porta SSH do servidor (padrão 22)
  --remote-port PORTA        porta remota exclusiva desta máquina no servidor
  --local-socks-port PORTA   porta SOCKS5 local (padrão 1080)
  --key-path CAMINHO         caminho da chave SSH (padrão ~/.ssh/tunnel_key)
  --install-dir DIR          pasta de instalação (padrão ~/.tunnel-tool)
  --repo-base URL            URL base alternativa dos scripts
  --iroh-exe CAMINHO         iroh-ssh local em vez de baixar
  --no-startup               não configura autostart
  --no-start                 não inicia o túnel ao final
  --non-interactive          falha em vez de perguntar valores ausentes
  --uninstall                para o túnel e remove o autostart
EOF
            exit 0
            ;;
        *)
            die "opção inválida: $1"
            ;;
    esac
done

while [[ "$RepoBase" == */ ]]; do RepoBase="${RepoBase%/}"; done
if [[ -z "$RepoBase" ]]; then
    RepoBase="https://raw.githubusercontent.com/lnyzz/remote-proxy-tool/main"
fi
REPO_BASE="$RepoBase"
[[ -n "${HOME:-}" ]] || die "HOME não definido."
if [[ -z "$InstallDir" ]]; then
    InstallDir="${TUNNEL_TOOL_DIR:-$HOME/.tunnel-tool}"
fi
while [[ "$InstallDir" == */ && "$InstallDir" != "/" ]]; do InstallDir="${InstallDir%/}"; done
if [[ -z "$KeyPath" ]]; then
    KeyPath="$HOME/.ssh/tunnel_key"
fi
tunnelDest="$InstallDir/tunnel.sh"
ConfigDest="$InstallDir/config.env"
INVITE_KEY_TMP=""
PAYLOAD_FILE=""
RESP_FILE=""
ERR_FILE=""
ENROLL_SSH_PID=""

cleanup_setup() {
    local rc=$?
    trap - EXIT INT TERM
    set +e
    if [[ -n "${ENROLL_SSH_PID:-}" ]]; then
        kill "$ENROLL_SSH_PID" 2>/dev/null || true
        wait "$ENROLL_SSH_PID" 2>/dev/null || true
    fi
    [[ -n "${INVITE_KEY_TMP:-}" ]] && rm -f "$INVITE_KEY_TMP" 2>/dev/null
    [[ -n "${PAYLOAD_FILE:-}" ]] && rm -f "$PAYLOAD_FILE" 2>/dev/null
    [[ -n "${RESP_FILE:-}" ]] && rm -f "$RESP_FILE" 2>/dev/null
    [[ -n "${ERR_FILE:-}" ]] && rm -f "$ERR_FILE" 2>/dev/null
    exit "$rc"
}
trap cleanup_setup EXIT
trap 'exit 143' TERM
trap 'exit 130' INT

if (( Uninstall )); then
    do_uninstall
fi

# ---------------------------------------------------------------------------
# Dependencias basicas
# ---------------------------------------------------------------------------
SSH_EXE="$(command -v ssh 2>/dev/null || true)"
KEYGEN_EXE="$(command -v ssh-keygen 2>/dev/null || true)"
PYTHON_EXE="$(command -v python3 2>/dev/null || true)"
if [[ -z "$SSH_EXE" || -z "$KEYGEN_EXE" ]]; then
    die "OpenSSH Client (ssh/ssh-keygen) não encontrado." "$(pkg_install_cmd openssh)"
fi
if [[ -z "$PYTHON_EXE" ]]; then
    die "Python 3 não encontrado." "$(pkg_install_cmd python3)"
fi

_src="${BASH_SOURCE[0]:-}"
SRC_DIR=""
if [[ -n "$_src" && -f "$_src" && "$_src" != /dev/fd/* && "$_src" != /proc/*/fd/* ]]; then
    SRC_DIR="$(cd "$(dirname "$_src")" 2>/dev/null && pwd || true)"
fi

suggestedHost="$(get_sanitized_hostname)"
if ! is_uint "$LocalSocksPort" || (( LocalSocksPort <= 0 )); then
    if [[ -n "${TUNNEL_LOCAL_SOCKS_PORT:-}" ]]; then
        LocalSocksPort="$TUNNEL_LOCAL_SOCKS_PORT"
    else
        LocalSocksPort=1080
    fi
fi
if ! is_uint "$LocalSocksPort"; then
    die "Porta SOCKS local inválida: $LocalSocksPort"
fi

# ---------------------------------------------------------------------------
# Convite de auto-registro (opcional)
# ---------------------------------------------------------------------------
USE_IROH=0
INV_MODE=""
INV_TOKEN=""
INV_FP=""
INV_SSH_PORT=22
INV_IROH_ID=""
INV_ENROLL_URL=""
inviteIrohId=""
if [[ -n "$Invite" ]]; then
    mkdir -p "$InstallDir"
    decode_invite
    if [[ "$INV_MODE" == "iroh" ]]; then
        USE_IROH=1
        inviteIrohId="$INV_IROH_ID"
        ServerHost="$INV_SERVER_HOST"
        SshPort="$INV_SSH_PORT"
        step "Convite detectado: auto-registro P2P via Iroh (endpoint ${INV_IROH_ID:0:12}...)"
    elif [[ "$INV_MODE" == "direct" ]]; then
        ServerHost="$INV_SERVER_HOST"
        SshPort="$INV_SSH_PORT"
        step "Convite detectado: auto-registro em $INV_ENROLL_URL"
    else
        die "Convite inválido: formato não reconhecido."
    fi
fi

# ---------------------------------------------------------------------------
# Coleta de dados (modo manual; no modo convite vem do servidor)
# ---------------------------------------------------------------------------
if [[ -z "$Invite" ]]; then
    if [[ -z "$ServerHost" ]]; then
        ServerHost="$(read_value 'Host ou IP do servidor Linux' '' 1)"
    fi
    if [[ -z "$ServerUser" ]]; then
        ServerUser="$(read_value 'Usuário SSH desta máquina no servidor' "tun_$suggestedHost" 0)"
    fi
    if ! is_uint "$SshPort" || (( SshPort <= 0 )); then
        ssh_port_text="$(read_value 'Porta SSH do servidor' '22' 0)"
        is_uint "$ssh_port_text" || die "Porta SSH inválida: $ssh_port_text"
        SshPort="$ssh_port_text"
    fi
    if ! is_uint "$RemotePort" || (( RemotePort <= 0 )); then
        remote_port_text="$(read_value 'Porta remota exclusiva desta máquina no servidor (ex: 10001)' '' 1)"
        is_uint "$remote_port_text" || die "Porta remota inválida: $remote_port_text"
        RemotePort="$remote_port_text"
    fi
fi

# ---------------------------------------------------------------------------
# Instala tunnel.sh + socks5.py + iroh-ssh (transporte P2P)
# ---------------------------------------------------------------------------
install_client_files

irohDest=""
if (( USE_IROH )); then
    irohDest="$InstallDir/iroh-ssh"
    resolve_iroh "$irohDest" "$IrohExe"
fi

# ---------------------------------------------------------------------------
# Chave SSH exclusiva
# ---------------------------------------------------------------------------
mkdir -p "$(dirname "$KeyPath")"
chmod 700 "$(dirname "$KeyPath")" 2>/dev/null || true
pubPath="$KeyPath.pub"
if [[ -f "$KeyPath" ]]; then
    if [[ ! -f "$pubPath" ]]; then
        step 'Derivando chave pública a partir da chave existente...'
        if ! "$KEYGEN_EXE" -y -f "$KeyPath" > "$pubPath" 2>/dev/null; then
            rm -f "$pubPath" 2>/dev/null || true
            die "Chave privada existente em $KeyPath não pode ser lida."
        fi
    fi
    detail "Reutilizando chave existente em $KeyPath"
else
    step "Gerando chave SSH exclusiva desta máquina em $KeyPath ..."
    rm -f "$pubPath" 2>/dev/null || true
    if ! "$KEYGEN_EXE" -q -t ed25519 -f "$KeyPath" -C "tunnel-$suggestedHost" -N "" >/dev/null 2>&1 || [[ ! -f "$KeyPath" ]]; then
        die 'ssh-keygen falhou ao gerar a chave.'
    fi
fi
chmod 600 "$KeyPath" 2>/dev/null || true
chmod 644 "$pubPath" 2>/dev/null || true

pubKey="$(head -n 1 "$pubPath" 2>/dev/null | tr -d '\r' | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' || true)"
[[ -n "$pubKey" ]] || die "Chave pública vazia em $pubPath."

# ---------------------------------------------------------------------------
# Auto-registro no servidor (quando há convite)
# ---------------------------------------------------------------------------
ENROLLED=0
REGISTERED_HOSTNAME=""
if [[ -n "$Invite" ]]; then
    step 'Registrando esta máquina automaticamente no servidor...'
    local_client_id="$(get_client_id)"
    PAYLOAD_FILE="$(mktemp "${TMPDIR:-/tmp}/remote-proxy-payload.XXXXXX")"
    chmod 600 "$PAYLOAD_FILE" 2>/dev/null || true
    build_enroll_payload "$suggestedHost" "$pubKey" "$local_client_id" > "$PAYLOAD_FILE"

    RESP_FILE="$(mktemp "${TMPDIR:-/tmp}/remote-proxy-resp.XXXXXX")"
    ERR_FILE="$(mktemp "${TMPDIR:-/tmp}/remote-proxy-err.XXXXXX")"
    if (( USE_IROH )); then
        local_enroll_port="$("$PYTHON_EXE" -c 'import socket
s = socket.socket()
s.bind(("127.0.0.1", 0))
print(s.getsockname()[1])
s.close()')"
        enroll_ssh_log="$InstallDir/enroll_ssh.log"
        iroh_proxy_quoted="\"$irohDest\" proxy $INV_IROH_ID"
        chmod 600 "$INVITE_KEY_TMP" 2>/dev/null || true
        "$SSH_EXE" -n -N \
            -L "127.0.0.1:${local_enroll_port}:127.0.0.1:8443" \
            -o "ProxyCommand=$iroh_proxy_quoted" \
            -o StrictHostKeyChecking=accept-new \
            -o BatchMode=yes \
            -o ExitOnForwardFailure=yes \
            -o ConnectTimeout=20 \
            -o IdentitiesOnly=yes \
            -i "$INVITE_KEY_TMP" \
            -E "$enroll_ssh_log" \
            -p "$SshPort" \
            "rpenroll@${INV_IROH_ID}" </dev/null >/dev/null 2>&1 &
        ENROLL_SSH_PID=$!
        if ! wait_local_port "$local_enroll_port" "$ENROLL_SSH_PID" 160; then
            tail_msg="$(tail -n 6 "$enroll_ssh_log" 2>/dev/null | tr '\n' ' ' || true)"
            kill "$ENROLL_SSH_PID" 2>/dev/null || true
            wait "$ENROLL_SSH_PID" 2>/dev/null || true
            ENROLL_SSH_PID=""
            die "o túnel P2P de inscrição não abriu a porta local 127.0.0.1:$local_enroll_port. $tail_msg" "verifique se os serviços remote-proxy-iroh e remote-proxy-enroll estão ativos no servidor, se o convite não foi rotacionado e se há saída de internet (UDP/QUIC). Para configurar manualmente, rode o setup sem o convite."
        fi
        if ! enroll_post "https://127.0.0.1:${local_enroll_port}/enroll" "$INV_TOKEN" "$INV_FP" "$PAYLOAD_FILE" > "$RESP_FILE" 2> "$ERR_FILE"; then
            err_msg="$(tr '\n' ' ' < "$ERR_FILE" 2>/dev/null | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' || true)"
            kill "$ENROLL_SSH_PID" 2>/dev/null || true
            wait "$ENROLL_SSH_PID" 2>/dev/null || true
            ENROLL_SSH_PID=""
            die "Falha no auto-registro P2P via Iroh: ${err_msg:-erro desconhecido}." "verifique se os serviços remote-proxy-iroh e remote-proxy-enroll estão ativos no servidor, se o convite não foi rotacionado e se há saída de internet (UDP/QUIC). Para configurar manualmente, rode o setup sem o convite."
        fi
        kill "$ENROLL_SSH_PID" 2>/dev/null || true
        wait "$ENROLL_SSH_PID" 2>/dev/null || true
        ENROLL_SSH_PID=""
    else
        if ! enroll_post "$INV_ENROLL_URL" "$INV_TOKEN" "$INV_FP" "$PAYLOAD_FILE" > "$RESP_FILE" 2> "$ERR_FILE"; then
            err_msg="$(tr '\n' ' ' < "$ERR_FILE" 2>/dev/null | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' || true)"
            die "Falha no auto-registro em $INV_ENROLL_URL: ${err_msg:-erro desconhecido}." "verifique se o serviço de inscrição está ativo, se o convite não foi rotacionado e se a porta está acessível a partir desta máquina. Para configurar manualmente, rode o setup sem o convite."
        fi
    fi

    if ! resp_assign="$(parse_enroll_response "$RESP_FILE" 2> "$ERR_FILE")"; then
        err_msg="$(cat "$ERR_FILE" 2>/dev/null || true)"
        die "Auto-registro recusado pelo servidor: ${err_msg:-erro desconhecido}"
    fi
    eval "$resp_assign"
    ServerUser="$RESP_USERNAME"
    RemotePort="$RESP_REMOTE_PORT"
    REGISTERED_HOSTNAME="$RESP_HOSTNAME"
    if [[ -n "$RESP_SSH_PORT" ]]; then
        if ! is_uint "$SshPort" || (( SshPort <= 0 )) || [[ "$INV_MODE" == "iroh" ]]; then
            SshPort="$RESP_SSH_PORT"
        fi
    fi
    ENROLLED=1
    rm -f "$INVITE_KEY_TMP" 2>/dev/null || true
    INVITE_KEY_TMP=""
    detail "Máquina registrada: usuário $ServerUser, porta remota $RemotePort"
fi

# ---------------------------------------------------------------------------
# Validacoes finais
# ---------------------------------------------------------------------------
ServerHost="$(printf '%s' "$ServerHost" | tr -d '[:space:]')"
ServerUser="$(printf '%s' "$ServerUser" | tr -d '[:space:]')"
is_valid_host "$ServerHost" || die "Host do servidor inválido: $ServerHost"
[[ "$ServerUser" =~ ^tun_[a-z0-9_]+$ ]] || die "Usuário SSH inválido: use o formato tun_<hostname> (ex: tun_notebookcasa), gerado pelo servidor."
if ! is_uint "$SshPort" || (( SshPort < 1 || SshPort > 65535 )); then
    die "Porta SSH fora da faixa valida: $SshPort"
fi
if ! is_uint "$RemotePort" || (( RemotePort < 1024 || RemotePort > 65535 )); then
    die "Porta remota deve estar entre 1024 e 65535: $RemotePort"
fi
if ! is_uint "$LocalSocksPort" || (( LocalSocksPort < 1024 || LocalSocksPort > 65535 )); then
    die "Porta SOCKS local deve estar entre 1024 e 65535: $LocalSocksPort"
fi

# ---------------------------------------------------------------------------
# Configuracao + autostart
# ---------------------------------------------------------------------------
write_config
detail "Configuracao salva em $ConfigDest"

SERVICE_SCOPE="none"
SERVICE_UNIT_PATH=""
if (( NoStartup == 0 )); then
    setup_autostart || true
fi

# ---------------------------------------------------------------------------
# Teste rápido de autenticação (informativo)
# ---------------------------------------------------------------------------
step 'Verificando acesso ao servidor...'
auth_proxy=""
if (( USE_IROH )) && [[ -n "$irohDest" ]]; then
    auth_proxy="\"$irohDest\" proxy $INV_IROH_ID"
fi
authorized=0
if test_server_auth "$auth_proxy"; then
    authorized=1
fi

# ---------------------------------------------------------------------------
# Inicia o túnel em segundo plano
# ---------------------------------------------------------------------------
started=0
if (( NoStart == 0 )); then
    if start_tunnel_bg; then
        started=1
        step 'Túnel iniciado em segundo plano (reconexão automática ativa).'
    else
        warn "falha ao iniciar o túnel em segundo plano."
    fi
fi

# ---------------------------------------------------------------------------
# Resumo
# ---------------------------------------------------------------------------
if (( ENROLLED )); then
    header 'remote-proxy-tool configurado'
    say "  Usuário SSH   $ServerUser"
    if (( authorized )); then
        say '  Túnel         conectado'
    elif (( started )); then
        say '  Túnel         iniciado; reconecta sozinho'
    else
        warn 'não foi possível confirmar a conexão.'
    fi
    print_client_info
    exit 0
fi

hostNameForAdd="${ServerUser#tun_}"
safePubKey="$(printf '%s' "$pubKey" | sed "s/'/'\\\\''/g")"
serverCmd="remote-proxy add $hostNameForAdd $RemotePort '$safePubKey'"
header 'remote-proxy-tool configurado'
say "  Usuário SSH   $ServerUser"
if (( authorized )); then
    say '  Servidor      acesso confirmado'
else
    say '  Servidor      chave ainda não autorizada'
    header 'Autorize esta máquina no servidor, uma vez'
    say "  $serverCmd"
fi
print_client_info
