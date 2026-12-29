#!/bin/sh
# Escaneia as imagens que estão em produção (ADR 0115). Roda na imagem do Trivy, que não tem bash, curl nem jq.
set -eu

for servico in $SERVICOS; do
  # A main do gitops é o que o Argo CD mantém no cluster.
  valores=$(wget -q -O - "$GITOPS_URL/apps/$servico/values-prod.yaml") || valores=""
  imagem=$(printf '%s\n' "$valores" | sed -n 's/^  repository: *//p' | head -n 1 | tr -d "\"' \r")
  tag=$(printf '%s\n' "$valores" | sed -n 's/^  tag: *//p' | head -n 1 | tr -d "\"' \r")
  if [ -z "$imagem" ] || [ -z "$tag" ]; then
    echo "$servico: imagem não encontrada no gitops." >&2
    continue
  fi

  # Uma imagem com problema não impede as outras: a entrega dá falta do relatório e reprova o Job.
  if trivy image --no-progress --skip-version-check --format json --output "$RELATORIOS/parcial" "$imagem:$tag"; then
    mv "$RELATORIOS/parcial" "$RELATORIOS/$servico.$tag.json"
    echo "$servico: escaneado na tag $tag."
  else
    echo "$servico: o Trivy falhou." >&2
  fi
done
