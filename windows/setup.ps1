<#
.SYNOPSIS
    Setup turnkey do cliente Windows do remote-proxy-tool.

.DESCRIPTION
    Modo automatico (com convite gerado no servidor por "sudo remote-proxy invite"):

        $env:REMOTE_PROXY_INVITE='<codigo-do-convite>'; iex (irm https://raw.githubusercontent.com/lnyzz/remote-proxy-tool/main/windows/setup.ps1)

    O script gera a chave, registra esta maquina sozinho no servidor e
    inicia o tunel. Nada precisa ser executado no servidor por maquina.

    O convite atual usa rede P2P via Iroh: o servidor nao precisa de IP
    publico nem de port forwarding, e o Windows so precisa de saida para a
    internet (UDP/QUIC). O cliente baixa o iroh-ssh com checksum verificado,
    usa a chave de inscricao restrita do convite para alcancar o HTTPS local
    do servidor e depois conecta o SSH reverso pelo mesmo Endpoint Iroh.

    Modo manual (sem convite):

        iex (irm https://raw.githubusercontent.com/lnyzz/remote-proxy-tool/main/windows/setup.ps1)

    Pergunta servidor, usuario, porta SSH e porta remota, inicia o tunel em
    modo de reconexao e mostra (e copia) o comando "remote-proxy add" para
    autorizar a chave no servidor.

    Em ambos os modos:
      - instala o tunnel.ps1 em %USERPROFILE%\.tunnel-tool
      - gera uma chave ed25519 exclusiva em %USERPROFILE%\.ssh\tunnel_key
      - cria o atalho de autostart na pasta Startup do Windows
      - inicia o tunel em segundo plano com reconexao automatica
#>

[CmdletBinding()]
param(
    [string]$ServerHost = $env:TUNNEL_SERVER_HOST,
    [string]$ServerUser = $env:TUNNEL_SERVER_USER,
    [int]$RemotePort = 0,
    [int]$SshPort = 0,
    [int]$LocalSocksPort = 0,
    [string]$KeyPath,
    [string]$InstallDir,
    [string]$RepoBase = '',
    [string]$Invite = $env:REMOTE_PROXY_INVITE,
    [string]$IrohExe = $env:REMOTE_PROXY_IROH_EXE,
    [switch]$NoStartup,
    [switch]$NoStart,
    [switch]$NonInteractive,
    [switch]$Uninstall
)

$ErrorActionPreference = 'Stop'
$script:IsWin = ($env:OS -eq 'Windows_NT')

if (-not $RepoBase) {
    if ($env:REMOTE_PROXY_REPO) { $RepoBase = $env:REMOTE_PROXY_REPO }
    else { $RepoBase = 'https://raw.githubusercontent.com/lnyzz/remote-proxy-tool/main' }
}
$RepoBase = $RepoBase.TrimEnd([char[]]@('/'))

$script:IrohVersion = '0.2.12'
$script:IrohUrl = 'https://github.com/rustonbsd/iroh-ssh/releases/download/' + $script:IrohVersion + '/iroh-ssh.exe'
$script:IrohSha256 = 'd50813aea4425c2113edcb889ffcc1a97f5a0d85517a35ef56114de45d8bda64'

function Get-HomeDir {
    if ($env:USERPROFILE) { return $env:USERPROFILE }
    if ($env:HOME) { return $env:HOME }
    return [Environment]::GetFolderPath('UserProfile')
}

function Get-SanitizedHostName {
    $name = $env:COMPUTERNAME
    if (-not $name) { $name = [System.Net.Dns]::GetHostName() }
    if (-not $name) { $name = 'pc' }
    $clean = [regex]::Replace(([string]$name).ToLowerInvariant(), '[^a-z0-9_]', '')
    if ($clean.Length -gt 28) { $clean = $clean.Substring(0, 28) }
    if (-not $clean) { $clean = 'pc' }
    return $clean
}

function Get-ClientId {
    $raw = ''
    if ($script:IsWin) {
        try {
            $raw = [string](Get-ItemProperty -Path 'HKLM:\SOFTWARE\Microsoft\Cryptography' -Name MachineGuid -ErrorAction Stop).MachineGuid
        } catch {}
    }
    if (-not $raw) {
        $raw = [string]$env:COMPUTERNAME + '|' + [string]$env:USERNAME + '|' + (Get-HomeDir)
    }
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $bytes = $sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($raw))
        $hex = -join ($bytes | ForEach-Object { $_.ToString('x2') })
        return $hex.Substring(0, 32)
    } finally {
        $sha.Dispose()
    }
}

function Read-Value {
    param(
        [string]$Prompt,
        [string]$Default = '',
        [switch]$Required
    )
    if ($NonInteractive) {
        if ($Default) { return $Default }
        throw "Parametro obrigatorio ausente em modo non-interactive: $Prompt"
    }
    while ($true) {
        $label = $Prompt
        if ($Default) { $label = "$Prompt [$Default]" }
        $val = Read-Host $label
        if ([string]::IsNullOrWhiteSpace($val)) {
            if ($Default) { return $Default }
            if ($Required) {
                Write-Host 'Valor obrigatorio. Tente novamente.' -ForegroundColor Yellow
                continue
            }
            return ''
        }
        return $val.Trim()
    }
}

function Write-Utf8NoBom {
    param([string]$Path, [string]$Content)
    $enc = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($Path, $Content, $enc)
}

function Get-RemoteFile {
    param([string]$Url, [string]$Destination)
    try {
        if ($PSVersionTable.PSVersion.Major -lt 6) {
            try {
                [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
            } catch {}
        }
        $cmd = Get-Command Invoke-WebRequest -ErrorAction SilentlyContinue
        if ($cmd) {
            Invoke-WebRequest -Uri $Url -OutFile $Destination -UseBasicParsing -ErrorAction Stop
        } else {
            $wc = New-Object System.Net.WebClient
            $wc.DownloadFile($Url, $Destination)
        }
    } catch {
        throw "Falha ao baixar $Url : $_"
    }
}

function Find-OpenSshExe {
    param([string]$BaseName)
    $cmd = Get-Command $BaseName -ErrorAction SilentlyContinue | Where-Object { $_.CommandType -eq 'Application' } | Select-Object -First 1
    if ($cmd) { return $cmd.Path }
    if ($script:IsWin -and $env:SystemRoot) {
        $fallback = Join-Path (Join-Path $env:SystemRoot 'System32\OpenSSH') $BaseName
        if (Test-Path -LiteralPath $fallback) { return $fallback }
    }
    return $null
}

function ConvertTo-WinArg {
    param([string]$Arg)
    if ($Arg -eq '') { return '""' }
    if ($Arg -notmatch '[\s"]') { return $Arg }
    $escaped = $Arg -replace '(\\*)"', '$1$1\"'
    $escaped = $escaped -replace '(\\+)$', '$1$1'
    return '"' + $escaped + '"'
}

function Start-ProcessWithArgs {
    param([string]$Exe, [string[]]$Arguments)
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

function Stop-ProcessTree {
    param([System.Diagnostics.Process]$Process)
    if ($null -eq $Process) { return }
    try {
        if (-not $Process.HasExited) {
            if ($script:IsWin -and (Get-Command taskkill.exe -ErrorAction SilentlyContinue)) {
                & taskkill.exe /PID $Process.Id /T /F *> $null
            } else {
                Stop-Process -Id $Process.Id -Force -ErrorAction SilentlyContinue
            }
        }
    } catch {}
}

function Get-FreeTcpPort {
    $listener = New-Object System.Net.Sockets.TcpListener([System.Net.IPAddress]::Loopback, 0)
    try {
        $listener.Start()
        return ([System.Net.IPEndPoint]$listener.LocalEndpoint).Port
    } finally {
        try { $listener.Stop() } catch {}
    }
}

function Wait-LocalTcpPort {
    param(
        [int]$Port,
        [System.Diagnostics.Process]$Process,
        [int]$TimeoutSeconds = 30
    )
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    while ((Get-Date) -lt $deadline) {
        if ($Process -and $Process.HasExited) { return $false }
        $client = $null
        try {
            $client = New-Object System.Net.Sockets.TcpClient
            $ar = $client.BeginConnect('127.0.0.1', $Port, $null, $null)
            if ($ar.AsyncWaitHandle.WaitOne(300, $false) -and $client.Connected) {
                $client.EndConnect($ar)
                return $true
            }
        } catch {
        } finally {
            if ($client) { try { $client.Close() } catch {} }
        }
        Start-Sleep -Milliseconds 250
    }
    return $false
}

function Get-FileSha256OrEmpty {
    param([string]$Path)
    try {
        if (Test-Path -LiteralPath $Path) {
            return (Get-FileHash -LiteralPath $Path -Algorithm SHA256 -ErrorAction Stop).Hash.ToLowerInvariant()
        }
    } catch {}
    return ''
}

function Resolve-IrohExe {
    param(
        [string]$Destination,
        [string]$SourceExe = ''
    )
    if ($SourceExe) {
        if (-not (Test-Path -LiteralPath $SourceExe)) {
            throw "iroh-ssh nao encontrado em $SourceExe (REMOTE_PROXY_IROH_EXE)."
        }
        $srcFull = [System.IO.Path]::GetFullPath($SourceExe)
        $dstFull = [System.IO.Path]::GetFullPath($Destination)
        if ($srcFull -ne $dstFull) {
            $srcHash = Get-FileSha256OrEmpty -Path $SourceExe
            $dstHash = Get-FileSha256OrEmpty -Path $Destination
            if (-not $srcHash -or $srcHash -ne $dstHash) {
                try {
                    Copy-Item -LiteralPath $SourceExe -Destination $Destination -Force -ErrorAction Stop
                } catch {
                    throw "Nao foi possivel instalar/atualizar o iroh-ssh em $Destination (feche o tunel e tente novamente): $_"
                }
            }
        }
        return $Destination
    }
    if (-not $script:IsWin) {
        $cmd = Get-Command iroh-ssh -ErrorAction SilentlyContinue | Where-Object { $_.CommandType -eq 'Application' } | Select-Object -First 1
        if (-not $cmd) {
            throw 'iroh-ssh nao encontrado. Defina REMOTE_PROXY_IROH_EXE para testar em ambiente nao-Windows.'
        }
        $srcFull = [System.IO.Path]::GetFullPath($cmd.Path)
        $dstFull = [System.IO.Path]::GetFullPath($Destination)
        if ($srcFull -ne $dstFull) {
            $srcHash = Get-FileSha256OrEmpty -Path $cmd.Path
            $dstHash = Get-FileSha256OrEmpty -Path $Destination
            if (-not $srcHash -or $srcHash -ne $dstHash) {
                try {
                    Copy-Item -LiteralPath $cmd.Path -Destination $Destination -Force -ErrorAction Stop
                } catch {
                    throw "Nao foi possivel instalar/atualizar o iroh-ssh em $Destination (feche o tunel e tente novamente): $_"
                }
            }
        }
        return $Destination
    }

    if (Test-Path -LiteralPath $Destination) {
        try {
            $existing = (Get-FileHash -LiteralPath $Destination -Algorithm SHA256 -ErrorAction Stop).Hash.ToLowerInvariant()
            if ($existing -eq $script:IrohSha256) { return $Destination }
        } catch {}
    }

    $tmp = "$Destination.download"
    Write-Host "==> Baixando iroh-ssh $($script:IrohVersion) de $($script:IrohUrl) ..." -ForegroundColor Cyan
    Get-RemoteFile -Url $script:IrohUrl -Destination $tmp
    try {
        $hash = (Get-FileHash -LiteralPath $tmp -Algorithm SHA256 -ErrorAction Stop).Hash.ToLowerInvariant()
    } catch {
        Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
        throw "Falha ao calcular SHA-256 do iroh-ssh: $_"
    }
    if ($hash -ne $script:IrohSha256) {
        Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
        throw "Checksum do iroh-ssh nao confere (esperado $($script:IrohSha256), obtido $hash). Download abortado."
    }
    try {
        Move-Item -LiteralPath $tmp -Destination $Destination -Force -ErrorAction Stop
    } catch {
        Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
        throw "Nao foi possivel instalar o iroh-ssh em $Destination (feche o tunel e tente novamente): $_"
    }
    return $Destination
}

function Install-StartupShortcut {
    param([string]$TunnelPath, [string]$WorkDir, [string]$TunnelArgs = '-Quiet')
    $startupDir = [Environment]::GetFolderPath('Startup')
    if (-not $startupDir) {
        $startupDir = Join-Path $env:APPDATA 'Microsoft\Windows\Start Menu\Programs\Startup'
    }
    if (-not (Test-Path -LiteralPath $startupDir)) {
        New-Item -ItemType Directory -Path $startupDir -Force | Out-Null
    }
    $lnkPath = Join-Path $startupDir 'remote-proxy-tool.lnk'

    $psExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    if (-not (Test-Path -LiteralPath $psExe)) {
        $cmd = Get-Command powershell.exe -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($cmd) { $psExe = $cmd.Path } else { $psExe = (Get-Process -Id $PID).Path }
    }

    $shell = New-Object -ComObject WScript.Shell
    $shortcut = $shell.CreateShortcut($lnkPath)
    $shortcut.TargetPath = $psExe
    $shortcut.Arguments = '-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "' + $TunnelPath + '" ' + $TunnelArgs
    $shortcut.WorkingDirectory = $WorkDir
    $shortcut.WindowStyle = 7
    $shortcut.Description = 'remote-proxy-tool - tunel SSH reverso + SOCKS5'
    $shortcut.Save()
    return $lnkPath
}

function Test-ServerAuth {
    param(
        [string]$SshExe,
        [string]$HostName,
        [int]$Port,
        [string]$User,
        [string]$KeyFile,
        [string]$ProxyCommand = ''
    )
    $errFile = [System.IO.Path]::GetTempFileName()
    $outFile = [System.IO.Path]::GetTempFileName()
    try {
        $probeArgs = @(
            '-o', 'BatchMode=yes',
            '-o', 'ConnectTimeout=8',
            '-o', 'StrictHostKeyChecking=accept-new'
        )
        if ($ProxyCommand) {
            $probeArgs += @('-o', "ProxyCommand=$ProxyCommand")
        }
        $probeArgs += @(
            '-p', "$Port",
            '-i', $KeyFile,
            "$User@$HostName",
            'true'
        )
        if ($PSVersionTable.PSVersion.Major -ge 7) {
            $psi = New-Object System.Diagnostics.ProcessStartInfo
            $psi.FileName = $SshExe
            $psi.UseShellExecute = $false
            $psi.CreateNoWindow = $true
            $psi.RedirectStandardError = $true
            $psi.RedirectStandardOutput = $true
            foreach ($a in $probeArgs) { $psi.ArgumentList.Add($a) }
            $p = [System.Diagnostics.Process]::Start($psi)
            $stdoutTask = $p.StandardOutput.ReadToEndAsync()
            $stderrText = $p.StandardError.ReadToEnd()
            $p.WaitForExit()
            $code = $p.ExitCode
            if ($stdoutTask) { $null = $stdoutTask.Wait(1000) }
        } else {
            $quoted = (($probeArgs | ForEach-Object { ConvertTo-WinArg $_ }) -join ' ')
            $p = Start-Process -FilePath $SshExe -ArgumentList $quoted -NoNewWindow -PassThru -Wait -RedirectStandardError $errFile -RedirectStandardOutput $outFile
            $code = $p.ExitCode
            $stderrText = ''
            if (Test-Path -LiteralPath $errFile) {
                $stderrText = [string](Get-Content -LiteralPath $errFile -Raw -ErrorAction SilentlyContinue)
            }
        }
        # Exit code 255 means falha de conexao/autenticacao do proprio ssh.
        # Codigos diferentes de 0 e 255 (ex.: 1 do ForceCommand nologin)
        # indicam que a autenticacao funcionou e o comando remoto foi negado.
        if ($code -eq 255) { return $false }
        return $true
    } catch {
        return $false
    } finally {
        Remove-Item -LiteralPath $errFile -Force -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $outFile -Force -ErrorAction SilentlyContinue
    }
}

function ConvertFrom-Base64Url {
    param([string]$Value)
    $s = ([string]$Value).Trim().Replace('-', '+').Replace('_', '/')
    $pad = (4 - ($s.Length % 4)) % 4
    if ($pad -eq 1) { throw 'codificacao base64url invalida' }
    if ($pad -gt 0) { $s += ('=' * $pad) }
    return [System.Text.Encoding]::UTF8.GetString([System.Convert]::FromBase64String($s))
}

$script:PinnedHttpSource = @'
using System;
using System.IO;
using System.Net;
using System.Net.Security;
using System.Security.Cryptography;
using System.Security.Cryptography.X509Certificates;
using System.Text;

namespace RemoteProxyTool
{
    public static class PinnedHttp
    {
        public static string PostJson(string url, string token, string body, string expectedSha256)
        {
            try
            {
                ServicePointManager.SecurityProtocol = ServicePointManager.SecurityProtocol | SecurityProtocolType.Tls12;
            }
            catch { }
            RemoteCertificateValidationCallback oldCallback = ServicePointManager.ServerCertificateValidationCallback;
            try
            {
                ServicePointManager.ServerCertificateValidationCallback = delegate(object sender, X509Certificate certificate, X509Chain chain, SslPolicyErrors sslPolicyErrors)
                {
                    if (certificate == null) return false;
                    using (SHA256 sha = SHA256.Create())
                    {
                        byte[] hash = sha.ComputeHash(certificate.GetRawCertData());
                        StringBuilder sb = new StringBuilder(hash.Length * 2);
                        for (int i = 0; i < hash.Length; i++)
                        {
                            sb.Append(hash[i].ToString("x2"));
                        }
                        return string.Equals(sb.ToString(), expectedSha256, StringComparison.OrdinalIgnoreCase);
                    }
                };
                HttpWebRequest req = (HttpWebRequest)WebRequest.Create(url);
                req.Method = "POST";
                req.Proxy = null;
                req.Timeout = 15000;
                req.ReadWriteTimeout = 15000;
                req.ContentType = "application/json";
                req.Headers.Add("X-Enroll-Token", token);
                byte[] data = Encoding.UTF8.GetBytes(body);
                req.ContentLength = data.Length;
                using (Stream rs = req.GetRequestStream())
                {
                    rs.Write(data, 0, data.Length);
                }
                using (HttpWebResponse resp = (HttpWebResponse)req.GetResponse())
                using (StreamReader reader = new StreamReader(resp.GetResponseStream(), Encoding.UTF8))
                {
                    return reader.ReadToEnd();
                }
            }
            catch (WebException we)
            {
                string detail = we.Message;
                if (we.Response != null)
                {
                    try
                    {
                        using (StreamReader er = new StreamReader(we.Response.GetResponseStream(), Encoding.UTF8))
                        {
                            string bodyErr = er.ReadToEnd();
                            if (!string.IsNullOrEmpty(bodyErr)) { detail = bodyErr; }
                        }
                    }
                    catch { }
                }
                throw new InvalidOperationException(detail, we);
            }
            finally
            {
                ServicePointManager.ServerCertificateValidationCallback = oldCallback;
            }
        }
    }
}
'@

function Invoke-EnrollRequest {
    param(
        [string]$Url,
        [string]$Token,
        [string]$Fingerprint,
        [string]$Body
    )
    if (-not ('RemoteProxyTool.PinnedHttp' -as [type])) {
        # PS 7 (.NET 9+) marca HttpWebRequest/ServicePointManager como obsoletos (SYSLIB0014).
        # -IgnoreWarnings em vez de #pragma: o C# 5 do PS 5.1 so aceita codigo numerico.
        Add-Type -TypeDefinition $script:PinnedHttpSource -Language CSharp -IgnoreWarnings -WarningAction SilentlyContinue -ErrorAction Stop
    }
    return [RemoteProxyTool.PinnedHttp]::PostJson($Url, $Token, $Body, $Fingerprint)
}

# ---------------------------------------------------------------------------
# Resolve caminhos e modo -Uninstall
# ---------------------------------------------------------------------------
$homeDir = Get-HomeDir
if (-not $InstallDir) { $InstallDir = Join-Path $homeDir '.tunnel-tool' }
if (-not $KeyPath) { $KeyPath = Join-Path (Join-Path $homeDir '.ssh') 'tunnel_key' }
$tunnelDest = Join-Path $InstallDir 'tunnel.ps1'
$configDest = Join-Path $InstallDir 'config.json'
$startupLnkPath = $null

if ($Uninstall) {
    if (Test-Path -LiteralPath $tunnelDest) {
        try { & $tunnelDest -Stop -Quiet } catch {}
    }
    if ($script:IsWin) {
        $startupDir = [Environment]::GetFolderPath('Startup')
        if (-not $startupDir) {
            $startupDir = Join-Path $env:APPDATA 'Microsoft\Windows\Start Menu\Programs\Startup'
        }
        $lnk = Join-Path $startupDir 'remote-proxy-tool.lnk'
        if (Test-Path -LiteralPath $lnk) {
            Remove-Item -LiteralPath $lnk -Force -ErrorAction SilentlyContinue
            Write-Host 'Atalho de inicializacao removido.'
        }
    }
    Write-Host "Tunel parado e autostart removido. Arquivos mantidos em $InstallDir (chave em $KeyPath)."
    return
}

# ---------------------------------------------------------------------------
# OpenSSH Client
# ---------------------------------------------------------------------------
$sshBase = if ($script:IsWin) { 'ssh.exe' } else { 'ssh' }
$keygenBase = if ($script:IsWin) { 'ssh-keygen.exe' } else { 'ssh-keygen' }
$sshExe = Find-OpenSshExe -BaseName $sshBase
$keygenExe = Find-OpenSshExe -BaseName $keygenBase

if (-not $sshExe -or -not $keygenExe) {
    if ($script:IsWin) {
        Write-Host 'OpenSSH Client nao encontrado; tentando instalar o recurso do Windows...' -ForegroundColor Yellow
        try {
            Add-WindowsCapability -Online -Name 'OpenSSH.Client~~~~0.0.1.0' -ErrorAction Stop | Out-Null
        } catch {
            Write-Host "Nao foi possivel instalar automaticamente: $_" -ForegroundColor Yellow
        }
        $sshExe = Find-OpenSshExe -BaseName $sshBase
        $keygenExe = Find-OpenSshExe -BaseName $keygenBase
    }
    if (-not $sshExe -or -not $keygenExe) {
        throw 'OpenSSH Client nao encontrado. No Windows, instale em Configuracoes > Aplicativos > Recursos Opcionais > OpenSSH Client (ou rode como admin: Add-WindowsCapability -Online -Name OpenSSH.Client~~~~0.0.1.0) e execute o setup novamente.'
    }
}

# ---------------------------------------------------------------------------
# Convite de auto-registro (opcional)
# ---------------------------------------------------------------------------
$inviteData = $null
$inviteMode = ''
$inviteEnrollUrl = ''
$inviteToken = ''
$inviteFingerprint = ''
$inviteSshHost = ''
$inviteSshPort = 22
$inviteIrohId = ''
$inviteEnrollKey = ''

if ($Invite) {
    try {
        $inviteJson = ConvertFrom-Base64Url -Value $Invite
        $inviteData = $inviteJson | ConvertFrom-Json
    } catch {
        throw "Convite invalido: nao foi possivel decodificar o codigo. Copie novamente a linha gerada por 'sudo remote-proxy invite'."
    }
    if ($null -eq $inviteData -or -not $inviteData.t -or -not $inviteData.f) {
        throw 'Convite invalido: campos obrigatorios ausentes.'
    }
    $inviteToken = ([string]$inviteData.t).Trim()
    $inviteFingerprint = ([string]$inviteData.f).Trim().ToLowerInvariant()
    if (-not $inviteToken) { throw 'Convite invalido: token ausente.' }
    if ($inviteFingerprint -notmatch '^[0-9a-f]{64}$') {
        throw 'Convite invalido: fingerprint do certificado invalido.'
    }
    if ($inviteData.p) {
        $parsedPort = 0
        if (-not [int]::TryParse([string]$inviteData.p, [ref]$parsedPort) -or $parsedPort -lt 1 -or $parsedPort -gt 65535) {
            throw 'Convite invalido: porta SSH invalida.'
        }
        $inviteSshPort = $parsedPort
    }

    if ($inviteData.i -and $inviteData.e) {
        $inviteIrohId = ([string]$inviteData.i).Trim().ToLowerInvariant()
        if ($inviteIrohId -notmatch '^[0-9a-f]{64}$') {
            throw 'Convite invalido: Endpoint ID do Iroh invalido.'
        }
        $inviteEnrollKey = [string]$inviteData.e
        if ($inviteEnrollKey -notmatch 'BEGIN OPENSSH PRIVATE KEY' -or $inviteEnrollKey -notmatch 'END OPENSSH PRIVATE KEY') {
            throw 'Convite invalido: chave SSH de inscricao ausente ou invalida.'
        }
        $inviteMode = 'iroh'
        $ServerHost = $inviteIrohId
        $SshPort = $inviteSshPort
        Write-Host "==> Convite detectado: auto-registro P2P via Iroh (endpoint $($inviteIrohId.Substring(0,12))...)" -ForegroundColor Cyan
    } elseif ($inviteData.u) {
        $inviteEnrollUrl = ([string]$inviteData.u).Trim()
        if ($inviteEnrollUrl -notmatch '^https://[^/\s]+/enroll$') {
            throw "Convite invalido: URL de inscricao inesperada ($inviteEnrollUrl)."
        }
        if ($inviteData.h) {
            $inviteSshHost = ([string]$inviteData.h).Trim()
        } else {
            try { $inviteSshHost = ([Uri]$inviteEnrollUrl).Host } catch { $inviteSshHost = '' }
        }
        if ($inviteSshHost -notmatch '^[A-Za-z0-9._:\-\[\]]+$') {
            throw 'Convite invalido: host SSH invalido.'
        }
        $inviteMode = 'direct'
        $ServerHost = $inviteSshHost
        $SshPort = $inviteSshPort
        Write-Host "==> Convite detectado: auto-registro em $inviteEnrollUrl" -ForegroundColor Cyan
    } else {
        throw 'Convite invalido: formato nao reconhecido. Gere um novo convite com sudo remote-proxy invite.'
    }
}

# ---------------------------------------------------------------------------
# Coleta de dados (modo manual; no modo convite vem do servidor)
# ---------------------------------------------------------------------------
$suggestedHost = Get-SanitizedHostName
if (-not $inviteData) {
    if (-not $ServerHost) {
        $ServerHost = Read-Value -Prompt 'Host ou IP do servidor Linux' -Required
    }
    if (-not $ServerUser) {
        $ServerUser = Read-Value -Prompt 'Usuario SSH desta maquina no servidor' -Default ('tun_' + $suggestedHost)
    }
    if ($SshPort -le 0) {
        $sshPortText = Read-Value -Prompt 'Porta SSH do servidor' -Default '22'
        $SshPort = 0
        if (-not [int]::TryParse($sshPortText, [ref]$SshPort)) { throw "Porta SSH invalida: $sshPortText" }
    }
    if ($RemotePort -le 0) {
        $remotePortText = Read-Value -Prompt 'Porta remota exclusiva desta maquina no servidor (ex: 10001)' -Required
        if (-not [int]::TryParse($remotePortText, [ref]$RemotePort)) { throw "Porta remota invalida: $remotePortText" }
    }
}
if ($LocalSocksPort -le 0) {
    if ($env:TUNNEL_LOCAL_SOCKS_PORT) {
        $LocalSocksPort = [int]$env:TUNNEL_LOCAL_SOCKS_PORT
    } else {
        $LocalSocksPort = 1080
    }
}

# ---------------------------------------------------------------------------
# Instala tunnel.ps1
# ---------------------------------------------------------------------------
if (-not (Test-Path -LiteralPath $InstallDir)) {
    New-Item -ItemType Directory -Path $InstallDir -Force | Out-Null
}

$localTunnel = $null
if ($PSScriptRoot) {
    $candidate = Join-Path $PSScriptRoot 'tunnel.ps1'
    if (Test-Path -LiteralPath $candidate) { $localTunnel = $candidate }
}

if ($localTunnel) {
    $srcFull = [System.IO.Path]::GetFullPath($localTunnel)
    $dstFull = [System.IO.Path]::GetFullPath($tunnelDest)
    if ($srcFull -ne $dstFull) {
        Copy-Item -LiteralPath $localTunnel -Destination $tunnelDest -Force
    }
    Write-Host '==> tunnel.ps1 instalado a partir do diretorio local.' -ForegroundColor Cyan
} else {
    Write-Host "==> Baixando tunnel.ps1 de $RepoBase/windows/tunnel.ps1 ..." -ForegroundColor Cyan
    Get-RemoteFile -Url "$RepoBase/windows/tunnel.ps1" -Destination $tunnelDest
    Write-Host "==> tunnel.ps1 instalado em $tunnelDest" -ForegroundColor Cyan
}

# ---------------------------------------------------------------------------
# iroh-ssh (transporte P2P) quando o convite usa Iroh
# ---------------------------------------------------------------------------
$irohDest = ''
if ($inviteMode -eq 'iroh') {
    $irohFileName = if ($script:IsWin) { 'iroh-ssh.exe' } else { 'iroh-ssh' }
    $irohDest = Join-Path $InstallDir $irohFileName
    $irohDest = Resolve-IrohExe -Destination $irohDest -SourceExe $IrohExe
    if (-not $script:IsWin) {
        try { & chmod 755 $irohDest } catch {}
    }
    Write-Host "==> iroh-ssh instalado em $irohDest" -ForegroundColor Cyan
}

# ---------------------------------------------------------------------------
# Chave SSH exclusiva
# ---------------------------------------------------------------------------
$sshDir = Split-Path -Parent $KeyPath
if (-not (Test-Path -LiteralPath $sshDir)) {
    New-Item -ItemType Directory -Path $sshDir -Force | Out-Null
}
$pubPath = "$KeyPath.pub"

if (Test-Path -LiteralPath $KeyPath) {
    if (-not (Test-Path -LiteralPath $pubPath)) {
        Write-Host '==> Derivando chave publica a partir da chave existente...' -ForegroundColor Cyan
        $derived = & $keygenExe -y -f $KeyPath 2>$null
        if ($LASTEXITCODE -ne 0 -or -not $derived) {
            throw "Chave privada existente em $KeyPath nao pode ser lida."
        }
        Write-Utf8NoBom -Path $pubPath -Content ((($derived | Out-String).Trim()) + "`n")
    }
    Write-Host "==> Reutilizando chave existente em $KeyPath" -ForegroundColor Cyan
} else {
    Write-Host "==> Gerando chave SSH exclusiva desta maquina em $KeyPath ..." -ForegroundColor Cyan
    $comment = 'tunnel-' + $suggestedHost
    if ($PSVersionTable.PSVersion.Major -ge 7) {
        # PS 7+ passa argumentos nativamente; string vazia funciona.
        & $keygenExe -t ed25519 -f $KeyPath -C $comment -N ''
    } else {
        # Windows PowerShell 5.1 descarta argumento vazio; '""' vira vazio no parser do Windows.
        & $keygenExe -t ed25519 -f $KeyPath -C $comment -N '""'
    }
    if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $KeyPath)) {
        throw 'ssh-keygen falhou ao gerar a chave.'
    }
}

if ($script:IsWin) {
    try {
        & icacls $KeyPath /inheritance:r | Out-Null
        & icacls $KeyPath /grant:r "$($env:USERNAME):(R)" | Out-Null
    } catch {}
}

$pubKey = ([string](Get-Content -LiteralPath $pubPath -Raw)).Trim()
if (-not $pubKey) { throw "Chave publica vazia em $pubPath." }

# ---------------------------------------------------------------------------
# Auto-registro no servidor (quando ha convite)
# ---------------------------------------------------------------------------
$enrolled = $false
$registeredHostname = $null
if ($inviteData) {
    Write-Host '==> Registrando esta maquina automaticamente no servidor...' -ForegroundColor Cyan
    $clientId = Get-ClientId
    $enrollPayload = [ordered]@{
        hostname = $suggestedHost
        pubkey = $pubKey
        client_id = $clientId
    } | ConvertTo-Json -Compress -Depth 4

    $resp = $null
    if ($inviteMode -eq 'iroh') {
        $localEnrollPort = Get-FreeTcpPort
        $enrollTempKey = Join-Path $InstallDir ('enroll_key_' + [Guid]::NewGuid().ToString('N') + '.tmp')
        $enrollSshLog = Join-Path $InstallDir 'enroll_ssh.log'
        $enrollProc = $null
        try {
            Write-Utf8NoBom -Path $enrollTempKey -Content (($inviteEnrollKey.Trim()) + "`n")
            if ($script:IsWin) {
                try {
                    & icacls $enrollTempKey /inheritance:r | Out-Null
                    & icacls $enrollTempKey /grant:r "$($env:USERNAME):(R)" | Out-Null
                } catch {}
            } else {
                try { & chmod 600 $enrollTempKey } catch {}
            }
            $irohProxy = '"' + $irohDest + '" proxy ' + $inviteIrohId
            $enrollSshArgs = @(
                '-N',
                '-L', "127.0.0.1:${localEnrollPort}:127.0.0.1:8443",
                '-o', "ProxyCommand=$irohProxy",
                '-o', 'StrictHostKeyChecking=accept-new',
                '-o', 'BatchMode=yes',
                '-o', 'ExitOnForwardFailure=yes',
                '-o', 'ConnectTimeout=20',
                '-o', 'IdentitiesOnly=yes',
                '-i', $enrollTempKey,
                '-E', $enrollSshLog,
                '-p', "$SshPort",
                "rpenroll@$inviteIrohId"
            )
            $enrollProc = Start-ProcessWithArgs -Exe $sshExe -Arguments $enrollSshArgs
            if (-not (Wait-LocalTcpPort -Port $localEnrollPort -Process $enrollProc -TimeoutSeconds 40)) {
                $logTail = ''
                if (Test-Path -LiteralPath $enrollSshLog) {
                    try { $logTail = ((Get-Content -LiteralPath $enrollSshLog -Tail 6 -ErrorAction SilentlyContinue) -join ' | ') } catch {}
                }
                throw "o tunel P2P de inscricao nao abriu a porta local 127.0.0.1:$localEnrollPort. $logTail"
            }
            $respText = Invoke-EnrollRequest -Url "https://127.0.0.1:$localEnrollPort/enroll" -Token $inviteToken -Fingerprint $inviteFingerprint -Body $enrollPayload
            $resp = $respText | ConvertFrom-Json
        } catch {
            $errMsg = $_.Exception.Message
            if ($errMsg -match '"error"\s*:\s*"([^"]*)"') { $errMsg = $Matches[1] }
            throw "Falha no auto-registro P2P via Iroh: $errMsg. Verifique se os servicos remote-proxy-iroh e remote-proxy-enroll estao ativos no servidor, se o convite nao foi rotacionado e se ha saida de internet (UDP/QUIC). Para configurar manualmente, rode o setup sem o convite."
        } finally {
            Stop-ProcessTree -Process $enrollProc
            Remove-Item -LiteralPath $enrollTempKey -Force -ErrorAction SilentlyContinue
        }
        $ServerHost = $inviteIrohId
    } else {
        try {
            $respText = Invoke-EnrollRequest -Url $inviteEnrollUrl -Token $inviteToken -Fingerprint $inviteFingerprint -Body $enrollPayload
            $resp = $respText | ConvertFrom-Json
        } catch {
            $errMsg = $_.Exception.Message
            if ($errMsg -match '"error"\s*:\s*"([^"]*)"') { $errMsg = $Matches[1] }
            throw "Falha no auto-registro em $inviteEnrollUrl : $errMsg. Verifique se o servico de inscricao esta ativo, se o convite nao foi rotacionado e se a porta esta acessivel a partir desta maquina. Para configurar manualmente, rode o setup sem o convite."
        }
    }

    if ($null -eq $resp -or -not $resp.ok) {
        $errMsg = 'resposta invalida do servidor'
        if ($resp -and $resp.error) { $errMsg = [string]$resp.error }
        throw "Auto-registro recusado pelo servidor: $errMsg"
    }
    if (-not $resp.username -or -not $resp.remote_port) {
        throw 'Auto-registro retornou dados incompletos do servidor.'
    }
    $ServerUser = ([string]$resp.username).Trim()
    $RemotePort = [int]$resp.remote_port
    if ($resp.hostname) { $registeredHostname = ([string]$resp.hostname).Trim() }
    if ($resp.ssh_port) {
        $respSshPort = 0
        if ([int]::TryParse([string]$resp.ssh_port, [ref]$respSshPort) -and $respSshPort -ge 1 -and $respSshPort -le 65535) {
            if ($SshPort -le 0 -or $inviteMode -eq 'iroh') { $SshPort = $respSshPort }
        }
    }
    $enrolled = $true
    Write-Host "==> Maquina registrada: usuario $ServerUser, porta remota $RemotePort" -ForegroundColor Green
}

# ---------------------------------------------------------------------------
# Validacoes finais
# ---------------------------------------------------------------------------
$ServerHost = ([string]$ServerHost).Trim()
$ServerUser = ([string]$ServerUser).Trim()
if ($ServerHost -notmatch '^[A-Za-z0-9._:\-\[\]]+$') { throw "Host do servidor invalido: $ServerHost" }
if ($ServerUser -notmatch '^tun_[a-z0-9_]+$') { throw "Usuario SSH invalido: use o formato tun_<hostname> (ex: tun_notebookcasa), gerado pelo servidor." }
if ($SshPort -lt 1 -or $SshPort -gt 65535) { throw "Porta SSH fora da faixa valida: $SshPort" }
if ($RemotePort -lt 1024 -or $RemotePort -gt 65535) { throw "Porta remota deve estar entre 1024 e 65535: $RemotePort" }
if ($LocalSocksPort -lt 1024 -or $LocalSocksPort -gt 65535) { throw "Porta SOCKS local deve estar entre 1024 e 65535: $LocalSocksPort" }

# ---------------------------------------------------------------------------
# Configuracao + autostart
# ---------------------------------------------------------------------------
$config = [ordered]@{
    ServerHost = $ServerHost
    ServerUser = $ServerUser
    RemotePort = $RemotePort
    LocalSocksPort = $LocalSocksPort
    SshPort = $SshPort
    KeyPath = $KeyPath
    RetryDelaySeconds = 10
    MaxRetries = 0
}
if ($inviteMode -eq 'iroh' -and $inviteIrohId) {
    $config['IrohEndpointId'] = $inviteIrohId
    $config['IrohExePath'] = $irohDest
}
$json = $config | ConvertTo-Json -Depth 4
Write-Utf8NoBom -Path $configDest -Content ($json + "`n")
Write-Host "==> Configuracao salva em $configDest" -ForegroundColor Cyan

if ($script:IsWin) {
    if (-not $NoStartup) {
        try {
            $startupLnkPath = Install-StartupShortcut -TunnelPath $tunnelDest -WorkDir $InstallDir -TunnelArgs '-Quiet'
            Write-Host "==> Autostart criado: $startupLnkPath" -ForegroundColor Cyan
        } catch {
            Write-Host "AVISO: nao foi possivel criar o atalho de autostart: $_" -ForegroundColor Yellow
        }
    }
} else {
    Write-Host '==> Ambiente nao-Windows: autostart ignorado.' -ForegroundColor DarkGray
}

# ---------------------------------------------------------------------------
# Teste rapido de autenticacao (informativo)
# ---------------------------------------------------------------------------
Write-Host '==> Verificando acesso ao servidor...' -ForegroundColor Cyan
$authProxy = ''
if ($inviteMode -eq 'iroh' -and $irohDest) {
    $authProxy = '"' + $irohDest + '" proxy ' + $inviteIrohId
}
$authorized = Test-ServerAuth -SshExe $sshExe -HostName $ServerHost -Port $SshPort -User $ServerUser -KeyFile $KeyPath -ProxyCommand $authProxy

# ---------------------------------------------------------------------------
# Inicia o tunel em segundo plano
# ---------------------------------------------------------------------------
$started = $false
if (-not $NoStart) {
    try {
        if ($script:IsWin) {
            $psExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
            if (-not (Test-Path -LiteralPath $psExe)) {
                $cmd = Get-Command powershell.exe -ErrorAction SilentlyContinue | Select-Object -First 1
                if ($cmd) { $psExe = $cmd.Path } else { $psExe = (Get-Process -Id $PID).Path }
            }
        } else {
            $psExe = (Get-Process -Id $PID).Path
        }
        $startArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass')
        if ($script:IsWin) {
            $startArgs += @('-WindowStyle', 'Hidden')
        }
        $startArgs += @('-File', $tunnelDest, '-Quiet')
        $argString = (($startArgs | ForEach-Object { ConvertTo-WinArg $_ }) -join ' ')
        if ($script:IsWin) {
            Start-Process -FilePath $psExe -ArgumentList $argString -WindowStyle Hidden | Out-Null
        } else {
            Start-Process -FilePath $psExe -ArgumentList $argString | Out-Null
        }
        $started = $true
        Write-Host '==> Tunel iniciado em segundo plano (reconexao automatica ativa).' -ForegroundColor Cyan
    } catch {
        Write-Host "AVISO: falha ao iniciar o tunel em segundo plano: $_" -ForegroundColor Yellow
    }
}

# ---------------------------------------------------------------------------
# Resumo
# ---------------------------------------------------------------------------
if ($enrolled) {
    $hostLabel = if ($registeredHostname) { $registeredHostname } else { $ServerUser.Substring(4) }
    Write-Host ''
    Write-Host '============================================================' -ForegroundColor Green
    Write-Host ' Cliente remote-proxy-tool configurado e registrado' -ForegroundColor Green
    Write-Host '------------------------------------------------------------'
    if ($inviteMode -eq 'iroh') {
        Write-Host ' Conexao            : P2P via Iroh (sem IP publico/port forwarding)' -ForegroundColor Cyan
        Write-Host " Endpoint Iroh      : $inviteIrohId"
    } else {
        Write-Host " Servidor           : $ServerHost (SSH porta $SshPort)"
    }
    Write-Host " Hostname logico    : $hostLabel" -ForegroundColor Cyan
    Write-Host " Usuario SSH        : $ServerUser" -ForegroundColor Cyan
    Write-Host " Porta remota       : $RemotePort (proxy SOCKS5 em 127.0.0.1:$RemotePort no servidor)" -ForegroundColor Cyan
    Write-Host " SOCKS local        : 127.0.0.1:$LocalSocksPort (egresso pela internet desta maquina)"
    Write-Host " Chave privada      : $KeyPath"
    Write-Host " Pasta de instalacao: $InstallDir"
    if ($startupLnkPath) { Write-Host " Autostart          : $startupLnkPath" }
    Write-Host ' Registro automatico: OK (nada precisa ser rodado no servidor)' -ForegroundColor Green
    if ($authorized) {
        Write-Host ' Acesso ao servidor : autenticacao OK' -ForegroundColor Green
    } elseif ($started) {
        Write-Host ' Acesso ao servidor : aguardando conexao (o tunel reconecta sozinho)' -ForegroundColor Yellow
    } else {
        Write-Host ' Acesso ao servidor : ainda nao verificado' -ForegroundColor Yellow
    }
    Write-Host ''
    Write-Host " Teste no servidor   : curl --socks5-hostname 127.0.0.1:$RemotePort https://ifconfig.me" -ForegroundColor Cyan
    Write-Host ''
    Write-Host " Logs   : $(Join-Path $InstallDir 'tunnel.log')"
    Write-Host " Parar  : powershell -ExecutionPolicy Bypass -File `"$tunnelDest`" -Stop"
    Write-Host " Status : powershell -ExecutionPolicy Bypass -File `"$tunnelDest`" -Status"
    Write-Host '============================================================' -ForegroundColor Green
    return
}

$hostNameForAdd = $ServerUser.Substring(4)
$safePubKey = $pubKey.Replace("'", "'\''")
$serverCmd = "sudo remote-proxy add $hostNameForAdd $RemotePort '$safePubKey'"

$copied = $false
if ($script:IsWin) {
    try {
        if (Get-Command Set-Clipboard -ErrorAction SilentlyContinue) {
            Set-Clipboard -Value $serverCmd -ErrorAction Stop
            $copied = $true
        }
    } catch {}
}

Write-Host ''
Write-Host '============================================================' -ForegroundColor Green
Write-Host ' Cliente remote-proxy-tool configurado' -ForegroundColor Green
Write-Host '------------------------------------------------------------'
Write-Host " Servidor           : $ServerHost (SSH porta $SshPort)"
Write-Host " Usuario SSH        : $ServerUser"
Write-Host " Porta remota       : $RemotePort (proxy SOCKS5 em 127.0.0.1:$RemotePort no servidor)"
Write-Host " SOCKS local        : 127.0.0.1:$LocalSocksPort (egresso pela internet desta maquina)"
Write-Host " Chave privada      : $KeyPath"
Write-Host " Pasta de instalacao: $InstallDir"
if ($startupLnkPath) { Write-Host " Autostart          : $startupLnkPath" }
if ($authorized) {
    Write-Host ' Servidor           : autenticacao OK (chave ja autorizada)' -ForegroundColor Green
} else {
    Write-Host ' Servidor           : chave ainda nao autorizada (ou servidor inacessivel)' -ForegroundColor Yellow
    Write-Host '                      O tunel vai reconectar sozinho apos voce rodar o comando abaixo.' -ForegroundColor Yellow
}
Write-Host ''
Write-Host ' Chave publica desta maquina:' -ForegroundColor Cyan
Write-Host "   $pubKey"
Write-Host ''
Write-Host ' Rode este comando no servidor Linux (uma vez) para autorizar esta maquina:' -ForegroundColor Cyan
Write-Host "   $serverCmd" -ForegroundColor Yellow
if ($copied) {
    Write-Host '   (comando copiado para a area de transferencia)' -ForegroundColor DarkGray
}
Write-Host ''
Write-Host " Logs   : $(Join-Path $InstallDir 'tunnel.log')"
Write-Host " Parar  : powershell -ExecutionPolicy Bypass -File `"$tunnelDest`" -Stop"
Write-Host " Status : powershell -ExecutionPolicy Bypass -File `"$tunnelDest`" -Status"
Write-Host '============================================================' -ForegroundColor Green
