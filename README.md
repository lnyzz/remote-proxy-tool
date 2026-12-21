# remote-proxy-tool

Ferramenta pessoal para usar suas próprias máquinas Windows como proxies
SOCKS5 acessíveis a partir do seu servidor Linux, via túnel SSH reverso.
O tráfego do proxy **sai pela conexão de internet da máquina Windows**.

Sem cadastro, sem serviço de terceiros e sem porta de entrada exposta nas
máquinas Windows.

> Uso exclusivamente pessoal, nas suas próprias máquinas e redes.
> Cada máquina usa uma chave SSH própria e só pode abrir a porta remota
> que você autorizou para ela.

## Como funciona

```
[Cliente/curl] --> 127.0.0.1:10001 no servidor Linux
                        |
                        | túnel SSH reverso (-R)
                        v
             [Windows: SOCKS5 local 127.0.0.1:1080] --> internet da máquina Windows
```

1. No Windows, o `tunnel.ps1` sobe um **proxy SOCKS5 local** em
   `127.0.0.1:1080` (implementado em C#/.NET embutido no próprio script,
   sem dependências extras) e abre **um único processo `ssh.exe`** com:
   - `-R <porta_remota>:127.0.0.1:1080` (encaminha a porta remota até o
     SOCKS5 local).
2. No servidor, cada máquina tem um usuário SSH **restrito** (sem shell,
   sem exec, somente port-forward) e uma porta fixa e exclusiva, escutando
   apenas em `localhost` (`GatewayPorts no`).
3. Para usar o proxy de uma máquina específica, aponte seu cliente para
   `socks5h://127.0.0.1:<porta_daquela_maquina>` no servidor.

> Importante: o `-D` do OpenSSH **não** é usado porque ele faz o tráfego
> sair pela máquina errada (pelo servidor SSH, não pelo Windows). O SOCKS5
> local embutido garante que o egresso seja pela internet do Windows.

## Estrutura

```
remote-proxy-tool/
├── windows/
│   ├── setup.ps1            <- setup turnkey do cliente (rodar via iex)
│   └── tunnel.ps1           <- daemon do tunel + SOCKS5 local
├── server/
│   ├── remote-proxy.sh      <- script unico: setup / add / list / remove
│   ├── sshd_tunnel.conf     <- referencia do trecho de config do sshd
│   ├── provision_host.sh    <- wrapper legado para "remote-proxy add"
│   ├── list_hosts.sh        <- wrapper legado para "remote-proxy list"
│   └── remove_host.sh       <- wrapper legado para "remote-proxy remove"
└── docs/
    └── gerando_chaves.md    <- como as chaves sao geradas
```

## Instalação — Servidor Linux (um único script)

```bash
curl -fsSL https://raw.githubusercontent.com/lnyzz/remote-proxy-tool/main/server/remote-proxy.sh -o /tmp/remote-proxy.sh
sudo bash /tmp/remote-proxy.sh setup
```

Ou, se já tiver o repositório clonado/baixado:

```bash
sudo ./server/remote-proxy.sh setup
```

O `setup` faz tudo sozinho (e pode ser rodado de novo sem duplicar nada):

- instala o OpenSSH Server se não existir (apt, pacman, dnf, yum, zypper, apk);
- cria o grupo `tunnelusers`;
- injeta/atualiza um bloco gerenciado no final do `/etc/ssh/sshd_config`
  (faz backup antes e valida com `sshd -t`; se falhar, restaura o backup);
- gera chaves de host que estiverem faltando (`ssh-keygen -A`);
- habilita e inicia/recarrega o serviço `sshd` ou `ssh`;
- libera a porta SSH no `ufw`/`firewalld` se algum deles estiver ativo;
- instala o comando `remote-proxy` em `/usr/local/bin/remote-proxy`.

> Requer `sudo` (ou `pkexec bash /tmp/remote-proxy.sh setup`).

## Instalação — Cliente Windows (uma linha)

No PowerShell da máquina Windows (usuário normal, não precisa de admin):

```powershell
iex (irm https://raw.githubusercontent.com/lnyzz/remote-proxy-tool/main/windows/setup.ps1)
```

O script:

1. verifica o OpenSSH Client (tenta instalar o recurso do Windows se faltar);
2. pergunta: host/IP do servidor, usuário SSH (padrão `tun_<COMPUTERNAME>`),
   porta SSH (padrão 22) e porta remota exclusiva desta máquina (ex.: `10001`);
3. instala o `tunnel.ps1` em `%USERPROFILE%\.tunnel-tool\`;
4. gera uma chave `ed25519` exclusiva em `%USERPROFILE%\.ssh\tunnel_key`
   (se ainda não existir);
5. cria um atalho na pasta Startup do Windows para iniciar o túnel oculto
   no logon;
6. inicia o túnel em segundo plano com **reconexão automática**;
7. mostra a chave pública e **copia para a área de transferência** o comando
   exato para autorizar a máquina no servidor.

### Autorizar a máquina no servidor

Rode uma única vez no servidor o comando mostrado pelo cliente:

```bash
sudo remote-proxy add <hostname> <porta> '<chave-publica>'
```

Exemplo:

```bash
sudo remote-proxy add notebook-casa 10001 'ssh-ed25519 AAAA... tunnel-notebook-casa'
```

O `<hostname>` sugerido pelo cliente é o sufixo do usuário (ex.:
`tun_notebookcasa` → hostname `notebookcasa`). A porta deve ser a mesma
que você informou no setup do cliente.

Como o cliente já está rodando em modo de reconexão (a cada ~10 s), assim
que a chave for cadastrada o túnel conecta sozinho — não precisa reiniciar
nada no Windows.

Também é possível omitir a porta no `add` para o servidor escolher a
próxima livre (10001, 10002, ...); nesse caso, use a porta escolhida no
setup do cliente:

```bash
sudo remote-proxy add notebook-casa auto /tmp/notebook-casa_key.pub
```

A chave pública também fica salva em `%USERPROFILE%\.ssh\tunnel_key.pub`
no Windows, caso queira copiá-la manualmente.

## Usando o proxy

Com o túnel da máquina `notebook-casa` ativo (porta 10001), no servidor
ou em qualquer lugar com acesso a ele:

```bash
curl --socks5-hostname 127.0.0.1:10001 https://ifconfig.me
```

Isso retorna o IP público da conexão de internet do `notebook-casa`.
Exemplo de navegador/perfil: proxy SOCKS5 `127.0.0.1:10001` (com DNS remoto).

## Gerenciando máquinas

```bash
remote-proxy list
```

```
HOSTNAME             USUARIO              PORTA    SOCKS    STATUS
----------------------------------------------------------------------------
notebook-casa        tun_notebookcasa     10001    127.0.0.1:10001 ATIVO
pc-trabalho          tun_pctrabalho       10002    127.0.0.1:10002 offline
```

```bash
sudo remote-proxy add <hostname> [porta|auto] [arquivo.pub|-]
sudo remote-proxy remove <hostname|usuario>
sudo remote-proxy setup        # reaplicar/atualizar config do servidor
```

- `add` sem arquivo `.pub` lê a chave da entrada padrão (ou pede para colar).
- `remove` encerra processos do usuário, apaga o usuário SSH, a home e o
  registro.
- Reaproveitar a mesma chave pública em duas máquinas é bloqueado.

## Gerenciando o cliente Windows

```powershell
# Status
powershell -ExecutionPolicy Bypass -File "$env:USERPROFILE\.tunnel-tool\tunnel.ps1" -Status

# Parar
powershell -ExecutionPolicy Bypass -File "$env:USERPROFILE\.tunnel-tool\tunnel.ps1" -Stop

# Ver logs
Get-Content "$env:USERPROFILE\.tunnel-tool\tunnel.log" -Tail 30
```

- Configuração: `%USERPROFILE%\.tunnel-tool\config.json`
- Logs: `%USERPROFILE%\.tunnel-tool\tunnel.log` e `ssh.log`
- Autostart: atalho `remote-proxy-tool.lnk` na pasta Startup do usuário
- Para parar o túnel: `tunnel.ps1 -Stop` (o atalho de autostart continua)
- Para parar e remover o autostart (mantendo arquivos/chave):
  ```powershell
  & ([scriptblock]::Create((irm https://raw.githubusercontent.com/lnyzz/remote-proxy-tool/main/windows/setup.ps1))) -Uninstall
  ```

### Parâmetros opcionais do setup

```powershell
& ([scriptblock]::Create((irm https://raw.githubusercontent.com/lnyzz/remote-proxy-tool/main/windows/setup.ps1))) `
    -ServerHost "meu.servidor.com" -ServerUser "tun_notebookcasa" `
    -RemotePort 10001 -SshPort 22 -LocalSocksPort 1080
```

- `-LocalSocksPort` (padrão `1080`, ou env `TUNNEL_LOCAL_SOCKS_PORT`):
  porta SOCKS5 local no Windows (escolha outra se 1080 já estiver em uso).
- `-NoStartup`: não cria o atalho de autostart.
- `-NoStart`: não inicia o túnel ao final (apenas configura e mostra a chave).
- `-NonInteractive`: falha em vez de perguntar valores ausentes.
- `-Uninstall`: para o túnel e remove o atalho de autostart.
- Variáveis de ambiente aceitas: `TUNNEL_SERVER_HOST`, `TUNNEL_SERVER_USER`,
  `REMOTE_PROXY_REPO`.

## Personalizando a URL do GitHub

Os scripts usam por padrão:

```
https://raw.githubusercontent.com/lnyzz/remote-proxy-tool/main
```

Se você publicar em outro usuário/repositório/branch, troque:

- `REPO_RAW_BASE` em `server/remote-proxy.sh` (ou defina
  `REMOTE_PROXY_REPO_BASE` ao rodar o setup);
- o valor padrão de `$RepoBase` em `windows/setup.ps1` (ou defina
  `REMOTE_PROXY_REPO`).

## Segurança — o que já está embutido

- Cada máquina usa uma **chave própria**; chave reutilizada é recusada.
- Usuário SSH de cada máquina restrito via `authorized_keys`:
  `restrict,port-forwarding,permitlisten="localhost:<porta>"` — sem shell,
  sem SFTP, sem exec, e só pode abrir a porta autorizada.
- No `sshd_config`, `Match Group tunnelusers` aplica `AllowTcpForwarding remote`,
  `PermitOpen none`, `PermitTTY no`, `ForceCommand nologin`; e
  `GatewayPorts no` garante bind apenas em loopback no servidor.
- O script Windows nunca abre porta de entrada pública; o SOCKS5 local escuta
  apenas em `127.0.0.1` e a conexão SSH é sempre de saída.
- A chave privada no Windows recebe ACL restrita (`icacls`).
- O setup do servidor faz backup do `sshd_config` antes de alterar e restaura
  se a validação falhar.

## Limitações / próximos passos

- A autorização da chave no servidor exige rodar o comando `remote-proxy add`
  uma vez (o cliente não tem como gravar a própria chave no servidor sem uma
  credencial de administrador).
- `fail2ban` no servidor para mitigar brute-force no SSH.
- Rotacionar chaves periodicamente (basta remover e adicionar o host de novo).
- Monitoramento/alerta quando uma máquina fica offline.
