#!/usr/bin/env bash
#
# tunnel.sh - daemon do túnel reverso SSH + SOCKS5 (remote-proxy-tool) no Linux.
#
# Lê a configuração de ~/.tunnel-tool/config.env (ou --config) e mantém:
#   1. Um proxy SOCKS5 local em 127.0.0.1:<LocalSocksPort> (socks5.py) que
#      conecta aos destinos usando a internet DESTA máquina (o -D do OpenSSH
#      não serve: ele faria o egresso sair pelo servidor SSH).
#   2. Um processo ssh com -R <RemotePort>:127.0.0.1:<LocalSocksPort>
#      encaminhando a porta remota no servidor Linux até esse SOCKS5 local.
#
# Reconecta automaticamente se a conexão cair ou se a chave ainda não
# estiver autorizada no servidor.
#
# Modos:
#   tunnel.sh                 Inicia/reinicia o túnel (encerra instância anterior)
#   tunnel.sh --stop          Encerra o túnel em execução
#   tunnel.sh --status        Mostra se o túnel está ativo
#
set -uo pipefail

SERVICE_NAME="remote-proxy-tool.service"
SCRIPT_PATH="$(readlink -f "${BASH_SOURCE[0]}" 2>/dev/null || echo "${BASH_SOURCE[0]}")"
SCRIPT_DIR="$(dirname "$SCRIPT_PATH")"

# ---------------------------------------------------------------------------
# Argumentos: pré-scan de --config antes de carregar a configuração
# ---------------------------------------------------------------------------
CONFIG_PATH=""
QUIET=0
ACTION="run"
ENV_TOOL_DIR="${TUNNEL_TOOL_DIR:-}"
if [[ -n "$ENV_TOOL_DIR" ]]; then
    INSTALL_DIR="$ENV_TOOL_DIR"
elif [[ -f "$SCRIPT_DIR/socks5.py" ]]; then
    INSTALL_DIR="$SCRIPT_DIR"
else
    INSTALL_DIR="${HOME:-/tmp}/.tunnel-tool"
fi

args=("$@")
i=0
while (( i < ${#args[@]} )); do
    a="${args[$i]}"
    case "$a" in
        --config)
            if (( i + 1 < ${#args[@]} )); then CONFIG_PATH="${args[$((i + 1))]}"; fi
            i=$((i + 1))
            ;;
        --config=*) CONFIG_PATH="${a#*=}" ;;
    esac
    i=$((i + 1))
done
if [[ -z "$CONFIG_PATH" ]]; then
    CONFIG_PATH="$INSTALL_DIR/config.env"
fi

# Padrões (sobrescritos pela configuração e pela linha de comando)
SERVER_HOST=""
SERVER_USER=""
REMOTE_PORT=0
LOCAL_SOCKS_PORT=1080
SSH_PORT=22
KEY_PATH="${HOME:-}/.ssh/tunnel_key"
RETRY_DELAY_SECONDS=10
MAX_RETRIES=0
IROH_ENDPOINT_ID=""
IROH_EXE_PATH=""

if [[ -f "$CONFIG_PATH" ]]; then
    # shellcheck disable=SC1090
    if ! source "$CONFIG_PATH" 2>/dev/null; then
        printf 'aviso: falha ao ler configuração (%s)\n' "$CONFIG_PATH" >&2
    fi
fi

while (( $# > 0 )); do
    case "$1" in
        --config|--config=*)
            if [[ "$1" == "--config" ]]; then shift; fi
            shift
            ;;
        --server-host)
            SERVER_HOST="${2:-}"; shift 2 ;;
        --server-host=*) SERVER_HOST="${1#*=}"; shift ;;
        --server-user)
            SERVER_USER="${2:-}"; shift 2 ;;
        --server-user=*) SERVER_USER="${1#*=}"; shift ;;
        --remote-port)
            REMOTE_PORT="${2:-0}"; shift 2 ;;
        --remote-port=*) REMOTE_PORT="${1#*=}"; shift ;;
        --local-socks-port)
            LOCAL_SOCKS_PORT="${2:-0}"; shift 2 ;;
        --local-socks-port=*) LOCAL_SOCKS_PORT="${1#*=}"; shift ;;
        --key-path)
            KEY_PATH="${2:-}"; shift 2 ;;
        --key-path=*) KEY_PATH="${1#*=}"; shift ;;
        --ssh-port)
            SSH_PORT="${2:-0}"; shift 2 ;;
        --ssh-port=*) SSH_PORT="${1#*=}"; shift ;;
        --max-retries)
            MAX_RETRIES="${2:-0}"; shift 2 ;;
        --max-retries=*) MAX_RETRIES="${1#*=}"; shift ;;
        --retry-delay)
            RETRY_DELAY_SECONDS="${2:-0}"; shift 2 ;;
        --retry-delay=*) RETRY_DELAY_SECONDS="${1#*=}"; shift ;;
        --iroh-endpoint-id)
            IROH_ENDPOINT_ID="${2:-}"; shift 2 ;;
        --iroh-endpoint-id=*) IROH_ENDPOINT_ID="${1#*=}"; shift ;;
        --iroh-exe-path)
            IROH_EXE_PATH="${2:-}"; shift 2 ;;
        --iroh-exe-path=*) IROH_EXE_PATH="${1#*=}"; shift ;;
        --stop|--parar) ACTION="stop"; shift ;;
        --status) ACTION="status"; shift ;;
        --quiet|-q) QUIET=1; shift ;;
        -h|--help)
            printf 'uso: tunnel.sh [--config arquivo] [--stop] [--status] [--quiet]\n'
            exit 0
            ;;
        *)
            printf 'erro: opção inválida: %s\n' "$1" >&2
            exit 2
            ;;
    esac
done

# ---------------------------------------------------------------------------
# Arquivos e utilitários de log/PID
# ---------------------------------------------------------------------------
LOG_DIR="$INSTALL_DIR"
LOG_FILE="$LOG_DIR/tunnel.log"
SSH_ERR_LOG="$LOG_DIR/ssh.log"
SOCKS_LOG="$LOG_DIR/socks.log"
PID_FILE="$LOG_DIR/tunnel.pid"
SSH_PID_FILE="$LOG_DIR/ssh.pid"
SOCKS_PID_FILE="$LOG_DIR/socks.pid"
SOCKS_SCRIPT="$INSTALL_DIR/socks5.py"
if [[ ! -f "$SOCKS_SCRIPT" && -f "$SCRIPT_DIR/socks5.py" ]]; then
    SOCKS_SCRIPT="$SCRIPT_DIR/socks5.py"
fi

log() {
    local level="$1" msg="$2" line
    mkdir -p "$LOG_DIR" 2>/dev/null || true
    line="[$(date '+%Y-%m-%d %H:%M:%S')] [$level] $msg"
    printf '%s\n' "$line" >> "$LOG_FILE" 2>/dev/null || true
    if (( QUIET == 0 )); then
        printf '%s\n' "$line"
    fi
}

rotate_logs() {
    local file size old
    for file in "$LOG_FILE" "$SSH_ERR_LOG" "$SOCKS_LOG"; do
        [[ -f "$file" ]] || continue
        size="$(wc -c < "$file" 2>/dev/null | tr -d '[:space:]')"
        if [[ "$size" =~ ^[0-9]+$ ]] && (( size > 1048576 )); then
            old="${file}.old"
            rm -f "$old" 2>/dev/null || true
            mv -f "$file" "$old" 2>/dev/null || true
        fi
    done
}

is_uint() {
    [[ "${1:-}" =~ ^[0-9]+$ ]]
}

read_pid() {
    local file="$1" raw
    [[ -f "$file" ]] || return 1
    raw="$(head -n 1 "$file" 2>/dev/null | tr -d '[:space:]')"
    [[ "$raw" =~ ^[0-9]+$ ]] || return 1
    printf '%s' "$raw"
}

pid_alive() {
    local pid="$1"
    [[ "$pid" =~ ^[0-9]+$ ]] && kill -0 "$pid" 2>/dev/null
}

proc_cmdline() {
    tr '\0' ' ' < "/proc/${1}/cmdline" 2>/dev/null || true
}

get_alive_pid() {
    local file="$1" pid cmd pat
    shift
    pid="$(read_pid "$file")" || return 1
    pid_alive "$pid" || return 1
    cmd="$(proc_cmdline "$pid")"
    for pat in "$@"; do
        if [[ "$cmd" == *"$pat"* ]]; then
            printf '%s' "$pid"
            return 0
        fi
    done
    return 1
}

stop_one() {
    local file="$1" label="$2" pid
    shift 2
    if pid="$(get_alive_pid "$file" "$@")"; then
        kill -TERM "$pid" 2>/dev/null || true
        for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
            pid_alive "$pid" || break
            sleep 0.1
        done
        if pid_alive "$pid"; then
            kill -KILL "$pid" 2>/dev/null || true
        fi
        log "INFO" "$label (PID $pid) finalizado."
    fi
    rm -f "$file" 2>/dev/null || true
}

stop_tunnel() {
    # Encerra primeiro os filhos (ssh e SOCKS5), depois o loop do túnel.
    stop_one "$SSH_PID_FILE" "Processo ssh" "ssh"
    stop_one "$SOCKS_PID_FILE" "SOCKS5 local" "socks5.py"
    stop_one "$PID_FILE" "Loop do túnel" "tunnel.sh"
}

# ---------------------------------------------------------------------------
# Modos --stop / --status
# ---------------------------------------------------------------------------
if [[ "$ACTION" == "stop" ]]; then
    stop_tunnel
    exit 0
fi

if [[ "$ACTION" == "status" ]]; then
    loop_pid="$(get_alive_pid "$PID_FILE" "tunnel.sh" || true)"
    ssh_pid="$(get_alive_pid "$SSH_PID_FILE" "ssh" || true)"
    socks_pid="$(get_alive_pid "$SOCKS_PID_FILE" "socks5.py" || true)"
    if [[ -n "$loop_pid" && -n "$ssh_pid" && -n "$socks_pid" ]]; then
        log "INFO" "Túnel ATIVO (loop PID $loop_pid, ssh PID $ssh_pid, SOCKS5 PID $socks_pid) -> $SERVER_USER@$SERVER_HOST porta remota $REMOTE_PORT"
        exit 0
    elif [[ -n "$loop_pid" ]]; then
        log "WARN" "Loop ativo (PID $loop_pid), ssh desconectado; reconectando..."
        exit 0
    else
        log "WARN" "Túnel parado."
        exit 1
    fi
fi

# ---------------------------------------------------------------------------
# Validacoes
# ---------------------------------------------------------------------------
if [[ -z "$SERVER_HOST" ]]; then
    log "ERROR" "Informe ServerHost no config.env ou na linha de comando."
    exit 1
fi
if [[ -z "$SERVER_USER" ]]; then
    log "ERROR" "Informe ServerUser no config.env ou na linha de comando."
    exit 1
fi
if ! is_uint "$REMOTE_PORT" || (( REMOTE_PORT < 1024 || REMOTE_PORT > 65535 )); then
    log "ERROR" "Informe RemotePort entre 1024 e 65535 (porta exclusiva desta máquina no servidor)."
    exit 1
fi
if ! is_uint "$LOCAL_SOCKS_PORT" || (( LOCAL_SOCKS_PORT < 1024 || LOCAL_SOCKS_PORT > 65535 )); then
    log "ERROR" "LocalSocksPort deve estar entre 1024 e 65535: $LOCAL_SOCKS_PORT"
    exit 1
fi
if ! is_uint "$SSH_PORT" || (( SSH_PORT <= 0 || SSH_PORT > 65535 )); then
    log "ERROR" "SshPort inválida: $SSH_PORT"
    exit 1
fi
if ! is_uint "$MAX_RETRIES"; then MAX_RETRIES=0; fi
if ! is_uint "$RETRY_DELAY_SECONDS" || (( RETRY_DELAY_SECONDS <= 0 )); then RETRY_DELAY_SECONDS=10; fi
if [[ -z "$KEY_PATH" || ! -f "$KEY_PATH" ]]; then
    log "ERROR" "Chave privada não encontrada em: ${KEY_PATH:-<vazio>}"
    exit 1
fi

SSH_EXE="$(command -v ssh 2>/dev/null || true)"
if [[ -z "$SSH_EXE" ]]; then
    log "ERROR" "ssh não encontrado. Instale o OpenSSH Client e rode o setup.sh novamente."
    exit 1
fi
PYTHON_EXE="$(command -v python3 2>/dev/null || true)"
if [[ -z "$PYTHON_EXE" ]]; then
    log "ERROR" "python3 não encontrado. Instale o Python 3 e rode o setup.sh novamente."
    exit 1
fi
if [[ ! -f "$SOCKS_SCRIPT" ]]; then
    log "ERROR" "socks5.py não encontrado em $SOCKS_SCRIPT. Rode o setup.sh novamente."
    exit 1
fi

# Transporte P2P via Iroh (quando configurado pelo convite): o ssh local usa
# "iroh-ssh proxy <EndpointId>" como ProxyCommand, então não é necessário IP
# público nem porta SSH acessível no servidor.
IROH_PROXY_COMMAND=""
if [[ -n "$IROH_ENDPOINT_ID" ]]; then
    IROH_ENDPOINT_ID="$(printf '%s' "$IROH_ENDPOINT_ID" | tr '[:upper:]' '[:lower:]' | tr -d '[:space:]')"
    if ! [[ "$IROH_ENDPOINT_ID" =~ ^[0-9a-f]{64}$ ]]; then
        log "ERROR" "IrohEndpointId inválido no config.env."
        exit 1
    fi
    if [[ -z "$IROH_EXE_PATH" ]]; then
        if [[ -x "$INSTALL_DIR/iroh-ssh" ]]; then
            IROH_EXE_PATH="$INSTALL_DIR/iroh-ssh"
        else
            IROH_EXE_PATH="$(command -v iroh-ssh 2>/dev/null || true)"
        fi
    fi
    if [[ -z "$IROH_EXE_PATH" || ! -x "$IROH_EXE_PATH" ]]; then
        log "ERROR" "iroh-ssh não encontrado em ${IROH_EXE_PATH:-$INSTALL_DIR/iroh-ssh}. Rode o setup novamente com o convite."
        exit 1
    fi
    IROH_PROXY_COMMAND="\"$IROH_EXE_PATH\" proxy $IROH_ENDPOINT_ID"
fi

chmod 600 "$KEY_PATH" 2>/dev/null || true
mkdir -p "$LOG_DIR" 2>/dev/null || true
rotate_logs

# Encerra instância anterior (se houver) antes de assumir os PID files.
stop_tunnel

# ---------------------------------------------------------------------------
# Loop principal
# ---------------------------------------------------------------------------
SSH_CHILD_PID=""
SOCKS_CHILD_PID=""
SLEEP_CHILD_PID=""

cleanup() {
    local rc=$?
    trap - EXIT INT TERM
    set +e
    if [[ -n "$SLEEP_CHILD_PID" ]]; then
        kill -TERM "$SLEEP_CHILD_PID" 2>/dev/null
    fi
    if [[ -n "$SSH_CHILD_PID" ]]; then
        kill -TERM "$SSH_CHILD_PID" 2>/dev/null
        wait "$SSH_CHILD_PID" 2>/dev/null
    fi
    if [[ -n "$SOCKS_CHILD_PID" ]]; then
        kill -TERM "$SOCKS_CHILD_PID" 2>/dev/null
        wait "$SOCKS_CHILD_PID" 2>/dev/null
    fi
    rm -f "$SSH_PID_FILE" "$SOCKS_PID_FILE" 2>/dev/null
    local cur=""
    cur="$(read_pid "$PID_FILE" 2>/dev/null || true)"
    if [[ "$cur" == "$$" ]]; then
        rm -f "$PID_FILE" 2>/dev/null
    fi
    exit "$rc"
}
trap cleanup EXIT
# Saída limpa em TERM (systemd stop / tunnel.sh --stop) para não reiniciar.
trap 'exit 0' TERM
trap 'exit 130' INT

wait_local_ready() {
    local port="$1" pid="$2" tries="${3:-60}" n
    for ((n = 0; n < tries; n++)); do
        if [[ -n "$pid" ]] && ! pid_alive "$pid"; then
            return 1
        fi
        if (exec 3<>"/dev/tcp/127.0.0.1/$port") 2>/dev/null; then
            return 0
        fi
        sleep 0.25
    done
    return 1
}

# Sobe o SOCKS5 local desta máquina; o ssh apenas encaminha a porta remota até ele.
"$PYTHON_EXE" "$SOCKS_SCRIPT" --bind 127.0.0.1 --port "$LOCAL_SOCKS_PORT" >> "$SOCKS_LOG" 2>&1 &
SOCKS_CHILD_PID=$!
printf '%s\n' "$SOCKS_CHILD_PID" > "$SOCKS_PID_FILE"
if ! wait_local_ready "$LOCAL_SOCKS_PORT" "$SOCKS_CHILD_PID" 60; then
    log "ERROR" "Falha ao iniciar o proxy SOCKS5 local em 127.0.0.1:$LOCAL_SOCKS_PORT. Verifique se a porta já está em uso (veja $SOCKS_LOG)."
    exit 1
fi
log "INFO" "Proxy SOCKS5 local ativo em 127.0.0.1:$LOCAL_SOCKS_PORT (egresso por esta máquina)."

printf '%s\n' "$$" > "$PID_FILE"

SSH_ARGS=(
    -N
    -R "${REMOTE_PORT}:127.0.0.1:${LOCAL_SOCKS_PORT}"
    -o StrictHostKeyChecking=accept-new
    -o BatchMode=yes
    -o ServerAliveInterval=30
    -o ServerAliveCountMax=3
    -o ExitOnForwardFailure=yes
    -o ConnectTimeout=15
)
if [[ -n "$IROH_PROXY_COMMAND" ]]; then
    SSH_ARGS+=(-o "ProxyCommand=$IROH_PROXY_COMMAND")
fi
SSH_ARGS+=(
    -p "$SSH_PORT"
    -i "$KEY_PATH"
    -E "$SSH_ERR_LOG"
    "${SERVER_USER}@${SERVER_HOST}"
)

if [[ -n "$IROH_PROXY_COMMAND" ]]; then
    log "INFO" "Transporte P2P via Iroh ativo (Endpoint ${IROH_ENDPOINT_ID:0:12}...)."
fi

attempt=0
rc=0
while true; do
    attempt=$((attempt + 1))
    if (( MAX_RETRIES > 0 && attempt > MAX_RETRIES )); then
        log "ERROR" "Número máximo de tentativas ($MAX_RETRIES) atingido. Encerrando."
        rc=1
        break
    fi

    log "INFO" "Conectando: $SERVER_USER@$SERVER_HOST (SSH:$SSH_PORT) | porta remota $REMOTE_PORT -> SOCKS local 127.0.0.1:$LOCAL_SOCKS_PORT (tentativa $attempt)"
    "$SSH_EXE" "${SSH_ARGS[@]}" < /dev/null &
    SSH_CHILD_PID=$!
    printf '%s\n' "$SSH_CHILD_PID" > "$SSH_PID_FILE"
    wait "$SSH_CHILD_PID"
    rc=$?
    SSH_CHILD_PID=""
    rm -f "$SSH_PID_FILE" 2>/dev/null || true

    log "WARN" "Conexão encerrada (código de saída: $rc)."
    if (( MAX_RETRIES > 0 && attempt >= MAX_RETRIES )); then
        log "ERROR" "Número máximo de tentativas ($MAX_RETRIES) atingido. Encerrando."
        rc=1
        break
    fi
    log "INFO" "Aguardando $RETRY_DELAY_SECONDS segundos antes de reconectar..."
    sleep "$RETRY_DELAY_SECONDS" &
    SLEEP_CHILD_PID=$!
    wait "$SLEEP_CHILD_PID" 2>/dev/null || true
    SLEEP_CHILD_PID=""
done
exit "$rc"
