#!/bin/sh
# Shared functions of bluegreen.sh and maintenance.sh. Source this file.
#
# The scripts find everything by name (NAME_PREFIX) and change the gateways and
# the containers directly. They do not run Terraform, so a release or a
# maintenance switch never applies an infrastructure change, and it works when
# the Terraform state is not available.
#
# Environment:
#   NAME_PREFIX    "<project>-<environment>" of Terraform (webapp-prod)
#   DOMAIN_NAME    public domain of the website
#   REGION_KEYS    regions to work on. Default: "primary secondary".
#                  Set "secondary" while region 1 is down
#   RUNNER_CIDR    address of this machine. Default: its public address
#   ATTEMPTS, SLEEP_SECONDS   retries of the checks
#
# The compute platform (aca or aks) and the settings of each region come from
# the Key Vault secret "release-settings", which Terraform writes.

NAME_PREFIX="${NAME_PREFIX:-webapp-prod}"
DOMAIN_NAME="${DOMAIN_NAME:-${TF_VAR_domain_name:-}}"
REGION_KEYS="${REGION_KEYS:-primary secondary}"
ATTEMPTS="${ATTEMPTS:-40}"
SLEEP_SECONDS="${SLEEP_SECONDS:-10}"
NETWORK_API="2024-05-01"
RULE_NAME="ci-$(date +%s)-$$"

WORK_DIR=$(mktemp -d)
OPENED=""
cleanup() {
  close_access
  rm -rf "$WORK_DIR"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

log() { printf '%s %s\n' "$(date -u +%H:%M:%S)" "$*" >&2; }
die() { log "ERROR: $*"; exit 1; }

other_color() { if [ "$1" = "blue" ]; then echo green; else echo blue; fi; }

need() {
  # need VALUE DESCRIPTION
  [ -n "$1" ] || die "$2 not found in $STACK. Did the iac pipeline run, and is NAME_PREFIX=$NAME_PREFIX right?"
}

setting() { jq -r ".$1" "$SETTINGS"; }

# Sets the variables of one region: use_region primary|secondary
use_region() {
  case "$1" in
    primary | secondary) ;;
    *) die "unknown region key: $1 (use primary or secondary)" ;;
  esac
  # The resource group, the cluster and the environment all have this name.
  STACK="$NAME_PREFIX-$1"
  SETTINGS="$WORK_DIR/$STACK.json"

  if [ ! -s "$SETTINGS" ]; then
    vault=$(az keyvault list --resource-group "$STACK" --query '[0].name' --output tsv) || die "cannot read the resource group $STACK"
    need "$vault" "Key Vault"
    az keyvault secret show --vault-name "$vault" --name release-settings --query value --output tsv >"$SETTINGS.new" \
      || die "cannot read release-settings in $vault"
    address=$(az network public-ip show --resource-group "$STACK" --name "$STACK-gateway" --query ipAddress --output tsv)
    need "$address" "gateway address"
    jq --arg vault "$vault" --arg address "$address" '. + {vault: $vault, address: $address}' "$SETTINGS.new" >"$SETTINGS"
    rm "$SETTINGS.new"
  fi
  [ -n "${SUBSCRIPTION:-}" ] || SUBSCRIPTION=$(az account show --query id --output tsv)
  GROUP_URL="https://management.azure.com/subscriptions/$SUBSCRIPTION/resourceGroups/$STACK/providers"
  GATEWAY_URL="$GROUP_URL/Microsoft.Network/applicationGateways/$STACK-gateway?api-version=$NETWORK_API"
  ADDRESS=$(setting address)
  PLATFORM=$(setting platform)

  # Both regions always have the same platform. A difference means that an
  # apply stopped in the middle.
  [ "${FIRST_PLATFORM:=$PLATFORM}" = "$PLATFORM" ] \
    || die "the regions have different platforms ($FIRST_PLATFORM and $PLATFORM). An apply did not finish. Run the iac pipeline again."
  case "$PLATFORM" in
    aca) ;;
    aks) aks_connect ;;
    *) die "unknown compute platform '$PLATFORM' in $STACK" ;;
  esac
}

# --- gateway ------------------------------------------------------------------
# The live color is the opposite of the pool of the test listener. The
# production listener has the live color, or the maintenance page.

gateway_read() {
  # Prints the gateway when no other change is running.
  i=1
  while :; do
    gateway=$(az rest --method get --url "$GATEWAY_URL" --output json) || die "cannot read the gateway of $STACK"
    state=$(printf '%s' "$gateway" | jq -r .properties.provisioningState)
    case "$state" in Succeeded | Failed) break ;; esac
    [ "$i" -lt "$ATTEMPTS" ] || die "the gateway of $STACK is busy for too long ($state)"
    i=$((i + 1))
    sleep "$SLEEP_SECONDS"
  done
  printf '%s' "$gateway"
}

pool_of() {
  # pool_of RULE, reads a gateway from standard input
  jq -r --arg rule "$1" '.properties.requestRoutingRules[] | select(.name == $rule)
    | .properties.backendAddressPool.id | split("/") | last'
}

read_traffic() {
  # Sets LIVE, MODE (maintenance on or off) and PREVIOUS (old release) for the
  # scripts that source this file.
  current=$(gateway_read)
  test_pool=$(printf '%s' "$current" | pool_of test)
  case "$test_pool" in
    blue | green) ;;
    *) die "the test listener of $STACK has an unknown target: $test_pool" ;;
  esac
  LIVE=$(other_color "$test_pool")
  if [ "$(printf '%s' "$current" | pool_of prod)" = "maintenance" ]; then MODE=on; else MODE=off; fi
  # shellcheck disable=SC2034
  PREVIOUS=$(printf '%s' "$current" | jq -r '.tags["release-previous"] // ""')
}

write_traffic() {
  # write_traffic LIVE MODE PREVIOUS: one change of the gateway for all three.
  # The If-Match header makes Azure refuse it if somebody else was faster.
  current=$(gateway_read)
  printf '%s' "$current" | jq --arg live "$1" --arg standby "$(other_color "$1")" --arg mode "$2" --arg previous "$3" '
    .id as $id
    | def target($pool; $settings; $rewrite):
        .properties.backendAddressPool = {id: "\($id)/backendAddressPools/\($pool)"}
        | .properties.backendHttpSettings = {id: "\($id)/backendHttpSettingsCollection/\($settings)"}
        | if $rewrite then .properties.rewriteRuleSet = {id: "\($id)/rewriteRuleSets/maintenance"}
          else del(.properties.rewriteRuleSet) end;
    .properties.requestRoutingRules |= map(
      if .name == "prod" and $mode == "on" then target("maintenance"; "maintenance"; true)
      elif .name == "prod" then target($live; "app"; false)
      elif .name == "test" then target($standby; "app"; false)
      else . end)
    | if $previous == "" then . else .tags["release-previous"] = $previous end' >"$WORK_DIR/gateway.json"
  az rest --method put --url "$GATEWAY_URL" --body "@$WORK_DIR/gateway.json" --output none \
    --headers "Content-Type=application/json" "If-Match=$(printf '%s' "$current" | jq -r .etag)" \
    || die "the gateway of $STACK refused the change. Nothing was changed. Run the job again."
  state=$(gateway_read | jq -r .properties.provisioningState)
  [ "$state" = "Succeeded" ] || die "the change of the gateway of $STACK ended with $state"
  # shellcheck disable=SC2034
  LIVE="$1"
  # shellcheck disable=SC2034
  MODE="$2"
}

# --- network access of this machine to the gateway -----------------------------

open_access() {
  # The gateway accepts Front Door only. Add this machine until the script ends.
  if [ -z "${RUNNER_CIDR:-}" ]; then
    ip=$(curl -fsS --max-time 10 https://api.ipify.org) || die "cannot read the public address of this machine. Set RUNNER_CIDR."
    RUNNER_CIDR="$ip/32"
  fi
  # Two rules cannot have the same number. Jobs of different pipelines may meet.
  number=$((200 + $$ % 3000))
  for key in $REGION_KEYS; do
    use_region "$key"
    OPENED="$OPENED $STACK"
    az network nsg rule create --resource-group "$STACK" --nsg-name "$STACK-gateway" --name "$RULE_NAME" \
      --priority "$number" --access Allow --direction Inbound --protocol Tcp \
      --source-address-prefixes "$RUNNER_CIDR" --destination-port-ranges 443 8443 --output none \
      || die "cannot open the network of $STACK for this machine. Run the job again."
  done
}

close_access() {
  for stack in $OPENED; do
    az network nsg rule delete --resource-group "$stack" --nsg-name "$stack-gateway" --name "$RULE_NAME" --output none \
      || log "WARNING: could not remove the rule $RULE_NAME from $stack-gateway"
  done
  OPENED=""
}

# --- HTTP checks --------------------------------------------------------------

fetch() {
  # fetch PORT PATH: request to the gateway of the current region. The
  # certificate is for the site domain, so curl connects to the address but uses
  # the site name. The WAF accepts only requests with the id of our Front Door.
  curl -fsS --max-time 10 --header "X-Azure-FDID: $(setting front_door_id)" \
    --connect-to "$DOMAIN_NAME:$1:$ADDRESS:$1" "https://$DOMAIN_NAME:$1$2"
}

wait_for() {
  # wait_for TEXT PORT PATH: until the answer contains TEXT
  i=1
  while [ "$i" -le "$ATTEMPTS" ]; do
    if body=$(fetch "$2" "$3" 2>&1) && printf '%s' "$body" | grep -qiF -- "$1"; then
      log "OK $STACK port $2: found '$1'"
      return 0
    fi
    log "attempt $i, $STACK port $2: $(printf '%s' "$body" | tr '\n' ' ' | cut -c1-160)"
    i=$((i + 1))
    [ "$i" -gt "$ATTEMPTS" ] || sleep "$SLEEP_SECONDS"
  done
  log "FAILED $STACK port $2: no '$1' after $ATTEMPTS attempts"
  return 1
}

# --- containers (blue and green) on Container Apps or AKS -----------------------

# shellcheck source=scripts/platform-aca.sh
. "$SCRIPT_DIR/platform-aca.sh"
# shellcheck source=scripts/platform-aks.sh
. "$SCRIPT_DIR/platform-aks.sh"

running_tag() {
  # running_tag COLOR: image tag that the color is set to run, or "none"
  image=$("${PLATFORM}_running_image" "$1")
  echo "${image##*:}"
}

replicas() { "${PLATFORM}_replicas" "$1"; }

scale() { "${PLATFORM}_scale" "$1" "$2"; }

roll_out() {
  # roll_out COLOR TAG: start TAG and wait until it is healthy
  log "roll out $2 on $STACK/$1 ($PLATFORM)"
  "${PLATFORM}_roll_out" "$1" "$(setting registry)/web:$2" "$2"
}

remove_all() { "${PLATFORM}_remove_all"; }
