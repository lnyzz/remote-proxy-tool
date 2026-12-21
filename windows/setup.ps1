<#
.SYNOPSIS
    Setup turnkey do cliente Windows do remote-proxy-tool.

.DESCRIPTION
    Modo automatico (com convite gerado no servidor por "sudo remote-proxy invite"):

        $env:REMOTE_PROXY_INVITE='<codigo-do-convite>'; iex (irm https://raw.githubusercontent.com/lnyzz/remote-proxy-tool/main/windows/setup.ps1)

    O script gera a chave, registra esta maquina sozinho no servidor (HTTPS
    com token e certificado fixado), grava a config e inicia o tunel. Nada
    precisa ser executado no servidor por maquina.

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

function Quote-Arg {
    param([string]$Arg)
    if ($Arg -eq '') { return '""' }
    if ($Arg -notmatch '[\s"]') { return $Arg }
    return '"' + ($Arg -replace '"', '\"') + '"'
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
        [string]$KeyFile
    )
    $errFile = [System.IO.Path]::GetTempFileName()
    $outFile = [System.IO.Path]::GetTempFileName()
    try {
        $probeArgs = @(
            '-o', 'BatchMode=yes',
            '-o', 'ConnectTimeout=8',
            '-o', 'StrictHostKeyChecking=accept-new',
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
            $quoted = (($probeArgs | ForEach-Object { Quote-Arg $_ }) -join ' ')
            $p = Start-Process -FilePath $SshExe -ArgumentList $quoted -NoNewWindow -PassThru -Wait -RedirectStandardError $errFile -RedirectStandardOutput $outFile
            $code = $p.ExitCode
            $stderrText = ''
            if (Test-Path -LiteralPath $errFile) {
                $stderrText = [string](Get-Content -LiteralPath $errFile -Raw -ErrorAction SilentlyContinue)
            }
        }
        if ($code -eq 255 -and ($stderrText -match 'Permission denied|Host key verification failed|Connection refused|Connection timed out|Operation timed out|Could not resolve|No route to host|Network is unreachable')) {
            return $false
        }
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
#pragma warning disable SYSLIB0014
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
        Add-Type -TypeDefinition $script:PinnedHttpSource -Language CSharp -ErrorAction Stop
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
$inviteEnrollUrl = ''
$inviteToken = ''
$inviteFingerprint = ''
$inviteSshHost = ''
$inviteSshPort = 22

if ($Invite) {
    try {
        $inviteJson = ConvertFrom-Base64Url -Value $Invite
        $inviteData = $inviteJson | ConvertFrom-Json
    } catch {
        throw "Convite invalido: nao foi possivel decodificar o codigo. Copie novamente a linha gerada por 'sudo remote-proxy invite'."
    }
    if ($null -eq $inviteData -or -not $inviteData.u -or -not $inviteData.t -or -not $inviteData.f) {
        throw 'Convite invalido: campos obrigatorios ausentes.'
    }
    $inviteEnrollUrl = ([string]$inviteData.u).Trim()
    $inviteToken = ([string]$inviteData.t).Trim()
    $inviteFingerprint = ([string]$inviteData.f).Trim().ToLowerInvariant()
    if ($inviteEnrollUrl -notmatch '^https://[^/\s]+/enroll$') {
        throw "Convite invalido: URL de inscricao inesperada ($inviteEnrollUrl)."
    }
    if ($inviteFingerprint -notmatch '^[0-9a-f]{64}$') {
        throw 'Convite invalido: fingerprint do certificado invalido.'
    }
    if ($inviteData.h) {
        $inviteSshHost = ([string]$inviteData.h).Trim()
    } else {
        try { $inviteSshHost = ([Uri]$inviteEnrollUrl).Host } catch { $inviteSshHost = '' }
    }
    if ($inviteSshHost -notmatch '^[A-Za-z0-9._:\-\[\]]+$') {
        throw 'Convite invalido: host SSH invalido.'
    }
    if ($inviteData.p) {
        $parsedPort = 0
        if (-not [int]::TryParse([string]$inviteData.p, [ref]$parsedPort) -or $parsedPort -lt 1 -or $parsedPort -gt 65535) {
            throw 'Convite invalido: porta SSH invalida.'
        }
        $inviteSshPort = $parsedPort
    }
    $ServerHost = $inviteSshHost
    $SshPort = $inviteSshPort
    Write-Host "==> Convite detectado: auto-registro em $inviteEnrollUrl" -ForegroundColor Cyan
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
    try {
        $respText = Invoke-EnrollRequest -Url $inviteEnrollUrl -Token $inviteToken -Fingerprint $inviteFingerprint -Body $enrollPayload
        $resp = $respText | ConvertFrom-Json
    } catch {
        $errMsg = $_.Exception.Message
        if ($errMsg -match '"error"\s*:\s*"([^"]*)"') { $errMsg = $Matches[1] }
        throw "Falha no auto-registro em $inviteEnrollUrl : $errMsg. Verifique se o servico de inscricao esta ativo, se o convite nao foi rotacionado e se a porta esta acessivel a partir desta maquina. Para configurar manualmente, rode o setup sem o convite."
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
    if ($resp.ssh_port -and $SshPort -le 0) { $SshPort = [int]$resp.ssh_port }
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
$authorized = Test-ServerAuth -SshExe $sshExe -HostName $ServerHost -Port $SshPort -User $ServerUser -KeyFile $KeyPath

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
        $argString = (($startArgs | ForEach-Object { Quote-Arg $_ }) -join ' ')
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
    Write-Host " Servidor           : $ServerHost (SSH porta $SshPort)"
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
