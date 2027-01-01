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
| `Rollout` | No lugar do `Deployment`, para trocar de versão em blue/green, com teste antes da troca. Desligado por padrão (`rollout.enabled`); hoje, só no `donation-service` ([como funciona](#bluegreen-no-donation-service)) |
| `ConfigMap` | Configuração que não é segredo (fila, tabela, região), como variável de ambiente. Mudou, os pods reiniciam. Com o `Rollout`, ela vai dentro do pod, para um pod antigo não ler a configuração da versão nova |
| `ExternalSecret` | A `DATABASE_URL`, lida do Secrets Manager pelo `ClusterSecretStore` da `addons` |
| `Job` de migration | Cria as tabelas antes do `Deployment`. Roda a cada sync, então o SQL tem de ser idempotente |
| Telemetria (`otel`) | Variáveis `OTEL_*` no container: o nome do serviço (o do release), a versão (a tag da imagem), o ambiente e o endereço do Collector. Desligada por padrão e ligada no values de cada serviço ([ADR 0046](https://github.com/fiap-hackathon-dclt/.github/blob/main/docs/decisoes/0046-instrumentacao-dos-servicos.md)) |
| `ScaledJob` | No lugar do `Deployment` e do `Service`, para quem trabalha e termina, como o `aiops-service`. O KEDA olha a fila a cada 5 s e cria um pod por mensagem; sem mensagem, não há pod. Desligado por padrão. Quem o liga põe `deployment.enabled` e `service.enabled` em `false` ([ADR 0100](https://github.com/fiap-hackathon-dclt/.github/blob/main/docs/decisoes/0100-o-alerta-acorda-a-ia-por-sns-sqs-e-keda.md)) |
| `Role` e `RoleBinding` (`rbac`) | Leitura da API do Kubernetes, só no namespace e nos objetos que o values pedir. Desligada por padrão |

Ordem do sync: segredo e configuração (onda 0) → migration (onda 1) → `Deployment` ou `Rollout` (onda 2).

| Serviço | Porta | Réplicas | Na API | AWS | Banco |
|---|---|---|---|---|---|
| `ngo-service` | 8081 | 1 | `/ngos` | — | PostgreSQL `ngo_db` |
| `donation-service` | 8082 | 2 (caminho crítico) | `/donations` | publica na fila de doações | PostgreSQL `donation_db` |
| `volunteer-service` | 8083 | 1 | `/volunteers`, só o cadastro | DynamoDB `SolidaryTechVolunteers` | — |
| `analytics-service` | 8084 | 1 | `/totais` | consome a fila; DynamoDB `SolidaryTechAnalytics` | — |
| `aiops-service` | — | nenhuma; um pod por alerta | — | consome a fila de alertas; DynamoDB `SolidaryTechAIOps` | — |

O `aiops-service` recebe um alerta SEV1 ou SEV2 do Grafana ou do Datadog, junta os fatos, pede uma hipótese à IA da OpenAI e manda tudo no Slack numa mensagem só (ADRs [0098](https://github.com/fiap-hackathon-dclt/.github/blob/main/docs/decisoes/0098-auxiliar-de-diagnostico-com-ia-para-sev1-e-sev2.md) e [0103](https://github.com/fiap-hackathon-dclt/.github/blob/main/docs/decisoes/0103-os-guardrails-da-ia-ficam-no-codigo.md)). Ele fica no namespace `aiops`, e no Argo CD aparece **sem nenhum pod**: é o normal dele. Sete cuidados:

- **O `activeDeadlineSeconds` (480) tem de ser menor que os 600 s em que a fila esconde a mensagem.** Se for maior, dois pods analisam o mesmo alerta. Os 600 s ficam no `solidarytech-iac`, em `infra/aiops.tf`
- **Quem tenta de novo é a fila, não o Job.** A mensagem reaparece 10 min depois de lida, e na terceira falha vai para a fila `solidarytech-aiops-alerts-dlq`
- **O texto do alerta é um contrato.** Os seis campos saem de `kube-prometheus-stack/alerting/notificacoes.yaml` e, nos alertas do Datadog, de `datadog/aiops.tf`, no `solidarytech-iac`. São lidos pelo `alerta.py` do serviço: mudou um lado, mudam os outros
- **O log fica só no pod.** Ficam guardados os 20 últimos Jobs que deram certo e os 20 últimos que falharam
- **Um Job com "Fila vazia" no log é normal.** A contagem de mensagens do SQS chega atrasada, e o KEDA cria um ou outro à toa. Vários seguidos, por minutos, indicam uma mensagem escondida: uma análise falhou, e a fila só a devolve depois dos 600 s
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

## Blue/green no `donation-service`

Uma versão nova só recebe usuários depois de passar num teste. Quem conduz a troca é o Argo Rollouts, instalado por `platform/argo-rollouts` (chart 2.44.3, onda -3), que só enxerga o namespace `solidarytech` ([ADR 0120](https://github.com/fiap-hackathon-dclt/.github/blob/main/docs/decisoes/0120-blue-green-com-teste-antes-da-troca.md)).

| Passo | O que acontece | Quem atende os usuários |
|---|---|---|
| 1. Subida | A versão nova sobe inteira, num grupo próprio do ALB com 0% dos pedidos | A antiga |
| 2. Teste | O k6 chama os pods dela por 1 min, a 10 pedidos por segundo. Com 1% de erro ou mais, ou com p95 de 100 ms ou mais, a versão é barrada. É também o tempo de o ALB aprovar os pods | A antiga |
| 3. Troca | O ALB passa 100% dos pedidos para a nova | A nova |
| 4. Conferência | O Prometheus confere a nova 15 vezes, a cada 30 s: erro, lentidão e a sonda pública. Os limites são os do teste. Na segunda conferência ruim da mesma medida, os usuários voltam sozinhos para a antiga, que segue de pé até o fim | A nova |

- **Versão barrada ou desfeita pede um PR de reversão no mesmo dia.** Reverta o commit `chore: promote`. A primeira subida do ambiente não tem versão antiga para manter e **pula o teste e a conferência**: sem a reversão, a versão com defeito entra no ar na manhã seguinte
- **O teste não protege de tudo.** A migration roda no banco de produção antes dele, e a versão nova já usa o mesmo banco e a mesma fila. Uma versão barrada ainda pode ter atrapalhado quem estava na antiga. Ele também não vê falha na fila: o serviço responde 201 sem esperar o envio ao SQS. Quem pega é o monitor `fila_envio`, do Datadog, que avisa no teste e depois da troca, mas não barra a versão
- **A conferência olha só a versão nova,** pelo código que o nome do pod carrega, e só enxerga erro e lentidão uns 2 min 30 s depois da troca. Até lá, quem protege é a sonda
- **Ela também desfaz a troca sem culpa da versão:** se o banco cair, se o Prometheus ficar uns 5 min fora ou se não chegar dado nenhum até o fim. Com o tráfego sintético desligado e sem usuários, todo deploy seria desfeito. Passado o problema, o `Retry`, no menu do `Rollout` no Argo CD, começa a troca de novo
- **Para voltar à mão durante a conferência, use o `Abort`, no menu do `Rollout` no Argo CD, e não o `Rollback`.** O `Rollback` muda a versão no cluster, e o Argo CD desfaz, porque quem manda é o Git. Depois da conferência, a volta é só pelo Git, e passa pelo teste de novo: uns 2 min até a troca
- **O teste conta nas métricas de produção,** porque o k6 chama os mesmos pods que vão atender os usuários. Uma versão barrada gasta budget de erros: a de 31/12/2026 teria gasto 36% do mês. Se quase tudo falhar, ela passa dos 10% de erro do monitor do Datadog, toca o celular como SEV1 e acorda a IA. Se só as doações falharem, fica perto de 4%, e ele não toca. Para saber se algum usuário foi afetado, olhe o peso da versão nova no `Rollout`: barrada no teste, ela nunca saiu de 0%
- **Barrada, a versão nova fica de pé por 10 min, sem usuários,** para dar tempo de ler o log dela no Argo CD. O pod do k6 fica até o Argo Rollouts limpar o histórico
- **As doações do teste são gravadas de verdade:** cerca de 120 por deploy, de dez doadores que voltam, cada vez com outro valor: `Teste de deploy (k6)` e um número de 0 a 9. São centavos porque o valor chega ao dashboard de negócio pela fila: somam uns R$ 8 por deploy
- **O roteiro do teste, a rota medida e a sonda** ficam em `rollout`, no `values-prod.yaml` do serviço. Quem ligar o blue/green em outro serviço escreve os dele
- **Ligar ou desligar o `rollout.enabled` pede o ambiente desligado.** Com ele ligado, o Argo CD apagaria o formato antigo antes de criar o novo, e o serviço ficaria sem nenhum pod
- **Espere o Rollout ficar `Healthy` antes de outro merge que mude o serviço.** Uma terceira versão durante a conferência leva os usuários de volta para a antiga, com alguns segundos de falha. Reverter pode a qualquer momento
- **No Argo CD, `Degraded` pede olhar a mensagem:** `RolloutAborted` é versão barrada no teste ou desfeita na conferência, e `ProgressDeadlineExceeded` é versão que não conseguiu subir. Nos três casos, os usuários ficam na antiga

```bash
kubectl get rollout,analysisrun,jobs -n solidarytech
kubectl get rollout donation-service -n solidarytech -o jsonpath='{.status.phase}: {.status.message}'
```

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
- **Alertas do SLO:** em *Alerting*, pasta `SolidaryTech`, avaliados a cada minuto no Thanos Query. São quatro de burn rate, dois de consumo do budget de 30 dias, que só valem a partir de 10 mil requisições, e dois das sondas: a do caminho espera 2 min, e a completa, 15, como seguro. Nos 10 min depois de o endereço da API ser pedido, a do caminho não dispara, porque o ambiente ainda está subindo ([ADR 0086](https://github.com/fiap-hackathon-dclt/.github/blob/main/docs/decisoes/0086-carencia-na-sonda-e-nao-existe-mais-curto-no-dns.md)). Cada um leva o rótulo `papel`: os das sondas são `chamar`, que pede ação na hora, e os outros seis são `informar` ([ADRs 0080](https://github.com/fiap-hackathon-dclt/.github/blob/main/docs/decisoes/0080-cada-alerta-tem-um-papel-chamar-ou-informar.md) e [0085](https://github.com/fiap-hackathon-dclt/.github/blob/main/docs/decisoes/0085-um-incidente-por-falha.md)). O sidecar do Grafana os carrega de um ConfigMap com o rótulo `grafana_alert`: mudar um limite é um PR no `values.yaml` do `slo`, e uma mudança na tela não fica
- **Destino dos alertas:** os 8 vão para o canal `#alertas` do Slack, o mesmo dos monitores do Datadog ([ADR 0093](https://github.com/fiap-hackathon-dclt/.github/blob/main/docs/decisoes/0093-datadog-chega-ao-slack-por-webhook.md)). As duas sondas, que são SEV1, também abrem incidente no PagerDuty, as duas no mesmo ([ADRs 0085](https://github.com/fiap-hackathon-dclt/.github/blob/main/docs/decisoes/0085-um-incidente-por-falha.md) e [0094](https://github.com/fiap-hackathon-dclt/.github/blob/main/docs/decisoes/0094-pagerduty-recebe-so-o-que-toca.md)): é a única falha que o Datadog não vê, porque nenhum pedido chega ao serviço. A mensagem começa com o nível, que vem do campo `nivel` de cada alerta no `values.yaml` do `slo`. Vai uma mensagem quando o alerta dispara e outra quando volta ao normal. Enquanto o problema dura, os `informar` só repetem depois de 24 h ([ADR 0087](https://github.com/fiap-hackathon-dclt/.github/blob/main/docs/decisoes/0087-o-mesmo-aviso-uma-vez-por-subida.md)). Os alertas SEV1 e SEV2 também vão para um tópico da AWS, o do `aiops-service`, com a role `role-eks-solidarytech-grafana`; a volta ao normal não vai ([ADR 0100](https://github.com/fiap-hackathon-dclt/.github/blob/main/docs/decisoes/0100-o-alerta-acorda-a-ia-por-sns-sqs-e-keda.md)). A rota dele tem `continue: true`: sem isso, uma SEV1 não chegaria ao Slack nem ao PagerDuty. O endereço do webhook vem do secret `SLACK_WEBHOOK_URL`, e a chave do PagerDuty, da stage `pagerduty`. Os dois chegam pelo Secrets Manager e por um `ExternalSecret`. **Sem esses segredos na AWS, o pod do Grafana não sobe:** quem os grava é o `IaC — Observability`, no `solidarytech-iac`
- **Pastas dos dashboards:** `SolidaryTech` tem os nossos, e `Cluster`, os que vêm com o chart (Kubernetes, nós, Prometheus e Grafana). O nome sai da anotação `grafana_folder` do ConfigMap: um sistema novo ganha a pasta dele escrevendo o nome ali. Sem a anotação, o dashboard fica solto na raiz ([ADR 0118](https://github.com/fiap-hackathon-dclt/.github/blob/main/docs/decisoes/0118-dashboards-do-grafana-em-pastas-por-sistema.md))
- **Dashboard SRE:** *SLO do donation-service*, em <https://grafana.solidarytech.vitaolabs.com.br/d/slo-donation-service>. Uma linha para disponibilidade e outra para latência, cada uma com o SLI dos 30 dias, o budget consumido (em 100%, acabou), o burn rate e o consumo ao longo do tempo. Lê as mesmas séries `donation:*` dos alertas. O desenho é o JSON em `platform/observability/slo/dashboards/`: uma edição na tela não fica, e mudar é um PR
- **Dashboard de negócio:** *Negócio: doações e arrecadação*, em <https://grafana.solidarytech.vitaolabs.com.br/d/negocio-doacoes>. Mostra o arrecadado hoje e no mês, as doações, o valor médio, a arrecadação por minuto contra o dia anterior e a de cada dia por causa. O dia começa à meia-noite de Brasília. O valor vem do `analytics-service`, e as doações, do `donation-service`: se só o primeiro parar, a linha do dinheiro cai sem nenhuma doação perdida, e a fila entrega o resto quando ele voltar
- **Dashboard das sondas:** *Blackbox: endereços testados*, em <https://grafana.solidarytech.vitaolabs.com.br/d/blackbox>. O seletor *Endereço testado* aceita um, vários ou todos, e cada selecionado ganha um row com a situação, a disponibilidade no período, o código HTTP, o tempo de resposta, o DNS e o prazo do certificado. O gráfico *Onde o tempo foi gasto* separa DNS, conexão, TLS, espera e transferência. Numa queda, só um serviço em vermelho é aquele serviço; só a `donation-caminho` e a `donation-health` em vermelho é a entrada (DNS, certificado ou ALB); tudo vazio é o cluster, e quem avisa é o Datadog. Uma sonda nova no `values.yaml` do `blackbox-exporter` aparece sozinha
- **Dashboard de logs:** *Logs: microsserviços*, em <https://grafana.solidarytech.vitaolabs.com.br/d/logs-microsservicos>. Mostra os erros de cada serviço, os que mais se repetem, com o motivo, e as linhas. Os filtros de nível e de busca valem só para a lista de linhas. Abrindo uma linha que tem trace, há o link dele no Datadog. Zero erro não garante serviço de pé: quem diz isso são as sondas ([ADR 0117](https://github.com/fiap-hackathon-dclt/.github/blob/main/docs/decisoes/0117-dashboard-de-logs-dos-microsservicos.md))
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

## Como uma versão chega ao cluster

```
merge na main de solidarytech-microservices
  → CI testa, varre e publica a imagem no ECR, com o SHA do commit como tag
  → CD grava a nova tag no values do serviço, aqui
  → Argo CD detecta a diferença e sincroniza
  → nova versão no cluster; no donation-service, só depois do teste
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
| Trivy `config` no que cada chart renderiza, **em modo relatório** | Configuração insegura: pod sem `securityContext`, root, sistema de arquivos com escrita, `hostPath`, RBAC amplo. **Não reprova**: a tabela por chart e por regra sai no resumo do job, e os JSONs ficam 30 dias como artefato `trivy-config`, no caminho `solidarytech-gitops/<chart>/<sha>/` ([ADR 0056](https://github.com/fiap-hackathon-dclt/.github/blob/main/docs/decisoes/0056-thanos-sem-disco-antes-do-slo.md)) |

Os schemas vêm fixados por commit: um PR valida igual hoje e daqui a um mês. Um tipo de objeto sem schema reprova, então um CRD novo, como os do Datadog, precisa ter schema no catálogo e o grupo dele na lista do `SCHEMAS`, no `validate.yml`. A exceção é a própria definição (`CustomResourceDefinition`) nos charts da plataforma: ela não tem schema nesse endereço, e a esteira a pula. Os schemas ficam em cache entre as execuções, e só são baixados de novo quando esse arquivo muda ([desafio 0047](https://github.com/fiap-hackathon-dclt/.github/blob/main/docs/desafios/0047-validacao-falha-no-download-dos-modelos.md)).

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
