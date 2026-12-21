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
ENROLL_DIR="/etc/tunnel-tool/enroll"
ENROLL_ENV="$ENROLL_DIR/enroll.env"
ENROLL_LIB_DIR="/usr/local/lib/remote-proxy"
ENROLL_SERVER_PY="$ENROLL_LIB_DIR/enroll_server.py"
ENROLL_SERVICE_NAME="remote-proxy-enroll.service"
DEFAULT_ENROLL_PORT=8443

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

ensure_python3() {
    if command -v python3 >/dev/null 2>&1; then
        return 0
    fi
    say "Python 3 nao encontrado; tentando instalar (necessario para o servico de inscricao)..."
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
        die "Python 3 nao esta instalado e nenhum gerenciador de pacotes conhecido foi encontrado."
    fi
    command -v python3 >/dev/null 2>&1 || die "nao foi possivel instalar Python 3."
}

ensure_openssl_cli() {
    if command -v openssl >/dev/null 2>&1; then
        return 0
    fi
    say "openssl nao encontrado; tentando instalar..."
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
        die "openssl nao esta instalado e nenhum gerenciador de pacotes conhecido foi encontrado."
    fi
    command -v openssl >/dev/null 2>&1 || die "nao foi possivel instalar openssl."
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
    local port
    if [[ ! -d /run/systemd/system ]]; then
        return 0
    fi
    for port in "$@"; do
        [[ -n "$port" ]] || continue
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

# ---------------------------------------------------------------------------
# Servico de inscricao automatica (HTTPS com token + certificado fixado)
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
    raise RuntimeError("muitas maquinas com o mesmo nome base; escolha outro nome de computador")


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
        raise RuntimeError("tempo esgotado ao provisionar a maquina no servidor")
    out = proc.stdout or ""
    if proc.returncode != 0:
        msg = ""
        for line in out.splitlines():
            if line.startswith("ERRO:"):
                msg = line[5:].strip()
                break
        if not msg:
            lines = [ln.strip() for ln in out.splitlines() if ln.strip()]
            msg = lines[-1] if lines else "falha ao provisionar a maquina no servidor"
        raise RuntimeError(msg)
    m_user = re.search(r"Usuario SSH\s*:\s*(\S+)", out)
    m_port = re.search(r"Porta remota\s*:\s*(\d+)", out)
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
            self._send_json(404, {"ok": False, "error": "nao encontrado"})

    def do_POST(self):
        if self.path != "/enroll":
            self._send_json(404, {"ok": False, "error": "nao encontrado"})
            return
        ip = self.client_address[0] if self.client_address else "?"
        if is_rate_limited(ip):
            self._send_json(429, {"ok": False, "error": "muitas tentativas invalidas; aguarde alguns minutos"})
            return
        token = self.headers.get("X-Enroll-Token", "")
        if not ENROLL_TOKEN or not hmac.compare_digest(token, ENROLL_TOKEN):
            record_failure(ip)
            self._send_json(403, {"ok": False, "error": "token de inscricao invalido"})
            return
        try:
            length = int(self.headers.get("Content-Length", "0"))
        except ValueError:
            length = 0
        if length <= 0 or length > MAX_BODY:
            self._send_json(413 if length > MAX_BODY else 400, {"ok": False, "error": "corpo da requisicao invalido"})
            return
        try:
            raw = self.rfile.read(length)
            data = json.loads(raw.decode("utf-8"))
        except Exception:
            self._send_json(400, {"ok": False, "error": "JSON invalido"})
            return
        if not isinstance(data, dict):
            self._send_json(400, {"ok": False, "error": "JSON invalido"})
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
            self._send_json(400, {"ok": False, "error": "chave publica invalida"})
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
                username, port = run_add(hostname, pubkey)
                if not re.match(r"^tun_[a-z0-9_]+$", username):
                    raise RuntimeError("nome de usuario retornado pelo servidor e invalido")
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
            self._send_json(500, {"ok": False, "error": "falha interna no servico de inscricao"})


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
        sys.exit("ENROLL_TOKEN vazio; configure o servico com remote-proxy setup")
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    try:
        ctx.minimum_version = ssl.TLSVersion.TLSv1_2
    except Exception:
        pass
    ctx.load_cert_chain(ENROLL_CERT, ENROLL_KEY)
    server = TLSServer(("0.0.0.0", ENROLL_PORT), EnrollHandler, ctx)
    sys.stderr.write("remote-proxy enrollment ouvindo em 0.0.0.0:%d\n" % ENROLL_PORT)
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
    warn "systemd nao esta rodando; reinicie manualmente o servico de inscricao para aplicar a alteracao."
    return 1
}

install_enrollment() {
    local ssh_port="$1"
    local python_bin openssl_bin cert key fp token host port orig_host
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
            || die "falha ao gerar certificado TLS do servico de inscricao."
        chmod 600 "$key"
        chmod 644 "$cert"
    fi
    fp="$(cert_fingerprint "$cert")"
    [[ "$fp" =~ ^[0-9a-f]{64}$ ]] || die "nao foi possivel calcular o fingerprint do certificado de inscricao."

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
    host="$(normalize_enroll_host "$host")" || die "host de inscricao invalido: $orig_host (use hostname/IPv4 ou [IPv6], sem esquema/porta; ou defina REMOTE_PROXY_ENROLL_HOST)."

    port="${REMOTE_PROXY_ENROLL_PORT:-$(get_env_value "$ENROLL_ENV" ENROLL_PORT || true)}"
    if [[ -z "$port" ]]; then
        port="$DEFAULT_ENROLL_PORT"
    fi
    if ! [[ "$port" =~ ^[0-9]+$ ]] || (( port < 1024 || port > 65535 )); then
        die "porta de inscricao invalida: $port (use um numero entre 1024 e 65535)."
    fi

    local tmp
    tmp="$(mktemp)"
    cat > "$tmp" <<EOF
ENROLL_PORT=$port
ENROLL_TOKEN=$token
ENROLL_CERT=$cert
ENROLL_KEY=$key
ENROLL_FINGERPRINT=$fp
ENROLL_HOST=$host
ENROLL_SSH_PORT=$ssh_port
ENROLL_REGISTRY_DIR=$REGISTRY_DIR
ENROLL_CLI=/usr/local/bin/remote-proxy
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
        systemctl enable "$ENROLL_SERVICE_NAME" >/dev/null 2>&1 || warn "nao foi possivel habilitar $ENROLL_SERVICE_NAME."
        if systemctl restart "$ENROLL_SERVICE_NAME" >/dev/null 2>&1 && systemctl is-active --quiet "$ENROLL_SERVICE_NAME"; then
            say "Servico de inscricao ativo em https://$host:$port (systemd: $ENROLL_SERVICE_NAME)."
        else
            warn "o servico $ENROLL_SERVICE_NAME nao subiu; veja: journalctl -u $ENROLL_SERVICE_NAME"
        fi
    else
        warn "systemd nao esta rodando; servico de inscricao nao foi iniciado (arquivos em $ENROLL_DIR)."
    fi
}

build_invite_string() {
    local host="$1" port="$2" token="$3" fp="$4" ssh_port="$5"
    ENROLL_INV_HOST="$host" ENROLL_INV_PORT="$port" ENROLL_INV_TOKEN="$token" \
    ENROLL_INV_FP="$fp" ENROLL_INV_SSH="$ssh_port" python3 - <<'PY'
import base64, json, os
host = os.environ["ENROLL_INV_HOST"]
port = os.environ["ENROLL_INV_PORT"]
payload = {
    "v": 1,
    "u": "https://%s:%s/enroll" % (host, port),
    "t": os.environ["ENROLL_INV_TOKEN"],
    "f": os.environ["ENROLL_INV_FP"],
    "h": host,
    "p": int(os.environ["ENROLL_INV_SSH"]),
}
raw = json.dumps(payload, separators=(",", ":")).encode("utf-8")
print(base64.urlsafe_b64encode(raw).decode("ascii").rstrip("="))
PY
}

print_invite_block() {
    local host_override="${1:-}" port token fp ssh_port host invite
    [[ -s "$ENROLL_ENV" ]] || return 0
    port="$(get_env_value "$ENROLL_ENV" ENROLL_PORT || true)"
    token="$(get_env_value "$ENROLL_ENV" ENROLL_TOKEN || true)"
    fp="$(get_env_value "$ENROLL_ENV" ENROLL_FINGERPRINT || true)"
    ssh_port="$(get_env_value "$ENROLL_ENV" ENROLL_SSH_PORT || true)"
    host="${host_override:-$(get_env_value "$ENROLL_ENV" ENROLL_HOST || true)}"
    [[ -n "$port" && -n "$token" && -n "$fp" && -n "$host" ]] || return 0
    invite="$(build_invite_string "$host" "$port" "$token" "$fp" "${ssh_port:-22}")"

    cat <<EOF

Inscricao automatica de maquinas Windows:
  Servico HTTPS : https://$host:$port/enroll (certificado fixado por fingerprint)
  No Windows, execute esta linha no PowerShell (uma vez por maquina):

  \$env:REMOTE_PROXY_INVITE='$invite'; iex (irm $REPO_RAW_BASE/windows/setup.ps1)

  O cliente gera a chave, se registra sozinho neste servidor e ja conecta.
  Nada precisa ser rodado aqui por maquina. O servico precisa estar acessivel
  em https://$host:$port a partir do Windows (firewall/NAT).
  Gerenciar / rotacionar o convite:
      sudo remote-proxy list
      sudo remote-proxy invite --rotate
EOF
}

cmd_invite() {
    require_root
    local rotate=0 host="" arg
    while (( $# > 0 )); do
        arg="$1"
        shift
        case "$arg" in
            --rotate|rotate) rotate=1 ;;
            -h|--help)
                say "uso: remote-proxy invite [--rotate] [host]"
                return 0
                ;;
            -*)
                die "opcao invalida: $arg"
                ;;
            *)
                if [[ -z "$host" ]]; then
                    host="$arg"
                else
                    die "uso: remote-proxy invite [--rotate] [host]"
                fi
                ;;
        esac
    done

    [[ -s "$ENROLL_ENV" ]] || die "servico de inscricao nao configurado; rode: sudo remote-proxy setup"
    if (( rotate )); then
        local new_token
        new_token="$(generate_enroll_token)"
        set_env_value "$ENROLL_ENV" ENROLL_TOKEN "$new_token"
        say "Token de inscricao rotacionado (convites antigos nao funcionam mais)."
        restart_enroll_service || true
    fi
    if [[ -n "$host" ]]; then
        local orig_host="$host"
        host="$(normalize_enroll_host "$host")" || die "host invalido: $orig_host (use hostname/IPv4 ou [IPv6], sem esquema/porta)."
        set_env_value "$ENROLL_ENV" ENROLL_HOST "$host"
    fi
    print_invite_block "$host"
    if [[ -d /run/systemd/system ]] && command -v systemctl >/dev/null 2>&1; then
        if ! systemctl is-active --quiet "$ENROLL_SERVICE_NAME"; then
            warn "o servico $ENROLL_SERVICE_NAME nao esta ativo; rode: sudo systemctl start $ENROLL_SERVICE_NAME"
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
    install_sshd_config
    reload_sshd_service

    local port enroll_port ips cli_status="nao instalada (use o caminho deste script)"
    port="$(detect_ssh_port)"
    install_enrollment "$port"
    enroll_port="$(get_env_value "$ENROLL_ENV" ENROLL_PORT || true)"
    if [[ -n "$enroll_port" ]]; then
        open_firewall "$port" "$enroll_port"
    else
        open_firewall "$port"
    fi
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
 Firewall           : portas liberadas automaticamente quando detectado
 IP local detectado : ${ips:-nao detectado}
 Inscricao HTTPS    : porta ${enroll_port:-$DEFAULT_ENROLL_PORT}
============================================================

 Proximos passos:
  1. No Windows, rode a linha de convite mostrada abaixo (auto-registro).
     Nao e necessario rodar nenhum comando aqui no servidor por maquina.

  2. Alternativa manual (sem o servico de inscricao):
     no Windows use iex (irm $REPO_RAW_BASE/windows/setup.ps1) sem convite,
     ele mostrara a chave publica; aqui rode:
       sudo remote-proxy add <hostname> [porta|auto] '<chave-publica>'

  Gerenciar maquinas:
      sudo remote-proxy list
      sudo remote-proxy remove <hostname>
      sudo remote-proxy invite --rotate
============================================================
EOF
    print_invite_block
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

    # Uma unica chave por maquina: ao re-adicionar, a chave antiga e substituida.
    # Se a chave realmente mudou, encerra sessoes antigas desse usuario.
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
        # Pode ser que o registro ja tenha sido apagado, mas o usuario exista,
        # ou que o alvo tenha sido o nome do usuario/sem sanitizacao.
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
  setup                                      Configura o servidor (sshd, firewall, CLI, inscricao HTTPS)
  invite [--rotate] [host]                   Mostra a linha de auto-registro para o Windows
  add <hostname> [porta|auto] [pubkey|-]     Provisiona uma maquina Windows manualmente
  list                                       Lista maquinas e status online/offline
  remove <hostname|usuario>                  Remove uma maquina provisionada

Exemplos:
  sudo remote-proxy setup
  sudo remote-proxy invite
  sudo remote-proxy invite --rotate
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
        invite|convite|enroll-invite) cmd_invite "$@" ;;
        add|provision|provision_host) cmd_add "$@" ;;
        list|ls) cmd_list "$@" ;;
        remove|rm|deprovision) cmd_remove "$@" ;;
        help|-h|--help) usage ;;
        *) usage >&2; die "comando desconhecido: $cmd" ;;
    esac
}

main "$@"
