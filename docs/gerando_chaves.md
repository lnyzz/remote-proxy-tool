# Gerando uma chave SSH exclusiva por máquina

Cada máquina Windows precisa de **seu próprio par de chaves**. Nunca reutilize
a mesma chave privada em duas máquinas — se uma for comprometida, você
revoga só aquela, sem afetar as demais. O servidor bloqueia a mesma chave
pública em dois hosts diferentes.

## Opção 1 — Automático pelo setup (recomendado)

Ao rodar o setup do cliente:

```powershell
iex (irm https://raw.githubusercontent.com/lnyzz/remote-proxy-tool/main/windows/setup.ps1)
```

ele gera automaticamente, se ainda não existir:

- `%USERPROFILE%\.ssh\tunnel_key` — chave **privada** (fica só nesta máquina)
- `%USERPROFILE%\.ssh\tunnel_key.pub` — chave **pública** (mostrada na tela)

e já exibe (e copia para a área de transferência) o comando `remote-proxy add`
que deve ser rodado no servidor com essa chave pública.

## Opção 2 — Manual no Windows

No PowerShell da máquina que você está configurando:

```powershell
ssh-keygen -t ed25519 -f "$env:USERPROFILE\.ssh\tunnel_key" -C "tunnel-notebook-casa" -N '""'
```

Copie o conteúdo do arquivo `.pub` e leve para o servidor para usar com:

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

## Boas práticas

- Use sempre `ed25519` (mais rápido e seguro que RSA para esse uso).
- Nunca reaproveite arquivos `.pub`/privada entre máquinas diferentes.
- Se uma máquina for formatada/vendida/comprometida, rode no servidor:
  ```bash
  sudo remote-proxy remove <hostname>
  ```
  Isso encerra os processos, apaga o usuário SSH, a home e o registro.
