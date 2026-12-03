# solidarytech-gitops

Estado desejado do cluster da **SolidaryTech**. O Argo CD observa este repositório e sincroniza o cluster com ele.

É a **única via de deploy**. Ninguém roda `kubectl apply` na própria máquina: para mudar o que está no cluster, muda-se este repositório, e o histórico de commits é o registro auditável do que foi promovido, quando e por qual build.

## Estrutura

```
applications/   uma Application do Argo CD por serviço; a root application (stage addons) sincroniza esta pasta
apps/<serviço>/values-prod.yaml   imagem, porta, requests e limits, configuração, segredo e tabelas de cada serviço
charts/base/    um chart só, instalado uma vez por serviço
```

É o desenho do ToggleMaster. O CD (`reusable-workflows/cd.yml`) grava a tag nova em `apps/<serviço>/values-prod.yaml`.

| Peça do chart | O que faz |
|---|---|
| `Deployment` e `Service` | Só `ClusterIP`: nada é exposto na internet. Acesso por `kubectl port-forward` |
| `ServiceAccount` | Anotada com a role IRSA do serviço, criada pela `infra` |
| `ConfigMap` | Configuração que não é segredo (fila, tabela, região), como variável de ambiente. Mudou, os pods reiniciam |
| `ExternalSecret` | A `DATABASE_URL`, lida do Secrets Manager pelo `ClusterSecretStore` da `addons` |
| `Job` de migration | Cria as tabelas antes do `Deployment`. Roda a cada sync, então o SQL tem de ser idempotente |

Ordem do sync: segredo e configuração (onda 0) → migration (onda 1) → `Deployment` (onda 2).

| Serviço | Porta | Réplicas | AWS | Banco |
|---|---|---|---|---|
| `ngo-service` | 8081 | 1 | — | PostgreSQL `ngo_db` |
| `donation-service` | 8082 | 2 (caminho crítico) | publica na fila de doações | PostgreSQL `donation_db` |
| `volunteer-service` | 8083 | 1 | DynamoDB `SolidaryTechVolunteers` | — |
| `analytics-service` | 8084 | 1 | consome a fila; DynamoDB `SolidaryTechAnalytics` | — |

```bash
kubectl port-forward -n solidarytech svc/donation-service 8082:8082
curl -X POST localhost:8082/donations -H 'Content-Type: application/json' \
  -d '{"ngo_id": 1, "amount": 50, "donor_name": "Teste"}'
```

## O que ainda vai morar aqui

| Peça | Conteúdo |
|---|---|
| **Observabilidade** | Collector OpenTelemetry e a integração com o Datadog |
| **Dashboards** | O dashboard SRE, com SLIs, SLOs e consumo do error budget do `donation-service` |
| **DefectDojo** | O destino dos achados dos scanners, com o importador do KEDA |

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
| kubeconform nas `applications/` | O mesmo, nas Applications do Argo CD |

Os schemas vêm fixados por commit: um PR valida igual hoje e daqui a um mês. Um tipo de objeto sem schema reprova, então um CRD novo, como os do KEDA ou do Datadog, precisa ter schema no catálogo.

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

Os quatro serviços, com os PRs validados e o CD automático. A primeira tag de cada um foi gravada à mão ([ADR 0034](https://github.com/fiap-hackathon-dclt/.github/blob/main/docs/decisoes/0034-gitops-servicos-no-cluster.md)); desde o commit `dd819a1` dos microsserviços, quem grava é o CD.
