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

O **auto-registro** funciona assim: o servidor expõe um pequeno serviço
HTTPS em `https://<servidor>:8443/enroll` que só aceita requisições com um
token de convite. O `setup.ps1` no Windows envia a chave pública e o nome
da máquina; o servidor cria o usuário restrito, escolhe a próxima porta
livre e devolve usuário/porta para o cliente. O cliente valida o
certificado do servidor por **fingerprint fixado (pin)** e já grava a
configuração e conecta. Nada precisa ser copiado nem rodado no servidor
por máquina.

## Estrutura

```
remote-proxy-tool/
├── windows/
│   ├── setup.ps1            <- setup turnkey do cliente (rodar via iex)
│   └── tunnel.ps1           <- daemon do tunel + SOCKS5 local
├── server/
│   ├── remote-proxy.sh      <- script unico: setup / invite / add / list / remove
│   ├── sshd_tunnel.conf     <- referencia do trecho de config do sshd
│   ├── provision_host.sh    <- wrapper legado para "remote-proxy add"
│   ├── list_hosts.sh        <- wrapper legado para "remote-proxy list"
│   └── remove_host.sh       <- wrapper legado para "remote-proxy remove"
└── docs/
    └── gerando_chaves.md    <- como as chaves sao geradas e rotacionadas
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

- instala o OpenSSH Server, Python 3 e `openssl` se faltarem (apt, pacman,
  dnf, yum, zypper, apk);
- cria o grupo `tunnelusers`;
- injeta/atualiza um bloco gerenciado no final do `/etc/ssh/sshd_config`
  (faz backup antes e valida com `sshd -t`; se falhar, restaura o backup);
- gera chaves de host que estiverem faltando (`ssh-keygen -A`);
- habilita e inicia/recarrega o serviço `sshd` ou `ssh`;
- libera as portas SSH e de inscrição no `ufw`/`firewalld` se algum deles
  estiver ativo;
- instala o comando `remote-proxy` em `/usr/local/bin/remote-proxy`;
- gera certificado TLS autoassinado, token de inscrição e instala o
  serviço systemd **`remote-proxy-enroll.service`** (porta padrão `8443`);
- imprime a **linha de convite** para Windows.

Arquivos do serviço de inscrição no servidor:

| Caminho | Conteúdo |
|---|---|
| `/etc/tunnel-tool/enroll/enroll.env` | porta, token, host, fingerprint (modo 600) |
| `/etc/tunnel-tool/enroll/cert.pem`, `key.pem` | certificado TLS autoassinado e chave |
| `/usr/local/lib/remote-proxy/enroll_server.py` | servidor HTTPS de inscrição |
| `/etc/systemd/system/remote-proxy-enroll.service` | unit systemd |
| `/etc/tunnel-tool/hosts/*.conf` | registro das máquinas provisionadas |

> O setup aceita `REMOTE_PROXY_ENROLL_HOST` (host/IP público que aparece no
> convite) e `REMOTE_PROXY_ENROLL_PORT` (porta HTTPS, padrão `8443`). Ex.:
> `sudo env REMOTE_PROXY_ENROLL_HOST=meu.dominio.com remote-proxy setup`.
> Se o servidor estiver atrás de NAT, encaminhe também a porta de inscrição
> (padrão `8443/tcp`) para ele, além da porta SSH.
>
> Requer `sudo` (ou `pkexec bash /tmp/remote-proxy.sh setup`).

## Instalação — Cliente Windows (automática, uma linha)

No servidor, gere o convite:

```bash
sudo remote-proxy invite
```

Ele mostra uma linha como:

```powershell
$env:REMOTE_PROXY_INVITE='eyJ2IjoxLCJ1Ijoi...'; iex (irm https://raw.githubusercontent.com/lnyzz/remote-proxy-tool/main/windows/setup.ps1)
```

No PowerShell da máquina Windows (usuário normal, não precisa de admin),
cole e execute essa linha. O script:

1. verifica o OpenSSH Client (tenta instalar o recurso do Windows se faltar);
2. baixa/instala o `tunnel.ps1` em `%USERPROFILE%\.tunnel-tool\`;
3. gera uma chave `ed25519` exclusiva em `%USERPROFILE%\.ssh\tunnel_key`
   (se ainda não existir);
4. envia a chave pública ao servidor usando o HTTPS com token e certificado
   fixado; o servidor cria o usuário `tun_<hostname>` e escolhe a próxima
   porta livre (`10001`, `10002`, ...);
5. grava `config.json`, cria o atalho na pasta Startup do Windows e inicia
   o túnel em segundo plano com **reconexão automática**;
6. mostra o resumo com hostname, usuário, porta remota e teste rápido.

Pronto: **nenhum comando precisa ser executado no servidor por máquina**.
O convite pode ser usado em várias máquinas; máquinas com o mesmo nome de
computador recebem sufixo (`winclient_2`, ...) e porta própria.

### Rotacionar o convite

O token fica no servidor (root) e vale até ser rotacionado. Se ele vazar
ou você quiser invalidar convites antigos:

```bash
sudo remote-proxy invite --rotate
```

Isso gera um token novo, reinicia o serviço de inscrição e mostra a nova
linha. Os convites antigos passam a receber HTTP 403. As máquinas já
registradas continuam funcionando (a autorização delas é a chave SSH em
`authorized_keys`, não o token).

Para trocar só o host mostrado no convite (ex.: usar um domínio):

```bash
sudo remote-proxy invite meu.dominio.com
```

## Alternativa manual (sem o serviço de inscrição)

Se preferir não usar o convite HTTPS (ou se a porta de inscrição não
estiver acessível), rode no Windows:

```powershell
iex (irm https://raw.githubusercontent.com/lnyzz/remote-proxy-tool/main/windows/setup.ps1)
```

O script pergunta host/IP do servidor, usuário SSH (`tun_<COMPUTERNAME>`),
porta SSH e porta remota exclusiva (ex.: `10001`), gera a chave, inicia o
túnel em modo de reconexão e **copia para a área de transferência** o
comando exato para autorizar a máquina. Rode esse comando uma vez no
servidor:

```bash
sudo remote-proxy add <hostname> <porta> '<chave-publica>'
```

Exemplo:

```bash
sudo remote-proxy add notebook-casa 10001 'ssh-ed25519 AAAA... tunnel-notebook-casa'
```

Também dá para omitir a porta para o servidor escolher a próxima livre
(`auto`):

```bash
sudo remote-proxy add notebook-casa auto /tmp/notebook-casa_key.pub
```

Assim que a chave for cadastrada, o túnel conecta sozinho (o cliente já
fica reconectando a cada ~10 s).

## Usando o proxy

Com o túnel da máquina `winclient` ativo (porta 10001), no servidor ou em
qualquer lugar com acesso a ele:

```bash
curl --socks5-hostname 127.0.0.1:10001 https://ifconfig.me
```

Isso retorna o IP público da conexão de internet da máquina Windows.
Exemplo de navegador/perfil: proxy SOCKS5 `127.0.0.1:10001` (com DNS
remoto). Substitua `10001` pela porta da máquina desejada (`remote-proxy list`).

## Gerenciando máquinas

```bash
sudo remote-proxy list
```

```
HOSTNAME             USUARIO              PORTA    SOCKS    STATUS
----------------------------------------------------------------------------
winclient            tun_winclient        10001    127.0.0.1:10001 ATIVO
notebook-casa        tun_notebookcasa     10002    127.0.0.1:10002 offline
```

```bash
sudo remote-proxy remove <hostname|usuario>
sudo remote-proxy invite [--rotate] [host]
sudo remote-proxy add <hostname> [porta|auto] [arquivo.pub|-]
sudo remote-proxy setup        # reaplicar/atualizar config do servidor
```

- `add` sem arquivo `.pub` lê a chave da entrada padrão (ou pede para colar).
- `remove` encerra processos do usuário, apaga o usuário SSH, a home e o
  registro.
- Reaproveitar a mesma chave pública em duas máquinas é bloqueado.
- Re-adicionar o mesmo hostname com uma chave nova substitui a chave antiga
  (rotação) e encerra sessões antigas desse usuário.
- `list` mostra `ATIVO` quando a porta remota está escutando em loopback.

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

### Parâmetros e variáveis do setup

| Parâmetro / variável | Descrição |
|---|---|
| `REMOTE_PROXY_INVITE` / `-Invite` | código do convite (gera o auto-registro) |
| `-LocalSocksPort` / `TUNNEL_LOCAL_SOCKS_PORT` | porta SOCKS5 local no Windows (padrão `1080`) |
| `-NoStartup` | não cria o atalho de autostart |
| `-NoStart` | não inicia o túnel ao final (apenas configura/registra) |
| `-NonInteractive` | falha em vez de perguntar valores ausentes |
| `-Uninstall` | para o túnel e remove o atalho de autostart |
| `TUNNEL_SERVER_HOST`, `TUNNEL_SERVER_USER` | valores padrão do modo manual |
| `REMOTE_PROXY_REPO` | URL base alternativa para baixar `tunnel.ps1` |

No modo convite, host, porta SSH, usuário e porta remota vêm do servidor;
use `-LocalSocksPort` se a porta `1080` já estiver em uso no Windows.

## Personalizando a URL do GitHub

Os scripts usam por padrão:

```
https://raw.githubusercontent.com/lnyzz/remote-proxy-tool/main
```

Se publicar em outro usuário/repositório/branch, troque:

- `REPO_RAW_BASE` em `server/remote-proxy.sh` (ou defina
  `REMOTE_PROXY_REPO_BASE` ao rodar o setup);
- o valor padrão de `$RepoBase` em `windows/setup.ps1` (ou defina
  `REMOTE_PROXY_REPO`).

## Segurança — o que já está embutido

- Cada máquina usa uma **chave própria** (`ed25519`); chave reutilizada em
  outra máquina é recusada.
- O serviço de inscrição só aceita POST em `/enroll` com o token do convite
  (comparação em tempo constante), corpo limitado e rate limit por IP
  (20 falhas de token em 5 minutos → HTTP 429).
- O cliente valida o certificado TLS do serviço de inscrição por
  **fingerprint SHA-256 fixado** no convite (não depende de CA pública);
  o token não trafega sem TLS.
- O endpoint de inscrição só aceita uma chave pública em formato válido,
  deriva o hostname/usuário com validação e chama o `remote-proxy add`;
  nunca executa conteúdo enviado pelo cliente.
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
- O token do convite fica em `/etc/tunnel-tool/enroll/enroll.env` (root,
  modo 600); os scripts públicos do GitHub não contêm segredos.

## Limitações

- O auto-registro exige que a porta HTTPS de inscrição (padrão `8443/tcp`)
  esteja acessível a partir da máquina Windows (firewall e, se houver NAT,
  encaminhamento de porta). Se não for possível, use o modo manual.
- O token do convite é compartilhado entre as máquinas que você registrar;
  quem tiver o convite consegue criar usuários SSH restritos até você rodar
  `sudo remote-proxy invite --rotate`.
- Se duas máquinas diferentes usarem o mesmo nome de computador, a segunda
  recebe sufixo (`_2`, `_3`, ...) automaticamente.
- `fail2ban` no servidor é recomendado para mitigar brute-force no SSH.
- Para trocar a chave de uma máquina, apague
  `%USERPROFILE%\.ssh\tunnel_key*` no Windows e rode o setup novamente com
  um convite válido; o servidor mantém a mesma porta e revoga a chave antiga.
