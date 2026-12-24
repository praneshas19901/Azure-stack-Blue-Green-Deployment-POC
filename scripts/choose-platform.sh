#!/bin/sh
# The Container Apps or AKS switch. Prints the platform that Terraform must
# build. It is one choice for the whole installation: both regions always use
# the same one.
#
#   choose-platform.sh           the platform for the next plan
#   choose-platform.sh current   the platform that exists now, or "none"
#
# Environment:
#   COMPUTE_PLATFORM          aca, aks, or keep (stay on the current one)
#   CONFIRM_PLATFORM_CHANGE   "true" allows a change of an existing platform.
#                             Users see the maintenance page during that change
#   NAME_PREFIX
set -eu

NAME_PREFIX="${NAME_PREFIX:-webapp-prod}"
WANTED="${COMPUTE_PLATFORM:-keep}"

die() { echo "ERROR: $*" >&2; exit 1; }

# Terraform puts the platform in a tag of the gateway. An empty answer means
# that nothing is built yet.
CURRENT=$(az resource list --name "$NAME_PREFIX-primary-gateway" --resource-type Microsoft.Network/applicationGateways \
  --query '[0].tags."compute-platform"' --output tsv) || die "cannot read the current platform"
CURRENT="${CURRENT:-none}"

if [ "${1:-}" = "current" ]; then
  echo "$CURRENT"
  exit 0
fi

case "$WANTED" in
  keep)
    [ "$CURRENT" != "none" ] \
      || die "choose the platform first. Run the iac pipeline by hand and set 'Compute platform' to aca or aks."
    WANTED="$CURRENT"
    ;;
  aca | aks) ;;
  *) die "COMPUTE_PLATFORM must be aca, aks or keep, not '$WANTED'" ;;
esac

if [ "$CURRENT" != "none" ] && [ "$CURRENT" != "$WANTED" ] && [ "${CONFIRM_PLATFORM_CHANGE:-}" != "true" ]; then
  die "the website runs on $CURRENT. A change to $WANTED removes $CURRENT. Users see the maintenance page until the next release. To do it, tick 'Confirm a platform change'."
fi

echo "compute platform: $WANTED (now: $CURRENT)" >&2
echo "$WANTED"
