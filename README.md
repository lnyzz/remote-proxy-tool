# remote-proxy-tool

Ferramenta pessoal para usar suas próprias máquinas Windows ou Linux como
proxies SOCKS5 acessíveis a partir do seu servidor Linux, via túnel SSH
reverso. O tráfego do proxy **sai pela conexão de internet da máquina
hospedeira (Windows ou Linux)**.

Funciona **sem IP público e sem port forwarding no servidor**: a conexão
usa a rede P2P do [Iroh](https://www.iroh.computer/) (via
[`iroh-ssh`](https://github.com/rustonbsd/iroh-ssh)), sem cadastro, login
ou conta em serviço de terceiros. O servidor e a máquina hospedeira só
precisam de saída para a internet (UDP/QUIC). A rede Iroh usa relays
públicos para atravessar NAT quando não há conexão direta.

> Uso exclusivamente pessoal, nas suas próprias máquinas e redes.
> Cada máquina usa uma chave SSH própria e só pode abrir a porta remota
> que você autorizou para ela.

## Início rápido

1. **Servidor Linux** (como root):

   ```bash
   curl -fsSL https://raw.githubusercontent.com/lnyzz/remote-proxy-tool/main/server/remote-proxy.sh -o /tmp/remote-proxy.sh
   bash /tmp/remote-proxy.sh setup
   ```

2. **Hospedeiro (Windows ou Linux)**: na máquina escolhida como proxy,
   execute a linha correspondente que o servidor mostrou:
   - Windows (PowerShell):
     `$env:REMOTE_PROXY_INVITE='...'; iex (irm .../windows/setup.ps1)`
   - Linux (bash):
     `curl -fsSL .../linux/setup.sh | REMOTE_PROXY_INVITE='...' bash`

   Para ver as linhas de novo, rode `remote-proxy` no servidor.
3. **Usar o proxy**, no servidor:

   ```bash
   curl --socks5-hostname 127.0.0.1:10001 https://ifconfig.me
   ```

   Deve retornar o IP público da máquina hospedeira.

## Como funciona

```
[Cliente/curl] --> 127.0.0.1:10001 no servidor Linux
                        |
                        | túnel SSH reverso (-R)
                        v
    [Hospedeiro Windows/Linux: SOCKS5 local 127.0.0.1:1080]
                        |
                        +--> internet da máquina hospedeira
                        ^
                        | P2P via Iroh (ProxyCommand "iroh-ssh proxy <EndpointId>")
                        v
                  sshd local no servidor Linux
```

1. Na máquina hospedeira, o cliente sobe um **proxy SOCKS5 local** em
   `127.0.0.1:1080` e abre **um único processo `ssh`** com:
   - no Windows, `tunnel.ps1` implementa o SOCKS5 em C#/.NET embutido no
     próprio script (sem dependências extras) e usa `ssh.exe`;
   - no Linux, `tunnel.sh` inicia `socks5.py` (Python 3, só biblioteca
     padrão) e usa o `ssh` do OpenSSH Client;
   - `ProxyCommand` apontando para `iroh-ssh proxy <EndpointId>` (quando o
     convite é P2P), que conecta o `ssh` ao `sshd` local do servidor pela
     rede P2P Iroh;
   - `-R <porta_remota>:127.0.0.1:1080` (encaminha a porta remota até o
     SOCKS5 local).
2. No servidor, cada máquina tem um usuário SSH **restrito** (sem shell,
   sem exec, somente port-forward) e uma porta fixa e exclusiva, escutando
   apenas em `localhost` (`GatewayPorts no`).
3. Para usar o proxy de uma máquina específica, aponte seu cliente para
   `socks5h://127.0.0.1:<porta_daquela_maquina>` no servidor.

> O `-D` do OpenSSH **não** é usado porque ele faz o tráfego sair pelo
> servidor SSH, não pela máquina hospedeira. O SOCKS5 local garante que o
> egresso seja pela internet da máquina hospedeira.

### Auto-registro

- No servidor, o `iroh-ssh` roda como serviço systemd (`remote-proxy-iroh`)
  com uma **identidade persistente** (Endpoint ID) e expõe apenas o `sshd`
  local. No modo P2P, o serviço HTTPS de inscrição escuta somente em
  `127.0.0.1:8443`.
- O convite contém o Endpoint ID, um token e uma **chave SSH de inscrição
  restrita** (`rpenroll`). Essa chave só pode abrir um encaminhamento local
  para a porta de inscrição; não dá shell nem acesso a mais nada.
- O `setup.ps1` (Windows) ou `setup.sh` (Linux) grava essa chave em um
  arquivo temporário restrito e, no modo P2P, baixa antes o `iroh-ssh` (com
  SHA-256 conferido). Em seguida usa a chave para encaminhar o HTTPS de
  inscrição (pelo túnel P2P ou direto), envia a chave pública da máquina e o
  nome do computador ao servidor (validando o certificado por fingerprint
  fixado) e apaga a chave temporária.
- O servidor cria o usuário restrito, escolhe a próxima porta livre e devolve
  usuário e porta. O cliente grava a configuração e conecta (via Iroh no modo
  P2P, ou direto ao `sshd` no modo HTTPS direto), agora com a chave SSH
  exclusiva da máquina.
- Nada precisa ser copiado nem executado no servidor por máquina.

## Estrutura

```
remote-proxy-tool/
├── windows/
│   ├── setup.ps1            <- setup do cliente Windows (rodar via iex)
│   └── tunnel.ps1           <- daemon do túnel + SOCKS5 local (C#/.NET)
├── linux/
│   ├── setup.sh             <- setup do cliente Linux (curl | bash)
│   ├── tunnel.sh            <- daemon do túnel no Linux (bash + OpenSSH)
│   └── socks5.py            <- SOCKS5 local em Python 3 (stdlib)
├── server/
│   ├── remote-proxy.sh      <- script único: setup / invite / windows / linux / add / list / remove
│   ├── sshd_tunnel.conf     <- referência do trecho de config do sshd
│   ├── provision_host.sh    <- wrapper legado para "remote-proxy add"
│   ├── list_hosts.sh        <- wrapper legado para "remote-proxy list"
│   └── remove_host.sh       <- wrapper legado para "remote-proxy remove"
├── docs/
│   └── gerando_chaves.md    <- como as chaves são geradas e rotacionadas
└── .github/workflows/
    └── windows-e2e.yml      <- teste E2E manual no Windows (PowerShell 5.1 e 7)
```

## Servidor Linux

A instalação altera serviços do sistema, SSH e firewall, então **todos os
comandos `remote-proxy` do servidor devem ser executados como `root`** (por
exemplo, numa sessão aberta com `sudo -i`).

Baixe e execute o instalador:

```bash
curl -fsSL https://raw.githubusercontent.com/lnyzz/remote-proxy-tool/main/server/remote-proxy.sh -o /tmp/remote-proxy.sh
bash /tmp/remote-proxy.sh setup
```

Com o repositório clonado, use `./server/remote-proxy.sh setup`.

O `setup` faz tudo sozinho e pode ser rodado de novo sem duplicar nada:

- instala o OpenSSH Server, Python 3 e `openssl` se faltarem (apt, pacman,
  dnf, yum, zypper, apk);
- cria o grupo `tunnelusers`;
- injeta/atualiza um bloco gerenciado no final do `/etc/ssh/sshd_config`
  (faz backup antes e valida com `sshd -t`; se falhar, restaura o backup),
  incluindo as restrições do usuário de inscrição `rpenroll`;
- gera chaves de host que estiverem faltando (`ssh-keygen -A`);
- habilita e inicia/recarrega o serviço `sshd` ou `ssh`;
- baixa o binário `iroh-ssh` v0.2.12 (x86_64 ou aarch64) com **SHA-256
  fixado no script**, cria o usuário de sistema `rptiroh`, gera a
  identidade persistente em `/etc/tunnel-tool/iroh` e instala o serviço
  systemd **`remote-proxy-iroh.service`**;
- gera certificado TLS autoassinado, token de inscrição, a chave SSH de
  inscrição e instala o serviço systemd **`remote-proxy-enroll.service`**
  (escutando em `127.0.0.1:8443` quando o Iroh está ativo);
- libera somente a porta SSH no `ufw`/`firewalld` se algum deles estiver
  ativo (a porta de inscrição **não** é aberta no modo P2P);
- instala o comando `remote-proxy` em `/usr/local/bin/remote-proxy`;
- mostra o resumo do servidor e a visão geral descrita abaixo.

Se o servidor não conseguir baixar/executar o `iroh-ssh` (por exemplo,
arquitetura não suportada), o setup cai automaticamente no
[modo direto HTTPS](#modo-direto-https-fallback-sem-iroh), escutando a
inscrição em `0.0.0.0:8443` e liberando essa porta no firewall.

Arquivos criados no servidor:

| Caminho | Conteúdo |
|---|---|
| `/etc/tunnel-tool/enroll/enroll.env` | porta, bind, token, host, fingerprint, limite de máquinas e Endpoint Iroh (modo 600) |
| `/etc/tunnel-tool/enroll/cert.pem`, `key.pem` | certificado TLS autoassinado e chave |
| `/etc/tunnel-tool/enroll/enroll_ssh_key`, `.pub` | chave SSH do usuário restrito de inscrição `rpenroll` (privada modo 600) |
| `/etc/tunnel-tool/iroh/irohssh_ed25519*` | identidade persistente do nó Iroh (Endpoint ID estável) |
| `/usr/local/bin/iroh-ssh` | binário `iroh-ssh` v0.2.12 (checksum verificado) |
| `/usr/local/lib/remote-proxy/enroll_server.py` | servidor HTTPS de inscrição |
| `/etc/systemd/system/remote-proxy-enroll.service` | unit systemd do HTTPS de inscrição |
| `/etc/systemd/system/remote-proxy-iroh.service` | unit systemd do endpoint Iroh |
| `/etc/tunnel-tool/hosts/*.conf` | registro das máquinas provisionadas |

### Visão geral: `remote-proxy` sem argumentos

Rodar `remote-proxy` sozinho (ou `remote-proxy status`) mostra, nesta ordem:

```
Windows e Linux (P2P via Iroh)
  Execute uma vez, na máquina escolhida como proxy:

  Windows (PowerShell):
  $env:REMOTE_PROXY_INVITE='eyJ2Ijoy...'; iex (irm https://raw.githubusercontent.com/lnyzz/remote-proxy-tool/main/windows/setup.ps1)

  Linux (bash):
  curl -fsSL https://raw.githubusercontent.com/lnyzz/remote-proxy-tool/main/linux/setup.sh | REMOTE_PROXY_INVITE='eyJ2Ijoy...' bash

  Não precisa de IP público nem de port forwarding.

Proxy
  Cada máquina conectada abre um SOCKS5 neste servidor (127.0.0.1:<porta>).
  O tráfego sai pela internet da máquina hospedeira (Windows ou Linux). Portas: remote-proxy list

  curl --socks5-hostname 127.0.0.1:10001 https://ifconfig.me
  export ALL_PROXY=socks5h://127.0.0.1:10001

  Use socks5h (e --socks5-hostname) para resolver DNS pela máquina hospedeira.

Máquinas
  2 máquinas cadastradas, 1 online.

Comandos
  remote-proxy list                 máquinas e status
  remote-proxy invite --rotate      novo convite (invalida os anteriores)
  remote-proxy add <nome> [porta]   cadastro manual, sem convite
  remote-proxy remove <nome>        remove uma máquina
```

Os exemplos da seção `Proxy` usam a porta da primeira máquina online (ou da
primeira cadastrada; sem máquinas, aparece `<porta>`). Para ver só o comando
do Windows, use `remote-proxy windows`; para ver só o do Linux, use
`remote-proxy linux`.

### Saída do terminal

A saída é minimalista: texto simples em seções, sem símbolos decorativos.
A única cor é a dos comandos que você deve copiar (no servidor, o convite;
no Windows, os comandos `-Status` e `-Stop`; no Linux, os comandos
destacados pelo `setup.sh`). As cores são desativadas quando a saída é
redirecionada ou quando `NO_COLOR` está definido.

- Erros aparecem como `erro: ...`, avisos como `aviso: ...`, e a correção
  sugerida como `dica: ...`.
- Para ver detalhes extras durante um diagnóstico, defina
  `REMOTE_PROXY_VERBOSE=1` antes do comando (vale para servidor, Windows e
  Linux).

## Cliente Windows

### Automático, uma linha (recomendado)

No servidor, rode `remote-proxy` (ou `remote-proxy windows`) para obter a
linha do convite para Windows:

```powershell
$env:REMOTE_PROXY_INVITE='eyJ2IjoyLCJpIjoi...'; iex (irm https://raw.githubusercontent.com/lnyzz/remote-proxy-tool/main/windows/setup.ps1)
```

No PowerShell da máquina Windows (usuário normal, não precisa de admin),
cole e execute essa linha. O script:

1. verifica o OpenSSH Client (tenta instalar o recurso do Windows se faltar);
2. baixa/instala o `tunnel.ps1` em `%USERPROFILE%\.tunnel-tool\`;
3. quando o convite é P2P, baixa o `iroh-ssh.exe` v0.2.12 para
   `%USERPROFILE%\.tunnel-tool\` e confere o SHA-256 fixado no script;
4. gera uma chave `ed25519` exclusiva em `%USERPROFILE%\.ssh\tunnel_key`
   (se ainda não existir);
5. usa a chave restrita de inscrição do convite para abrir um túnel local
   (via Iroh no modo P2P, ou direto no modo HTTPS direto) até o HTTPS de
   inscrição do servidor, envia a chave pública da máquina e o nome do
   computador (validando o certificado por fingerprint fixado) e apaga a
   chave temporária;
6. o servidor cria o usuário `tun_<hostname>` e escolhe a próxima porta
   livre (`10001`, `10002`, ...);
7. grava `config.json` (incluindo `IrohEndpointId` e `IrohExePath`), cria o
   atalho na pasta Startup do Windows e inicia o túnel em segundo plano com
   **reconexão automática**;
8. mostra o resumo: usuário SSH, estado do túnel, SOCKS5 local, porta no
   servidor, comandos de teste, caminho dos logs e os comandos de status e
   parada.

Nenhum comando precisa ser executado no servidor por máquina e o Windows
não precisa de IP público nem de porta de entrada liberada. O convite pode
ser usado em várias máquinas; máquinas com o mesmo nome de computador
recebem sufixo (`_2`, `_3`, ...) e porta própria.

### Alternativa manual (sem convite)

Se preferir não usar convite (ou se nem Iroh nem a porta de inscrição
estiverem disponíveis), rode no Windows:

```powershell
iex (irm https://raw.githubusercontent.com/lnyzz/remote-proxy-tool/main/windows/setup.ps1)
```

O script pergunta host/IP do servidor, usuário SSH (`tun_<COMPUTERNAME>`),
porta SSH e porta remota exclusiva (ex.: `10001`), gera a chave, inicia o
túnel em modo de reconexão (SSH direto, sem Iroh) e **copia para a área de
transferência** o comando exato para autorizar a máquina. Rode esse comando
uma vez no servidor:

```bash
remote-proxy add <hostname> <porta> '<chave-publica>'
```

Exemplo:

```bash
remote-proxy add notebook-casa 10001 'ssh-ed25519 AAAA... tunnel-notebook-casa'
```

Para o servidor escolher a próxima porta livre, use `auto` (a chave pode vir
de um arquivo `.pub`):

```bash
remote-proxy add notebook-casa auto /tmp/notebook-casa_key.pub
```

Assim que a chave for cadastrada, o túnel conecta sozinho (o cliente já fica
reconectando a cada ~10 s). Nesse modo o Windows precisa alcançar o `sshd`
do servidor (IP público/port forwarding ou VPN).

### Gerenciando o cliente

```powershell
# Status
powershell -ExecutionPolicy Bypass -File "$env:USERPROFILE\.tunnel-tool\tunnel.ps1" -Status

# Parar (o atalho de autostart continua)
powershell -ExecutionPolicy Bypass -File "$env:USERPROFILE\.tunnel-tool\tunnel.ps1" -Stop

# Ver logs
Get-Content "$env:USERPROFILE\.tunnel-tool\tunnel.log" -Tail 30
```

Para parar e remover o autostart (mantendo arquivos e chave):

```powershell
& ([scriptblock]::Create((irm https://raw.githubusercontent.com/lnyzz/remote-proxy-tool/main/windows/setup.ps1))) -Uninstall
```

Arquivos no Windows:

- configuração: `%USERPROFILE%\.tunnel-tool\config.json`
- binário P2P: `%USERPROFILE%\.tunnel-tool\iroh-ssh.exe`
- logs: `%USERPROFILE%\.tunnel-tool\tunnel.log` e `ssh.log`
- autostart: atalho `remote-proxy-tool.lnk` na pasta Startup do usuário
- chave: `%USERPROFILE%\.ssh\tunnel_key`

#### Parâmetros do `setup.ps1`

| Parâmetro / variável | Descrição |
|---|---|
| `-Invite` / `REMOTE_PROXY_INVITE` | código do convite (ativa o auto-registro) |
| `-LocalSocksPort` / `TUNNEL_LOCAL_SOCKS_PORT` | porta SOCKS5 local no Windows (padrão `1080`) |
| `-NoStartup` | não cria o atalho de autostart |
| `-NoStart` | não inicia o túnel ao final (apenas configura/registra) |
| `-NonInteractive` | falha em vez de perguntar valores ausentes |
| `-Uninstall` | para o túnel e remove o atalho de autostart |
| `-ServerHost`, `-ServerUser`, `-SshPort`, `-RemotePort` | valores do modo manual (também `TUNNEL_SERVER_HOST` e `TUNNEL_SERVER_USER`) |
| `-KeyPath`, `-InstallDir` | caminhos alternativos da chave e da pasta de instalação |
| `-RepoBase` / `REMOTE_PROXY_REPO` | URL base alternativa para baixar o `tunnel.ps1` |
| `-IrohExe` / `REMOTE_PROXY_IROH_EXE` | usa um `iroh-ssh` local em vez de baixar (avançado/testes; no Windows o padrão é baixar com checksum) |
| `REMOTE_PROXY_VERBOSE=1` | mostra detalhes adicionais |

No modo convite, host, porta SSH, usuário e porta remota vêm do servidor;
use `-LocalSocksPort` se a porta `1080` já estiver em uso no Windows.

## Cliente Linux

O cliente Linux tem paridade com o cliente Windows: auto-registro por
convite (P2P via Iroh ou HTTPS direto), modo manual, túnel SSH reverso com
SOCKS5 local, reconexão automática, autostart e gerenciamento por linha de
comando. Rode como **usuário normal** (não precisa de `root`); a instalação
fica em `~/.tunnel-tool`.

Pré-requisitos: `bash`, OpenSSH Client (`ssh` e `ssh-keygen`) e `python3`
(para o SOCKS5 local e a validação TLS/JSON). O download usa `curl`, `wget`
ou o próprio Python 3. O `iroh-ssh` Linux tem binários oficiais para
`x86_64` e `aarch64` (com SHA-256 fixado no `setup.sh`); em outras
arquiteturas, use o modo manual ou o modo direto HTTPS.

### Automático, uma linha (recomendado)

No servidor, rode `remote-proxy` (ou `remote-proxy linux`) para obter a
linha do convite:

```bash
curl -fsSL https://raw.githubusercontent.com/lnyzz/remote-proxy-tool/main/linux/setup.sh | REMOTE_PROXY_INVITE='eyJ2IjoyLCJpIjoi...' bash
```

Na máquina Linux, cole e execute essa linha no terminal. O script:

1. verifica `ssh`, `ssh-keygen` e `python3` (mostra o comando de instalação
   adequado ao gerenciador de pacotes se faltar algum);
2. baixa/instala o `tunnel.sh` e o `socks5.py` em `~/.tunnel-tool/`;
3. baixa o `iroh-ssh` v0.2.12 para `~/.tunnel-tool/iroh-ssh` e confere o
   SHA-256 fixado no script (quando o convite é P2P);
4. gera uma chave `ed25519` exclusiva em `~/.ssh/tunnel_key` (modo 600; se
   ainda não existir);
5. usa a chave restrita de inscrição do convite para abrir um túnel local
   (via Iroh no modo P2P, ou direto no modo HTTPS direto) até o HTTPS de
   inscrição do servidor, envia a chave pública da máquina e o nome do
   computador (validando o certificado por fingerprint fixado) e apaga a
   chave temporária;
6. o servidor cria o usuário `tun_<hostname>` e escolhe a próxima porta
   livre (`10001`, `10002`, ...);
7. grava `~/.tunnel-tool/config.env` (incluindo `IROH_ENDPOINT_ID` e
   `IROH_EXE_PATH` quando for P2P), configura o autostart via systemd de
   usuário (`~/.config/systemd/user/remote-proxy-tool.service`, com
   `loginctl enable-linger` quando possível) e inicia o túnel em segundo
   plano com **reconexão automática**;
8. mostra o resumo: usuário SSH, estado do túnel, SOCKS5 local, porta no
   servidor, comandos de teste, caminho dos logs e os comandos de status e
   parada.

Nenhum comando precisa ser executado no servidor por máquina e a máquina
Linux não precisa de IP público nem de porta de entrada liberada. O convite
pode ser usado em várias máquinas; máquinas com o mesmo hostname recebem
sufixo (`_2`, `_3`, ...) e porta própria.

Se o systemd de usuário não estiver disponível (container, WSL sem systemd,
etc.), o `setup.sh` avisa, não configura autostart e inicia o túnel em
segundo plano com `setsid`; nesse caso, inicie-o novamente após reiniciar a
máquina com `~/.tunnel-tool/tunnel.sh`.

### Alternativa manual (sem convite)

Se preferir não usar convite (ou se nem Iroh nem a porta de inscrição
estiverem disponíveis), rode no Linux:

```bash
curl -fsSL https://raw.githubusercontent.com/lnyzz/remote-proxy-tool/main/linux/setup.sh | bash
```

O script pergunta host/IP do servidor, usuário SSH (`tun_<hostname>`), porta
SSH e porta remota exclusiva (ex.: `10001`), gera a chave, inicia o túnel em
modo de reconexão (SSH direto, sem Iroh) e mostra o comando exato para
autorizar a máquina. Rode esse comando uma vez no servidor:

```bash
remote-proxy add <hostname> <porta> '<chave-publica>'
```

Exemplo:

```bash
remote-proxy add notebook-casa 10001 'ssh-ed25519 AAAA... tunnel-notebook-casa'
```

Para o servidor escolher a próxima porta livre, use `auto` (a chave pode vir
de um arquivo `.pub`, por exemplo `~/.ssh/tunnel_key.pub`):

```bash
remote-proxy add notebook-casa auto ~/.ssh/tunnel_key.pub
```

Assim que a chave for cadastrada, o túnel conecta sozinho (o cliente já fica
reconectando a cada ~10 s). Nesse modo a máquina Linux precisa alcançar o
`sshd` do servidor (IP público/port forwarding ou VPN).

### Gerenciando o cliente

```bash
# Status
~/.tunnel-tool/tunnel.sh --status

# Parar (o autostart continua configurado)
~/.tunnel-tool/tunnel.sh --stop

# Ver logs
tail -n 30 ~/.tunnel-tool/tunnel.log

# Serviço systemd de usuário (quando usado)
systemctl --user status remote-proxy-tool.service
journalctl --user -u remote-proxy-tool.service
```

Para parar e remover o autostart (mantendo arquivos e chave):

```bash
curl -fsSL https://raw.githubusercontent.com/lnyzz/remote-proxy-tool/main/linux/setup.sh | bash -s -- --uninstall
```

Se a instalação usou `--install-dir` ou `--key-path` alternativos, informe os
mesmos caminhos no `--uninstall`.

Arquivos no Linux:

- configuração: `~/.tunnel-tool/config.env`
- binário P2P: `~/.tunnel-tool/iroh-ssh`
- scripts: `~/.tunnel-tool/tunnel.sh` e `~/.tunnel-tool/socks5.py`
- logs: `~/.tunnel-tool/tunnel.log`, `ssh.log` e `socks.log`
- autostart: `~/.config/systemd/user/remote-proxy-tool.service` (systemd de
  usuário; se rodar como root, `/etc/systemd/system/remote-proxy-tool.service`)
- chave: `~/.ssh/tunnel_key` (privada, modo 600) e `~/.ssh/tunnel_key.pub`

#### Parâmetros do `setup.sh`

| Parâmetro / variável | Descrição |
|---|---|
| `--invite` / `REMOTE_PROXY_INVITE` | código do convite (ativa o auto-registro) |
| `--server-host`, `--server-user`, `--ssh-port`, `--remote-port` | valores do modo manual (também `TUNNEL_SERVER_HOST` e `TUNNEL_SERVER_USER`) |
| `--local-socks-port` / `TUNNEL_LOCAL_SOCKS_PORT` | porta SOCKS5 local no Linux (padrão `1080`) |
| `--key-path`, `--install-dir` | caminhos alternativos da chave e da pasta de instalação |
| `--repo-base` / `REMOTE_PROXY_REPO` | URL base alternativa para baixar os scripts |
| `--iroh-exe` / `REMOTE_PROXY_IROH_EXE` | usa um `iroh-ssh` local em vez de baixar (avançado/testes) |
| `--no-startup` | não configura o autostart systemd |
| `--no-start` | não inicia o túnel ao final (apenas configura/registra) |
| `--non-interactive` | falha em vez de perguntar valores ausentes |
| `--uninstall` | para o túnel e remove o autostart |
| `REMOTE_PROXY_VERBOSE=1` | mostra detalhes adicionais |

No modo convite, host, porta SSH, usuário e porta remota vêm do servidor;
use `--local-socks-port` se a porta `1080` já estiver em uso no Linux.

## Usando o proxy

Com o túnel da máquina `winclient` ativo (porta 10001), no servidor:

```bash
curl --socks5-hostname 127.0.0.1:10001 https://ifconfig.me
export ALL_PROXY=socks5h://127.0.0.1:10001
```

Isso retorna o IP público da conexão de internet da máquina hospedeira. Use
`socks5h` (ou `--socks5-hostname`) para que o DNS também seja resolvido pela
máquina hospedeira. Em navegadores, configure proxy SOCKS5 `127.0.0.1:10001`
com DNS remoto. Substitua `10001` pela porta da máquina desejada
(`remote-proxy list`).

## Gerenciando máquinas

```bash
remote-proxy list
```

```
HOSTNAME             SOCKS5             STATUS    USUÁRIO
winclient            127.0.0.1:10001    online    tun_winclient
notebook-casa        127.0.0.1:10002    offline   tun_notebookcasa
```

`online` significa que a porta remota está escutando em loopback no servidor.

| Comando | O que faz |
|---|---|
| `remote-proxy` / `status` | visão geral: convite, uso do proxy, máquinas e comandos |
| `remote-proxy windows` | mostra só o comando PowerShell para uma nova máquina Windows |
| `remote-proxy linux` | mostra só o comando bash para uma nova máquina Linux |
| `remote-proxy list` | lista máquinas, SOCKS5 e status |
| `remote-proxy add <hostname> [porta\|auto] [arquivo.pub\|-]` | cadastra uma máquina manualmente |
| `remote-proxy remove <hostname\|usuario>` | remove uma máquina |
| `remote-proxy invite [opções] [host]` | mostra ou rotaciona o convite |
| `remote-proxy setup` | reaplica/atualiza a configuração do servidor |

- `add` sem arquivo `.pub` lê a chave da entrada padrão (ou pede para colar).
- `remove` encerra processos do usuário e apaga o usuário SSH, a home e o
  registro.
- Reaproveitar a mesma chave pública em duas máquinas é bloqueado.
- Re-adicionar o mesmo hostname com uma chave nova substitui a chave antiga
  (rotação) e encerra sessões antigas desse usuário.

## Convite

### Rotacionar

O convite contém o token e a chave SSH de inscrição. Se ele vazar ou você
quiser invalidar convites antigos:

```bash
remote-proxy invite --rotate
```

Isso gera um token novo, **rotaciona a chave SSH de inscrição** (encerrando
sessões `rpenroll` ativas), reinicia o serviço de inscrição e mostra a nova
linha. Os convites antigos passam a falhar (HTTP 403 para token antigo e
chave de inscrição recusada pelo sshd). As máquinas já registradas continuam
funcionando: a autorização delas é a chave SSH própria em `authorized_keys`,
não o convite.

> Como a chave de inscrição é rotacionada, para cadastrar uma máquina nova ou
> reconfigurar uma existente você precisa do convite novo.

### Rotação seletiva (manter algumas máquinas e remover outras)

Junto com `--rotate`, você escolhe quais máquinas continuam registradas. As
mantidas **não perdem a chave, a porta nem o túnel ativo**; as deixadas de
fora são removidas (túnel encerrado, usuário SSH, home e registro apagados).

```bash
# Tem 3 máquinas (maq1, maq2, maq3) e quer manter 2
remote-proxy invite --rotate --keep maq1,maq2

# Ou remova só as indesejadas, mantendo o resto
remote-proxy invite --rotate --revoke maq3
```

- `--keep` (ou `--manter`) recebe uma lista separada por vírgulas (ou repita
  a opção) e remove todas as máquinas que não estejam na lista.
- `--revoke` (ou `--remover`) recebe uma lista e remove apenas essas máquinas.
- Os nomes aceitam o hostname ou o usuário (`tun_maq3`).
- `--keep` e `--revoke` não podem ser usados juntos e exigem `--rotate`.
- A validação das listas acontece **antes** de rotacionar token e chave: se
  algum nome não existir, nada é alterado.
- Para uma máquina removida voltar, rode o setup nela com um convite válido
  (uma nova porta será escolhida se a antiga tiver sido liberada).

### Limite de máquinas

Por padrão o servidor aceita até **10 máquinas cadastradas**. O limite
protege contra alguém com o convite criar usuários e portas em massa. Uma
máquina já cadastrada continua podendo rotacionar a própria chave mesmo com
o limite atingido; o limite vale para novos cadastros.

```bash
# Altera o limite (1 a 1000) sem rotacionar o convite nem desconectar nada
remote-proxy invite --max-hosts 20

# Ou no próximo setup
REMOTE_PROXY_MAX_HOSTS=20 remote-proxy setup
```

Ao atingir o limite, o `/enroll` responde HTTP 403
(`limite de máquinas cadastradas atingido (N)`) para máquinas novas.

### Trocar o host do convite

No modo direto, para mostrar um domínio em vez do IP detectado:

```bash
remote-proxy invite meu.dominio.com
```

No modo P2P Iroh o convite usa o Endpoint ID, não o host/IP do servidor.

## Modo direto HTTPS (fallback, sem Iroh)

Se o servidor não puder usar Iroh (arquitetura sem binário ou bloqueio de
UDP/QUIC) e você puder expor a porta `8443/tcp` para a máquina hospedeira,
o setup usa o convite **v1** (HTTPS direto):

- o serviço de inscrição escuta em `0.0.0.0:8443`;
- o cliente (Windows ou Linux) envia a inscrição diretamente para
  `https://<servidor>:8443/enroll` com token e certificado fixado;
- o túnel SSH reverso conecta direto no `sshd` do servidor
  (`<host>:<porta SSH>`), usando a chave exclusiva da máquina.

Nesse modo, libere `8443/tcp` e a porta SSH no firewall/NAT.

## Variáveis de ambiente do servidor

| Variável | Descrição |
|---|---|
| `REMOTE_PROXY_ENROLL_BIND` | força o endereço de bind da inscrição (`127.0.0.1` ou `0.0.0.0`) |
| `REMOTE_PROXY_ENROLL_HOST` | host/IP mostrado no convite do modo direto |
| `REMOTE_PROXY_ENROLL_PORT` | porta do HTTPS de inscrição (padrão `8443`) |
| `REMOTE_PROXY_MAX_HOSTS` | limite de máquinas no próximo `setup` (padrão `10`; 1 a 1000) |
| `REMOTE_PROXY_REPO_BASE` | URL base alternativa dos scripts mostrada no convite |
| `REMOTE_PROXY_SSHD_CONFIG` | caminho alternativo do `sshd_config` |
| `REMOTE_PROXY_SSH_SERVICE` | nome da unit systemd do sshd, se a detecção automática falhar |
| `REMOTE_PROXY_VERBOSE=1` | mostra detalhes adicionais |

## Personalizando a URL do GitHub

Os scripts usam por padrão:

```
https://raw.githubusercontent.com/lnyzz/remote-proxy-tool/main
```

Se publicar em outro usuário, repositório ou branch, troque:

- `REPO_RAW_BASE` em `server/remote-proxy.sh` (ou defina
  `REMOTE_PROXY_REPO_BASE` ao rodar o setup);
- o valor padrão de `$RepoBase` em `windows/setup.ps1` (ou defina
  `REMOTE_PROXY_REPO`);
- o valor padrão de `REPO_BASE` em `linux/setup.sh` (ou defina
  `REMOTE_PROXY_REPO` ou passe `--repo-base`).

## Segurança

- Cada máquina usa uma **chave própria** (`ed25519`); chave reutilizada em
  outra máquina é recusada.
- O binário `iroh-ssh` do servidor (x86_64/aarch64), o `iroh-ssh.exe` do
  Windows e o `iroh-ssh` do Linux (x86_64/aarch64) têm **SHA-256 fixado**
  nos scripts; download com checksum divergente é abortado.
- O `iroh-ssh` no servidor roda como usuário de sistema sem login
  (`rptiroh`) e só encaminha conexões para o `sshd` local; não expõe nenhum
  outro serviço.
- No modo P2P, o serviço de inscrição escuta apenas em `127.0.0.1:8443`; no
  cliente (Windows ou Linux) o acesso é feito via túnel SSH local usando a
  chave de inscrição.
- A chave SSH de inscrição (`rpenroll`) é restrita duas vezes:
  `authorized_keys` com `restrict,port-forwarding,permitopen="127.0.0.1:8443"`
  e bloco `Match User rpenroll` no `sshd_config` com `ForceCommand nologin`,
  sem TTY/X11/agent forwarding, `AllowTcpForwarding local` e
  `PermitOpen 127.0.0.1:8443`. Ela não abre shell nem acessa outros hosts.
- O serviço de inscrição só aceita POST em `/enroll` com o token do convite
  (comparação em tempo constante), corpo limitado e rate limit por IP
  (20 falhas de token em 5 minutos → HTTP 429).
- O cliente valida o certificado TLS por **fingerprint SHA-256 fixado** no
  convite (não depende de CA pública); o token e a chave pública não
  trafegam sem TLS.
- O endpoint de inscrição só aceita uma chave pública em formato válido,
  deriva o hostname/usuário com validação e chama o `remote-proxy add`;
  nunca executa conteúdo enviado pelo cliente.
- O cadastro de novas máquinas é limitado (padrão 10, máximo 1000; ajustável
  com `invite --max-hosts N`).
- `invite --rotate` invalida token e chave de inscrição antigos sem
  desconectar as máquinas mantidas; `--keep`/`--revoke` removem as demais.
- O usuário SSH de cada máquina é restrito via `authorized_keys`:
  `restrict,port-forwarding,permitlisten="localhost:<porta>"` — sem shell,
  sem SFTP, sem exec, e só pode abrir a porta autorizada.
- No `sshd_config`, `Match Group tunnelusers` aplica
  `AllowTcpForwarding remote`, `PermitOpen none`, `PermitTTY no` e
  `ForceCommand nologin`; `GatewayPorts no` garante bind apenas em loopback.
- Os clientes Windows e Linux nunca abrem porta de entrada pública; o SOCKS5
  local escuta apenas em `127.0.0.1` e a conexão SSH é sempre de saída.
- A chave privada no Windows recebe ACL restrita (`icacls`) e no Linux fica
  em `~/.ssh/tunnel_key` com modo `600`; a chave temporária de inscrição
  também é restrita (modo `600` no Linux) e apagada ao final.
- O setup do servidor faz backup do `sshd_config` antes de alterar e restaura
  se a validação falhar.
- Tokens e chaves privadas ficam somente no servidor (root, modo 600) e nas
  máquinas hospedeiras; os scripts públicos do GitHub não contêm segredos.

## Limitações

- No modo P2P Iroh, o servidor e a máquina hospedeira (Windows ou Linux)
  precisam sair para a internet em UDP/QUIC. Redes que bloqueiam todo UDP de
  saída podem impedir a conexão; nesse caso use o modo direto HTTPS (com
  `8443/tcp` acessível) ou o modo manual.
- O Iroh depende dos relays públicos de travessia de NAT (sem cadastro).
  Se estiverem fora do ar ou inacessíveis na sua rede, a conexão pode falhar
  temporariamente e o cliente tenta reconectar a cada ~10 s.
- O convite é compartilhado entre as máquinas que você registrar: quem o
  tiver consegue criar usuários SSH restritos até o limite de máquinas ou até
  você rodar `remote-proxy invite --rotate`. Trate o convite como segredo.
- Se duas máquinas usarem o mesmo nome de computador (hostname), a segunda
  recebe sufixo (`_2`, `_3`, ...) automaticamente.
- Recomenda-se `fail2ban` no servidor para mitigar brute-force no SSH.
- No Linux, o autostart usa o systemd de usuário; sem ele (containers, WSL
  sem systemd), o túnel roda em segundo plano, mas precisa ser iniciado
  manualmente após reiniciar a máquina.
- Para trocar a chave de uma máquina, apague `%USERPROFILE%\.ssh\tunnel_key*`
  no Windows ou `~/.ssh/tunnel_key*` no Linux (parando antes o túnel com
  `tunnel.sh --stop`) e rode o setup novamente com um convite válido; o
  servidor mantém a mesma porta e revoga a chave antiga.

Detalhes sobre as chaves em [docs/gerando_chaves.md](docs/gerando_chaves.md).
