# `colima-prune`: removes build cache and unused images older than $KEEP_HOURS, never volumes, and gives the space back to macOS (docs/user/ammi.md).

export DOCKER_HOST="unix://$COLIMA_HOME/$PROFILE/docker.sock"

echo "$(date '+%F %T') colima-prune: older than $KEEP_HOURS h"
docker builder prune --all --force --filter "until=${KEEP_HOURS}h" | tail -1
docker image prune --all --force --filter "until=${KEEP_HOURS}h" | tail -1
colima ssh --profile "$PROFILE" -- sudo fstrim /var/lib/docker
