#!/bin/sh
# Installs Terraform for one job and checks the download.
# Usage: . scripts/install-terraform.sh   (needs TERRAFORM_VERSION)
set -eu
: "${TERRAFORM_VERSION:?}"

tools="${AGENT_TEMPDIRECTORY:-/tmp}/terraform-$TERRAFORM_VERSION"
if [ ! -x "$tools/terraform" ]; then
  mkdir -p "$tools"
  file="terraform_${TERRAFORM_VERSION}_linux_amd64.zip"
  base="https://releases.hashicorp.com/terraform/$TERRAFORM_VERSION"
  curl -fsSL -o "$tools/$file" "$base/$file"
  curl -fsSL "$base/terraform_${TERRAFORM_VERSION}_SHA256SUMS" | grep " $file\$" >"$tools/sum"
  (cd "$tools" && sha256sum -c sum >/dev/null && unzip -qo "$file")
fi
PATH="$tools:$PATH"
export PATH
terraform version
