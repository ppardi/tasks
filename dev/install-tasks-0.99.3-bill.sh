#!/usr/bin/env bash
# Installs Tasks fork release 0.99.3 into Nextcloud AIO.
#
# FOR BILL (cloud.pardi.net). Run as a user who can sudo docker:
#     bash install-tasks-0.99.3-bill.sh
# It verifies the download's checksum and refuses to install a bad package, backs up your current
# Tasks app first (if you have one), and tells you where the backup is at the end. If Tasks is not
# installed yet, it installs and enables it.
#
# The path is the one that worked for Talk 25.99.3 (notes/install-talk-25.99.3.sh), with its two
# lessons: the old app is parked OUTSIDE custom_apps, and once occ upgrade has started, a failure
# HOLDS the new files and turns maintenance mode on instead of reverting. Tasks has no migrations
# and no database tables, but the app version still changes, so occ upgrade IS required (it also
# registers the new nightly RolloverJob declared in info.xml).
set -euo pipefail

C=nextcloud-aio-nextcloud
APPS=/var/www/html/custom_apps
VER=0.99.3
BASE=https://github.com/ppardi/tasks/releases/download/v$VER
WORK=/root/tasks-release-$VER
STAMP=$(date +%Y%m%d-%H%M%S)
EXPECTED_SHA=c4cc2c3e22f4bcb6a2b772572548ee90573ed417f406cf4cb8b910fb2066e201

say() { printf '\n== %s\n' "$1"; }
occ() { sudo docker exec --user www-data "$C" php occ "$@"; }

say "Current state"
NC=$(occ status --output=json | python3 -c 'import json,sys; print(json.load(sys.stdin)["versionstring"])')
echo "Nextcloud: $NC"
case "${NC%%.*}" in
  31|32|33|34|35) ;;
  *) echo "!! Tasks $VER supports Nextcloud 31 to 35; this is $NC. Refusing to install."; exit 1 ;;
esac
if sudo docker exec "$C" test -d "$APPS/tasks"; then
  HAVE=1
  sudo docker exec --user www-data "$C" sh -c "grep -m1 '<version>' $APPS/tasks/appinfo/info.xml" || true
  echo "database records tasks at: $(occ config:app:get tasks installed_version 2>/dev/null || echo unknown)"
else
  HAVE=0
  echo "Tasks is not installed: this will be a fresh install."
fi

say "Download and verify"
sudo mkdir -p "$WORK"
sudo curl -fsSL -o "$WORK/tasks-$VER.tar.gz" "$BASE/tasks-$VER.tar.gz"
actual=$(sudo sha256sum "$WORK/tasks-$VER.tar.gz" | awk '{print $1}')
echo "sha256:   $actual"
echo "expected: $EXPECTED_SHA"
[ "$actual" = "$EXPECTED_SHA" ] || { echo "!! checksum mismatch, refusing to install"; exit 1; }

say "Unpack and sanity-check the build before it goes near the app directory"
sudo rm -rf "$WORK/tasks"
sudo tar -xzf "$WORK/tasks-$VER.tar.gz" -C "$WORK"
sudo grep -m1 '<version>' "$WORK/tasks/appinfo/info.xml"
sudo grep -q "<version>$VER</version>" "$WORK/tasks/appinfo/info.xml" \
  || { echo "!! the build is not $VER, refusing to install"; exit 1; }
sudo test -f "$WORK/tasks/lib/Dav/ParseOnArrivalPlugin.php" \
  || { echo "!! the build is missing lib/Dav/ParseOnArrivalPlugin.php, refusing to install"; exit 1; }
sudo test -f "$WORK/tasks/js/tasks-main.mjs" \
  || { echo "!! the build is missing js/tasks-main.mjs, refusing to install"; exit 1; }

if [ "$HAVE" = 1 ]; then
  say "Back up the installed app"
  sudo docker cp "$C:$APPS/tasks" "$WORK/tasks-backup-$STAMP"
  sudo du -sh "$WORK/tasks-backup-$STAMP"

  say "Swap in the new app"
  # Parked OUTSIDE custom_apps: Nextcloud scans that directory and would read a leftover
  # "tasks.old-<stamp>" as an app, failing occ upgrade's integrity check.
  sudo docker exec -u root "$C" mv "$APPS/tasks" "/tmp/tasks.old-$STAMP"
else
  say "Put the app in place"
fi

hold() {
  echo
  echo "!! Something failed after the new files were installed."
  echo "   Leaving $VER in place and putting the instance into maintenance mode so nobody can"
  echo "   trigger a half-upgrade from the browser."
  sudo docker exec --user www-data "$C" php occ maintenance:mode --on || true
  echo "   Report this output. The previous app is at $WORK/tasks-backup-$STAMP"
  echo "   and /tmp/tasks.old-$STAMP inside the container."
}
trap hold ERR

sudo docker cp "$WORK/tasks" "$C:$APPS/tasks"
sudo docker exec -u root "$C" chown -R www-data:www-data "$APPS/tasks"

say "Leave maintenance mode so the upgrade can run"
# occ upgrade refuses to start while maintenance is on, and a previous failed attempt may
# have left it on. This must come after the files are in place, never before.
occ maintenance:mode --off

say "Finish the upgrade"
occ upgrade
# Enabling is a no-op if it already is; on a fresh install it installs the app and registers
# its nightly job.
occ app:enable tasks

say "Verify"
sudo docker exec --user www-data "$C" sh -c "grep -m1 '<version>' $APPS/tasks/appinfo/info.xml"
echo "database records tasks at: $(occ config:app:get tasks installed_version)"
occ app:list --output=json | python3 -c 'import json,sys; d=json.load(sys.stdin); print("tasks enabled:", d["enabled"].get("tasks"))'
occ background-job:list --class='OCA\Tasks\BackgroundJob\RolloverJob' --output=json
echo "expected: files $VER, database $VER, tasks enabled $VER, one RolloverJob"
occ status
trap - ERR
echo
echo "NOTE: occ upgrade may print schema warnings (missing indexes, unexpected tables). Those"
echo "      reflect your instance's own history and are not caused by this install. If you want"
echo "      them checked, run: occ db:schema:check -v"

cat <<EOF

== Installed $VER.

Check above that occ status shows maintenance: false AND needsDbUpgrade: false. If either is
wrong the site is not serving users, so say so rather than treating this as done.

EOF
if [ "$HAVE" = 1 ]; then
  cat <<EOF
Previous app kept at $WORK/tasks-backup-$STAMP (host) and /tmp/tasks.old-$STAMP (container).
Once you are happy:
    sudo docker exec -u root $C rm -rf /tmp/tasks.old-$STAMP
EOF
fi
