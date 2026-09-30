#!/usr/bin/env bash
# Cluster-wide settings that don't fit in the app of apps (singleton cluster
# resources and cluster-specific content). Re-runnable. Requires: oc as cluster-admin, jq.
#
#   1. Enables the OpenShift Pipelines console plugin.
#   2. Trusts the CA of the *.apps certificate (self-signed) cluster-wide
#      (proxy trustedCA). That lets the pipeline pods (buildah push) and the nodes
#      (image pull) talk to Quay over HTTPS.
#      The MCO applies it by restarting services, without rebooting the nodes.
#   3. Adds the Quay cicd user to the global pull secret: the nodes pull the private
#      images (apps-<env>/<app>) without a pull secret per namespace. No node disruption.
set -euo pipefail

QUAY_NS=${QUAY_NS:-quay}
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT

echo ">> 1. OpenShift Pipelines console plugin"
if oc get console.operator.openshift.io cluster -o jsonpath='{.spec.plugins}' | grep -q '"pipelines-console-plugin"'; then
  echo "   already enabled"
else
  oc patch console.operator.openshift.io cluster --type json \
    -p '[{"op":"add","path":"/spec/plugins/-","value":"pipelines-console-plugin"}]'
fi

echo ">> 2. Trust the *.apps CA (proxy trustedCA / user-ca-bundle)"
oc get cm default-ingress-cert -n openshift-config-managed -o jsonpath='{.data.ca-bundle\.crt}' > "$TMP/ingress-ca.crt"
CURRENT=$(oc get proxy cluster -o jsonpath='{.spec.trustedCA.name}')
BUNDLE_CM=${CURRENT:-user-ca-bundle}
oc get cm "$BUNDLE_CM" -n openshift-config -o jsonpath='{.data.ca-bundle\.crt}' > "$TMP/bundle.crt" 2>/dev/null || : > "$TMP/bundle.crt"
if grep -qF "$(sed -n 2p "$TMP/ingress-ca.crt")" "$TMP/bundle.crt"; then
  echo "   CA already present in $BUNDLE_CM"
else
  cat "$TMP/ingress-ca.crt" >> "$TMP/bundle.crt"
  oc create cm "$BUNDLE_CM" -n openshift-config --from-file=ca-bundle.crt="$TMP/bundle.crt" \
    --dry-run=client -o yaml | oc apply -f -
  echo "   CA added to $BUNDLE_CM"
fi
if [ "$CURRENT" != "$BUNDLE_CM" ]; then
  oc patch proxy cluster --type merge -p "{\"spec\":{\"trustedCA\":{\"name\":\"$BUNDLE_CM\"}}}"
fi

echo ">> 3. Quay credentials in the global pull secret"
HOST=$(oc get route registry-quay -n "$QUAY_NS" -o jsonpath='{.spec.host}')
AUTH=$(printf 'cicd:%s' "$(oc get secret quay-cicd -n "$QUAY_NS" -o jsonpath='{.data.password}' | base64 -d)" | base64 -w0)
oc get secret pull-secret -n openshift-config -o jsonpath='{.data.\.dockerconfigjson}' | base64 -d > "$TMP/pull.json"
if [ "$(jq -r --arg h "$HOST" '.auths[$h].auth // ""' "$TMP/pull.json")" = "$AUTH" ]; then
  echo "   $HOST already in the pull secret"
else
  jq --arg h "$HOST" --arg a "$AUTH" '.auths[$h] = {auth: $a}' "$TMP/pull.json" > "$TMP/pull-new.json"
  oc set data secret/pull-secret -n openshift-config --from-file=.dockerconfigjson="$TMP/pull-new.json"
  echo "   $HOST added"
fi

echo "Done. Track the rollout on the nodes with: oc get mcp"
