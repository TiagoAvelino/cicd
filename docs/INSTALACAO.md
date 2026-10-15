# Instalação em um cluster novo (passo a passo)

Registro da instalação feita no cluster `tiago-cluster` (OpenShift 4.22, AWS us-east-2,
3 masters + 1 worker, storage `gp3-csi`), domínio dos apps `apps.tiago-cluster.sandbox1427.opentlc.com`.
O mesmo roteiro serve para qualquer cluster novo: troque o domínio e os tokens.

Nenhum segredo é registrado aqui. Senhas e tokens ficam no cluster (Secrets, Vault).

## Visão geral

```
GitHub TiagoAvelino/cicd  ──(Argo CD)──►  plataforma + pipelines no cluster
GitHub TiagoAvelino/apps  ──(Argo CD, branch kustomize)──►  apps-dev | apps-hml | apps-prod
GitHub TiagoAvelino/apps  ──(webhook push)──►  EventListeners Tekton  ──►  build, Quay, commit na branch kustomize
```

| Repositório | Papel | Branch lida pelo Argo CD |
|---|---|---|
| `TiagoAvelino/cicd` (este) | Operadores, ferramentas, pipelines Tekton, app of apps | `main` |
| `TiagoAvelino/apps` | Aplicação "Consulta Integrada" (backend Quarkus + front React) e seus manifestos | `kustomize` |

As branches `dev`, `hml` e `prod` do `apps` disparam as pipelines. A pipeline grava a nova
imagem na branch `kustomize`, e o Argo CD sincroniza.

Os dois repositórios são **privados**, por isso o Argo CD e as pipelines precisam de um PAT.

## Pré-requisitos

- `oc` e `jq` na máquina; `gh` autenticado (para os webhooks); `python3` (opcional, para testes de webhook).
- Acesso `kubeadmin` ao cluster.
- Um PAT do GitHub com acesso de **leitura e escrita** em `cicd` e `apps` (a pipeline faz push na branch `kustomize`).

## Passo a passo

### 1. Login

```bash
oc login https://api.<cluster>.<dominio>:6443 -u kubeadmin -p '<senha>' --insecure-skip-tls-verify=true
```

### 2. OpenShift GitOps (Argo CD)

Instalado por Subscription do OLM (canal `latest`, `redhat-operators`):

```bash
cat <<'EOF' | oc apply -f -
apiVersion: operators.coreos.com/v1alpha1
kind: Subscription
metadata:
  name: openshift-gitops-operator
  namespace: openshift-operators
spec:
  channel: latest
  name: openshift-gitops-operator
  source: redhat-operators
  sourceNamespace: openshift-marketplace
  installPlanApproval: Automatic
EOF
```

O operador cria sozinho a instância `openshift-gitops` no namespace `openshift-gitops`.
Em seguida, habilite Helm nos builds do kustomize (o chart dos apps é renderizado com
`helmCharts`):

```bash
oc patch argocd openshift-gitops -n openshift-gitops --type merge \
  -p '{"spec":{"kustomizeBuildOptions":"--enable-helm"}}'
```

### 3. Credenciais dos repositórios no Argo CD

Um Secret por repositório, com o label `argocd.argoproj.io/secret-type: repository`:

| Secret (ns `openshift-gitops`) | URL |
|---|---|
| `repo-github-cicd` | `https://github.com/TiagoAvelino/cicd.git` |
| `repo-github-apps` | `https://github.com/TiagoAvelino/apps.git` |

Campos: `type: git`, `url`, `username: TiagoAvelino`, `password: <PAT>`.
O Secret `repo-github-cicd` também é a origem do `kv/cicd/git` no Vault (passo 7),
que vira o `git-credentials` das pipelines.

### 4. Ajustar o domínio do cluster nos repositórios

O domínio aparece em dois lugares e **muda a cada cluster**:

| Onde | Arquivo | Commit desta instalação |
|---|---|---|
| `cicd` (branch `main`) | `argocd/apps/values.yaml` → `pipelinesDefaults.clusterDomain` | `33e5770` |
| `apps` (branch `kustomize`) | `kustomize/**/values.yaml` → `image:` (host do Quay) | `60c4b6c` |

```bash
sed -i 's/<dominio-antigo>/<dominio-novo>/' argocd/apps/values.yaml      # cicd, main
grep -rl '<dominio-antigo>' kustomize | xargs sed -i 's/<dominio-antigo>/<dominio-novo>/'   # apps, kustomize
```

Atenção: a branch `kustomize` do `apps` recebe commits das pipelines. Faça `git fetch` antes de
editar, senão o push é rejeitado (aconteceu nesta instalação).

### 5. Bootstrap do app of apps

```bash
oc apply -f argocd/bootstrap/root-app.yaml
```

A `cicd-root` cria, via Argo CD, as Applications abaixo (ondas de sync e retry cuidam da ordem):

| Application | Namespace | O que instala |
|---|---|---|
| `openshift-pipelines-operator` | `openshift-operators` | OpenShift Pipelines (Tekton + Triggers) |
| `external-secrets-operator` | `external-secrets-operator` | External Secrets + ClusterSecretStore `hashicorp-vault` |
| `quay-operator` | `openshift-operators` | Red Hat Quay |
| `mcg-operator`, `mcg` | `openshift-storage` | NooBaa (MCG) com backing store `pv-pool`, usado pelo Quay |
| `vault` | `vault` | Vault em modo dev |
| `quay` | `quay` | `QuayRegistry`, Job `quay-configure` (usuários `quayadmin` e `cicd`) |
| `sonarqube` | `sonarqube` | SonarQube + PostgreSQL, quality gate |
| `yq-image` | `openshift` | Imagem `yq` usada pelas pipelines |
| `cicd-pipelines-openshift-cicd` | `openshift-cicd` | Pipelines, tasks, EventListeners, Routes, ExternalSecrets |

Todas ficam `Synced/Healthy` em cerca de 5 a 10 minutos. A `cicd-pipelines-openshift-cicd`
fica `Degraded` até o passo 7, porque os ExternalSecrets ainda não têm dados no Vault.

### 6. ApplicationSet dos apps

```bash
oc apply -f kustomize/argocd/applicationset.yaml     # arquivo da branch kustomize do repo apps
```

Gera 6 Applications `apps-<env>-<app>` (`dev|hml|prod` x `quarkus-backend|front-end`),
com os namespaces `apps-dev`, `apps-hml` e `apps-prod`. Até a primeira pipeline publicar uma
imagem no Quay, os pods ficam em `ImagePullBackOff` (esperado).

### 7. Popular o Vault

Depois que Vault e SonarQube estiverem `Running`:

```bash
./scripts/seed-vault.sh
```

Grava em `kv/cicd/*`: credencial Git, pull secret da Red Hat, admin do Argo CD, secret do
webhook (gerado aqui, na primeira vez), senha do usuário `cicd` do Quay e o token `tekton` do
SonarQube. Em seguida os ExternalSecrets passam a `SecretSynced` e a Application das pipelines
converge. Se o pod `vault-0` reiniciar, rode o script de novo (modo dev guarda tudo em memória).

### 8. Usuário `cicd` do Quay (correção manual nesta instalação)

O Job `quay-configure` criou o `quayadmin`, mas falhou ao criar o `cicd` (mensagem
`Cannot initialize user in a non-empty database` nas tentativas seguintes). O token do
`initialize` só é devolvido uma vez, então o Job não consegue se recuperar sozinho.
Verifique:

```bash
H=quay.<dominio>
curl -sk -o /dev/null -w '%{http_code}\n' -u "cicd:$(oc get secret quay-cicd -n quay -o jsonpath='{.data.password}' | base64 -d)" "https://$H/v2/auth?service=$H"
```

Se não retornar `200`, crie o usuário pela API autenticando como `quayadmin` (sessão + CSRF):

1. `GET /csrf_token`, depois `POST /api/v1/signin` com usuário/senha do Secret `quay-admin`.
2. `POST /api/v1/superuser/users/` com `{"username":"cicd","email":"cicd@example.com"}`.
3. `PUT /api/v1/superuser/users/cicd` com `{"password":"<senha do Secret quay-cicd>"}`.

Confirme o login `cicd` com `200`. Melhoria pendente: tornar o Job idempotente nesse caso.

O super usuário `gitops` do Quay (leitura de tudo, citado no README) foi criado com
`POST /api/v1/superuser/users/`, mas está com a senha aleatória gerada pelo Quay, que não foi guardada.
O Quay não permite alterar nem apagar um super usuário pela API (`Cannot update a superuser`,
`Cannot delete a superuser`). Para definir a senha: tire `gitops` de `extraSuperUsers`, defina a
senha com `PUT /api/v1/superuser/users/gitops` e devolva-o à lista. Outra opção é gravar o hash
bcrypt direto no banco do Quay.

### 9. Ajustes do cluster

```bash
./scripts/configure-cluster.sh
```

Habilita o plugin do OpenShift Pipelines no console, faz o cluster confiar na CA do `*.apps`
(`proxy/cluster` → `user-ca-bundle`) e adiciona o usuário `cicd` do Quay ao pull secret global.
Rode **depois** do passo 8, porque o script usa a senha do `cicd`. O MCO reaplica a config sem
reiniciar os nós (verifique com `oc get mcp`).

### 10. Webhooks do GitHub

São quatro webhooks, todos `application/json`, evento **push**, SSL verification desabilitada
(certificado do `*.apps` é autoassinado):

| Repositório | Destino | Secret |
|---|---|---|
| `apps` | `https://cobuild-maven-buildah-openshift-cicd.<dominio>/?app=quarkus-backend&path=backend` | `github-webhook-secret` (ns `openshift-cicd`) |
| `apps` | `https://cobuild-generic-buildah-openshift-cicd.<dominio>/?app=front-end&path=front-end` | `github-webhook-secret` |
| `apps` | `https://openshift-gitops-server-openshift-gitops.<dominio>/api/webhook` | `webhook.github.secret` do `argocd-secret` |
| `cicd` | `https://openshift-gitops-server-openshift-gitops.<dominio>/api/webhook` | `webhook.github.secret` do `argocd-secret` |

- Os dois primeiros já existiam apontando para o cluster antigo e foram **atualizados** (URL e secret)
  com `gh api -X PATCH repos/TiagoAvelino/apps/hooks/<id>`.
- Os de Argo CD foram **criados** com `gh api -X POST repos/TiagoAvelino/<repo>/hooks`. Eles só pedem
  um refresh imediato das Applications, e sem eles o Argo CD detecta mudanças no polling (3 min).
- O secret do Argo CD é gravado com `oc patch secret argocd-secret -n openshift-gitops` em `webhook.github.secret`.
  Se o operador o regenerar, repita o patch e atualize o webhook.

Teste: *Recent Deliveries* → `ping` deve devolver 200/202.

### 11. Primeira execução das pipelines

Não havia pushes em `dev`/`hml`/`prod` para reenviar pelo GitHub, e um commit vazio não passa
pelo filtro `?path=`. Para a primeira build, foi enviado ao EventListener um evento `push`
assinado (HMAC SHA-256 com o secret do webhook) apontando para o HEAD real da branch. Em uso normal
basta fazer push em `dev`, `hml` ou `prod` alterando `backend/` ou `front-end/`.

### 12. Login HTPasswd no OpenShift (usuário `gitops`, cluster-admin)

O cluster vem só com o `kubeadmin`, sem identity provider. Foi adicionado um provedor HTPasswd e
o usuário `gitops` com `cluster-admin`:

```bash
htpasswd -c -B -b users.htpasswd gitops '<senha>'
oc create secret generic htpass-secret -n openshift-config --from-file=htpasswd=users.htpasswd
rm users.htpasswd
oc patch oauth cluster --type merge -p '{"spec":{"identityProviders":[{"name":"htpasswd","mappingMethod":"claim","type":"HTPasswd","htpasswd":{"fileData":{"name":"htpass-secret"}}}]}}'
oc adm policy add-cluster-role-to-user cluster-admin gitops
```

Atenção: o `patch` acima **substitui** a lista `identityProviders`. Nesta instalação ela estava
vazia. Se o cluster já tiver outro provedor, inclua-o na lista.

O operador `authentication` reinicia os pods do OAuth (cerca de 1 a 2 minutos; acompanhe com
`oc get co authentication`). No console, a tela de login passa a mostrar a opção `htpasswd`
ao lado de `kube:admin`.

Para adicionar usuários ou trocar senhas, extraia o arquivo do Secret, rode `htpasswd -B -b` nele e
reaplique com `oc set data secret/htpass-secret -n openshift-config --from-file=htpasswd=users.htpasswd`.

#### Admin no Argo CD

O `cluster-admin` do OpenShift **não** vale no Argo CD. O login no Argo CD é feito pelo Dex com o
OAuth do OpenShift, e o RBAC do Argo CD (`argocd-rbac-cm`, gerado a partir do CR `ArgoCD`) só olha
os **grupos** do usuário:

```
g, system:cluster-admins, role:admin
g, cluster-admins, role:admin
policy.default: ""        # sem grupo = não vê nenhuma Application
```

Por isso o `gitops` foi colocado num grupo do OpenShift com esse nome:

```bash
oc adm groups new cluster-admins gitops
```

Os grupos entram no token no momento do login. Se o usuário já estava logado no Argo CD, ele
precisa sair e entrar de novo. Para conferir a política:
`argocd admin settings rbac can cluster-admins sync applications '*/*' --namespace openshift-gitops`,
rodado no pod `openshift-gitops-server`.

## Verificação

```bash
oc get applications -n openshift-gitops                 # tudo Synced/Healthy
oc get externalsecret -n openshift-cicd                 # SecretSynced
oc get pipelinerun -n openshift-cicd
oc get route -n apps-dev
```

## Acessos (sem senhas)

| Serviço | URL |
|---|---|
| Console OpenShift | `https://console-openshift-console.<dominio>` (`kubeadmin`, ou `gitops` pelo provedor `htpasswd`, cluster-admin) |
| Argo CD | `https://openshift-gitops-server-openshift-gitops.<dominio>` (admin: Secret `openshift-gitops-cluster`, ns `openshift-gitops`) |
| Quay | `https://quay.<dominio>` (Secrets `quay-admin` e `quay-cicd`, ns `quay`) |
| SonarQube | `https://sonarqube.<dominio>` (Secret `sonarqube-admin`, ns `sonarqube`) |
| Vault | `https://vault.<dominio>` (modo dev) |

## Problemas encontrados e como foram resolvidos

| Sintoma | Causa | Ação |
|---|---|---|
| `git push` na branch `kustomize` rejeitado | A branch recebe commits automáticos das pipelines | `git fetch`, refazer a troca de domínio sobre a versão do remoto |
| ExternalSecrets `Degraded` / Application das pipelines `OutOfSync` | Vault ainda vazio | `scripts/seed-vault.sh` |
| `quay-configure` em `Error` | Falha parcial na primeira execução (usuário `cicd` não criado) | Passo 8 |
| Pods dos apps em `ImagePullBackOff` | Imagens do cluster antigo / placeholders `<env>-initial` | Executar as pipelines (passo 11) |
| `curl` ao EventListener retorna `000` | Certificado autoassinado | Usar `-k` |
| Não foi possível definir a senha do super usuário `gitops` no Quay | A API do Quay bloqueia alterar ou apagar super usuários | Pendente, ver passo 8 |
| `gitops` loga no Argo CD mas não vê nenhuma Application | O RBAC do Argo CD só dá admin aos grupos `cluster-admins`/`system:cluster-admins` | Grupo `cluster-admins` com o `gitops` (passo 12) |
| ExternalSecrets e `hashicorp-vault` `Degraded` dias depois | O `vault-0` reiniciou e, em modo dev, perdeu os dados | `scripts/seed-vault.sh`; se continuarem em erro, mudar a anotação `force-sync` dos ExternalSecrets |
| Task `argocd-sync` falha com `another operation is already in progress`, mas o deploy acontece | Disputa: o push na `kustomize` aciona o webhook do Argo CD, o sync automático começa e o `argocd app sync` da pipeline chega com uma operação em andamento | Pendente. A task `argocd-task-sync-and-wait` é do OpenShift Pipelines e não pode ser editada |
| `argocd-sync` falhou no backend `prod` (`another operation is already in progress`) | Sync automático do Argo CD rodando ao mesmo tempo | Nenhuma: a imagem já estava na branch `kustomize` e o Argo CD sincronizou sozinho |
| Pipeline do front-end `prod` falhou (`App front-end doesn't exists in .tekton.yaml`) | O `.tekton.yaml` da branch `prod` do `apps` só tem o `quarkus-backend` (a branch está atrás de `hml`) | **Mantido de propósito** para demonstrar o erro no Argo CD: `apps-prod-front-end` fica `Degraded` (`ImagePullBackOff`). Para corrigir, promover `dev -> hml -> prod` (merge) e reexecutar |

## Estado final desta instalação

| Ambiente | Backend | Front-end |
|---|---|---|
| `dev` | Healthy | Healthy |
| `hml` | Healthy | Healthy |
| `prod` | Healthy | Degraded (erro mantido de propósito para a demonstração) |

Plataforma (Pipelines, External Secrets, Vault, Quay, MCG, SonarQube, yq) e as pipelines: todas `Synced/Healthy`.
