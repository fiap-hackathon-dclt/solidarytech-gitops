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

## Rightsizing

Requests e limits não são chutados: partem de um valor inicial conservador, são medidos sob carga e ajustados aqui, por commit. O enunciado exige que o ajuste chegue ao cluster pelo fluxo GitOps, então o antes e o depois ficam no histórico deste repositório.

## Estado

Os quatro serviços. A primeira tag de cada um foi gravada à mão; o CD automático é a próxima etapa.
