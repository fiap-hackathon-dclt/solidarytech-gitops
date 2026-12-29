#!/bin/bash
# Leva um relatório do S3 ao DefectDojo (ADR 0113). Trata um aviso da fila por execução.
set -euo pipefail

# O DefectDojo só responde pelo nome público dele, mesmo por dentro do cluster.
dojo() { curl -sS --max-time 30 -H "Host: $DOJO_HOST" "$@"; }

# Entra antes de pegar o aviso: com o DefectDojo fora do ar, nenhuma das cinco tentativas é gasta.
token=$(jq -n '{username: "admin", password: env.DD_ADMIN_PASSWORD}' \
  | dojo --fail --retry 8 --retry-delay 15 --retry-all-errors --json @- "$DOJO_URL/api/v2/api-token-auth/" \
  | jq -er .token)
# Num arquivo, o token não aparece na linha de comando.
printf 'Authorization: Token %s' "$token" > /tmp/login

aviso=$(aws sqs receive-message --queue-url "$AWS_SQS_URL" --wait-time-seconds 5 --output json)
recibo=$(jq -r '.Messages[0].ReceiptHandle // empty' <<< "$aviso")
if [ -z "$recibo" ]; then
  echo "Fila vazia."
  exit 0
fi
apaga_aviso() { aws sqs delete-message --queue-url "$AWS_SQS_URL" --receipt-handle "$recibo"; }

registro=$(jq -c '.Messages[0].Body | fromjson | .Records[0] // empty' <<< "$aviso")
# O S3 manda um aviso de teste sempre que o bucket é recriado.
if [ -z "$registro" ]; then
  echo "Aviso sem relatório, descartado."
  apaga_aviso
  exit 0
fi
bucket=$(jq -r .s3.bucket.name <<< "$registro")
chave=$(jq -r .s3.object.key <<< "$registro")
gerado=$(jq -r .eventTime <<< "$registro")

# <repositório>/<serviço>/<commit>/<ferramenta>.json (ADR 0022)
IFS=/ read -r _ servico commit arquivo <<< "$chave"
case "$arquivo" in
  gitleaks.json) tipo="Gitleaks Scan" ;;
  gosec.json) tipo="Gosec Scanner" ;;
  bandit.json) tipo="Bandit Scan" ;;
  trivy-*.json) tipo="Trivy Scan" ;;
  *) echo "Relatório desconhecido: $chave" >&2; exit 1 ;;
esac
# Com o arquivo no título, o Trivy da imagem não fecha os achados do Trivy das dependências.
titulo="$servico/${arquivo%.json}"

# Um relatório velho que chega atrasado reabriria falhas já corrigidas.
ultimo=$(dojo --fail -G -H @/tmp/login --data-urlencode "title=$titulo" "$DOJO_URL/api/v2/tests/" \
  | jq -r '.results[0].version // empty')
if [[ "$ultimo" == 2* && "$ultimo" > "$gerado" ]]; then
  echo "$chave: já existe um relatório mais novo, descartado."
  apaga_aviso
  exit 0
fi

aws s3 cp --only-show-errors "s3://$bucket/$chave" /tmp/relatorio.json
# O Trivy põe a tag da imagem no nome do alvo: com ela, cada commit fecharia e recriaria os mesmos achados.
if [ "$arquivo" = trivy-image.json ]; then
  jq --arg tag ":$commit " '(.Results[]?.Target) |= sub($tag; " ")' /tmp/relatorio.json > /tmp/sem-tag.json
  mv /tmp/sem-tag.json /tmp/relatorio.json
fi
dojo --fail-with-body --max-time 150 -H @/tmp/login \
  -F file=@/tmp/relatorio.json \
  --form-string scan_type="$tipo" \
  --form-string product_type_name=SolidaryTech \
  --form-string product_name="$servico" \
  --form-string engagement_name=Esteira \
  --form-string test_title="$titulo" \
  --form-string version="$gerado" \
  --form-string commit_hash="$commit" \
  --form-string environment=Production \
  --form-string auto_create_context=true \
  -o /tmp/resposta.json "$DOJO_URL/api/v2/reimport-scan/" \
  || { echo "$chave: recusado pelo DefectDojo: $(head -c 500 /tmp/resposta.json)" >&2; exit 1; }

apaga_aviso
echo "$chave: importado, $(jq -r .statistics.after.total.active /tmp/resposta.json) achados abertos."
