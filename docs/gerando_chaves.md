# Gerando e rotacionando chaves

Existem três tipos de chave/identidade no `remote-proxy-tool`:

1. **Chave SSH de cada máquina hospedeira (Windows ou Linux)** (`tunnel_key`):
   garante que cada máquina só abre a porta remota autorizada para ela.
   Nunca reutilize a mesma chave privada em duas máquinas.
2. **Identidade Iroh do servidor** (`/etc/tunnel-tool/iroh/irohssh_ed25519*`):
   define o Endpoint ID P2P do servidor. É persistente; não é uma senha e não
   precisa ser trocada em uso normal.
3. **Chave SSH de inscrição** (`/etc/tunnel-tool/enroll/enroll_ssh_key*`):
   chave do usuário restrito `rpenroll`, usada apenas para abrir o túnel
   local até o HTTPS de inscrição em `127.0.0.1:8443`. Fica dentro do
   convite e é rotacionada junto com o token por `invite --rotate`.

## Opção 1 — Automático pelo setup com convite (recomendado)

No servidor, gere o convite:

```bash
remote-proxy invite
```

Na máquina escolhida, execute a linha mostrada (contém o token e a chave de
inscrição restrita; no modo P2P, também o Endpoint ID do Iroh) — no Windows
PowerShell:

```powershell
$env:REMOTE_PROXY_INVITE='...'; iex (irm https://raw.githubusercontent.com/lnyzz/remote-proxy-tool/main/windows/setup.ps1)
```

ou no Linux:

```bash
curl -fsSL https://raw.githubusercontent.com/lnyzz/remote-proxy-tool/main/linux/setup.sh | REMOTE_PROXY_INVITE='...' bash
```

O setup do cliente gera automaticamente, se ainda não existir:

- no Windows: `%USERPROFILE%\.ssh\tunnel_key` (privada) e
  `%USERPROFILE%\.ssh\tunnel_key.pub` (pública);
- no Linux: `~/.ssh/tunnel_key` (privada, modo 600) e
  `~/.ssh/tunnel_key.pub` (pública).

Para se registrar, o setup grava a chave de inscrição do convite em um
arquivo temporário restrito (ACL no Windows, modo 600 no Linux), abre um
encaminhamento SSH local até `127.0.0.1:8443` do servidor, envia a chave
pública da máquina pelo HTTPS com certificado fixado e **apaga a chave
temporária**. Quando o convite é P2P, o setup antes baixa o `iroh-ssh`
(`iroh-ssh.exe` no Windows; `iroh-ssh` no Linux, x86_64/aarch64) com
checksum SHA-256 verificado e usa `iroh-ssh proxy <EndpointId>` como
transporte. A chave privada `tunnel_key` nunca sai da máquina.

## Opção 2 — Manual pelo setup (sem convite)

Rode no Windows:

```powershell
iex (irm https://raw.githubusercontent.com/lnyzz/remote-proxy-tool/main/windows/setup.ps1)
```

ou no Linux:

```bash
curl -fsSL https://raw.githubusercontent.com/lnyzz/remote-proxy-tool/main/linux/setup.sh | bash
```

O modo manual usa SSH direto (sem Iroh): a máquina hospedeira precisa
alcançar o `sshd` do servidor. Ou gere a chave manualmente.

No Windows:

```powershell
ssh-keygen -t ed25519 -f "$env:USERPROFILE\.ssh\tunnel_key" -C "tunnel-notebook-casa"
```

No Linux:

```bash
ssh-keygen -t ed25519 -f ~/.ssh/tunnel_key -C "tunnel-notebook-casa"
```

Copie o conteúdo do `.pub` e registre no servidor:

```bash
remote-proxy add <hostname> <porta> '<chave-publica>'
```

Se estiver rodando o setup com PowerShell 7, o próprio script já usa a forma
correta de passar argumentos vazios/com espaços; no Windows PowerShell 5.1
ele usa a mesma regra de aspas do Windows (`ConvertTo-WinArg`). No Linux, o
`setup.sh` pode ser executado com `--non-interactive` e os valores passados
por opções (`--server-host`, `--server-user`, `--ssh-port`, `--remote-port`).

## Opção 3 — Gerar no servidor Linux e distribuir a privada

Só recomendado se você confia no canal de transporte da chave privada até a
máquina hospedeira (ex.: você mesmo está copiando localmente, nunca por
e-mail ou chat sem criptografia).

```bash
ssh-keygen -t ed25519 -f /tmp/notebook-casa_key -C "tunnel-notebook-casa" -N ""
remote-proxy add notebook-casa 10001 /tmp/notebook-casa_key.pub
```

Isso gera `/tmp/notebook-casa_key` (privada) e `/tmp/notebook-casa_key.pub`
(pública). Copie a privada manualmente para o Windows em
`%USERPROFILE%\.ssh\tunnel_key` (ACL restrita) ou para o Linux em
`~/.ssh/tunnel_key` (modo 600) e depois **apague a cópia da privada do
servidor**.

## Rotacionar o convite (token + chave de inscrição)

Se o convite vazar ou você quiser invalidar convites antigos:

```bash
remote-proxy invite --rotate
```

O comando:

- gera um token novo em `/etc/tunnel-tool/enroll/enroll.env`;
- gera um novo par de chaves `enroll_ssh_key*` para `rpenroll` e substitui a
  chave em `authorized_keys` (sessões `rpenroll` ativas são encerradas);
- reinicia o serviço de inscrição para carregar o token novo;
- mostra um convite novo.

Convites antigos deixam de funcionar: o token antigo recebe HTTP 403 e a
chave de inscrição antiga é recusada pelo `sshd`. As máquinas **já
registradas** continuam funcionando, pois usam as próprias chaves
`tunnel_key` em `authorized_keys`, não o convite.

### Rotacionar mantendo algumas máquinas e removendo outras

Use `--keep` (manter) ou `--revoke` (remover) junto com `--rotate`:

```bash
# Mantém apenas maq1 e maq2; qualquer outra máquina registrada é removida
remote-proxy invite --rotate --keep maq1,maq2

# Remove apenas maq3; as demais continuam registradas
remote-proxy invite --rotate --revoke maq3
```

- As máquinas mantidas continuam com a mesma chave, porta e túnel ativo
  (o `rpenroll` é encerrado, mas os usuários `tun_*` não são tocados).
- As máquinas deixadas de fora são removidas via `remote-proxy remove`
  (túnel encerrado, usuário SSH, home e registro apagados).
- Aceita hostname lógico, nome de usuário (`tun_*`) ou o nome do arquivo de
  registro; a lista pode ser separada por vírgulas ou repetindo a opção.
- `--keep` e `--revoke` são mutuamente exclusivos e exigem `--rotate`.
- Se algum nome da lista não existir, o comando aborta sem alterar token,
  chave ou máquinas.

### Limite máximo de máquinas cadastradas

O `/enroll` limita novos cadastros a `ENROLL_MAX_HOSTS` (padrão 10, faixa
1–1000), protegendo contra uso do convite para criar usuários/portas em
massa. Máquinas já cadastradas (mesmo `client_id` ou chave pública) ainda
podem se re-registrar e rotacionar a própria chave com o limite atingido.

```bash
remote-proxy invite --max-hosts 20
```

Isso altera apenas o limite (não rotaciona o convite nem desconecta
máquinas). O valor também pode ser definido no próximo setup com
`REMOTE_PROXY_MAX_HOSTS=20 remote-proxy setup`.

## Rotacionar a chave de uma máquina

Role a chave de uma máquina específica (mantendo a mesma porta):

1. Pare o túnel e apague a chave da máquina:

   No Windows:
   ```powershell
   powershell -ExecutionPolicy Bypass -File "$env:USERPROFILE\.tunnel-tool\tunnel.ps1" -Stop
   Remove-Item "$env:USERPROFILE\.ssh\tunnel_key*" -Force
   ```

   No Linux:
   ```bash
   ~/.tunnel-tool/tunnel.sh --stop
   rm -f ~/.ssh/tunnel_key ~/.ssh/tunnel_key.pub
   ```
2. Rode o setup novamente com um **convite válido** (se o anterior foi
   rotacionado, use o convite novo). Se estiver no modo manual, copie a nova
   chave pública e use `remote-proxy add <hostname> <porta> '<nova-chave>'`
   no servidor.

O servidor identifica a mesma máquina pelo `client_id` e mantém usuário/porta,
substitui a linha em `authorized_keys` (uma única chave por máquina) e
encerra sessões antigas desse usuário. A chave antiga deixa de funcionar.

## Rotacionar a identidade Iroh do servidor

O Endpoint ID é estável e só muda se você apagar
`/etc/tunnel-tool/iroh/irohssh_ed25519*` e rodar `remote-proxy setup`
novamente. Se fizer isso, **todos os convites atuais ficam inválidos** (o
Endpoint ID antigo some); gere um convite novo e rode o setup nas máquinas
que ainda não estiverem registradas com a chave própria. As máquinas já
registradas precisam atualizar o `IrohEndpointId`/`ServerHost` no
`config.json` (Windows) ou `IROH_ENDPOINT_ID`/`SERVER_HOST` no `config.env`
(Linux) — ou rode o setup novamente com o convite novo; a chave da máquina
é preservada se você não a apagar.

## Boas práticas

- Use sempre `ed25519` (mais rápido e seguro que RSA para esse uso).
- Nunca reaproveite arquivos `.pub`/privada entre máquinas diferentes.
- Trate o convite como segredo: ele contém o token e a chave de inscrição.
- Mantenha o limite de máquinas adequado ao seu uso (`invite --max-hosts N`)
  e, se o convite vazar, rode `invite --rotate` (com `--keep`/`--revoke` se
  quiser descartar máquinas não autorizadas sem afetar as demais).
- Se uma máquina for formatada/vendida/comprometida, rode no servidor:
  ```bash
  remote-proxy remove <hostname>
  ```
  Isso encerra os processos, apaga o usuário SSH, a home e o registro.
- O `remote-proxy-iroh.service` guarda a identidade Iroh em
  `/etc/tunnel-tool/iroh` (modo 700, dono `rptiroh`). Não a copie para
  lugares públicos nem a reutilize em outra instalação.
- Mantenha `fail2ban` (ou equivalente) ativo no servidor, principalmente se
  a porta SSH estiver exposta para o modo direto/manual.
