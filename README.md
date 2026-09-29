# CI/CD com Tekton + Argo CD

Pipelines Tekton (`maven-buildah` e `generic-buildah`) e as ferramentas de que elas
dependem (Vault + External Secrets, SonarQube, Nexus e imagem yq), publicadas via
Argo CD (OpenShift GitOps) usando o padrão *app of apps*.

## Estrutura

```
argocd/
  bootstrap/root-app.yaml        # Application raiz, aplicada uma única vez
  apps/                          # Chart do app of apps (gera as Applications filhas)
    values.yaml                  # <- componentes de plataforma, namespaces e cluster
platform/
  openshift-pipelines-operator/  # Operador OpenShift Pipelines
  external-secrets-operator/     # Operador External Secrets + ClusterSecretStore hashicorp-vault
  vault/                         # HashiCorp Vault (modo dev) + Job de configuração
  sonarqube/                     # SonarQube Community + PostgreSQL
  nexus/                         # Nexus Repository (mirror Maven)
  yq-image/                      # Imagem yq no namespace openshift
cicd-pipelines/helm/             # Chart com pipelines, tasks, triggers, RBAC e ExternalSecrets
scripts/seed-vault.sh            # Popula os segredos das pipelines no Vault
```

## Bootstrap

Pré-requisitos: OpenShift GitOps instalado e o Secret de repositório do Argo CD
(`repo-github-cicd` em `openshift-gitops`) com acesso a este repositório.

```bash
oc apply -f argocd/bootstrap/root-app.yaml   # 1. cria tudo via Argo CD
./scripts/seed-vault.sh                      # 2. popula o Vault (após as Applications ficarem Healthy)
# 3. habilita o plugin do OpenShift Pipelines no console (uma vez por cluster)
oc patch console.operator.openshift.io cluster --type json \
  -p '[{"op":"add","path":"/spec/plugins/-","value":"pipelines-console-plugin"}]'
```

O operador instalado por Subscription cria o `ConsolePlugin`, mas não o habilita.
Na instalação pelo console, é o OLM que pergunta se o plugin deve ser habilitado.
A lista `spec.plugins` do Console é atômica, por isso o Argo CD não a gerencia:
se gerenciasse, sobrescreveria os plugins adicionados por outros operadores.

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
O certificado do `*.apps` é autoassinado e as ferramentas Java (Maven e
sonar-scanner) o rejeitariam, por isso **as pipelines usam HTTP** nas Routes de
SonarQube e Nexus (`insecureEdgeTerminationPolicy: Allow`). No navegador, use HTTPS.

| Recurso | URL |
|---|---|
| Routes dos EventListeners | `https://<eventlistener>-<namespace>.<clusterDomain>` |
| SonarQube | `http(s)://sonarqube.<clusterDomain>` (ou `sonarqube.hostUrl`) |
| Nexus (mirror Maven) | `http(s)://nexus.<clusterDomain>/repository/maven-public/` (ou `maven.mirrorUrl`) |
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

As senhas de admin do SonarQube (`sonarqube/sonarqube-admin`) e do Nexus
(`nexus/nexus-admin`) e a do banco do Sonar são geradas pelo External Secrets
(gerador `Password`), uma única vez. Login: usuário `admin`.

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

## Fora do escopo

- **ServiceNow**: desligado (`serviceNow.enabled: false`).
- **Maven**: a task `maven-custom` usa `ubi8/openjdk-21` (Maven 3.8.5). Projetos com
  `maven-enforcer` exigindo Maven ≥ 3.9 precisam de `-Denforcer.skip=true` nos goals
  do `.tekton.yaml` ou de outra imagem.
