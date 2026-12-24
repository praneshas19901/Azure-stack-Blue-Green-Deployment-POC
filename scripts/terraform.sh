#!/bin/bash
# Terraform steps of pipelines/iac.yml: terraform.sh plan | apply
#
# The plan waits for its approval in the storage account of the state, not in a
# pipeline artifact. A plan holds a copy of the state, and the state has the
# Redis key and the private key of the gateway certificate.
set -euo pipefail

cd "$(dirname "$0")/.."
# shellcheck source=scripts/install-terraform.sh
. scripts/install-terraform.sh

# The AzureCLI task sets the first two (addSpnToEnvironment).
# shellcheck disable=SC2154
export ARM_CLIENT_ID="$servicePrincipalId" ARM_TENANT_ID="$tenantId"
ARM_SUBSCRIPTION_ID=$(az account show --query id --output tsv)
export ARM_SUBSCRIPTION_ID TF_IN_AUTOMATION=true TF_INPUT=0

PLAN_BLOB="plans/$BUILD_BUILDID.tfplan"
FILES="$AGENT_TEMPDIRECTORY/plan"
mkdir -p "$FILES"
blob() {
  az storage blob "$1" --auth-mode login --account-name "$STATE_ACCOUNT" --container-name tfstate --output none "${@:2}"
}

terraform -chdir=iac init -reconfigure -backend-config="storage_account_name=$STATE_ACCOUNT"

case "${1:-}" in
  plan)
    # Stops here if nobody has chosen Container Apps or AKS yet, or if the
    # choice would replace a running platform without a confirmation.
    TF_VAR_compute_platform=$(sh scripts/choose-platform.sh)
    export TF_VAR_compute_platform

    # 0 = no change, 2 = changes
    code=0
    terraform -chdir=iac plan -lock-timeout=120s -detailed-exitcode -out="$FILES/tfplan" || code=$?
    case "$code" in
      0) changes=false ;;
      2) changes=true ;;
      *) exit "$code" ;;
    esac
    [ "$changes" = "false" ] || blob upload --file "$FILES/tfplan" --name "$PLAN_BLOB" --overwrite
    echo "##vso[task.setvariable variable=changes;isOutput=true]$changes"
    echo "##vso[task.setvariable variable=platform;isOutput=true]$TF_VAR_compute_platform"
    ;;

  apply)
    blob download --file "$FILES/tfplan" --name "$PLAN_BLOB"
    current=$(sh scripts/choose-platform.sh current)
    if [ "$current" != "none" ] && [ "$current" != "$PLATFORM" ]; then
      echo "change from $current to $PLATFORM: show the maintenance page and remove blue and green"
      sh scripts/maintenance.sh on
      sh scripts/bluegreen.sh remove
    fi
    terraform -chdir=iac apply -lock-timeout=120s "$FILES/tfplan"
    blob delete --name "$PLAN_BLOB"
    ;;

  *)
    echo "use plan or apply" >&2
    exit 1
    ;;
esac
