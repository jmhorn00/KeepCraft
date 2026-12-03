#!/usr/bin/env bats
# Backup, verify, manifest, lock, GFS prune and restore.
load helpers

setup() { kc_setup; }
teardown() { kc_teardown; }

@test "backup of a running server pauses saves and writes a verified manifest" {
  KC_DETACH=nohup "$OPS/start.sh"
  run "$OPS/backup.sh" --trigger scheduled --json
  [ "$status" -eq 0 ]
  f="$(ls "$BACKUP_DIR"/test-01_*.tar.* | grep -v json)"
  [ -f "$f.json" ]
  python3 - "$f.json" <<'PY'
import json, sys
m = json.load(open(sys.argv[1]))
assert m["schema"] == 1 and m["verified"] is True and m["trigger"] == "scheduled", m
assert m["mc"] == "1.21.4" and m["size"] > 0 and len(m["sha256"]) == 64, m
PY
  # save-off ... save-all flush ... save-on, in order
  run grep -E '^save-(off|all flush|on)$' "$SERVER_DIR/fake-commands.log"
  [ "${lines[0]}" = "save-off" ]
  [ "${lines[1]}" = "save-all flush" ]
  [ "${lines[2]}" = "save-on" ]
  grep -q '"ok": true' "$SERVER_DIR/.keepcraft/last-backup.json"
}

@test "backup of a stopped server works without RCON" {
  mkdir -p "$SERVER_DIR/world" && echo x >"$SERVER_DIR/world/level.dat"
  run "$OPS/backup.sh"
  [ "$status" -eq 0 ]
  [ "$(ls "$BACKUP_DIR"/*.json | wc -l)" -eq 1 ]
}

@test "backup skips with exit 4 while another holds the lock" {
  mkdir -p "$SERVER_DIR/world" "$SERVER_DIR/.keepcraft" && echo x >"$SERVER_DIR/world/level.dat"
  flock "$SERVER_DIR/.keepcraft/backup.lock" sleep 3 &
  sleep 0.3
  run "$OPS/backup.sh"
  [ "$status" -eq 4 ]
  [[ "$output" == *skipped* ]]
}

@test "backup fails and notifies when there is no level.dat" {
  mkdir -p "$SERVER_DIR/world"
  run "$OPS/backup.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"level.dat not found"* ]]
  grep -q "notify backup_failed" "$SERVER_DIR/.keepcraft/ops.log"
  grep -q '"ok": false' "$SERVER_DIR/.keepcraft/last-backup.json"
  [ -z "$(ls -A "$BACKUP_DIR" | grep -v '^\.')" ]
}

@test "restore latest stops, keeps the old world, extracts and restarts" {
  KC_DETACH=nohup "$OPS/start.sh"
  echo original >"$SERVER_DIR/world/marker"
  "$OPS/backup.sh" >/dev/null 2>&1
  echo changed >"$SERVER_DIR/world/marker"
  KC_DETACH=nohup run "$OPS/restore.sh" latest --yes
  [ "$status" -eq 0 ]
  [ "$(cat "$SERVER_DIR/world/marker")" = original ]
  ls -d "$SERVER_DIR"/world.pre-restore-* >/dev/null
  [ "$(cat "$SERVER_DIR"/world.pre-restore-*/marker)" = changed ]
  kill -0 "$(pid)"
}

@test "restore refuses a backup from a newer MC version unless --force" {
  mkdir -p "$SERVER_DIR/world" && echo x >"$SERVER_DIR/world/level.dat"
  "$OPS/backup.sh" >/dev/null 2>&1
  f="$(ls "$BACKUP_DIR"/*.json)"
  python3 -c "import json,sys; p=sys.argv[1]; m=json.load(open(p)); m['mc']='26.1'; json.dump(m,open(p,'w'))" "$f"
  run "$OPS/restore.sh" latest --yes
  [ "$status" -eq 3 ]
  [[ "$output" == *"--force"* ]]
  run "$OPS/restore.sh" latest --yes --force
  [ "$status" -eq 0 ]
}

@test "restore --list shows backups" {
  mkdir -p "$SERVER_DIR/world" && echo x >"$SERVER_DIR/world/level.dat"
  "$OPS/backup.sh" --trigger manual >/dev/null 2>&1
  run "$OPS/restore.sh" --list
  [ "$status" -eq 0 ]
  [[ "$output" == *"manual"*"mc 1.21.4"* ]]
}

@test "GFS prune keeps hourly/daily/weekly representatives and pre-deploy backups" {
  python3 - "$BACKUP_DIR" <<'PY'
import datetime as dt, json, os, sys
d = sys.argv[1]
now = dt.datetime.now().replace(minute=0, second=0, microsecond=0)
def mk(t, trigger="scheduled"):
    name = f"test-01_{t:%Y-%m-%d_%H%M}.tar.zst"
    open(os.path.join(d, name), "w").write("x")
    json.dump({"schema": 1, "trigger": trigger}, open(os.path.join(d, name + ".json"), "w"))
for h in range(0, 24 * 60, 6):           # every 6h for 60 days
    mk(now - dt.timedelta(hours=h))
mk(now - dt.timedelta(days=90), "pre-deploy")
PY
  before="$(ls "$BACKUP_DIR"/*.zst | wc -l)"
  run python3 "$OPS/kc.py" gfs-prune "$BACKUP_DIR" 24 7 4
  [ "$status" -eq 0 ]
  after="$(ls "$BACKUP_DIR"/*.zst | wc -l)"
  [ "$after" -lt "$before" ]
  # 4 in the last 24h + up to 7 dailies + up to 4 weeklies (overlapping) + pre-deploy
  [ "$after" -ge 9 ] && [ "$after" -le 16 ]
  ls "$BACKUP_DIR"/*.json | wc -l | grep -qx "$after"
  python3 - "$BACKUP_DIR" <<'PY'
import glob, json, sys
assert any(json.load(open(f))["trigger"] == "pre-deploy" for f in glob.glob(sys.argv[1] + "/*.json"))
PY
}
