# Gerando e rotacionando uma chave SSH exclusiva por máquina

Cada máquina Windows precisa de **seu próprio par de chaves**. Nunca reutilize
a mesma chave privada em duas máquinas — se uma for comprometida, você
revoga só aquela, sem afetar as demais. O servidor bloqueia a mesma chave
pública em dois hosts diferentes.

## Opção 1 — Automático pelo setup com convite (recomendado)

No servidor, gere o convite:

```bash
sudo remote-proxy invite
```

No Windows, execute a linha mostrada (contém o token do convite):

```powershell
$env:REMOTE_PROXY_INVITE='...'; iex (irm https://raw.githubusercontent.com/lnyzz/remote-proxy-tool/main/windows/setup.ps1)
```

O setup do cliente gera automaticamente, se ainda não existir:

- `%USERPROFILE%\.ssh\tunnel_key` — chave **privada** (fica só nesta máquina)
- `%USERPROFILE%\.ssh\tunnel_key.pub` — chave **pública**

E já envia a pública ao servidor pelo HTTPS de inscrição, que cria o usuário
restrito e a porta exclusiva. A privada nunca sai do Windows.

## Opção 2 — Manual pelo setup (sem convite)

Rode no Windows:

```powershell
iex (irm https://raw.githubusercontent.com/lnyzz/remote-proxy-tool/main/windows/setup.ps1)
```

ou gere a chave manualmente:

```powershell
ssh-keygen -t ed25519 -f "$env:USERPROFILE\.ssh\tunnel_key" -C "tunnel-notebook-casa"
```

Copie o conteúdo do `.pub` e registre no servidor:

```bash
sudo remote-proxy add <hostname> <porta> '<chave-publica>'
```

Se estiver rodando o setup com PowerShell 7, o próprio script já usa a forma
correta de passar a senha vazia; no Windows PowerShell 5.1 ele usa `'""'`.

## Opção 3 — Gerar no servidor Linux e distribuir a privada

Só recomendado se você confia no canal de transporte da chave privada até o
Windows (ex.: você mesmo está copiando localmente, nunca por e-mail ou chat
sem criptografia).

```bash
ssh-keygen -t ed25519 -f /tmp/notebook-casa_key -C "tunnel-notebook-casa" -N ""
sudo remote-proxy add notebook-casa 10001 /tmp/notebook-casa_key.pub
```

Isso gera `/tmp/notebook-casa_key` (privada) e `/tmp/notebook-casa_key.pub`
(pública). Copie a privada manualmente para o Windows em
`%USERPROFILE%\.ssh\tunnel_key` e depois **apague a cópia da privada do servidor**.

## Rotacionar a chave de uma máquina

Role a chave de uma máquina específica (mantendo a mesma porta):

1. No Windows:
   ```powershell
   Remove-Item "$env:USERPROFILE\.ssh\tunnel_key*" -Force
   Stop-Process -Name ssh -ErrorAction SilentlyContinue
   ```
2. Rode o setup novamente com o convite (ou copie a nova chave pública e use
   `sudo remote-proxy add <hostname> <porta> '<nova-chave>'` no servidor).

O servidor identifica a mesma máquina pelo `client_id` e mantém usuário/porta,
substitui a linha em `authorized_keys` (uma única chave por máquina) e
encerra sessões antigas desse usuário. A chave antiga deixa de funcionar.

## Boas práticas

- Use sempre `ed25519` (mais rápido e seguro que RSA para esse uso).
- Nunca reaproveite arquivos `.pub`/privada entre máquinas diferentes.
- Se uma máquina for formatada/vendida/comprometida, rode no servidor:
  ```bash
  sudo remote-proxy remove <hostname>
  ```
  Isso encerra os processos, apaga o usuário SSH, a home e o registro.
- Se um convite vazar, rode `sudo remote-proxy invite --rotate` para invalidar
  os convites antigos.
