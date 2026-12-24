#!/bin/sh
# Container Apps part of the release scripts. lib.sh loads it. There is one
# container app per color: web-blue and web-green. platform-aks.sh has the same
# functions for AKS.

ACA_API="2025-01-01"
ROOT_DIR="$SCRIPT_DIR/.."

aca_list() { az rest --method get --url "$GROUP_URL/Microsoft.App/containerApps?api-version=$ACA_API" --output json; }

aca_get() {
  # Prints the container app of a color, or nothing
  aca_list | jq -c --arg name "web-$1" '.value[] | select(.name == $name)'
}

aca_put() {
  # aca_put COLOR FILE
  az rest --method put --url "$GROUP_URL/Microsoft.App/containerApps/web-$1?api-version=$ACA_API" \
    --headers "Content-Type=application/json" --body "@$2" --output none
}

aca_running_image() {
  image=$(aca_get "$1" | jq -r '.properties.template.containers[0].image')
  echo "${image:-none}"
}

aca_wait() {
  # aca_wait COLOR: until the newest revision is ready. Returns 1 if it is not.
  i=1
  while [ "$i" -le "$ATTEMPTS" ]; do
    state=$(aca_get "$1" | jq -r '.properties
      | if .provisioningState == "Failed" then "failed"
        elif .provisioningState != "Succeeded" then "waiting"
        elif (.latestRevisionName // "") != "" and .latestRevisionName == .latestReadyRevisionName then "ready"
        else "waiting" end')
    case "$state" in
      ready) return 0 ;;
      failed) return 1 ;;
    esac
    log "attempt $i: web-$1 in $STACK is not ready yet"
    i=$((i + 1))
    sleep "$SLEEP_SECONDS"
  done
  return 1
}

aca_revision() {
  # Prints the ready revision of a color
  name=$(aca_get "$1" | jq -r '.properties.latestReadyRevisionName // ""')
  [ -z "$name" ] || az rest --method get --output json \
    --url "$GROUP_URL/Microsoft.App/containerApps/web-$1/revisions/$name?api-version=$ACA_API"
}

aca_replicas() {
  count=$(aca_revision "$1" | jq -r '.properties.replicas // 0')
  echo "${count:-0}"
}

aca_body() { jq '{location, identity: (.identity | {type, userAssignedIdentities: (.userAssignedIdentities | map_values({}))}), properties: (.properties | {environmentId, workloadProfileName, configuration, template})}'; }

aca_scale() {
  # A container app has no "start N now", so raise the minimum. The next
  # deployment sets the normal minimum again.
  aca_get "$1" | aca_body | jq --argjson count "$2" '.properties.template.scale.minReplicas = $count' >"$WORK_DIR/scale.json"
  aca_put "$1" "$WORK_DIR/scale.json"
  aca_wait "$1" || die "web-$1 in $STACK did not scale to $2"
}

aca_roll_out() {
  # aca_roll_out COLOR IMAGE TAG
  before=$(aca_get "$1")
  jq -n -f "$ROOT_DIR/aca/web.jq" --argjson s "$(cat "$SETTINGS")" --arg color "$1" --arg image "$2" \
    --arg release "$3" >"$WORK_DIR/web.json"

  if aca_put "$1" "$WORK_DIR/web.json" && aca_wait "$1"; then
    return 0
  fi

  az containerapp logs show --resource-group "$STACK" --name "web-$1" --type system --tail 30 >&2 || true
  if [ -n "$before" ]; then
    printf '%s' "$before" | aca_body >"$WORK_DIR/before.json"
    aca_put "$1" "$WORK_DIR/before.json" || true
    result="The old image is back."
  else
    result="There is no older version to go back to."
  fi
  die "the image $3 did not become healthy on $STACK/web-$1. $result"
}

aca_remove_all() {
  # Azure refuses to delete an environment that still has apps.
  for color in blue green; do
    [ -z "$(aca_get "$color")" ] || az rest --method delete --output none \
      --url "$GROUP_URL/Microsoft.App/containerApps/web-$color?api-version=$ACA_API"
  done
  i=1
  while [ "$(aca_list | jq '[.value[] | select(.name | startswith("web-"))] | length')" != "0" ]; do
    [ "$i" -lt "$ATTEMPTS" ] || die "the container apps in $STACK are still there"
    i=$((i + 1))
    sleep "$SLEEP_SECONDS"
  done
}
