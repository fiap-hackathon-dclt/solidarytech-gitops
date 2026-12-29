# solidarytech-gitops

Estado desejado do cluster da **SolidaryTech**. O Argo CD observa este repositório e sincroniza o cluster com ele.

É a **única via de deploy**. Ninguém roda `kubectl apply` na própria máquina: para mudar o que está no cluster, muda-se este repositório, e o histórico de commits é o registro auditável do que foi promovido, quando e por qual build.

## Estrutura

```
applications/   uma Application do Argo CD por serviço ou peça de plataforma; a root application (stage addons) sincroniza esta pasta
apps/<serviço>/values-prod.yaml   imagem, porta, requests e limits, configuração, segredo e tabelas de cada serviço
charts/base/    um chart só, instalado uma vez por serviço
platform/       charts de terceiros, cada um dentro de um chart "embrulho" com o values versionado, e os charts próprios do tráfego sintético, do SLO e do dashboard de negócio
```

É o desenho do ToggleMaster. O CD (`reusable-workflows/cd.yml`) grava a tag nova em `apps/<serviço>/values-prod.yaml`.

| Peça do chart | O que faz |
|---|---|
| `Deployment`, `Service` e `Ingress` | O `Service` é `ClusterIP`. Com `ingress.enabled`, o serviço sai pelo ALB compartilhado em `https://api.solidarytech.vitaolabs.com.br`, só para IPs liberados ([ADRs 0051](https://github.com/fiap-hackathon-dclt/.github/blob/main/docs/decisoes/0051-exposicao-com-dominio-e-allowlist.md) e [0053](https://github.com/fiap-hackathon-dclt/.github/blob/main/docs/decisoes/0053-allowlist-em-prefix-list-liberada-por-script.md)). O `ingress.pathType` diz se sai o caminho e tudo abaixo dele (`Prefix`, o padrão) ou só ele (`Exact`) |
| Encerramento do pod | Antes de encerrar, o pod continua atendendo por 15 s (`preStop`), para o ALB parar de mandar tráfego. Sem isso, cada deploy derrubava requisições ([desafio 0040](https://github.com/fiap-hackathon-dclt/.github/blob/main/docs/desafios/0040-deploy-derruba-requisicoes.md)) |
| `ServiceAccount` | Anotada com a role IRSA do serviço, criada pela `infra` |
| `ConfigMap` | Configuração que não é segredo (fila, tabela, região), como variável de ambiente. Mudou, os pods reiniciam |
| `ExternalSecret` | A `DATABASE_URL`, lida do Secrets Manager pelo `ClusterSecretStore` da `addons` |
| `Job` de migration | Cria as tabelas antes do `Deployment`. Roda a cada sync, então o SQL tem de ser idempotente |
| Telemetria (`otel`) | Variáveis `OTEL_*` no container: o nome do serviço (o do release), a versão (a tag da imagem), o ambiente e o endereço do Collector. Desligada por padrão e ligada no values de cada serviço ([ADR 0046](https://github.com/fiap-hackathon-dclt/.github/blob/main/docs/decisoes/0046-instrumentacao-dos-servicos.md)) |
| `ScaledJob` | No lugar do `Deployment` e do `Service`, para quem trabalha e termina, como o `aiops-service`. O KEDA olha a fila a cada 30 s e cria um pod por mensagem; sem mensagem, não há pod. Desligado por padrão. Quem o liga põe `deployment.enabled` e `service.enabled` em `false` ([ADR 0100](https://github.com/fiap-hackathon-dclt/.github/blob/main/docs/decisoes/0100-o-alerta-acorda-a-ia-por-sns-sqs-e-keda.md)) |
| `Role` e `RoleBinding` (`rbac`) | Leitura da API do Kubernetes, só no namespace e nos objetos que o values pedir. Desligada por padrão |

Ordem do sync: segredo e configuração (onda 0) → migration (onda 1) → `Deployment` (onda 2).

| Serviço | Porta | Réplicas | Na API | AWS | Banco |
|---|---|---|---|---|---|
| `ngo-service` | 8081 | 1 | `/ngos` | — | PostgreSQL `ngo_db` |
| `donation-service` | 8082 | 2 (caminho crítico) | `/donations` | publica na fila de doações | PostgreSQL `donation_db` |
| `volunteer-service` | 8083 | 1 | `/volunteers`, só o cadastro | DynamoDB `SolidaryTechVolunteers` | — |
| `analytics-service` | 8084 | 1 | `/totais` | consome a fila; DynamoDB `SolidaryTechAnalytics` | — |
| `aiops-service` | — | nenhuma; um pod por alerta | — | consome a fila de alertas; DynamoDB `SolidaryTechAIOps` | — |

O `aiops-service` recebe um alerta SEV1 ou SEV2 do Grafana ou do Datadog, junta os fatos, pede uma hipótese à IA da OpenAI e manda tudo no Slack numa mensagem só (ADRs [0098](https://github.com/fiap-hackathon-dclt/.github/blob/main/docs/decisoes/0098-auxiliar-de-diagnostico-com-ia-para-sev1-e-sev2.md) e [0103](https://github.com/fiap-hackathon-dclt/.github/blob/main/docs/decisoes/0103-os-guardrails-da-ia-ficam-no-codigo.md)). Ele fica no namespace `aiops`, e no Argo CD aparece **sem nenhum pod**: é o normal dele. Seis cuidados:

- **O `activeDeadlineSeconds` (480) tem de ser menor que os 600 s em que a fila esconde a mensagem.** Se for maior, dois pods analisam o mesmo alerta. Os 600 s ficam no `solidarytech-iac`, em `infra/aiops.tf`
- **Quem tenta de novo é a fila, não o Job.** A mensagem reaparece 10 min depois de lida, e na terceira falha vai para a fila `solidarytech-aiops-alerts-dlq`
- **O texto do alerta é um contrato.** Os seis campos saem de `kube-prometheus-stack/alerting/notificacoes.yaml` e, nos alertas do Datadog, de `datadog/aiops.tf`, no `solidarytech-iac`. São lidos pelo `alerta.py` do serviço: mudou um lado, mudam os outros
- **O log fica só no pod.** Ficam guardados os 5 últimos Jobs que deram certo e os 5 últimos que falharam
- **O modelo e os preços mudam juntos.** `OPENAI_MODEL` e `OPENAI_PRECOS` ficam no `values-prod.yaml`: com o preço do modelo antigo, o aviso de gasto conta errado
- **Os segredos `solidarytech/openai/api-key` e `solidarytech/datadog/aiops` têm de existir na AWS.** Sem um deles, o cluster recriado não lê nem o webhook do Slack, e o serviço não sobe. O primeiro é gravado pela esteira `IaC — Observability`, do `solidarytech-iac`. O segundo, a chave que só lê traces, é criado pela stage `datadog`, que roda ao lado da `addons` ([ADR 0106](https://github.com/fiap-hackathon-dclt/.github/blob/main/docs/decisoes/0106-datadog-ao-lado-da-addons.md))

```bash
kubectl get scaledjob,jobs,pods -n aiops
kubectl logs -n aiops -l app.kubernetes.io/name=aiops-service --tail=50
```

Antes de chamar a API, libere o seu IP com o `scripts/liberar-ip.sh` do [`solidarytech-iac`](https://github.com/fiap-hackathon-dclt/solidarytech-iac#liberar-o-seu-ip):

```bash
curl -X POST https://api.solidarytech.vitaolabs.com.br/donations -H 'Content-Type: application/json' \
  -d '{"ngo_id": 1, "amount": 50, "donor_name": "Teste"}'
```

Do `volunteer-service`, só o cadastro (`POST /volunteers`) é publicado ([ADR 0076](https://github.com/fiap-hackathon-dclt/.github/blob/main/docs/decisoes/0076-so-o-cadastro-de-voluntarios-e-publicado.md)). A lista (`GET /volunteers/{ngo_id}`) mostra nome e e-mail sem login, e por isso só é alcançada por dentro do cluster ou por `kubectl port-forward -n solidarytech svc/volunteer-service 8083:8083`.

## Observabilidade

```
serviço ──OTLP──▶ otel-collector ─┬─ métricas ─▶ :8889 ◀── Prometheus (ServiceMonitor)
                                  │                            └─ remote_write ─▶ Thanos Receive ─ blocos de 2 h ─▶ S3
                                  │                                   Thanos Query (Receive + Store Gateway) ─▶ Grafana
                                  ├─ logs ─────▶ Loki ◀───────────────────────────────── Grafana
                                  └─ traces, métricas e logs ─▶ Datadog, quando datadog.enabled: true
```

Os serviços conhecem um endereço só, `otel-collector.observability.svc.cluster.local` (4317 gRPC, 4318 HTTP), e todo o roteamento fica no Collector ([ADR 0038](https://github.com/fiap-hackathon-dclt/.github/blob/main/docs/decisoes/0038-observabilidade-collector-no-meio-pilha-no-gitops.md)).

| Peça | Chart | O que faz | Onda |
|---|---|---|---|
| `platform/reloader` | `stakater/reloader` 2.2.21 | Reinicia o Collector quando a configuração ou a conta do Datadog mudam. Só age em quem tem a anotação `reloader.stakater.com/auto` | -3 |
| `platform/observability/kube-prometheus-stack` | 94.4.2 | Prometheus, Grafana e as métricas de nó, container e objetos do cluster. Traz os CRDs de `ServiceMonitor`. O Prometheus roda em duas réplicas, uma por zona, e envia tudo por `remote_write` ao Thanos Receive. Guarda também o destino dos alertas do Grafana, em `alerting/` | -3 |
| `platform/observability/loki` | 7.7.0 (Loki 3.6.20) | Logs, recebidos do Collector por OTLP. Monolítico | -2 |
| `platform/observability/otel-collector` | 0.184.1 (Collector 0.166.0) | O ponto único da telemetria. A configuração é montada no template do chart embrulho | -1 |
| `platform/observability/thanos` | `stevehipwell/thanos` 1.24.3 (Thanos 0.42.5) | O Receive (um roteador e um ingestor, com disco gp3 de 10 GiB, que grava no S3), o Query (junta o Receive e o Store Gateway, e deduplica as réplicas por `prometheus_replica` e `receive_replica`), o Store Gateway (lê o histórico do S3) e o Compactor (um só; compacta, faz downsampling e apaga depois de 30 dias, em todas as resoluções) ([ADRs 0050](https://github.com/fiap-hackathon-dclt/.github/blob/main/docs/decisoes/0050-prometheus-em-duas-zonas-com-thanos.md) e [0057](https://github.com/fiap-hackathon-dclt/.github/blob/main/docs/decisoes/0057-thanos-receive-com-disco-e-desligamento-antes-do-destroy.md)) | — |
| `platform/observability/slo` | próprio | As regras de gravação do SLO do `donation-service`: 11 contas que o Prometheus faz a cada 30 s e guarda como séries `donation:*`, lidas pelo dashboard e pelos alertas. Os 8 alertas do Grafana, listados no `values.yaml`. E o dashboard SRE ([ADRs 0061](https://github.com/fiap-hackathon-dclt/.github/blob/main/docs/decisoes/0061-regras-de-gravacao-a-mao-e-30-dias-pela-razao-das-somas.md), [0062](https://github.com/fiap-hackathon-dclt/.github/blob/main/docs/decisoes/0062-sete-alertas-do-slo-no-grafana.md), [0066](https://github.com/fiap-hackathon-dclt/.github/blob/main/docs/decisoes/0066-dashboard-sre-com-cinco-paineis-por-slo.md) e [0085](https://github.com/fiap-hackathon-dclt/.github/blob/main/docs/decisoes/0085-um-incidente-por-falha.md)) | — |
| `platform/observability/negocio` | próprio | O dashboard de negócio: quanto foi arrecadado, quantas doações entraram e para qual causa ([ADR 0090](https://github.com/fiap-hackathon-dclt/.github/blob/main/docs/decisoes/0090-dashboard-de-negocio-no-grafana.md)) | — |
| `platform/observability/blackbox-exporter` | `prometheus-blackbox-exporter` 12.1.1 (Blackbox 0.30.0) | A sonda: a cada 30 s, o Prometheus pede que ela chame `/donations/health` pela URL pública. Sai pelo NAT e volta pelo ALB, como um usuário, e enxerga o que o SLI não vê, como um 504 gerado pelo ALB. São dois alvos nessa rota: `donation-health` pergunta se dá para doar (só 2xx), e `donation-caminho`, se o pedido chega à aplicação (200 ou 503, com a resposta dela). Outros quatro, um por microsserviço, chamam o `/health` por dentro do cluster: mostram qual serviço está de pé, sem testar o banco nem ter alerta. O resultado é a série `probe_success`, com um dashboard próprio ([ADRs 0063](https://github.com/fiap-hackathon-dclt/.github/blob/main/docs/decisoes/0063-health-check-pelo-blackbox-numa-rota-de-dependencias.md) e [0085](https://github.com/fiap-hackathon-dclt/.github/blob/main/docs/decisoes/0085-um-incidente-por-falha.md)) | — |

- **Discos:** o Prometheus guarda 24 h (ou 3 GB) e o Loki 24 h, em `emptyDir`. O único disco da observabilidade é o do ingestor do Receive, num StorageClass `gp3` do driver EBS CSI, criptografado e com as tags obrigatórias. Ele sai junto com o StatefulSet, para não ficar órfão no destroy
- **Histórico no S3:** o Prometheus envia cada amostra em segundos, por `remote_write`, ao Thanos Receive, que fecha um bloco a cada 2 h e o envia ao bucket `solidarytech-thanos-<conta>`, do `foundation`, que sobrevive ao destroy. O Receive entra pela role IRSA `role-eks-solidarytech-thanos-receive`, com `aws_sdk_auth: true`, sem o qual o cliente S3 ignora a IRSA. Ao ser desligado, ele fecha e envia o bloco aberto. Tudo sai com o rótulo `cluster="eks-solidarytech"` ([ADR 0057](https://github.com/fiap-hackathon-dclt/.github/blob/main/docs/decisoes/0057-thanos-receive-com-disco-e-desligamento-antes-do-destroy.md))
- **Datadog:** `datadog.enabled` no `values.yaml` do Collector liga, junto, o `ExternalSecret` da conta, o exporter e o connector do Datadog nos pipelines e as variáveis do pod ([ADRs 0044](https://github.com/fiap-hackathon-dclt/.github/blob/main/docs/decisoes/0044-conta-do-datadog-trocavel.md) e [0045](https://github.com/fiap-hackathon-dclt/.github/blob/main/docs/decisoes/0045-collector-envia-pelo-exporter-do-datadog.md)). A key e o site vêm do Secrets Manager, gravados pelo `IaC — Observability`
- **A configuração do Collector usa os nomes atuais dos componentes** (`k8s_attributes`, `otlp_http`); foi validada com o binário do Collector 0.166.0, com o Datadog desligado e ligado
- **Grafana:** em <https://grafana.solidarytech.vitaolabs.com.br>, só para IPs liberados (o mesmo ALB da API). Usuário `admin` e a senha do secret `GRAFANA_ADMIN_PASSWORD`, trazida do Secrets Manager por um `ExternalSecret`. A senha gerada pelo chart mudaria a cada sync do Argo CD. A fonte de dados padrão, "Prometheus" (`uid: prometheus`), aponta para o Thanos Query: os painéis leem as réplicas deduplicadas e o histórico do S3 sem mudar nada
- **Alertas do SLO:** em *Alerting*, pasta `SLO`, avaliados a cada minuto no Thanos Query. São quatro de burn rate, dois de consumo do budget de 30 dias, que só valem a partir de 10 mil requisições, e dois das sondas: a do caminho espera 2 min, e a completa, 15, como seguro. Nos 10 min depois de o endereço da API ser pedido, a do caminho não dispara, porque o ambiente ainda está subindo ([ADR 0086](https://github.com/fiap-hackathon-dclt/.github/blob/main/docs/decisoes/0086-carencia-na-sonda-e-nao-existe-mais-curto-no-dns.md)). Cada um leva o rótulo `papel`: os das sondas são `chamar`, que pede ação na hora, e os outros seis são `informar` ([ADRs 0080](https://github.com/fiap-hackathon-dclt/.github/blob/main/docs/decisoes/0080-cada-alerta-tem-um-papel-chamar-ou-informar.md) e [0085](https://github.com/fiap-hackathon-dclt/.github/blob/main/docs/decisoes/0085-um-incidente-por-falha.md)). O sidecar do Grafana os carrega de um ConfigMap com o rótulo `grafana_alert`: mudar um limite é um PR no `values.yaml` do `slo`, e uma mudança na tela não fica
- **Destino dos alertas:** os 8 vão para o canal `#alertas` do Slack, o mesmo dos monitores do Datadog ([ADR 0093](https://github.com/fiap-hackathon-dclt/.github/blob/main/docs/decisoes/0093-datadog-chega-ao-slack-por-webhook.md)). As duas sondas, que são SEV1, também abrem incidente no PagerDuty, as duas no mesmo ([ADRs 0085](https://github.com/fiap-hackathon-dclt/.github/blob/main/docs/decisoes/0085-um-incidente-por-falha.md) e [0094](https://github.com/fiap-hackathon-dclt/.github/blob/main/docs/decisoes/0094-pagerduty-recebe-so-o-que-toca.md)): é a única falha que o Datadog não vê, porque nenhum pedido chega ao serviço. A mensagem começa com o nível, que vem do campo `nivel` de cada alerta no `values.yaml` do `slo`. Vai uma mensagem quando o alerta dispara e outra quando volta ao normal. Enquanto o problema dura, os `informar` só repetem depois de 24 h ([ADR 0087](https://github.com/fiap-hackathon-dclt/.github/blob/main/docs/decisoes/0087-o-mesmo-aviso-uma-vez-por-subida.md)). Os alertas SEV1 e SEV2 também vão para um tópico da AWS, o do `aiops-service`, com a role `role-eks-solidarytech-grafana`; a volta ao normal não vai ([ADR 0100](https://github.com/fiap-hackathon-dclt/.github/blob/main/docs/decisoes/0100-o-alerta-acorda-a-ia-por-sns-sqs-e-keda.md)). A rota dele tem `continue: true`: sem isso, uma SEV1 não chegaria ao Slack nem ao PagerDuty. O endereço do webhook vem do secret `SLACK_WEBHOOK_URL`, e a chave do PagerDuty, da stage `pagerduty`. Os dois chegam pelo Secrets Manager e por um `ExternalSecret`. **Sem esses segredos na AWS, o pod do Grafana não sobe:** quem os grava é o `IaC — Observability`, no `solidarytech-iac`
- **Dashboard SRE:** *SLO do donation-service*, em <https://grafana.solidarytech.vitaolabs.com.br/d/slo-donation-service>. Uma linha para disponibilidade e outra para latência, cada uma com o SLI dos 30 dias, o budget consumido (em 100%, acabou), o burn rate e o consumo ao longo do tempo. Lê as mesmas séries `donation:*` dos alertas. O desenho é o JSON em `platform/observability/slo/dashboards/`: uma edição na tela não fica, e mudar é um PR
- **Dashboard de negócio:** *Negócio: doações e arrecadação*, em <https://grafana.solidarytech.vitaolabs.com.br/d/negocio-doacoes>. Mostra o arrecadado hoje e no mês, as doações, o valor médio, a arrecadação por minuto contra o dia anterior e a de cada dia por causa. O dia começa à meia-noite de Brasília. O valor vem do `analytics-service`, e as doações, do `donation-service`: se só o primeiro parar, a linha do dinheiro cai sem nenhuma doação perdida, e a fila entrega o resto quando ele voltar
- **Dashboard das sondas:** *Blackbox: endereços testados*, em <https://grafana.solidarytech.vitaolabs.com.br/d/blackbox>. O seletor *Endereço testado* aceita um, vários ou todos, e cada selecionado ganha um row com a situação, a disponibilidade no período, o código HTTP, o tempo de resposta, o DNS e o prazo do certificado. O gráfico *Onde o tempo foi gasto* separa DNS, conexão, TLS, espera e transferência. Numa queda, só um serviço em vermelho é aquele serviço; só a `donation-caminho` e a `donation-health` em vermelho é a entrada (DNS, certificado ou ALB); tudo vazio é o cluster, e quem avisa é o Datadog. Uma sonda nova no `values.yaml` do `blackbox-exporter` aparece sozinha
- **Versões fixadas** pelo `Chart.lock` de cada embrulho; os `.tgz` baixados ficam fora do git. O `stevehipwell/thanos` tem um mantenedor só e não assina as versões: a imagem vai fixada por digest, e uma atualização dele pede a comparação do `helm template` das duas versões ([ADR 0058](https://github.com/fiap-hackathon-dclt/.github/blob/main/docs/decisoes/0058-chart-do-thanos-baixado-como-os-outros.md))

```bash
kubectl port-forward -n observability svc/kube-prometheus-stack-grafana 3000:80          # Grafana, sem liberar IP
kubectl port-forward -n observability svc/kube-prometheus-stack-prometheus 9090:9090     # Prometheus (não exposto)
```

## Tráfego sintético

O SLO precisa de tráfego para medir, e o ambiente não tem usuários. Um pod do k6, em `platform/trafego-sintetico`, chama a API a 5 req/s pela URL pública. Ele passa pelo DNS, pela allowlist, pelo TLS e pelo ALB, como um usuário de fora ([ADR 0055](https://github.com/fiap-hackathon-dclt/.github/blob/main/docs/decisoes/0055-trafego-sintetico-com-k6-num-pod-no-cluster.md)). Com essa taxa, cada rota passa do mínimo que o Watchdog do Datadog acompanha ([ADR 0088](https://github.com/fiap-hackathon-dclt/.github/blob/main/docs/decisoes/0088-trafego-sintetico-sobe-para-5-por-segundo.md)).

| Rota | Parte do tráfego | Espera |
|---|---|---|
| `GET /ngos` | 30% | 200 |
| `GET /ngos/{id}` | 14% | 200 |
| `POST /donations` | 14% | 201 |
| `POST /volunteers` | 14% | 201 |
| `GET /totais/causas` | 14% | 200 |
| `GET /donations` | 14% | 200 |

- **Taxa fixa:** o k6 inicia cinco requisições por segundo, responda a API rápido ou devagar. Uma lentidão aparece no SLI, em vez de reduzir o ritmo
- **Saída pelo NAT:** o IP do NAT entra na allowlist pelo `infra` do [`solidarytech-iac`](https://github.com/fiap-hackathon-dclt/solidarytech-iac). Sem ele, o pod só recebe timeout
- **Ligar e desligar:** `replicas` no `values.yaml`, 1 ou 0, por PR
- **Mudar o script:** um PR no `trafego.js`; o Reloader reinicia o pod
- **Log:** só as falhas, uma linha por requisição errada, e o resumo por rota quando o pod é encerrado. O log não vai para o Loki, porque o Collector só recebe OTLP

```bash
kubectl logs -n trafego-sintetico deploy/trafego-sintetico          # falhas do gerador
k6 run -e BASE_URL=https://api.solidarytech.vitaolabs.com.br platform/trafego-sintetico/trafego.js   # na sua máquina, com o IP liberado; Ctrl+C para parar
```

## DefectDojo

O destino dos achados dos scanners, em `platform/defectdojo`: o chart oficial, versão 1.9.80 (DefectDojo 3.6.300), no namespace `defectdojo`. Abre em <https://defectdojo.solidarytech.vitaolabs.com.br>, só para IPs liberados (o mesmo ALB do Grafana), com o usuário `admin` e a senha do secret `DEFECTDOJO_ADMIN_PASSWORD` ([ADR 0114](https://github.com/fiap-hackathon-dclt/.github/blob/main/docs/decisoes/0114-defectdojo-pelo-dominio.md)).

O cluster nasce de novo todo dia, e o DefectDojo não pode nascer vazio junto. O disco do banco e as senhas ficam na stage `foundation` do [`solidarytech-iac`](https://github.com/fiap-hackathon-dclt/solidarytech-iac), que sobrevive ao destroy ([ADR 0111](https://github.com/fiap-hackathon-dclt/.github/blob/main/docs/decisoes/0111-disco-e-senhas-do-defectdojo-fora-do-destroy.md)). Oito cuidados:

- **O disco já existe, e o cluster só o conecta.** O `volumeHandle` em `templates/disco.yaml` é o output `defectdojo_volume_id` da `foundation`. Trocar esse valor falha com o cluster de pé e, na subida seguinte, o DefectDojo abre vazio
- **O banco só roda na `us-east-1b`,** a zona do disco. Sem máquina livre nela, o pod espera o Karpenter subir uma
- **As senhas já estão gravadas no banco.** Mudar um valor no Secrets Manager não muda o banco: os pods passam a usar a senha nova, e o Postgres recusa a conexão. A do `admin` continua a antiga
- **O Job `defectdojo-initializer` roda a cada sync.** Ele cria as tabelas e, só na primeira vez, o `admin`
- **Arquivo anexado pela tela some quando o pod é recriado,** o que acontece a cada destroy. Só o banco fica no disco. A justificativa de um achado vai em texto, na própria nota
- **Atualizar o chart não tem volta.** A versão nova muda as tabelas do banco, e o revert do PR não as desfaz. Antes de atualizar, guarde uma cópia do disco (snapshot do EBS)
- **Por `port-forward` a tela não abre:** o DefectDojo só aceita o endereço do domínio, e responde 400 a qualquer outro
- **Para aposentar o DefectDojo, tire primeiro o Ingress daqui, e só depois o host `defectdojo` da `foundation` do iac.** Sem o certificado, o controller do ALB pode não montar o grupo, e a API ficaria fora do ar junto na subida seguinte (não testado)

```bash
kubectl get pods,pvc -n defectdojo
kubectl logs -n defectdojo job/defectdojo-initializer --tail=50
```

### O importador

> Só a esteira do `aiops-service` manda relatórios. O importador, a fila e o bucket saem depois que o reescaneamento, abaixo, estiver provado em produção ([ADR 0115](https://github.com/fiap-hackathon-dclt/.github/blob/main/docs/decisoes/0115-reescanear-o-que-esta-em-producao.md)).

Quando um relatório chega ao S3, um aviso entra na fila `solidarytech-scan-reports`, e o KEDA cria um Job que o leva ao DefectDojo. O Job está em `templates/importador.yaml`, e o script, em `importador/importar.sh` ([ADR 0113](https://github.com/fiap-hackathon-dclt/.github/blob/main/docs/decisoes/0113-importador-do-defectdojo-em-shell.md)). No DefectDojo, cada serviço é um produto, e cada arquivo de relatório é um teste dele. A falha que some do relatório novo é fechada sozinha.

- **O aviso só sai da fila depois de o DefectDojo aceitar o relatório.** Na quinta falha, ele vai para a `solidarytech-scan-reports-dlq`. Ninguém é avisado, e essa fila some no destroy, junto com o relatório
- **Um scanner novo precisa de uma linha no `case` do script,** com o nome do arquivo e o tipo no DefectDojo. Sem ela, o relatório termina na DLQ
- **Jobs que só descartam aviso são normais.** O S3 manda avisos de teste sempre que o bucket é recriado, a cada subida
- **O importador entra com a senha do `admin`.** Se ela mudar só na tela ou só no GitHub, todo Job falha no login, e os relatórios ficam parados na fila, que também some no destroy
- **Repetir no GitHub uma esteira antiga reabre falhas corrigidas.** O relatório velho chega com a data de hoje e vale como o mais novo, até o próximo merge do serviço
- **O log só existe no cluster,** nos cinco últimos Jobs certos e nos cinco últimos com falha. Ele não vai para o Loki nem para o Datadog

```bash
kubectl get jobs -n defectdojo
kubectl logs -n defectdojo -l app.kubernetes.io/name=defectdojo-importer --tail=20
```

### O reescaneamento

A esteira só olha a imagem no dia do merge, e uma falha pode ser publicada semanas depois. Por isso, um CronJob escaneia de novo as cinco imagens que estão em produção, às 0h, 4h, 8h, 12h, 16h e 20h de Brasília, e entrega o resultado direto na API do DefectDojo ([ADR 0115](https://github.com/fiap-hackathon-dclt/.github/blob/main/docs/decisoes/0115-reescanear-o-que-esta-em-producao.md)). Está em `templates/reescaneamento.yaml`. O `reescaneamento/escanear.sh` roda primeiro, com o Trivy, e o `reescaneamento/entregar.sh` manda os relatórios.

- **Um serviço novo precisa de uma linha em `reescaneamento.servicos`,** no `values.yaml`, com o nome da pasta dele em `apps/`. Sem ela, ninguém reescaneia a imagem
- **A tag vem da `main` deste repositório, não do cluster.** É o que o Argo CD mantém no ar. Com um sync parado, o relatório fala da versão nova, e não da que está rodando
- **Com o cluster desligado, a execução é pulada.** A seguinte olha tudo de novo, então nada se perde, só atrasa
- **Um serviço com problema não impede os outros,** mas o Job termina com falha e tenta mais uma vez. Ninguém é avisado
- **Um relatório sem nenhum pacote não é entregue.** Ele quer dizer que o Trivy não reconheceu a imagem, e o DefectDojo fecharia todos os achados do serviço. A trava não percebe quando só uma parte da imagem deixa de ser lida, como o binário Go
- **O achado marcado como falso positivo ou risco aceito continua assim** nos relatórios seguintes, enquanto for o mesmo achado. Para o DefectDojo, ele vira outro, sem a marcação, quando muda a versão do pacote instalado ou do sistema base da imagem, ou quando mudam o texto, a severidade ou a versão que corrige na base do Trivy
- **O CronJob e a esteira escrevem no mesmo teste,** `<serviço>/trivy-image`, no engagement `Esteira`. Mudar um desses nomes cria um teste novo, e os achados do antigo ficam abertos para sempre
- **O gosec, o Bandit e o Gitleaks não rodam aqui.** Eles leem o código, que só muda com merge, e continuam na esteira

```bash
kubectl get cronjob,jobs -n defectdojo
kubectl logs -n defectdojo -l app.kubernetes.io/name=defectdojo-scanner -c escanear --tail=50
kubectl logs -n defectdojo -l app.kubernetes.io/name=defectdojo-scanner -c entregar --tail=20
```

## Como uma versão chega ao cluster

```
merge na main de solidarytech-microservices
  → CI testa, varre e publica a imagem no ECR, com o SHA do commit como tag
  → CD grava a nova tag no values do serviço, aqui
  → Argo CD detecta a diferença e sincroniza
  → nova versão no cluster
```

O CD é o job `cd` do workflow de cada serviço, que grava aqui com uma deploy key: um commit `chore: promote <serviço> to <sha>`, com o link do commit de origem e da execução no corpo ([ADR 0035](https://github.com/fiap-hackathon-dclt/.github/blob/main/docs/decisoes/0035-cd-automatico-com-deploy-key-no-ssm.md)). Medido no primeiro deploy, em 03/12: do commit aqui ao sync, de 2 a 5 minutos, pelo intervalo de consulta do Argo CD.

Voltar uma versão é um PR revertendo o commit `chore: promote`. A imagem anterior continua no ECR enquanto estiver entre as 30 mais recentes do repositório.

## Validação e proteção da `main`

O workflow [`validate.yml`](.github/workflows/validate.yml) roda em todo PR e em todo push na `main`:

| Passo | O que pega |
|---|---|
| `helm lint` e `helm template` de cada serviço, com o próprio values | Values sem campo obrigatório, como a `tag`, e erro no template |
| kubeconform estrito, com os schemas do Kubernetes 1.37 e dos CRDs | Campo com erro de digitação, tipo errado e objeto sem schema conhecido |
| Os caminhos que o Ingress do `volunteer-service` publica | Qualquer coisa além de `/volunteers`, exato: um erro no values abriria a lista, com nome e e-mail ([ADR 0076](https://github.com/fiap-hackathon-dclt/.github/blob/main/docs/decisoes/0076-so-o-cadastro-de-voluntarios-e-publicado.md)) |
| `promtool test rules` nas regras e nos alertas do chart `slo`, com os dados simulados de `platform/observability/slo/tests/` | PromQL quebrado ou conta errada, que o kubeconform não lê: para ele, a expressão é só um texto. Quem muda uma regra atualiza o resultado esperado no mesmo PR |
| Os alertas do `slo` e os destinos (`alerting/notificacoes.yaml`) carregados num Grafana vazio, na versão do chart | Arquivo que o Grafana recusa, e que o impediria de subir, alerta com identificador repetido, destino faltando e a rota do `aiops` sem `continue`. Não pega um tipo de comparação errado no molde, que só falha na hora de avaliar |
| `jq` no JSON dos dashboards | Arquivo quebrado ou sem painéis. Não confere as consultas |
| kubeconform nas `applications/` | O mesmo, nas Applications do Argo CD |
| Trivy `config` no que cada chart renderiza, **em modo relatório** | Configuração insegura: pod sem `securityContext`, root, sistema de arquivos com escrita, `hostPath`, RBAC amplo. **Não reprova**: a tabela por chart e por regra sai no resumo do job, e os JSONs ficam 30 dias como artefato `trivy-config`, no caminho `solidarytech-gitops/<chart>/<sha>/`, que é o mesmo das esteiras e está pronto para o DefectDojo ([ADR 0056](https://github.com/fiap-hackathon-dclt/.github/blob/main/docs/decisoes/0056-thanos-sem-disco-antes-do-slo.md)) |

Os schemas vêm fixados por commit: um PR valida igual hoje e daqui a um mês. Um tipo de objeto sem schema reprova, então um CRD novo, como os do Datadog, precisa ter schema no catálogo e o grupo dele na lista do `SCHEMAS`, no `validate.yml`. Os schemas ficam em cache entre as execuções, e só são baixados de novo quando esse arquivo muda ([desafio 0047](https://github.com/fiap-hackathon-dclt/.github/blob/main/docs/desafios/0047-validacao-falha-no-download-dos-modelos.md)).

Testado com erros injetados, e os quatro reprovaram: values sem `tag`, `refreshIntervall` no `ExternalSecret`, `replicaCount: "dois"` e `selfHeall` numa Application.

A `main` tem dois rulesets ([ADR 0036](https://github.com/fiap-hackathon-dclt/.github/blob/main/docs/decisoes/0036-dois-rulesets-na-main-do-gitops.md)):

| Ruleset | Regras | Exceção |
|---|---|---|
| `main-por-pr` | PR obrigatório e o check `Validate manifests` verde, sem exigir a branch atualizada | A deploy key do CD, que grava a tag direto |
| `historico-protegido` | Sem apagar a `main` e sem force push | Nenhuma |

Os commits do CD entram sem PR: a validação deles roda depois, no push, como sinal.

**Renomear o job `Validate manifests` trava o merge de todos os PRs.** Os rulesets foram criados por `gh api`, com o login de um admin. Para conferir:

```bash
gh api repos/fiap-hackathon-dclt/solidarytech-gitops/rulesets
```

## Rightsizing

Requests e limits não são chutados: partem de um valor inicial conservador, são medidos sob carga e ajustados aqui, por commit. O enunciado exige que o ajuste chegue ao cluster pelo fluxo GitOps, então o antes e o depois ficam no histórico deste repositório.

## Estado

Os quatro serviços da plataforma, com os PRs validados e o CD automático. A primeira tag de cada um foi gravada à mão ([ADR 0034](https://github.com/fiap-hackathon-dclt/.github/blob/main/docs/decisoes/0034-gitops-servicos-no-cluster.md)); desde o commit `dd819a1` dos microsserviços, quem grava é o CD.
