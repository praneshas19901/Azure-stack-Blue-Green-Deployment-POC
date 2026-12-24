#!/bin/sh
# Maintenance page. The switch is at the gateway level: the production rule of
# each Application Gateway goes to the static website in Azure Storage instead
# of the live color. It does not depend on the compute platform. Blue, green and
# the live color do not change.
#
# Actions:
#   toggle    flip the current mode (this is the default)
#   on        show the maintenance page
#   off       show the live website again
#   status    show the mode of each region
#
# "on" uploads maintenance/index.html first, so the page is always the one in
# the repository.
#
# Environment: the values in lib.sh.
set -eu

SCRIPT_DIR=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
# shellcheck source=scripts/lib.sh
. "$SCRIPT_DIR/lib.sh"

ACTION="${1:-toggle}"
PAGE="$SCRIPT_DIR/../maintenance/index.html"
PAGE_TEXT="scheduled maintenance"

check_mode() {
  if [ "$1" = "on" ]; then
    wait_for "$PAGE_TEXT" 443 /some/path
  else
    wait_for '"status":"ok"' 443 /health
  fi
}

upload_page() {
  # The container of a static website is always called $web.
  # shellcheck disable=SC2016
  az storage blob upload --auth-mode login --account-name "$(setting site_account)" --container-name '$web' \
    --name maintenance.html --file "$PAGE" --overwrite --content-type "text/html; charset=utf-8" \
    --content-cache-control no-store --only-show-errors --output none || die "cannot upload the page to $STACK"
  curl -fsS --max-time 10 "https://$(setting site_host)/maintenance.html" | grep -qiF "$PAGE_TEXT" \
    || die "the maintenance page of $STACK does not answer. Nothing was changed."
}

case "$ACTION" in
  toggle | on | off | status) ;;
  *) die "unknown action: $ACTION (use toggle, on, off or status)" ;;
esac

# One region with the page on counts as on, so a toggle after a partial error
# brings every region back to the website.
CURRENT=off
for key in $REGION_KEYS; do
  use_region "$key"
  read_traffic
  log "$STACK: maintenance mode is $MODE"
  [ "$MODE" = "off" ] || CURRENT=on
done
[ "$ACTION" != "status" ] || exit 0

case "$ACTION" in
  toggle) if [ "$CURRENT" = "on" ]; then TARGET=off; else TARGET=on; fi ;;
  *) TARGET="$ACTION" ;;
esac

[ -n "$DOMAIN_NAME" ] || die "DOMAIN_NAME is required"
if [ "$TARGET" = "on" ]; then
  for key in $REGION_KEYS; do
    use_region "$key"
    upload_page
  done
fi
open_access

changed=""
for key in $REGION_KEYS; do
  use_region "$key"
  read_traffic
  [ "$MODE" != "$TARGET" ] || continue
  if [ "$TARGET" = "off" ] && [ "$(running_tag "$LIVE")" = "none" ]; then
    die "$STACK has no live release. Release the application before you turn maintenance mode off."
  fi
  log "$STACK: maintenance mode $TARGET"
  write_traffic "$LIVE" "$TARGET" ""
  changed="$changed $key"
  if ! check_mode "$TARGET"; then
    if [ "$TARGET" = "on" ]; then back=off; else back=on; fi
    for undo in $changed; do
      use_region "$undo"
      read_traffic
      write_traffic "$LIVE" "$back" ""
    done
    die "the check failed. Maintenance mode is $back again."
  fi
done

log "maintenance mode is $TARGET"
