#!/usr/bin/env bash
set -euo pipefail
umask 077
peer="$RUNNER_TEMP/peer/usr/share/rustdesk"
export XDG_SESSION_TYPE=x11
sudo systemd-run --quiet --unit=folder-test-desktop --uid="$(id -un)" --property=PAMName=login \
  --setenv="DISPLAY=$DISPLAY" --setenv="XAUTHORITY=$XAUTHORITY" --setenv=XDG_SESSION_TYPE=x11 \
  /usr/bin/xterm -title "File transfer test" -e /usr/bin/sleep 600
sleep 2
loginctl list-sessions --no-legend | awk 'END { print "Desktop sessions", NR }'
export TRANSFER_LIB="$peer/lib/librustdesk.so"
export TRANSFER_PASSWORD="$(openssl rand -hex 16)"
echo "::add-mask::$TRANSFER_PASSWORD"
mkdir -p "$RUNNER_TEMP/controlled/.config/rustdesk"
cfg="$RUNNER_TEMP/controlled/.config/rustdesk"
printf 'password = "%s"\n' "$TRANSFER_PASSWORD" > "$cfg/RustDesk.toml"
cat > "$cfg/RustDesk2.toml" <<'END'
[options]
direct-server = 'Y'
whitelist = '127.0.0.1/32,::ffff:127.0.0.1/128'
custom-rendezvous-server = '127.0.0.1'
verification-method = 'use-permanent-password'
END
HOME="$RUNNER_TEMP/controlled" XDG_CONFIG_HOME="$RUNNER_TEMP/controlled/.config" "$peer/rustdesk" --server > "$RUNNER_TEMP/peer.log" 2>&1 &
server=$!
trap 'kill "$server" 2>/dev/null || true' EXIT
for n in {1..30}; do
  if ss -lnt 'sport = :21118' | grep -q LISTEN; then break; fi
  sleep 1
done
ss -lnt 'sport = :21118' | grep -q LISTEN || { echo 'The local peer did not start'; exit 1; }
echo 'Ubuntu 24.04 | RustDesk File Transfer | Official 1.5.5 Linux peer | Direct loopback' > "$RUNNER_TEMP/counts"
for target in before fix; do
  if [[ $target == before ]]; then
    revision=3d1ae78ff3648a94ed3e2c32b7a85599e6fc699d
  else
    revision=c2facde3306791c05492a16332c1bcee9b4880a0
  fi
  git show "$revision:flutter/lib/models/file_model.dart" > lib/models/file_model.dart
  export XDG_CONFIG_HOME="$RUNNER_TEMP/$target-config"
  mkdir -p "$XDG_CONFIG_HOME/rustdesk"
  printf '[options]\ncustom-rendezvous-server = "127.0.0.1"\n' > "$XDG_CONFIG_HOME/rustdesk/RustDesk2.toml"
  echo "$target $revision" | tee -a "$RUNNER_TEMP/counts"
  TRANSFER_BUILD=$target flutter test --no-pub -r expanded --timeout 150s test/transfer_17751_test.dart | tee "$RUNNER_TEMP/$target.log"
  grep '^RESULT ' "$RUNNER_TEMP/$target.log" >> "$RUNNER_TEMP/counts"
  test "$(grep -c '^RESULT ' "$RUNNER_TEMP/$target.log")" -eq 4
  sleep 1
done
