#!/bin/sh
# Configura o Vault para o External Secrets. Idempotente: roda no Job PostSync do
# Argo CD e no scripts/seed-vault.sh (o modo dev perde tudo quando o pod reinicia).
# Variáveis: VAULT_ADDR, VAULT_TOKEN, KV_MOUNT, POLICY, POLICY_PATH, ESO_ROLE,
# ESO_SA, ESO_SA_NAMESPACE
set -eu

until vault status >/dev/null 2>&1; do echo "aguardando o Vault..."; sleep 5; done

vault secrets list -format=json | grep -q "\"${KV_MOUNT}/\"" \
  || vault secrets enable -path="${KV_MOUNT}" -version=2 kv

vault auth list -format=json | grep -q '"kubernetes/"' \
  || vault auth enable kubernetes
vault write auth/kubernetes/config kubernetes_host=https://kubernetes.default.svc

vault policy write "${POLICY}" - <<POLICY
path "${KV_MOUNT}/data/${POLICY_PATH}" {
  capabilities = ["read"]
}
path "${KV_MOUNT}/metadata/${POLICY_PATH}" {
  capabilities = ["read", "list"]
}
POLICY

vault write "auth/kubernetes/role/${ESO_ROLE}" \
  bound_service_account_names="${ESO_SA}" \
  bound_service_account_namespaces="${ESO_SA_NAMESPACE}" \
  policies="${POLICY}" \
  ttl=1h

echo "Vault configurado."
