#!/bin/bash
# Runs the AddressSanitizer/UndefinedBehaviorSanitizer build of charon as an IKEv1
# initiator against a production charon acting as the test gateway, both on 127.0.0.1, so
# real IKEv1 Aggressive Mode + PSK + XAuth + mode config + Quick Mode messages go through
# the sanitized parsers and state machines. Fails on any sanitizer report, a charon crash,
# or a tunnel that doesn't come up. CI only; it changes /Library/SwanBar.
#
#   ci/sanitizer-test.sh <production engine dir> <sanitizer engine dir>
#
# Each dir is what engine/build.sh wrote.
set -euo pipefail
prod_out="$(cd "$1" && pwd)"
asan_out="$(cd "$2" && pwd)"
versions=/Library/SwanBar/engine/versions
work=/private/tmp/swanbar-ci
prod_id="$(cat "$prod_out/engine-id")"
asan_id="$(cat "$asan_out/engine-id")"
case "$asan_id" in *-asan) ;; *) echo "::error::$asan_id isn't a sanitizer build" >&2; exit 1 ;; esac

sudo rm -rf "$work"
mkdir -p "$work/asan"
chmod 777 "$work/asan"
sudo mkdir -p "$versions" /Library/SwanBar/state /Library/SwanBar/state-asan
sudo chmod 700 /Library/SwanBar/state /Library/SwanBar/state-asan
sudo tar -xzf "$prod_out/engine.tar.gz" -C "$versions"
sudo tar -xzf "$asan_out/engine.tar.gz" -C "$versions"
sudo chown -R root:wheel /Library/SwanBar
prod="$versions/$prod_id"
asan="$versions/$asan_id"
swanctl="$prod/sbin/swanctl"
gw_uri=unix:///Library/SwanBar/state/charon.vici
client_uri=unix:///Library/SwanBar/state-asan/charon.vici

# The gateway listens on the standard ports; the client on others, so IKE floats to the
# NAT-T port as it would through a home router and ESP goes UDP-encapsulated.
cat > "$work/gateway.conf" <<CONF
include $prod/etc/strongswan.conf
charon {
  # strongSwan refuses Aggressive Mode with a PSK as a responder unless told otherwise;
  # only this test gateway answers it. SwanBar's charon is always the initiator.
  i_dont_care_about_security_and_use_aggressive_mode_psk = yes
  filelog {
    gateway {
      path = $work/gateway.log
      time_format = %T
      default = 1
      ike = 2
      cfg = 2
      enc = 1
      knl = 2
    }
  }
}
CONF
cat > "$work/client.conf" <<CONF
include $asan/etc/strongswan.conf
charon {
  port = 20500
  port_nat_t = 24500
  install_virtual_ip = no
  install_routes = no
  filelog {
    client {
      path = $work/client.log
      time_format = %T
      default = 1
      ike = 2
      cfg = 2
      enc = 2
      knl = 2
      net = 2
    }
  }
}
CONF
psk="0s$(printf 'swanbar-ci-psk' | base64)"
pass="0s$(printf 'swanbar-ci-pass' | base64)"
wrong="0s$(printf 'not-the-password' | base64)"
# One setting per line: strongSwan's parser reads a value up to the end of the line.
cat > "$work/gateway.swanctl.conf" <<CONF
connections {
  gw {
    version = 1
    aggressive = yes
    local_addrs = 127.0.0.1
    proposals = aes256-sha256-modp2048
    pools = ci-pool
    local-1 {
      auth = psk
      id = gw.swanbar.test
    }
    remote-1 {
      auth = psk
      id = "ci-user"
    }
    remote-2 {
      auth = xauth
      xauth_id = "ci-user"
    }
    children {
      net {
        local_ts = 10.199.0.0/24
        esp_proposals = aes256-sha256
      }
    }
  }
}
pools {
  ci-pool {
    addrs = 10.99.0.10-10.99.0.20
    dns = 10.199.0.53
  }
}
secrets {
  ike-ci {
    id-1 = gw.swanbar.test
    id-2 = "ci-user"
    secret = $psk
  }
  xauth-ci {
    id-1 = "ci-user"
    secret = $pass
  }
}
CONF
# The same shape SwanctlConfigRenderer writes, plus local_addrs for the test.
client_conf() { # xauth secret
  cat <<CONF
connections {
  ci {
    version = 1
    aggressive = yes
    proposals = aes256-sha256-modp2048
    rekey_time = 3600s
    remote_addrs = 127.0.0.1
    local_addrs = 127.0.0.1
    vips = 0.0.0.0
    local-1 {
      auth = psk
      id = "ci-user"
    }
    local-2 {
      auth = xauth
      id = "ci-user"
    }
    remote-1 {
      auth = psk
    }
    children {
      net {
        remote_ts = 10.199.0.0/24
        esp_proposals = aes256-sha256
        rekey_time = 1200s
        dpd_action = restart
        start_action = none
      }
    }
  }
}
secrets {
  ike-ci {
    id-1 = 127.0.0.1
    secret = $psk
  }
  xauth-ci {
    id-1 = "ci-user"
    secret = $1
  }
}
CONF
}
client_conf "$pass" > "$work/client.swanctl.conf"
client_conf "$wrong" > "$work/client-wrong.swanctl.conf"

asan_env=(
  "ASAN_OPTIONS=detect_leaks=0:abort_on_error=1:halt_on_error=1:detect_stack_use_after_return=1:strict_string_checks=1:log_path=$work/asan/asan"
  "UBSAN_OPTIONS=print_stacktrace=1:halt_on_error=1:log_path=$work/asan/ubsan"
)
start() { # name conf charon [env...]
  local name="$1" conf="$2" charon="$3"; shift 3
  sudo env "STRONGSWAN_CONF=$conf" "$@" "$charon" > "$work/$name.out" 2>&1 &
}
wait_socket() { # uri
  for _ in $(seq 1 80); do sudo "$swanctl" --stats --uri "$1" >/dev/null 2>&1 && return 0; sleep 0.25; done
  echo "::error::charon at $1 didn't start"; return 1
}
stop() { # piddir
  local pid
  pid="$(sudo cat "$1/charon.pid" 2>/dev/null || true)"
  [ -n "$pid" ] || return 0
  sudo kill -TERM "$pid" 2>/dev/null || true
  for _ in $(seq 1 80); do sudo kill -0 "$pid" 2>/dev/null || return 0; sleep 0.25; done
  echo "::error::charon $pid didn't stop on SIGTERM"; sudo kill -KILL "$pid" || true; return 1
}
cleanup() {
  local status=$?
  stop /Library/SwanBar/state-asan || true
  stop /Library/SwanBar/state || true
  if [ "$status" -ne 0 ]; then
    # Whatever charon printed before it stopped, and any sanitizer report it wrote.
    for file in "$work/client.out" "$work/gateway.out" $(find "$work/asan" -type f 2>/dev/null); do
      [ -s "$file" ] && { echo "::group::$file"; sudo tail -n 200 "$file"; echo "::endgroup::"; }
    done
    echo "::group::sanitized charon's libraries"; otool -L "$asan/libexec/ipsec/charon" || true
    otool -l "$asan/libexec/ipsec/charon" | grep -A2 LC_RPATH || true; echo "::endgroup::"
  fi
}
trap cleanup EXIT

start gateway "$work/gateway.conf" "$prod/libexec/ipsec/charon"
wait_socket "$gw_uri"
sudo "$swanctl" --load-all --noprompt --file "$work/gateway.swanctl.conf" --uri "$gw_uri"

start client "$work/client.conf" "$asan/libexec/ipsec/charon" "${asan_env[@]}"
wait_socket "$client_uri"
plugins="$(sudo "$swanctl" --stats --uri "$client_uri" | sed -n 's/^loaded plugins: //p')"
echo "Sanitized charon plugins: $plugins"
for plugin in $(cat "$asan/share/required-plugins"); do
  case " $plugins " in *" $plugin "*) ;; *) echo "::error::plugin $plugin isn't loaded"; exit 1 ;; esac
done

failures=0
expect() { # description command...
  local description="$1"; shift
  if "$@"; then echo "ok: $description"; else echo "::error::$description"; failures=$((failures + 1)); fi
}

echo "::group::Wrong XAuth password is refused"
sudo "$swanctl" --load-all --clear --noprompt --file "$work/client-wrong.swanctl.conf" --uri "$client_uri"
wrong_status=0
wrong_output="$(sudo "$swanctl" --initiate --child net --ike ci --timeout 20 --uri "$client_uri" 2>&1)" || wrong_status=$?
printf '%s\n' "$wrong_output"
expect "the connection with the wrong password failed" test "$wrong_status" -ne 0
expect "the peer rejected XAuth" grep -Fq "XAuth authentication of 'ci-user' (myself) failed" <<< "$wrong_output"
sudo "$swanctl" --terminate --ike ci --force --timeout 10 --uri "$client_uri" >/dev/null 2>&1 || true
echo "::endgroup::"

installed_child() {
  awk '$1 == "net:" && $3 == "reqid" && /, INSTALLED, / { sub(/,$/, "", $2); print $2 }'
}

wait_for_rekey() {
  local old_child="$1" current
  for _ in $(seq 1 80); do
    current="$(sudo "$swanctl" --list-sas --ike ci --uri "$client_uri")" || return 1
    if installed_child <<< "$current" | awk -v old="$old_child" '$0 != old { found = 1 } END { exit !found }'; then
      return 0
    fi
    sleep 0.25
  done
  return 1
}

echo "::group::Connect, rekey and disconnect (x3)"
sudo "$swanctl" --load-all --clear --noprompt --file "$work/client.swanctl.conf" --uri "$client_uri"
for round in 1 2 3; do
  expect "round $round: initiate" sudo "$swanctl" --initiate --child net --ike ci --timeout 30 --uri "$client_uri"
  sas="$(sudo "$swanctl" --list-sas --uri "$client_uri" || true)"
  echo "$sas"
  expect "round $round: IKE SA established" grep -q ESTABLISHED <<< "$sas"
  expect "round $round: virtual IP from mode config" grep -q "10\.99\.0\." <<< "$sas"
  old_child="$(installed_child <<< "$sas")"
  expect "round $round: CHILD_SA installed" test -n "$old_child"
  expect "round $round: rekey CHILD_SA" sudo "$swanctl" --rekey --child net --uri "$client_uri"
  if [ -n "$old_child" ]; then
    expect "round $round: rekey installed a replacement CHILD_SA" wait_for_rekey "$old_child"
  fi
  expect "round $round: terminate" sudo "$swanctl" --terminate --ike ci --timeout 20 --uri "$client_uri"
  sas="$(sudo "$swanctl" --list-sas --ike ci --uri "$client_uri")"
  expect "round $round: no remaining client SA" test -z "$sas"
done
echo "::endgroup::"

expect "sanitized charon still running" sudo kill -0 "$(sudo cat /Library/SwanBar/state-asan/charon.pid)"
stop /Library/SwanBar/state-asan || failures=$((failures + 1))
sleep 1

reports="$(find "$work/asan" -type f 2>/dev/null || true)"
if [ -n "$reports" ]; then
  echo "::error::Sanitizer reports:"
  for file in $reports; do echo "== $file"; cat "$file"; done
  failures=$((failures + 1))
fi
if grep -E "AddressSanitizer|UndefinedBehaviorSanitizer|runtime error:" "$work/client.out"; then
  echo "::error::sanitizer output from charon"; failures=$((failures + 1))
fi
echo "::group::client log (tail)"; sudo tail -n 120 "$work/client.log" || true; echo "::endgroup::"
echo "::group::gateway log (tail)"; sudo tail -n 180 "$work/gateway.log" || true; echo "::endgroup::"
[ "$failures" -eq 0 ] || { echo "$failures check(s) failed"; exit 1; }
echo "Sanitized charon negotiated IKEv1 Aggressive + PSK + XAuth with no sanitizer reports."
