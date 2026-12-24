#!/bin/sh
# AKS part of the release scripts. lib.sh loads it. There is one Deployment per
# color. platform-aca.sh has the same functions for Container Apps.
#
# Needs kubectl and kubelogin. If they are missing, the Azure CLI gets them.

NAMESPACE="${NAMESPACE:-webapp}"
K8S_DIR="$SCRIPT_DIR/../k8s"

ensure_kubectl() {
  if command -v kubectl >/dev/null && command -v kubelogin >/dev/null; then return 0; fi
  log "get kubectl and kubelogin"
  mkdir -p "$WORK_DIR/bin"
  az aks install-cli --install-location "$WORK_DIR/bin/kubectl" \
    --kubelogin-install-location "$WORK_DIR/bin/kubelogin" --only-show-errors >&2 || die "cannot install kubectl"
  PATH="$WORK_DIR/bin:$PATH"
}

aks_connect() {
  ensure_kubectl
  KUBECONFIG="$WORK_DIR/$STACK.kubeconfig"
  export KUBECONFIG
  [ -s "$KUBECONFIG" ] && return 0
  az aks get-credentials --resource-group "$STACK" --name "$(setting aks.cluster)" --file "$KUBECONFIG" \
    --only-show-errors >&2 || die "cannot connect to the cluster of $STACK"
  # Use the sign-in of the Azure CLI.
  kubelogin convert-kubeconfig --login azurecli --kubeconfig "$KUBECONFIG" >&2
}

kube() { kubectl --namespace "$NAMESPACE" --request-timeout=30s "$@"; }

# Server-side apply: no copy of the Secret in an annotation, and the
# autoscaler keeps the number of pods.
apply() { kubectl apply --server-side --force-conflicts --field-manager=release-scripts -f - >/dev/null; }

aks_running_image() {
  image=$(kube get deployment "$1" --ignore-not-found -o 'jsonpath={.spec.template.spec.containers[0].image}')
  echo "${image:-none}"
}

aks_replicas() {
  count=$(kube get deployment "$1" --ignore-not-found -o 'jsonpath={.spec.replicas}')
  echo "${count:-0}"
}

wait_rollout() { kubectl --namespace "$NAMESPACE" rollout status "deployment/$1" --timeout=11m >&2; }

aks_scale() {
  kube scale deployment "$1" --replicas="$2" >/dev/null
  wait_rollout "$1"
}

render() {
  # render FILE: fill in the {{...}} values. They hold no "|" or "&".
  sed -e "s|{{NAMESPACE}}|$NAMESPACE|g" \
    -e "s|{{WORKLOAD}}|$workload|g" \
    -e "s|{{IMAGE}}|$image|g" \
    -e "s|{{CONTAINER_PORT}}|$(setting port)|g" \
    -e "s|{{INGRESS_SUBNET}}|$(setting aks.ingress_subnet)|g" \
    -e "s|{{ADDRESS}}|$(setting "aks.addresses.$workload")|g" \
    -e "s|{{CONFIG_CHECKSUM}}|$checksum|g" \
    -e "s|{{CPU}}|$(setting 'cpu * 1000 | floor')m|g" \
    -e "s|{{MEMORY}}|$(setting 'memory_gib * 1024 | floor')Mi|g" \
    -e "s|{{MIN_PODS}}|$(setting min_replicas)|g" \
    -e "s|{{MAX_PODS}}|$(setting max_replicas)|g" \
    -e "s|{{CPU_TARGET}}|$(setting cpu_target)|g" \
    "$K8S_DIR/$1"
}

vault_secret() {
  az keyvault secret show --vault-name "$(setting vault)" --name "$1" --query value --output tsv \
    || die "cannot read the secret $1 of $STACK"
}

apply_settings() {
  # apply_settings COLOR TAG: the ConfigMap and the Secret of one color. Each
  # color has its own, so a deployment never changes the live color.
  config=$(jq -c --arg ns "$NAMESPACE" --arg name "$1" '
    {apiVersion: "v1", kind: "ConfigMap", metadata: {name: $name, namespace: $ns},
     data: (.env + {REDIS_KEY_PREFIX: "\($name):"})}' "$SETTINGS")
  database=$(vault_secret db-password)
  cache=$(vault_secret redis-key)
  # The values go through pipes, never through arguments or the log.
  manifest=$(printf '%s\n%s\n' "$database" "$cache" | jq -cRn --arg ns "$NAMESPACE" --arg name "$1" '
    [inputs] as $v
    | {apiVersion: "v1", kind: "Secret", type: "Opaque", metadata: {name: $name, namespace: $ns},
       stringData: {DB_PASSWORD: $v[0], REDIS_PASSWORD: $v[1]}}')
  printf '%s' "$config" | apply
  printf '%s' "$manifest" | apply
  checksum=$(printf '%s%s%s' "$config" "$manifest" "$2" | sha256sum | cut -c1-32)
  unset database cache manifest
}

aks_roll_out() {
  # aks_roll_out COLOR IMAGE TAG
  workload="$1"
  image="$2"
  checksum=""

  render namespace.yaml | apply
  render service.yaml | apply
  apply_settings "$workload" "$3"
  render web.yaml | apply

  # A new Deployment starts with one pod. Do not wait for the autoscaler.
  minimum=$(setting min_replicas)
  if [ "$(aks_replicas "$workload")" -lt "$minimum" ]; then
    kube scale deployment "$workload" --replicas="$minimum" >/dev/null
  fi

  if ! wait_rollout "$workload"; then
    kube get pods -l "app=$workload" >&2 || true
    kube get events --field-selector type=Warning --sort-by=.lastTimestamp >&2 || true
    if kube rollout undo "deployment/$workload" >&2; then result="The old pods are back."; else result="There is no older version to go back to."; fi
    die "the image $3 did not become healthy on $STACK/$workload. $result"
  fi
}

aks_remove_all() { kubectl delete namespace "$NAMESPACE" --ignore-not-found --timeout=10m >&2; }
