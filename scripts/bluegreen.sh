#!/bin/sh
# Blue-green release. Each region has two workloads (blue and green) on
# Container Apps or AKS. The routing rules of the Application Gateway decide
# which one is live.
#
# Actions:
#   deploy     start IMAGE_TAG on the standby color and test it (port 8443)
#   switch     send production traffic to IMAGE_TAG. It must be on the standby
#   rollback   go back to the release that was live before the last switch
#   status     show the state of each region
#   remove     delete both colors. The iac pipeline runs it before a change of
#              the compute platform. Turn maintenance mode on first
#
# Every action can run again after an error. A region that already has the
# wanted state is not changed.
#
# Environment: IMAGE_TAG (deploy and switch), and the values in lib.sh.
set -eu

SCRIPT_DIR=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
# shellcheck source=scripts/lib.sh
. "$SCRIPT_DIR/lib.sh"

IMAGE_TAG="${IMAGE_TAG:-}"
ACTION="${1:-status}"

check_color() {
  # check_color COLOR TAG PORT
  wait_for "\"color\":\"$1\",\"version\":\"$2\"" "$3" /health
}

deploy_standby() {
  # deploy_standby TAG: on the standby color of the current region
  standby=$(other_color "$LIVE")
  roll_out "$standby" "$1"
  check_color "$standby" "$1" 8443 || die "the smoke test of $1 failed in $STACK"
}

match_capacity() {
  # match_capacity LIVE STANDBY: the live color may have scaled out. Give the
  # standby the same number of containers before it gets the traffic.
  want=$(replicas "$1")
  have=$(replicas "$2")
  if [ "$have" -lt "$want" ]; then
    log "scale $STACK/$2 from $have to $want"
    scale "$2" "$want"
    # The standby restarted on Container Apps, so test it again.
    check_color "$2" "$3" 8443 || die "$STACK: the standby is not healthy after scaling. No traffic was moved here."
  fi
}

move_traffic() {
  # move_traffic TAG SAVE: the standby of every region must run TAG already.
  # SAVE=yes records the old release as the target of a rollback.
  tag="$1"
  save="$2"

  # Test every region before traffic moves in any region.
  todo=""
  for key in $REGION_KEYS; do
    use_region "$key"
    read_traffic
    standby=$(other_color "$LIVE")
    live_tag=$(running_tag "$LIVE")
    if [ "$live_tag" = "$tag" ]; then
      log "$STACK: $tag is already live on $LIVE"
      continue
    fi
    found=$(running_tag "$standby")
    [ "$found" = "$tag" ] \
      || die "$STACK: the standby color $standby runs $found, not $tag. A newer pipeline replaced it. Use the run of that pipeline."
    check_color "$standby" "$tag" 8443 || die "$STACK: the standby is not healthy. No traffic was moved."
    match_capacity "$LIVE" "$standby" "$tag"
    todo="$todo $key"
  done

  moved=""
  for key in $todo; do
    use_region "$key"
    read_traffic
    standby=$(other_color "$LIVE")
    previous=""
    [ "$save" != "yes" ] || previous=$(running_tag "$LIVE")
    log "$STACK: production traffic from $LIVE to $standby ($tag)"
    write_traffic "$standby" "$MODE" "$previous"
    moved="$moved $key"
    if [ "$MODE" = "on" ]; then
      log "$STACK: maintenance mode is on. Users see $tag when it goes off."
    elif ! check_color "$standby" "$tag" 443; then
      for undo in $moved; do
        use_region "$undo"
        read_traffic
        write_traffic "$(other_color "$LIVE")" "$MODE" ""
        log "$STACK: traffic is back on $LIVE"
      done
      die "the check of the production listener failed. All regions are back on the old release."
    fi
  done
  log "live release: $tag"
}

case "$ACTION" in
  deploy | switch) [ -n "$IMAGE_TAG" ] || die "IMAGE_TAG is required" ;;
  rollback) ;;
  status)
    for key in $REGION_KEYS; do
      use_region "$key"
      read_traffic
      echo "$STACK platform=$PLATFORM live=$LIVE blue=$(running_tag blue) green=$(running_tag green) previous=${PREVIOUS:-none} maintenance=$MODE"
    done
    exit 0
    ;;
  remove)
    for key in $REGION_KEYS; do
      use_region "$key"
      read_traffic
      [ "$MODE" = "on" ] || die "turn maintenance mode on first"
      remove_all
      log "$STACK: blue and green are removed"
    done
    exit 0
    ;;
  *) die "unknown action: $ACTION (use deploy, switch, rollback, status or remove)" ;;
esac

[ -n "$DOMAIN_NAME" ] || die "DOMAIN_NAME is required"
open_access

case "$ACTION" in
  deploy)
    for key in $REGION_KEYS; do
      use_region "$key"
      read_traffic
      if [ "$(running_tag "$LIVE")" = "$IMAGE_TAG" ]; then
        log "$STACK: $IMAGE_TAG is already live"
      else
        deploy_standby "$IMAGE_TAG"
      fi
    done
    log "$IMAGE_TAG is healthy on the standby color. Approve the switch to make it live."
    ;;

  switch)
    move_traffic "$IMAGE_TAG" yes
    ;;

  rollback)
    # All regions must agree on the release to go back to.
    target=""
    for key in $REGION_KEYS; do
      use_region "$key"
      read_traffic
      case "$PREVIOUS" in "" | none) die "$STACK has no earlier release" ;; esac
      [ -z "$target" ] || [ "$target" = "$PREVIOUS" ] \
        || die "the regions have different earlier releases ($target and $PREVIOUS). Release the wanted commit again instead."
      target="$PREVIOUS"
    done
    # A newer deployment may have replaced the old image on the standby color.
    for key in $REGION_KEYS; do
      use_region "$key"
      read_traffic
      if [ "$(running_tag "$LIVE")" != "$target" ] \
        && [ "$(running_tag "$(other_color "$LIVE")")" != "$target" ]; then
        log "$STACK: put $target back on the standby color first"
        deploy_standby "$target"
      fi
    done
    move_traffic "$target" no
    ;;
esac
