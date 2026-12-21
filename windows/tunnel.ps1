<#
.SYNOPSIS
    Daemon do tunel reverso SSH + SOCKS5 (remote-proxy-tool).

.DESCRIPTION
    Le a configuracao de %USERPROFILE%\.tunnel-tool\config.json (ou -ConfigPath)
    e mantem:
      1. Um proxy SOCKS5 local em 127.0.0.1:<LocalSocksPort> que conecta
         aos destinos usando a internet DESTA maquina (o -D do OpenSSH nao
         serve: ele faria o egresso sair pelo servidor SSH).
      2. Um processo ssh.exe com -R <RemotePort>:127.0.0.1:<LocalSocksPort>
         encaminhando a porta remota no servidor Linux ate esse SOCKS5 local.

    Reconecta automaticamente se a conexao cair ou se a chave ainda nao
    estiver autorizada no servidor.

    Modos:
      tunnel.ps1                 Inicia/reinicia o tunel (encerra instancia anterior)
      tunnel.ps1 -Stop           Encerra o tunel em execucao
      tunnel.ps1 -Status         Mostra se o tunel esta ativo
#>

[CmdletBinding()]
param(
    # Valores opcionais; se omitidos, vem do config.json
    [string]$ServerHost,
    [string]$ServerUser,
    [int]$RemotePort = 0,
    [int]$LocalSocksPort = 0,
    [string]$KeyPath,
    [int]$SshPort = 0,
    [int]$MaxRetries = -1,
    [int]$RetryDelaySeconds = 0,
    [string]$IrohEndpointId,
    [string]$IrohExePath,
    [string]$ConfigPath,

    # Encerra o tunel em execucao
    [switch]$Stop,

    # Mostra o status e sai
    [switch]$Status,

    # Nao escreve no console (usado pelo autostart)
    [switch]$Quiet
)

$ErrorActionPreference = 'Stop'
$script:IsWin = ($env:OS -eq 'Windows_NT')
$script:QuietMode = [bool]$Quiet

function Get-HomeDir {
    if ($env:USERPROFILE) { return $env:USERPROFILE }
    if ($env:HOME) { return $env:HOME }
    return [Environment]::GetFolderPath('UserProfile')
}

if ($env:TUNNEL_TOOL_DIR) {
    $script:InstallDir = $env:TUNNEL_TOOL_DIR
} else {
    $script:InstallDir = Join-Path (Get-HomeDir) '.tunnel-tool'
}
if (-not $ConfigPath) {
    $script:ConfigPath = Join-Path $script:InstallDir 'config.json'
} else {
    $script:ConfigPath = $ConfigPath
}

$script:LogDir = $script:InstallDir
$script:LogFile = Join-Path $script:InstallDir 'tunnel.log'
$script:PidFile = Join-Path $script:InstallDir 'tunnel.pid'
$script:SshPidFile = Join-Path $script:InstallDir 'ssh.pid'
$script:SshErrLog = Join-Path $script:InstallDir 'ssh.log'

function Write-Log {
    param(
        [string]$Message,
        [string]$Level = 'INFO'
    )
    if (-not (Test-Path -LiteralPath $script:LogDir)) {
        New-Item -ItemType Directory -Path $script:LogDir -Force | Out-Null
    }
    $line = '[{0}] [{1}] {2}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Level, $Message
    try { Add-Content -LiteralPath $script:LogFile -Value $line -ErrorAction SilentlyContinue } catch {}
    if (-not $script:QuietMode) { Write-Host $line }
}

function Rotate-Logs {
    foreach ($file in @($script:LogFile, $script:SshErrLog)) {
        if (Test-Path -LiteralPath $file) {
            $item = Get-Item -LiteralPath $file -ErrorAction SilentlyContinue
            if ($item -and $item.Length -gt 1MB) {
                $old = "$file.old"
                Remove-Item -LiteralPath $old -Force -ErrorAction SilentlyContinue
                Move-Item -LiteralPath $file -Destination $old -Force -ErrorAction SilentlyContinue
            }
        }
    }
}

function Get-AliveProcess {
    param(
        [string]$Path,
        [string[]]$Names
    )
    if (-not (Test-Path -LiteralPath $Path)) { return $null }
    $raw = Get-Content -LiteralPath $Path -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($null -eq $raw) { return $null }
    $raw = ([string]$raw).Trim()
    if ($raw -notmatch '^\d+$') { return $null }
    $p = Get-Process -Id ([int]$raw) -ErrorAction SilentlyContinue
    if ($null -eq $p) { return $null }
    if ($Names -and ($Names -notcontains $p.ProcessName)) { return $null }
    return $p
}

function Stop-FromPidFile {
    param(
        [string]$Path,
        [string[]]$Names,
        [string]$Label
    )
    $p = Get-AliveProcess -Path $Path -Names $Names
    if ($p) {
        try {
            Stop-Process -Id $p.Id -Force -ErrorAction Stop
            Write-Log "$Label (PID $($p.Id)) finalizado."
        } catch {
            Write-Log "Nao foi possivel finalizar $($Label) (PID $($p.Id)): $_" 'WARN'
        }
    }
    Remove-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue
}

function Stop-Tunnel {
    # Encerra primeiro o ssh filho, depois o loop do tunel.
    Stop-FromPidFile -Path $script:SshPidFile -Names @('ssh') -Label 'Processo ssh'
    Stop-FromPidFile -Path $script:PidFile -Names @('powershell', 'pwsh') -Label 'Loop do tunel'
}

function ConvertTo-WinArg {
    param([string]$Arg)
    if ($Arg -eq '') { return '""' }
    if ($Arg -notmatch '[\s"]') { return $Arg }
    $escaped = $Arg -replace '(\\*)"', '$1$1\"'
    $escaped = $escaped -replace '(\\+)$', '$1$1'
    return '"' + $escaped + '"'
}

# ---------------------------------------------------------------------------
# Proxy SOCKS5 local (egresso REAL pela maquina Windows)
#
# Importante: o "-D" do OpenSSH faz o SOCKS ser resolvido/egressado no
# SERVIDOR SSH, nao na maquina local. Por isso o tunel.ps1 sobe este SOCKS5
# local em 127.0.0.1:<LocalSocksPort> e o ssh apenas encaminha (-R) para ele.
# Assim o trafego que chega em servidor:RemotePort sai pela internet DESTA
# maquina Windows.
# ---------------------------------------------------------------------------
$script:Socks5Source = @'
using System;
using System.IO;
using System.Net;
using System.Net.Sockets;
using System.Text;
using System.Threading;

namespace RemoteProxyTool
{
    public class Socks5Server
    {
        private TcpListener _listener;
        private Thread _acceptThread;
        private volatile bool _running;
        private int _port;

        public int Port { get { return _port; } }
        public bool IsRunning { get { return _running; } }

        public void Start(int port)
        {
            if (_running) return;
            _port = port;
            _listener = new TcpListener(IPAddress.Loopback, port);
            _listener.Start();
            _running = true;
            _acceptThread = new Thread(AcceptLoop);
            _acceptThread.IsBackground = true;
            _acceptThread.Start();
        }

        public void Stop()
        {
            _running = false;
            try { if (_listener != null) _listener.Stop(); } catch { }
            _listener = null;
        }

        private void AcceptLoop()
        {
            while (_running)
            {
                TcpClient client = null;
                try
                {
                    client = _listener.AcceptTcpClient();
                }
                catch (Exception)
                {
                    if (!_running) break;
                    continue;
                }
                TcpClient captured = client;
                Thread t = new Thread(delegate() { HandleClient(captured); });
                t.IsBackground = true;
                t.Start();
            }
        }

        private void HandleClient(TcpClient client)
        {
            TcpClient target = null;
            try
            {
                client.NoDelay = true;
                NetworkStream cs = client.GetStream();
                cs.ReadTimeout = 20000;

                // Saudacao: VER, NMETHODS, METHODS
                int ver = cs.ReadByte();
                if (ver != 5) return;
                int nmethods = cs.ReadByte();
                if (nmethods <= 0) return;
                byte[] methods = ReadExact(cs, nmethods);
                bool noAuth = false;
                for (int i = 0; i < methods.Length; i++)
                {
                    if (methods[i] == 0) { noAuth = true; break; }
                }
                if (!noAuth)
                {
                    cs.Write(new byte[] { 5, 0xFF }, 0, 2);
                    cs.Flush();
                    return;
                }
                cs.Write(new byte[] { 5, 0 }, 0, 2);
                cs.Flush();

                // Requisicao: VER, CMD, RSV, ATYP, DST.ADDR, DST.PORT
                byte[] hdr = ReadExact(cs, 4);
                if (hdr[0] != 5) return;
                byte cmd = hdr[1];
                byte atyp = hdr[3];
                if (cmd != 1)
                {
                    SendReply(cs, 7);
                    return;
                }

                string host;
                if (atyp == 1)
                {
                    byte[] addr = ReadExact(cs, 4);
                    host = new IPAddress(addr).ToString();
                }
                else if (atyp == 3)
                {
                    int len = cs.ReadByte();
                    if (len <= 0) { SendReply(cs, 1); return; }
                    byte[] d = ReadExact(cs, len);
                    host = Encoding.ASCII.GetString(d);
                }
                else if (atyp == 4)
                {
                    byte[] addr = ReadExact(cs, 16);
                    host = new IPAddress(addr).ToString();
                }
                else
                {
                    SendReply(cs, 8);
                    return;
                }
                byte[] portBytes = ReadExact(cs, 2);
                int port = (portBytes[0] << 8) | portBytes[1];
                cs.ReadTimeout = Timeout.Infinite;

                int errCode;
                target = ConnectTarget(host, port, 15000, out errCode);
                if (target == null)
                {
                    SendReply(cs, (byte)errCode);
                    return;
                }
                SendReply(cs, 0);
                Relay(client, target);
            }
            catch (Exception)
            {
                // Conexao encerrada/erro: apenas fecha
            }
            finally
            {
                try { if (target != null) target.Close(); } catch { }
                try { client.Close(); } catch { }
            }
        }

        private static byte[] ReadExact(NetworkStream s, int count)
        {
            byte[] buf = new byte[count];
            int off = 0;
            while (off < count)
            {
                int r = s.Read(buf, off, count - off);
                if (r <= 0) throw new IOException("EOF");
                off += r;
            }
            return buf;
        }

        private static void SendReply(NetworkStream s, byte rep)
        {
            // VER=5, REP, RSV=0, ATYP=IPv4, BND.ADDR=0.0.0.0, BND.PORT=0
            byte[] r = new byte[] { 5, rep, 0, 1, 0, 0, 0, 0, 0, 0 };
            try { s.Write(r, 0, r.Length); s.Flush(); } catch { }
        }

        private static int MapSocketError(SocketError e)
        {
            switch (e)
            {
                case SocketError.ConnectionRefused: return 5;
                case SocketError.NetworkUnreachable: return 3;
                case SocketError.HostUnreachable:
                case SocketError.HostNotFound:
                case SocketError.TimedOut: return 4;
                default: return 1;
            }
        }

        private static TcpClient ConnectTarget(string host, int port, int timeoutMs, out int errCode)
        {
            errCode = 4;
            IPAddress[] addrs = null;
            IPAddress parsed;
            if (IPAddress.TryParse(host, out parsed))
            {
                addrs = new IPAddress[] { parsed };
            }
            else
            {
                try { addrs = Dns.GetHostAddresses(host); }
                catch { errCode = 4; return null; }
            }
            if (addrs == null || addrs.Length == 0) { errCode = 4; return null; }

            foreach (IPAddress addr in addrs)
            {
                if (addr.AddressFamily != AddressFamily.InterNetwork && addr.AddressFamily != AddressFamily.InterNetworkV6)
                    continue;
                TcpClient candidate = new TcpClient(addr.AddressFamily);
                try
                {
                    candidate.NoDelay = true;
                    IAsyncResult ar = candidate.BeginConnect(addr, port, null, null);
                    if (!ar.AsyncWaitHandle.WaitOne(timeoutMs, false))
                    {
                        try { candidate.Close(); } catch { }
                        errCode = 4;
                        continue;
                    }
                    candidate.EndConnect(ar);
                    errCode = 0;
                    return candidate;
                }
                catch (SocketException se)
                {
                    try { candidate.Close(); } catch { }
                    errCode = MapSocketError(se.SocketErrorCode);
                }
                catch (Exception)
                {
                    try { candidate.Close(); } catch { }
                    errCode = 1;
                }
            }
            return null;
        }

        private static void Relay(TcpClient client, TcpClient target)
        {
            NetworkStream cs = client.GetStream();
            NetworkStream ts = target.GetStream();
            Thread t1 = new Thread(delegate() { Pump(cs, ts, target.Client); });
            Thread t2 = new Thread(delegate() { Pump(ts, cs, client.Client); });
            t1.IsBackground = true;
            t2.IsBackground = true;
            t1.Start();
            t2.Start();
            t1.Join();
            t2.Join();
        }

        private static void Pump(Stream src, Stream dst, Socket dstSocket)
        {
            byte[] buf = new byte[16384];
            try
            {
                while (true)
                {
                    int n = src.Read(buf, 0, buf.Length);
                    if (n <= 0) break;
                    dst.Write(buf, 0, n);
                    dst.Flush();
                }
            }
            catch (Exception) { }
            try { dstSocket.Shutdown(SocketShutdown.Send); } catch { }
        }
    }
}
'@

function Start-Socks5Server {
    param([int]$Port)
    if (-not ('RemoteProxyTool.Socks5Server' -as [type])) {
        Add-Type -TypeDefinition $script:Socks5Source -Language CSharp -ErrorAction Stop
    }
    $srv = New-Object RemoteProxyTool.Socks5Server
    try {
        $srv.Start($Port)
    } catch {
        throw "Nao foi possivel abrir o proxy SOCKS5 local em 127.0.0.1:${Port}: $_. Verifique se a porta ja esta em uso."
    }
    return $srv
}

function Start-SshProcess {
    param(
        [string]$Exe,
        [string[]]$Arguments
    )
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $Exe
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    if ($PSVersionTable.PSVersion.Major -ge 7) {
        foreach ($a in $Arguments) { $psi.ArgumentList.Add($a) }
    } else {
        $psi.Arguments = (($Arguments | ForEach-Object { ConvertTo-WinArg $_ }) -join ' ')
    }
    return [System.Diagnostics.Process]::Start($psi)
}

# ---------------------------------------------------------------------------
# Carrega configuracao
# ---------------------------------------------------------------------------
if (Test-Path -LiteralPath $script:ConfigPath) {
    try {
        $cfg = Get-Content -LiteralPath $script:ConfigPath -Raw -ErrorAction Stop | ConvertFrom-Json
        if (-not $ServerHost -and $cfg.ServerHost) { $ServerHost = [string]$cfg.ServerHost }
        if (-not $ServerUser -and $cfg.ServerUser) { $ServerUser = [string]$cfg.ServerUser }
        if ($RemotePort -le 0 -and $cfg.RemotePort) { $RemotePort = [int]$cfg.RemotePort }
        if ($LocalSocksPort -le 0 -and $cfg.LocalSocksPort) { $LocalSocksPort = [int]$cfg.LocalSocksPort }
        if (-not $KeyPath -and $cfg.KeyPath) { $KeyPath = [string]$cfg.KeyPath }
        if ($SshPort -le 0 -and $cfg.SshPort) { $SshPort = [int]$cfg.SshPort }
        if ($MaxRetries -lt 0 -and $null -ne $cfg.MaxRetries) { $MaxRetries = [int]$cfg.MaxRetries }
        if ($RetryDelaySeconds -le 0 -and $cfg.RetryDelaySeconds) { $RetryDelaySeconds = [int]$cfg.RetryDelaySeconds }
        if (-not $IrohEndpointId -and $cfg.IrohEndpointId) { $IrohEndpointId = [string]$cfg.IrohEndpointId }
        if (-not $IrohExePath -and $cfg.IrohExePath) { $IrohExePath = [string]$cfg.IrohExePath }
    } catch {
        Write-Log "Falha ao ler configuracao ($($script:ConfigPath)): $_" 'WARN'
    }
}

if ($LocalSocksPort -le 0) { $LocalSocksPort = 1080 }
if ($SshPort -le 0) { $SshPort = 22 }
if ($MaxRetries -lt 0) { $MaxRetries = 0 }
if ($RetryDelaySeconds -le 0) { $RetryDelaySeconds = 10 }
if (-not $KeyPath) {
    $KeyPath = Join-Path (Join-Path (Get-HomeDir) '.ssh') 'tunnel_key'
}

# ---------------------------------------------------------------------------
# Modos -Stop / -Status
# ---------------------------------------------------------------------------
if ($Stop) {
    Stop-Tunnel
    return
}

if ($Status) {
    $loopP = Get-AliveProcess -Path $script:PidFile -Names @('powershell', 'pwsh')
    $sshP = Get-AliveProcess -Path $script:SshPidFile -Names @('ssh')
    if ($loopP -and $sshP) {
        Write-Log "Tunel ATIVO (loop PID $($loopP.Id), ssh PID $($sshP.Id)) -> $ServerUser@$ServerHost porta remota $RemotePort"
        exit 0
    } elseif ($loopP) {
        Write-Log "Loop ativo (PID $($loopP.Id)), ssh desconectado; reconectando..." 'WARN'
        exit 0
    } else {
        Write-Log 'Tunel parado.' 'WARN'
        exit 1
    }
}

# ---------------------------------------------------------------------------
# Validacoes
# ---------------------------------------------------------------------------
if (-not $ServerHost) { throw 'Informe -ServerHost no config.json ou na linha de comando.' }
if (-not $ServerUser) { throw 'Informe -ServerUser no config.json ou na linha de comando.' }
if ($RemotePort -le 0) { throw 'Informe -RemotePort (porta exclusiva desta maquina no servidor).' }
if (-not (Test-Path -LiteralPath $KeyPath)) { throw "Chave privada nao encontrada em: $KeyPath" }

# Transporte P2P via Iroh (quando configurado pelo convite): o ssh local usa
# "iroh-ssh proxy <EndpointId>" como ProxyCommand, entao nao e necessario IP
# publico nem porta SSH acessivel no servidor.
$irohProxyCommand = ''
if ($IrohEndpointId) {
    $IrohEndpointId = $IrohEndpointId.Trim().ToLowerInvariant()
    if ($IrohEndpointId -notmatch '^[0-9a-f]{64}$') {
        throw 'IrohEndpointId invalido no config.json.'
    }
    if (-not $IrohExePath) {
        $irohName = if ($script:IsWin) { 'iroh-ssh.exe' } else { 'iroh-ssh' }
        $IrohExePath = Join-Path $script:InstallDir $irohName
    }
    if (-not (Test-Path -LiteralPath $IrohExePath)) {
        $irohCmdName = if ($script:IsWin) { 'iroh-ssh.exe' } else { 'iroh-ssh' }
        $irohCmd = Get-Command $irohCmdName -ErrorAction SilentlyContinue | Where-Object { $_.CommandType -eq 'Application' } | Select-Object -First 1
        if ($irohCmd) {
            $IrohExePath = $irohCmd.Path
        } else {
            throw "iroh-ssh nao encontrado em $IrohExePath. Rode o setup novamente com o convite."
        }
    }
    $irohProxyCommand = '"' + $IrohExePath + '" proxy ' + $IrohEndpointId
}

$sshName = if ($script:IsWin) { 'ssh.exe' } else { 'ssh' }
$sshCmd = Get-Command $sshName -ErrorAction SilentlyContinue | Where-Object { $_.CommandType -eq 'Application' } | Select-Object -First 1
if (-not $sshCmd) {
    throw "ssh nao encontrado. No Windows instale o OpenSSH Client (Configuracoes > Aplicativos > Recursos Opcionais) ou rode o setup.ps1 novamente."
}
$sshExe = $sshCmd.Path

# Restringe permissao da chave (equivalente ao chmod 600)
if ($script:IsWin) {
    try {
        & icacls $KeyPath /inheritance:r | Out-Null
        & icacls $KeyPath /grant:r "$($env:USERNAME):(R)" | Out-Null
    } catch {
        Write-Log "Nao foi possivel ajustar ACL da chave automaticamente: $_" 'WARN'
    }
} elseif (Get-Command chmod -ErrorAction SilentlyContinue) {
    try { & chmod 600 $KeyPath } catch {}
}

# ---------------------------------------------------------------------------
# Loop principal
# ---------------------------------------------------------------------------
if (-not (Test-Path -LiteralPath $script:LogDir)) {
    New-Item -ItemType Directory -Path $script:LogDir -Force | Out-Null
}
Rotate-Logs

# Encerra instancia anterior (se houver) antes de assumir o PID file
Stop-Tunnel

# Sobe o SOCKS5 local desta maquina; o ssh apenas encaminha a porta remota ate ele.
$socksServer = $null
try {
    $socksServer = Start-Socks5Server -Port $LocalSocksPort
    Write-Log "Proxy SOCKS5 local ativo em 127.0.0.1:$LocalSocksPort (egresso por esta maquina)."
} catch {
    Write-Log "Falha ao iniciar SOCKS5 local: $_" 'ERROR'
    throw
}

Set-Content -LiteralPath $script:PidFile -Value $PID -Encoding Ascii

$sshArgs = @(
    '-N',
    '-R', "${RemotePort}:127.0.0.1:${LocalSocksPort}",
    '-o', 'StrictHostKeyChecking=accept-new',
    '-o', 'BatchMode=yes',
    '-o', 'ServerAliveInterval=30',
    '-o', 'ServerAliveCountMax=3',
    '-o', 'ExitOnForwardFailure=yes',
    '-o', 'ConnectTimeout=15'
)
if ($irohProxyCommand) {
    $sshArgs += @('-o', "ProxyCommand=$irohProxyCommand")
}
$sshArgs += @(
    '-p', "$SshPort",
    '-i', $KeyPath,
    '-E', $script:SshErrLog,
    "$ServerUser@$ServerHost"
)

if ($irohProxyCommand) {
    Write-Log "Transporte P2P via Iroh ativo (Endpoint $($IrohEndpointId.Substring(0,12))...)."
}

$attempt = 0
$proc = $null
try {
    while ($true) {
        $attempt++
        if ($MaxRetries -gt 0 -and $attempt -gt $MaxRetries) {
            Write-Log "Numero maximo de tentativas ($MaxRetries) atingido. Encerrando." 'ERROR'
            break
        }

        Write-Log "Conectando: $ServerUser@$ServerHost (SSH:$SshPort) | porta remota $RemotePort -> SOCKS local 127.0.0.1:$LocalSocksPort (tentativa $attempt)"
        $proc = Start-SshProcess -Exe $sshExe -Arguments $sshArgs
        Set-Content -LiteralPath $script:SshPidFile -Value $proc.Id -Encoding Ascii
        $proc.WaitForExit()
        $exitCode = $proc.ExitCode
        Remove-Item -LiteralPath $script:SshPidFile -Force -ErrorAction SilentlyContinue

        Write-Log "Conexao encerrada (codigo de saida: $exitCode)." 'WARN'
        if ($MaxRetries -gt 0 -and $attempt -ge $MaxRetries) {
            Write-Log "Numero maximo de tentativas ($MaxRetries) atingido. Encerrando." 'ERROR'
            break
        }
        Write-Log "Aguardando $RetryDelaySeconds segundos antes de reconectar..."
        Start-Sleep -Seconds $RetryDelaySeconds
    }
} finally {
    if ($proc -and -not $proc.HasExited) {
        try { $proc.Kill() } catch {}
    }
    if ($socksServer) {
        try { $socksServer.Stop() } catch {}
    }
    Remove-Item -LiteralPath $script:SshPidFile -Force -ErrorAction SilentlyContinue
    $current = Get-AliveProcess -Path $script:PidFile -Names @('powershell', 'pwsh', 'pwsh-preview')
    if ($current -and $current.Id -eq $PID) {
        Remove-Item -LiteralPath $script:PidFile -Force -ErrorAction SilentlyContinue
    }
}
