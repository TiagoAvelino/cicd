#!/usr/bin/env bash
# Popula no Vault (modo dev) os segredos lidos pelas pipelines via External Secrets.
# Re-executável: rode de novo sempre que o pod vault-0 reiniciar (o modo dev é em memória).
#
# Fontes (nenhum valor passa pelo Git):
#   kv/cicd/git                         <- Secret repo-github-cicd (openshift-gitops), mesmo PAT do Argo CD
#   kv/cicd/redhat-pull-secret          <- openshift-config/pull-secret
#   kv/cicd/argocd                      <- admin + openshift-gitops-cluster/admin.password
#   kv/cicd/sonarqube/sonarqube-token   <- token "tekton" gerado na API do SonarQube
#   kv/cicd/github-webhook              <- segredo dos webhooks do GitHub (reaproveita o existente)
#   kv/cicd/quay                        <- usuário cicd do Quay (Secret quay/quay-cicd)
#
# Requer: oc logado como cluster-admin, curl, jq.
set -euo pipefail

VAULT_NS=${VAULT_NS:-vault}
VAULT_TOKEN=${VAULT_TOKEN:-root}
KV=${KV:-kv}
PREFIX=${PREFIX:-cicd}
GITOPS_NS=${GITOPS_NS:-openshift-gitops}
REPO_SECRET=${REPO_SECRET:-repo-github-cicd}
SONAR_NS=${SONAR_NS:-sonarqube}
SONAR_TOKEN_NAME=${SONAR_TOKEN_NAME:-tekton}
PIPELINES_NS=${PIPELINES_NS:-openshift-cicd}
QUAY_NS=${QUAY_NS:-quay}

SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)

secret_field() { # namespace secret key
  oc get secret "$2" -n "$1" -o json | jq -r --arg k "$3" '.data[$k]' | base64 -d
}

vault_exec() {
  oc exec -i -n "$VAULT_NS" vault-0 -- env VAULT_TOKEN="$VAULT_TOKEN" VAULT_ADDR=http://127.0.0.1:8200 "$@"
}

echo ">> Configurando o Vault (kv, auth kubernetes, policy e role)"
vault_exec env KV_MOUNT="$KV" POLICY=cicd-read POLICY_PATH="$PREFIX/*" \
  ESO_ROLE=external-secrets ESO_SA=eso-vault-auth ESO_SA_NAMESPACE="$VAULT_NS" HOME=/tmp \
  sh -s < "$SCRIPT_DIR/../platform/vault/files/configure-vault.sh"

# Grava um JSON ({chave: valor}) em kv/<path> sem expor valores na linha de comando.
put() { # path json
  echo ">> $KV/$1"
  echo "$2" | vault_exec vault kv put -mount="$KV" "$1" - >/dev/null
}

put "$PREFIX/git" "$(jq -n \
  --arg u "$(secret_field "$GITOPS_NS" "$REPO_SECRET" username)" \
  --arg p "$(secret_field "$GITOPS_NS" "$REPO_SECRET" password)" \
  '{username: $u, password: $p}')"

put "$PREFIX/redhat-pull-secret" "$(jq -n \
  --arg d "$(secret_field openshift-config pull-secret .dockerconfigjson)" \
  '{".dockerconfigjson": $d}')"

put "$PREFIX/argocd" "$(jq -n \
  --arg p "$(secret_field "$GITOPS_NS" openshift-gitops-cluster admin.password)" \
  '{ARGOCD_USERNAME: "admin", ARGOCD_PASSWORD: $p}')"

# Mantém o segredo já usado nos webhooks do GitHub; gera um novo só na primeira vez.
if oc get secret github-webhook-secret -n "$PIPELINES_NS" >/dev/null 2>&1; then
  WEBHOOK_SECRET=$(secret_field "$PIPELINES_NS" github-webhook-secret secretToken)
else
  WEBHOOK_SECRET=$(od -An -N20 -tx1 /dev/urandom | tr -d " \n")
fi
put "$PREFIX/github-webhook" "$(jq -n --arg s "$WEBHOOK_SECRET" '{secretToken: $s}')"

put "$PREFIX/quay" "$(jq -n \
  --arg p "$(secret_field "$QUAY_NS" quay-cicd password)" \
  '{username: "cicd", password: $p}')"

echo ">> Gerando token '$SONAR_TOKEN_NAME' no SonarQube"
SONAR_URL="http://$(oc get route sonarqube -n "$SONAR_NS" -o jsonpath='{.spec.host}')"
SONAR_AUTH="admin:$(secret_field "$SONAR_NS" sonarqube-admin password)"
curl -sf -u "$SONAR_AUTH" -X POST "$SONAR_URL/api/user_tokens/revoke" --data-urlencode "name=$SONAR_TOKEN_NAME" >/dev/null || true
SONAR_TOKEN=$(curl -sf -u "$SONAR_AUTH" -X POST "$SONAR_URL/api/user_tokens/generate" \
  --data-urlencode "name=$SONAR_TOKEN_NAME" --data-urlencode type=GLOBAL_ANALYSIS_TOKEN | jq -r .token)
put "$PREFIX/sonarqube/sonarqube-token" "$(jq -n --arg t "$SONAR_TOKEN" '{token: $t}')"

# Após falhas (ex.: Vault reiniciado), o External Secrets entra em backoff; força a
# sincronização imediata em todos os namespaces que consomem o store.
echo ">> Forçando sincronização dos ExternalSecrets do store hashicorp-vault"
oc get externalsecret -A -o json \
  | jq -r '.items[] | select(.spec.secretStoreRef.name=="hashicorp-vault") | "\(.metadata.namespace) \(.metadata.name)"' \
  | while read -r ns name; do
      oc annotate externalsecret "$name" -n "$ns" force-sync="$(date +%s)" --overwrite >/dev/null
    done

echo "Pronto."
