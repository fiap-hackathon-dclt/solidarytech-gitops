#!/bin/bash
# Entrega ao DefectDojo os relatórios do escanear.sh (ADR 0115).
set -euo pipefail

# O DefectDojo só responde pelo nome público dele, mesmo por dentro do cluster.
dojo() { curl -sS --max-time 30 -H "Host: $DOJO_HOST" "$@"; }

token=$(jq -n '{username: "admin", password: env.DD_ADMIN_PASSWORD}' \
  | dojo --fail --retry 8 --retry-delay 15 --retry-all-errors --json @- "$DOJO_URL/api/v2/api-token-auth/" \
  | jq -er .token)
# Num arquivo, o token não aparece na linha de comando.
printf 'Authorization: Token %s' "$token" > /tmp/login

falhas=0
for servico in $SERVICOS; do
  arquivos=("$RELATORIOS/$servico".*.json)
  if [ ! -f "${arquivos[0]}" ]; then
    echo "$servico: sem relatório, veja o log do escanear." >&2
    falhas=1
    continue
  fi
  tag=${arquivos[0]##*/"$servico".}
  tag=${tag%.json}

  # Sem pacotes, o Trivy não reconheceu a imagem, e um relatório vazio fecharia todos os achados.
  if ! jq -e '[.Results[]?.Packages[]?] | length > 0' "${arquivos[0]}" > /dev/null; then
    echo "$servico: relatório sem pacotes, não entregue." >&2
    falhas=1
    continue
  fi

  # O Trivy põe a tag no nome do alvo: com ela, cada versão fecharia e recriaria os mesmos achados.
  jq --arg tag ":$tag " '(.Results[]?.Target) |= sub($tag; " ")' "${arquivos[0]}" > /tmp/relatorio.json

  # O mesmo teste que a esteira usa: o achado que some do relatório novo é fechado sozinho.
  if ! dojo --fail-with-body --max-time 150 -H @/tmp/login \
    -F file=@/tmp/relatorio.json \
    --form-string scan_type="Trivy Scan" \
    --form-string product_type_name=SolidaryTech \
    --form-string product_name="$servico" \
    --form-string engagement_name=Esteira \
    --form-string test_title="$servico/trivy-image" \
    --form-string version="$(date -u +%Y-%m-%dT%H:%M:%S.000Z)" \
    --form-string commit_hash="$tag" \
    --form-string environment=Production \
    --form-string auto_create_context=true \
    -o /tmp/resposta.json "$DOJO_URL/api/v2/reimport-scan/"; then
    echo "$servico: recusado pelo DefectDojo: $(head -c 500 /tmp/resposta.json)" >&2
    falhas=1
    continue
  fi
  echo "$servico: entregue, $(jq -r .statistics.after.total.active /tmp/resposta.json) achados abertos."
done
exit "$falhas"
