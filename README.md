# remote-proxy-tool

Ferramenta pessoal para usar suas próprias máquinas Windows como proxies
SOCKS5 acessíveis a partir do seu servidor Linux, via túnel SSH reverso.
O tráfego do proxy **sai pela conexão de internet da máquina Windows**.

Funciona **sem IP público e sem port forwarding no servidor**: a conexão
usa a rede P2P do [Iroh](https://www.iroh.computer/) (via
[`iroh-ssh`](https://github.com/rustonbsd/iroh-ssh)), sem cadastro, login
ou conta em serviço de terceiros. O servidor e o Windows só precisam de
saída para a internet (UDP/QUIC). A rede Iroh usa relays públicos para
atravessar NAT quando não há conexão direta; não é necessário criar conta.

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
                        ^
                        | P2P via Iroh (ProxyCommand "iroh-ssh proxy <EndpointId>")
                        v
                  sshd local no servidor Linux
```

1. No Windows, o `tunnel.ps1` sobe um **proxy SOCKS5 local** em
   `127.0.0.1:1080` (implementado em C#/.NET embutido no próprio script,
   sem dependências extras) e abre **um único processo `ssh.exe`** com:
   - `ProxyCommand` apontando para `iroh-ssh.exe proxy <EndpointId>`, que
     conecta o `ssh.exe` ao `sshd` local do servidor pela rede P2P Iroh;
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

O **auto-registro** funciona assim:

- No servidor, o `iroh-ssh` roda como serviço systemd (`remote-proxy-iroh`)
  com uma **identidade persistente** (Endpoint ID) e expõe apenas o `sshd`
  local. O serviço HTTPS de inscrição escuta somente em `127.0.0.1:8443`.
- O convite contém o Endpoint ID, um token e uma **chave SSH de inscrição
  restrita** (`rpenroll`). Essa chave só pode abrir um encaminhamento local
  para `127.0.0.1:8443`; não dá shell nem acesso a mais nada.
- O `setup.ps1` no Windows baixa o `iroh-ssh` (com SHA-256 conferido), usa
  essa chave temporariamente para encaminhar o HTTPS de inscrição pelo túnel
  P2P, envia a chave pública da máquina e o nome do computador ao servidor
  (validando o certificado por fingerprint fixado) e apaga a chave temporária.
- O servidor cria o usuário restrito, escolhe a próxima porta livre e devolve
  usuário/porta para o cliente. O Windows grava a configuração e conecta pelo
  mesmo Endpoint Iroh, agora com a chave SSH exclusiva da máquina.
- Nada precisa ser copiado nem executado no servidor por máquina.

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

## Instalação — Servidor Linux

A instalação altera serviços do sistema, SSH e firewall; por isso, precisa de privilégios administrativos. **Execute os comandos em uma sessão com privilégios de `root`.**

Baixe o instalador:

```bash
curl -fsSL https://raw.githubusercontent.com/lnyzz/remote-proxy-tool/main/server/remote-proxy.sh -o /tmp/remote-proxy.sh
```

Execute conforme seu contexto:

```bash
# Se já estiver como root:
bash /tmp/remote-proxy.sh setup

# Se estiver em uma conta comum:
bash /tmp/remote-proxy.sh setup
```

Ou, com o repositório clonado:

```bash
# Como root:
./server/remote-proxy.sh setup

# Como usuário comum:
./server/remote-proxy.sh setup
```

### Padrão visual do terminal

A saída usa uma hierarquia consistente inspirada em ferramentas como Homebrew, Git e Docker: etapas em ciano, confirmações em verde, avisos em amarelo e erros em vermelho. As cores são desativadas automaticamente quando a saída é redirecionada ou quando `NO_COLOR` está definido.

O `setup` faz tudo sozinho (e pode ser rodado de novo sem duplicar nada):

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
  ativo (a porta `8443` **não** é aberta no modo P2P);
- instala o comando `remote-proxy` em `/usr/local/bin/remote-proxy`;
- imprime a **linha de convite** para Windows.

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

> Requer privilégios de `root`. Abra uma sessão administrativa antes de executar.
>
> Se o servidor não conseguir baixar/executar o `iroh-ssh` (por exemplo,
> arquitetura não suportada), o setup cai automaticamente no **modo direto
> HTTPS** (descrito abaixo), escutando a inscrição em `0.0.0.0:8443` e
> liberando a porta no firewall.

## Instalação — Cliente Windows (automática, uma linha)

No servidor, gere o convite em uma sessão `root`:

```bash
remote-proxy invite
# alternativa: remote-proxy invite
```

Ele mostra uma linha como:

```powershell
$env:REMOTE_PROXY_INVITE='eyJ2IjoyLCJpIjoi...'; iex (irm https://raw.githubusercontent.com/lnyzz/remote-proxy-tool/main/windows/setup.ps1)
```

No PowerShell da máquina Windows (usuário normal, não precisa de admin),
cole e execute essa linha. O script:

1. verifica o OpenSSH Client (tenta instalar o recurso do Windows se faltar);
2. baixa/instala o `tunnel.ps1` em `%USERPROFILE%\.tunnel-tool\`;
3. baixa o `iroh-ssh.exe` v0.2.12 para `%USERPROFILE%\.tunnel-tool\` e
   confere o SHA-256 fixado no script;
4. gera uma chave `ed25519` exclusiva em `%USERPROFILE%\.ssh\tunnel_key`
   (se ainda não existir);
5. usa a chave restrita de inscrição do convite para abrir um túnel local
   via Iroh até o HTTPS de inscrição em `127.0.0.1:8443` do servidor, envia
   a chave pública da máquina e o nome do computador (validando o
   certificado por fingerprint fixado) e apaga a chave temporária;
6. o servidor cria o usuário `tun_<hostname>` e escolhe a próxima porta
   livre (`10001`, `10002`, ...);
7. grava `config.json` (incluindo `IrohEndpointId` e `IrohExePath`), cria o
   atalho na pasta Startup do Windows e inicia o túnel em segundo plano com
   **reconexão automática**;
8. mostra o resumo com hostname, usuário, porta remota e teste rápido.

Pronto: **nenhum comando precisa ser executado no servidor por máquina** e
o Windows não precisa de IP público nem de porta de entrada liberada. O
convite pode ser usado em várias máquinas; máquinas com o mesmo nome de
computador recebem sufixo (`winclient_2`, ...) e porta própria.

### Rotacionar o convite

O convite contém o token e a chave SSH de inscrição (restrita a
`127.0.0.1:8443`). Se ele vazar ou você quiser invalidar convites antigos:

```bash
remote-proxy invite --rotate
# ou, como usuário comum: remote-proxy invite --rotate
```

Isso gera um token novo, **rotaciona a chave SSH de inscrição** (encerrando
sessões `rpenroll` ativas), reinicia o serviço de inscrição e mostra a nova
linha. Os convites antigos passam a falhar (HTTP 403 para token antigo e
chave de inscrição recusada pelo sshd). As máquinas já registradas continuam
funcionando (a autorização delas é a chave SSH própria em `authorized_keys`,
não o convite).

> **Atenção:** como a chave de inscrição é rotacionada, para cadastrar uma
> nova máquina ou reconfigurar uma existente você precisa do convite novo.

#### Rotação seletiva (manter algumas máquinas e remover outras)

Junto com `--rotate`, você pode escolher quais máquinas continuam
registradas. As mantidas **não perdem a chave, a porta nem o túnel ativo**;
as deixadas de fora são removidas (túnel encerrado, usuário SSH, home e
registro apagados).

```bash
# Exemplo: tem 3 máquinas (maq1, maq2, maq3) e quer manter 2
remote-proxy invite --rotate --keep maq1,maq2
# (maq3 é removida; também aceita usuário tun_maq3 ou sufixos)

# Ou explicitamente remova só as indesejadas, mantendo o resto
remote-proxy invite --rotate --revoke maq3
```

- `--keep` / `--manter` recebe uma lista separada por vírgulas (ou repita a
  opção) e remove todas as máquinas registradas que não estejam na lista.
- `--revoke` / `--remover` recebe uma lista e remove apenas essas máquinas.
- `--keep` e `--revoke` não podem ser usados juntos, e exigem `--rotate`.
- As máquinas mantidas continuam registradas e conectadas; para que uma
  máquina removida volte, rode o setup nela com um convite válido (nova
  porta será escolhida se a antiga tiver sido liberada).
- A validação das listas acontece **antes** de rotacionar token/chave: se
  algum nome não existir, nada é alterado.

#### Limite máximo de máquinas

Por padrão o servidor aceita até **10 máquinas cadastradas**
(`ENROLL_MAX_HOSTS=10`). O limite protege contra alguém com o convite criar
usuários/portas em massa. Uma máquina já cadastrada continua podendo
re-inscrever/rotacionar a própria chave mesmo com o limite atingido; o
limite vale para novos cadastros.

```bash
# Alterar o limite (1 a 1000) sem rotacionar o convite nem desconectar nada
remote-proxy invite --max-hosts 20

# Também pode ser definido no próximo setup
REMOTE_PROXY_MAX_HOSTS=20 remote-proxy setup
```

Ao atingir o limite, o `/enroll` responde HTTP 403
(`limite de maquinas cadastradas atingido (N)`) para máquinas novas.

Para trocar o host mostrado no convite do modo direto (ex.: usar um
domínio):

```bash
remote-proxy invite meu.dominio.com
```

No modo P2P Iroh o convite usa o Endpoint ID, não o host/IP do servidor.

## Modo direto HTTPS (fallback, sem Iroh)

Se o servidor não puder usar Iroh (ex.: arquitetura sem binário ou bloqueio
de UDP/QUIC) e você puder expor a porta `8443/tcp` do servidor para o
Windows, o setup usa o convite **v1** (HTTPS direto):

- o serviço de inscrição escuta em `0.0.0.0:8443`;
- o Windows envia a inscrição diretamente para
  `https://<servidor>:8443/enroll` com token e certificado fixado;
- o túnel SSH reverso depois conecta direto no `sshd` do servidor
  (`host:22`), usando a chave exclusiva da máquina.

Nesse modo, encaminhe/libere `8443/tcp` e a porta SSH no firewall/NAT.
É possível forçar o endereço mostrado com `REMOTE_PROXY_ENROLL_HOST` e a
porta com `REMOTE_PROXY_ENROLL_PORT` (padrão `8443`).

## Alternativa manual (sem o serviço de inscrição)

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

Também dá para omitir a porta para o servidor escolher a próxima livre
(`auto`):

```bash
remote-proxy add notebook-casa auto /tmp/notebook-casa_key.pub
```

Assim que a chave for cadastrada, o túnel conecta sozinho (o cliente já
fica reconectando a cada ~10 s). Nesse modo o Windows precisa conseguir
alcançar o `sshd` do servidor (IP público/port forwarding ou VPN).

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
remote-proxy list
```

```
HOSTNAME             USUARIO              PORTA    SOCKS    STATUS
----------------------------------------------------------------------------
winclient            tun_winclient        10001    127.0.0.1:10001 ATIVO
notebook-casa        tun_notebookcasa     10002    127.0.0.1:10002 offline
```

```bash
remote-proxy remove <hostname|usuario>
remote-proxy invite [--rotate] [--keep h1,h2 | --revoke h3] [--max-hosts N] [host]
remote-proxy add <hostname> [porta|auto] [arquivo.pub|-]
remote-proxy setup        # reaplicar/atualizar config do servidor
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
- Binário P2P: `%USERPROFILE%\.tunnel-tool\iroh-ssh.exe`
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
| `REMOTE_PROXY_IROH_EXE` / `-IrohExe` | usa um `iroh-ssh` local em vez de baixar (avançado/testes; no Windows o padrão é baixar com checksum) |
| `REMOTE_PROXY_ENROLL_BIND` (servidor) | força o endereço de bind da inscrição (`127.0.0.1` ou `0.0.0.0`) |
| `REMOTE_PROXY_ENROLL_HOST` (servidor) | host/IP mostrado no convite do modo direto |
| `REMOTE_PROXY_ENROLL_PORT` (servidor) | porta do HTTPS de inscrição (padrão `8443`) |
| `REMOTE_PROXY_MAX_HOSTS` (servidor) | limite de máquinas cadastradas no próximo `setup` (padrão `10`; 1 a 1000) |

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
- O binário `iroh-ssh` do servidor (x86_64/aarch64) e o `iroh-ssh.exe` do
  Windows têm **SHA-256 fixado** nos scripts; download com checksum
  divergente é abortado.
- O `iroh-ssh` no servidor roda como usuário de sistema sem login
  (`rptiroh`) e só encaminha conexões para o `sshd` local na porta SSH; não
  expõe nenhum outro serviço.
- O serviço de inscrição escuta apenas em `127.0.0.1:8443` no modo P2P; no
  Windows o acesso é feito via túnel SSH local usando a chave de inscrição.
- A chave SSH de inscrição (`rpenroll`) é restrita duas vezes:
  `authorized_keys` com `restrict,port-forwarding,permitopen="127.0.0.1:8443"`
  e bloco `Match User rpenroll` no `sshd_config` com `ForceCommand nologin`,
  sem TTY/X11/agent forwarding, `AllowTcpForwarding local` e
  `PermitOpen 127.0.0.1:8443`. Ela não abre shell nem acessa outros hosts.
- O serviço de inscrição só aceita POST em `/enroll` com o token do convite
  (comparação em tempo constante), corpo limitado e rate limit por IP
  (20 falhas de token em 5 minutos → HTTP 429).
- O cliente valida o certificado TLS do serviço de inscrição por
  **fingerprint SHA-256 fixado** no convite (não depende de CA pública);
  o token e a chave pública não trafegam sem TLS.
- O endpoint de inscrição só aceita uma chave pública em formato válido,
  deriva o hostname/usuário com validação e chama o `remote-proxy add`;
  nunca executa conteúdo enviado pelo cliente.
- O cadastro de novas máquinas é limitado por `ENROLL_MAX_HOSTS` (padrão
  10, máximo 1000); o limite pode ser ajustado com `invite --max-hosts N`.
  Máquinas já cadastradas podem rotacionar a própria chave mesmo com o
  limite atingido.
- `invite --rotate` invalida token e chave de inscrição antigos sem
  desconectar as máquinas mantidas; `--keep`/`--revoke` permitem escolher
  quais continuam registradas e removem as demais (encerrando seus túneis e
  apagando usuário/home/registro).
- Usuário SSH de cada máquina restrito via `authorized_keys`:
  `restrict,port-forwarding,permitlisten="localhost:<porta>"` — sem shell,
  sem SFTP, sem exec, e só pode abrir a porta autorizada.
- No `sshd_config`, `Match Group tunnelusers` aplica `AllowTcpForwarding remote`,
  `PermitOpen none`, `PermitTTY no`, `ForceCommand nologin`; e
  `GatewayPorts no` garante bind apenas em loopback no servidor.
- O script Windows nunca abre porta de entrada pública; o SOCKS5 local escuta
  apenas em `127.0.0.1` e a conexão SSH é sempre de saída.
- A chave privada no Windows recebe ACL restrita (`icacls`); a chave
  temporária de inscrição também é restrita e apagada ao final.
- O setup do servidor faz backup do `sshd_config` antes de alterar e restaura
  se a validação falhar.
- Tokens e chaves privadas ficam somente no servidor (root, modo 600) e no
  Windows; os scripts públicos do GitHub não contêm segredos.

## Limitações

- No modo P2P Iroh, tanto o servidor quanto o Windows precisam conseguir
  sair para a internet em UDP/QUIC. Redes que bloqueiam todo UDP de saída
  podem impedir a conexão P2P; nesse caso use o modo direto HTTPS (com
  `8443/tcp` acessível) ou o modo manual.
- O Iroh depende da disponibilidade dos relays públicos de travessia de NAT
  (sem cadastro/conta). Se eles estiverem fora do ar ou inacessíveis na sua
  rede, a conexão P2P pode falhar temporariamente e o cliente tenta
  reconectar a cada ~10 s.
- O convite é compartilhado entre as máquinas que você registrar; quem tiver
  o convite consegue criar usuários SSH restritos até atingir o limite de
  máquinas cadastradas (padrão 10) ou você rodar
  `remote-proxy invite --rotate`. Trate o convite como segredo e ajuste
  o limite com `remote-proxy invite --max-hosts N` se precisar.
- Se duas máquinas diferentes usarem o mesmo nome de computador, a segunda
  recebe sufixo (`_2`, `_3`, ...) automaticamente.
- `fail2ban` no servidor é recomendado para mitigar brute-force no SSH.
- Para trocar a chave de uma máquina, apague
  `%USERPROFILE%\.ssh\tunnel_key*` no Windows e rode o setup novamente com
  um convite válido; o servidor mantém a mesma porta e revoga a chave antiga.


A saída padrão é compacta. Para exibir detalhes adicionais durante o diagnóstico, defina `REMOTE_PROXY_VERBOSE=1` antes de executar o comando.
