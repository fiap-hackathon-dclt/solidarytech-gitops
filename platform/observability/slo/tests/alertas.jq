# Converte os alertas do values.yaml em alertas do Prometheus, só para o promtool testar: mesma consulta, limite e espera.
{groups: [{name: "alertas", interval: "1m", rules: [.[] | {alert: .uid, for: (.por // "0s"),
  expr: ("(" + .consulta + ") " + (if has("acimaDe") then "> \(.acimaDe)" else "< \(.abaixoDe)" end))}]}]}
