# CI/CD com Tekton + Argo CD

Pipelines Tekton (`maven-buildah` e `generic-buildah`) e as ferramentas de que elas
dependem (Vault + External Secrets, SonarQube, Red Hat Quay + MCG e imagem yq), publicadas via
Argo CD (OpenShift GitOps) usando o padrão *app of apps*.

## Estrutura

```
argocd/
  bootstrap/root-app.yaml        # Application raiz, aplicada uma única vez
  apps/                          # Chart do app of apps (gera as Applications filhas)
    values.yaml                  # <- componentes de plataforma, namespaces e cluster
platform/
  openshift-pipelines-operator/  # Operador OpenShift Pipelines + Manual Approval Gate
  external-secrets-operator/     # Operador External Secrets + ClusterSecretStore hashicorp-vault
  vault/                         # HashiCorp Vault (modo dev) + Job de configuração
  sonarqube/                     # SonarQube Community + PostgreSQL
  quay-operator/                 # Operador Red Hat Quay
  mcg-operator/                  # Operador Multicloud Object Gateway (NooBaa)
  mcg/                           # NooBaa standalone + backing store pv-pool (EBS)
  quay/                          # QuayRegistry (registry das imagens) + Job que cria quayadmin/cicd
  yq-image/                      # Imagem yq no namespace openshift
cicd-pipelines/helm/             # Chart com pipelines, tasks, triggers, RBAC e ExternalSecrets
scripts/seed-vault.sh            # Popula os segredos das pipelines no Vault
scripts/configure-cluster.sh     # Ajustes do cluster todo: plugin, CA do *.apps, pull secret do Quay
```

Instalação completa em um cluster novo, com todos os passos e problemas encontrados: [docs/INSTALACAO.md](docs/INSTALACAO.md).

## Bootstrap

Pré-requisitos: OpenShift GitOps instalado e o Secret de repositório do Argo CD
(`repo-github-cicd` em `openshift-gitops`) com acesso a este repositório.

```bash
oc apply -f argocd/bootstrap/root-app.yaml   # 1. cria tudo via Argo CD
./scripts/seed-vault.sh                      # 2. popula o Vault (após as Applications ficarem Healthy)
./scripts/configure-cluster.sh               # 3. ajustes do cluster todo (uma vez por cluster)
```

O `configure-cluster.sh` cuida do que o Argo CD não deve gerenciar, porque são recursos
singleton do cluster ou conteúdo específico de cada cluster:

- **Plugin do OpenShift Pipelines no console.** O operador instalado por Subscription cria
  o `ConsolePlugin`, mas não o habilita. A lista `spec.plugins` do Console é atômica: se o
  Argo CD a gerenciasse, sobrescreveria os plugins de outros operadores.
- **Confiança na CA do `*.apps`** (autoassinada), via `proxy/cluster` `trustedCA`. Com isso,
  o buildah das pipelines faz push no Quay por HTTPS e os nós puxam as imagens. O MCO
  aplica a mudança reiniciando serviços, sem reboot dos nós.
- **Usuário `cicd` do Quay no pull secret global.** Os repositórios do Quay são privados, e
  os nós puxam as imagens sem pull secret por namespace. Essa mudança não interrompe os nós.

A `cicd-root` cria uma Application por item de `platform` e uma
`cicd-pipelines-<namespace>` por item de `pipelineNamespaces`. As ondas de sync
ordenam a criação; a convergência vem do retry de cada Application.

## Publicar as pipelines em outro namespace

Adicione um item em `argocd/apps/values.yaml` e faça commit:

```yaml
pipelineNamespaces:
  - name: openshift-cicd
    values: {}
  - name: outro-namespace
    values: {}   # sobrescreve pipelinesDefaults se necessário
```

O ClusterSecretStore é compartilhado: o novo namespace recebe os mesmos segredos
sem passo adicional (rode `scripts/seed-vault.sh` só se o Vault tiver reiniciado).

## URLs do cluster

Todas as URLs são derivadas de `clusterDomain` (wildcard `*.apps` do cluster).
O certificado do `*.apps` é autoassinado. Por isso o sonar-scanner usa HTTP na Route
do SonarQube (`insecureEdgeTerminationPolicy: Allow`). O push e o pull no Quay usam
HTTPS, porque o `configure-cluster.sh` faz o cluster confiar nessa CA. No navegador, use HTTPS.

| Recurso | URL |
|---|---|
| Routes dos EventListeners | `https://<eventlistener>-<namespace>.<clusterDomain>` |
| SonarQube | `http(s)://sonarqube.<clusterDomain>` (ou `sonarqube.hostUrl`) |
| Red Hat Quay (imagens das aplicações) | `https://quay.<clusterDomain>` (ou `imageRegistry.host`) |
| Vault (UI) | `https://vault.<clusterDomain>` |

## Segredos

As pipelines leem os segredos do Vault via External Secrets
(`ClusterSecretStore` `hashicorp-vault`, auth kubernetes). O `scripts/seed-vault.sh`
os grava a partir do próprio cluster; nenhum valor passa pelo Git:

| Vault (kv-v2) | Secret no namespace das pipelines | Origem |
|---|---|---|
| `kv/cicd/git` | `git-credentials` (basic-auth, `tekton.dev/git-0`) | Secret `repo-github-cicd` do Argo CD |
| `kv/cicd/redhat-pull-secret` | `redhat-pull-secret` (dockerconfigjson) | `openshift-config/pull-secret` |
| `kv/cicd/sonarqube/sonarqube-token` | `sonarqube-token` | token `tekton` gerado na API do SonarQube |
| `kv/cicd/argocd` | `argocd-env-secret` | admin do `openshift-gitops-cluster` |
| `kv/cicd/github-webhook` | `github-webhook-secret` | gerado no primeiro seed (mesmo valor do *Secret* dos webhooks no GitHub) |
| `kv/cicd/quay` | `quay-push-secret` (dockerconfigjson, push do buildah) | Secret `quay/quay-cicd` |

As senhas de admin do SonarQube (`sonarqube/sonarqube-admin`, usuário `admin`), a do
banco do Sonar e as do Quay (`quay/quay-admin` para o super usuário `quayadmin` e
`quay/quay-cicd` para o usuário `cicd` das pipelines) são geradas pelo External Secrets
(gerador `Password`), uma única vez. O Job `quay-configure` cria os dois usuários do Quay.
O super usuário `gitops` (em `extraSuperUsers`, com `FEATURE_SUPERUSERS_FULL_ACCESS`, ou seja,
vê todas as organizações e repositórios) foi criado à mão pela API do Quay. A senha dele
não fica no Git.

Com o Nexus removido, o Maven baixa as dependências do Maven Central
(`maven.mirrorUrl` para usar outro mirror). O PVC `maven-repo-pvc` guarda o cache `~/.m2`
entre as execuções.

### Vault em modo dev

O Vault roda em **modo dev** (em memória, token root `root`): adequado só para
demonstração. **Se o pod `vault-0` reiniciar, tudo o que está nele se perde.** Os
Secrets já criados continuam nos namespaces, mas param de ser atualizados até você rodar:

```bash
./scripts/seed-vault.sh
```

O script reaplica a configuração do Vault, grava os segredos e força a sincronização
dos ExternalSecrets.

## Disparo por webhook (GitHub)

Os EventListeners (`maven-buildah`, `generic-buildah` e as variantes `cobuild-*`)
recebem webhooks de **push do GitHub**:

- A assinatura é validada pelo ClusterInterceptor `github` com o Secret `github-webhook-secret`.
- Só as branches `dev`, `hml` e `prod` disparam a pipeline, e o nome da branch é o ambiente.
  As demais (`main`, `kustomize`...) são ignoradas.
- O repositório da aplicação também é o repositório GitOps. A pipeline atualiza a imagem na
  branch `kustomize` (`GITOPS_BRANCH`), que é a branch observada pelo Argo CD.
- No cobuild, o app (item de `apps[]` no `.tekton.yaml`) vai na URL do webhook:
  `https://<route>/?app=<nome>`.
- **Monorepo**: `apps[].path` no `.tekton.yaml` indica a pasta do app, por exemplo `path: backend`.
  Ela vira o diretório do Maven, o contexto do buildah e as fontes do SonarQube. Nesse caso,
  o Containerfile padrão passa a ser `<path>/container/Containerfile`. Sem `path`, vale a raiz.
- **Filtro por pasta**: `?path=<pasta-ou-arquivo>` na URL do webhook. Para vários caminhos, use
  `?path=a,b` ou `?path=a&path=b`.
  O EventListener só dispara quando o push altera algo dentro de um desses caminhos.
  Sem `path`, qualquer push nas branches dev/hml/prod dispara.

### Monorepo com uma pipeline por pasta

Cada app do repositório tem uma entrada em `apps[]` no `.tekton.yaml`, com o seu `path`, e
um webhook próprio apontando para o EventListener **cobuild** da pipeline certa:

| Pasta | Pipeline | Payload URL do webhook |
|---|---|---|
| `backend/` | maven-buildah | `https://cobuild-maven-buildah-openshift-cicd.<clusterDomain>/?app=quarkus-backend&path=backend` |
| `front-end/` | generic-buildah | `https://cobuild-generic-buildah-openshift-cicd.<clusterDomain>/?app=front-end&path=front-end` |

Um push que altera só `front-end/` roda apenas a generic-buildah, e um push que altera só
`backend/` roda apenas a maven-buildah. Se o push altera as duas pastas, as duas rodam.
Arquivos fora dessas pastas, como o `README.md` da raiz ou o `.tekton.yaml`, não disparam nada.

Para configurar, em *Settings → Webhooks* do repositório da aplicação:

| Campo | Valor |
|---|---|
| Payload URL | `https://maven-buildah-openshift-cicd.<clusterDomain>` (ou `generic-buildah-...`) |
| Content type | `application/json` |
| Secret | `oc get secret github-webhook-secret -n openshift-cicd -o jsonpath='{.data.secretToken}' \| base64 -d` |
| Events | *Just the push event* |

O PAT em `kv/cicd/git` (o do Argo CD) precisa de permissão de escrita no repositório da
aplicação, porque a pipeline faz push na branch `kustomize`.

## Aprovação manual de deploy (produção)

O Manual Approval Gate do OpenShift Pipelines pausa as pipelines `maven-buildah`
e `generic-buildah` entre `build-image` e `update-gitops` quando
`ENVIRONMENT_TO_DEPLOY` está em `manualApproval.environments` (padrão: `prod`,
branch `prod`). Nos demais ambientes a task `manual-approval` é
pulada e o fluxo segue normal.

- **Quem aprova:** membros do Group `aprovadores-prd`, definido em
  `argocd/apps/values.yaml` (`platform.openshift-pipelines-operator.values.approvalGroups`).
  O grupo é gerido pelo Git: `oc adm groups add-users` é revertido pelo Argo CD.
- **Como aprovar:** no console, em Pipelines > aba *Approvals* (ou no próprio
  PipelineRun), botões *Approve*/*Reject*. Via CLI:
  `opc approvaltask approve <nome> -n openshift-cicd -m "comentário"`.
- **Rejeição ou timeout** (`manualApproval.timeout`, padrão 4h): a pipeline falha
  e nada é publicado no repositório GitOps.
- **Auditoria:** o status do `ApprovalTask` registra quem aprovou/rejeitou e quando.

## Fora do escopo

- **ServiceNow**: desligado (`serviceNow.enabled: false`).
- **Maven**: a task `maven-custom` usa `ubi8/openjdk-21` (Maven 3.8.5). Projetos com
  `maven-enforcer` exigindo Maven ≥ 3.9 precisam de `-Denforcer.skip=true` nos goals
  do `.tekton.yaml` ou de outra imagem.
