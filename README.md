# CI/CD com Tekton + Argo CD

Pipelines Tekton (`maven-buildah` e `generic-buildah`) publicadas via Argo CD
(OpenShift GitOps) usando o padrão *app of apps*.

## Estrutura

```
argocd/
  bootstrap/root-app.yaml   # Application raiz, aplicada uma única vez
  apps/                     # Chart do app of apps (gera as Applications filhas)
    values.yaml             # <- configuração de namespaces e do cluster
platform/
  openshift-pipelines-operator/  # Subscription do operador OpenShift Pipelines
cicd-pipelines/
  helm/                     # Chart com pipelines, tasks, triggers e RBAC
  raw/custom-images/yq/     # Imagem yq usada pelas tasks (namespace openshift)
```

## Bootstrap

```bash
oc apply -f argocd/bootstrap/root-app.yaml
```

A `cicd-root` cria:

- `openshift-pipelines-operator`: instala o operador OpenShift Pipelines;
- `cicd-pipelines-<namespace>`: uma Application por item de
  `pipelineNamespaces`, que cria o namespace (se não existir) e instala o chart.

## Publicar as pipelines em outro namespace

Adicione um item em `argocd/apps/values.yaml` e faça commit:

```yaml
pipelineNamespaces:
  - name: openshift-cicd
    values: {}
  - name: outro-namespace
    values: {}   # sobrescreve pipelinesDefaults se necessário
```

## URLs do cluster

Todas as URLs são derivadas de `clusterDomain` (wildcard `*.apps` do cluster):

| Recurso | URL |
|---|---|
| Routes dos EventListeners | `<eventlistener>-<namespace>.<clusterDomain>` |
| SonarQube | `https://sonarqube.<clusterDomain>` (ou `sonarqube.hostUrl`) |
| Mirror Maven (Nexus) | `https://nexus.<clusterDomain>/repository/maven-public/` (ou `maven.mirrorUrl`) |

## Segunda etapa (ferramentas periféricas)

Ainda não instaladas no cluster; as pipelines existem mas precisam delas para executar:

- **HashiCorp Vault + External Secrets Operator**: `ClusterSecretStore` `hashicorp-vault`
  com as chaves em `kv/cicd/{git,redhat-pull-secret,sonarqube/sonarqube-token,argocd}`.
  Depois, `externalSecrets.enabled: true`.
- **SonarQube** em `sonarqube.<clusterDomain>`.
- **Nexus** em `nexus.<clusterDomain>`.
- **Imagem yq** (`cicd-pipelines/raw/custom-images/yq`) no namespace `openshift`.
- **Task `argocd-task-sync-and-wait`** no namespace `openshift-pipelines`.
- ServiceNow: fora do escopo (`serviceNow.enabled: false`).
