#!/bin/sh
# PostgreSQL: move the primary role to the server in the other region.
#
# The target is always the server that is not the primary now, so the same
# command also moves it back later. The writer name follows by itself. No DNS
# change, Terraform run or container restart is needed.
#
# Actions:
#   status      show both servers and their roles
#   switchover  planned move, no data loss. Both regions must be healthy
#   promote     after a region failure. Writes that did not reach the other
#               region yet are lost
#
# Environment: NAME_PREFIX
set -eu

NAME_PREFIX="${NAME_PREFIX:-webapp-prod}"
WAIT_SECONDS="${WAIT_SECONDS:-1800}"
SLEEP_SECONDS="${SLEEP_SECONDS:-15}"
API="2024-08-01"
ACTION="${1:-status}"

log() { printf '%s %s\n' "$(date -u +%H:%M:%S)" "$*" >&2; }
die() { log "ERROR: $*"; exit 1; }

case "$ACTION" in
  status | switchover | promote) ;;
  *) die "unknown action: $ACTION (use status, switchover or promote)" ;;
esac

SUBSCRIPTION=$(az account show --query id --output tsv) || die "the Azure CLI is not signed in"

server() {
  # server primary|secondary: name, role and state of the server in that region
  az rest --method get --output json \
    --url "https://management.azure.com/subscriptions/$SUBSCRIPTION/resourceGroups/$NAME_PREFIX-$1/providers/Microsoft.DBforPostgreSQL/flexibleServers?api-version=$API" \
    | jq -c '.value[0] // empty | {name, role: (.properties.replicationRole // "None"), state: .properties.state, ha: (.properties.highAvailability.state // "none")}'
}

role() { printf '%s' "$1" | jq -r '.role // "unknown"'; }

# During an outage only one region may answer.
one=$(server primary) || one=""
two=$(server secondary) || two=""

if [ "$ACTION" = "status" ]; then
  for line in "primary $one" "secondary $two"; do echo "$NAME_PREFIX-$line"; done
  exit 0
fi

if [ "$(role "$one")" = "Primary" ] || { [ -z "$one" ] && [ -n "$two" ]; }; then
  key=secondary
  target="$two"
elif [ "$(role "$two")" = "Primary" ] || { [ -z "$two" ] && [ -n "$one" ]; }; then
  key=primary
  target="$one"
else
  die "cannot tell which server is the primary. Run the status action."
fi
[ -n "$target" ] || die "there is no second server to move the primary role to"
[ "$(role "$target")" != "Primary" ] || die "the server in $NAME_PREFIX-$key is the primary already, and the other region does not answer. Nothing to do."
name=$(printf '%s' "$target" | jq -r .name)
group="$NAME_PREFIX-$key"

if [ "$ACTION" = "promote" ]; then option=forced; else option=planned; fi
log "$ACTION: $name in $group becomes the primary ($option)"
az postgres flexible-server replica promote --resource-group "$group" --name "$name" \
  --promote-mode switchover --promote-option "$option" --yes --output none

waited=0
while :; do
  now=$(server "$key") || now=""
  log "$name: role $(role "$now"), state $(printf '%s' "$now" | jq -r '.state // "unknown"')"
  if [ "$(role "$now")" = "Primary" ] && [ "$(printf '%s' "$now" | jq -r .state)" = "Ready" ]; then break; fi
  [ "$waited" -lt "$WAIT_SECONDS" ] || die "$name did not become the primary in $WAIT_SECONDS seconds. Look at the server in the portal."
  sleep "$SLEEP_SECONDS"
  waited=$((waited + SLEEP_SECONDS))
done
log "$name is the primary"

# A replica cannot have a standby in another zone, so the new primary has none.
if az postgres flexible-server update --resource-group "$group" --name "$name" \
  --zonal-resiliency Enabled --yes --output none; then
  log "the standby in another zone is on"
else
  log "WARNING: could not turn on the standby in another zone. The database works, but a zone failure stops it. Turn on high availability for $name later."
fi
