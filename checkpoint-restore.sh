# One owner at a time on stopped fixture stores; no Matrix credentials.
set -euo pipefail
candidate=$1
shift
scratch=$(mktemp -d)
pair_pid=''
stop_pair() {
  if [[ -n $pair_pid ]]; then
    kill "$pair_pid" 2>/dev/null || true
    wait "$pair_pid" 2>/dev/null || true
    pair_pid=''
  fi
}
cleanup() {
  stop_pair
  find "$scratch" -depth -delete
}
trap cleanup EXIT
fail() { echo "CHECKPOINT_RESTORE_FAILED: $*" >&2; exit 1; }

start_pair() {
  local package=$1 label=$2
  "$package/bin/communication-pair" "{ fixture $directory $place }" > "$scratch/$label.log" 2>&1 &
  pair_pid=$!
  for _ in $(seq 1 100); do
    if timeout 2 "$package/bin/communication-meta" Show > "$scratch/$label.show" 2>/dev/null &&
       grep -q '^Shown\.' "$scratch/$label.show"; then
      return
    fi
    kill -0 "$pair_pid" 2>/dev/null || break
    sleep .05
  done
  tail -15 "$scratch/$label.log" >&2
  fail "$label did not become ready"
}

configure() {
  local answer
  answer=$("$1/bin/communication-meta" "Configure.$2")
  [[ $answer == Configured.* ]] || fail "configuration was refused for $2"
}

for predecessor in "$@"; do
  old=${predecessor#*:}
  version=${predecessor%%:*}
  export HOME=$scratch/home-$version XDG_RUNTIME_DIR=$scratch/run-$version XDG_CONFIG_HOME=$scratch/config-$version
  directory=$XDG_RUNTIME_DIR/nexus/fixture
  place=$HOME/.local/state/nexus/fixture
  mkdir -p "$directory" "$place" "$XDG_CONFIG_HOME/nexus"
  printf '{ fixture }\n' > "$XDG_CONFIG_HOME/nexus/communication.datom"

  start_pair "$old" "$version-predecessor"
  configure "$old" 'Living.«@before:example.invalid»'
  configure "$old" 'Pause.7'
  before=$("$old/bin/communication-meta" Show)
  stop_pair

  database="$place/communication.matrix"
  checkpoint="$scratch/$version-checkpoint"
  [[ -f $database && ! -L $database ]] || fail "missing regular stopped store for $version"
  cp -p -- "$database" "$checkpoint"
  expected=$(sha256sum < "$checkpoint")
  [[ $(sha256sum < "$database") == "$expected" ]] || fail "stopped checkpoint digest mismatch"

  start_pair "$candidate" "$version-migrated"
  migrated=$("$candidate/bin/communication-meta" Show)
  [[ $migrated == *'@before:example.invalid'* && $migrated == *'Some.7'* ]] || fail "$version migration lost kept settings"
  configure "$candidate" 'Living.«@after:example.invalid»'
  stop_pair

  # Ensure the candidate sees stale sockets even if its previous shutdown
  # removed some of them. Only this throwaway runtime directory is used.
  python3 - "$directory" <<'PY'
import pathlib, socket, sys
for name in ("communication.sock", "communication-meta.sock",
             "communication-translator.sock", "communication-meta-translator.sock"):
    path = pathlib.Path(sys.argv[1], name)
    if not path.exists():
        with socket.socket(socket.AF_UNIX) as sock:
            sock.bind(str(path))
PY
  start_pair "$candidate" "$version-reopened"
  [[ $("$candidate/bin/communication-meta" Show) == *'@after:example.invalid'* ]] \
    || fail "$version candidate did not reopen the kept value over stale sockets"
  stop_pair

  # Preserve failed candidate state, then restore only while both owners
  # are stopped. A legacy predecessor may not reopen stale sockets.
  mv -- "$database" "$scratch/$version-candidate-store"
  [[ $(sha256sum < "$checkpoint") == "$expected" ]] || fail "checkpoint altered"
  cp -p -- "$checkpoint" "$database"
  [[ $(sha256sum < "$database") == "$expected" ]] || fail "restored file digest mismatch"
  if [[ $version == 0.4.7 ]]; then
    find "$directory" -type s -delete
  fi
  start_pair "$old" "$version-restored"
  after=$("$old/bin/communication-meta" Show)
  [[ $after == "$before" ]] || fail "$version predecessor did not read back exact restored configuration"
  stop_pair
  echo "CHECKPOINT_RESTORE_OK baseline=$version migrate=kept restart=stale-sockets restore=digest-and-readback"
done
