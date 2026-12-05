#!/bin/bash
# CI only. Both modes exercise the macOS IPsec kernel against an isolated Linux VM.
# Usage: ci/sanitizer-test.sh <gateway dir> <production engine dir> [sanitizer engine dir]
set -euo pipefail
gateway_out="$(cd "${1:?gateway artifact required}" && pwd)"
prod_out="$(cd "${2:?production engine artifact required}" && pwd)"
client_out="$prod_out"
state=/Library/SwanBar/state
if [ "$#" -eq 3 ]; then
  client_out="$(cd "$3" && pwd)"
  state=/Library/SwanBar/state-asan
fi

versions=/Library/SwanBar/engine/versions
prod_id="$(cat "$prod_out/engine-id")"
client_id="$(cat "$client_out/engine-id")"
if [ "$#" -eq 3 ]; then
  case "$client_id" in *-asan) ;; *) echo "::error::Expected a sanitizer build"; exit 1 ;; esac
fi
(cd "$gateway_out" && shasum -a 256 -c SHA256SUMS)

prod="$versions/$prod_id"
client="$versions/$client_id"
swanctl="$prod/sbin/swanctl"
client_uri="unix://$state/charon.vici"
gateway_host=192.168.106.20
gateway_inner=10.199.0.53
status_url="http://$gateway_host:8080/cgi-bin/status"
traffic_url="http://$gateway_inner:8080/proof"
rekey_peer="${SWANBAR_CI_REKEY_PEER:-client}"
esp_transport="${SWANBAR_CI_ESP_TRANSPORT:-native}"
case "$esp_transport" in
  native) encap=no; child_mode=TUNNEL ;;
  natt) encap=yes; child_mode=TUNNEL-in-UDP ;;
  *) echo "::error::Unknown CI ESP transport: $esp_transport"; exit 1 ;;
esac
guest_args='console=ttyAMA0 rdinit=/init panic=-1 ipv6.disable=1'
case "$rekey_peer" in
  client) ;;
  gateway) guest_args="$guest_args swanbar_rekey_peer=gateway" ;;
  *) echo "::error::Unknown CI rekey peer: $rekey_peer"; exit 1 ;;
esac
qemu="$(command -v qemu-system-aarch64)"
work="$(mktemp -d /private/tmp/swanbar-ci.XXXXXX)"
vm_pidfile="$work/gateway.pid"
vmnet_pidfile="$work/vmnet.pid"
direct_pidfile="$work/direct-link.pid"
esp_pidfile="$work/esp.pid"
client_started=0
vm_launcher=""
vmnet_launcher=""
direct_launcher=""
direct_interface=""
esp_launcher=""

client_swanctl() { sudo "$swanctl" "$@" --uri "$client_uri"; }
get_http() { curl --noproxy '*' --fail --silent --show-error --max-time 4 "$@"; }

stop_client() {
  local pid
  pid="$(sudo cat "$state/charon.pid" 2>/dev/null || true)"
  [ -n "$pid" ] || return 0
  sudo kill -TERM "$pid" 2>/dev/null || true
  for _ in $(seq 1 80); do sudo kill -0 "$pid" 2>/dev/null || return 0; sleep 0.25; done
  echo "::error::charon $pid didn't stop on SIGTERM"
  sudo kill -KILL "$pid" 2>/dev/null || true
  return 1
}

stop_test_process() {
  local launcher="$1" pidfile="$2" pid
  pid="$(sudo cat "$pidfile" 2>/dev/null)" || pid="$launcher"
  sudo kill -TERM "$pid" 2>/dev/null || true
  for _ in $(seq 1 20); do
    if ! sudo kill -0 "$pid" 2>/dev/null; then break; fi
    sleep 0.25
  done
  if sudo kill -0 "$pid" 2>/dev/null; then
    echo "::warning::Test process $pid did not stop on SIGTERM"
    sudo kill -KILL "$pid" 2>/dev/null || true
  fi
  wait "$launcher" 2>/dev/null || true
}

stop_gateway() {
  if [ -n "$vm_launcher" ]; then
    stop_test_process "$vm_launcher" "$vm_pidfile"
    vm_launcher=""
    sudo rm -f "$vm_pidfile"
  fi
}

cleanup() {
  local status=$? file
  trap - EXIT
  set +e
  if [ "$client_started" -eq 1 ]; then
    if [ "$status" -ne 0 ] && [ "${initial_ipsec+x}" ]; then diagnose_network_state; fi
    client_swanctl --terminate --ike ci --force --timeout 5 >/dev/null 2>&1
    if ! stop_client; then status=1; fi
    if [ "${initial_ipsec+x}" ]; then
      if wait_until 10 network_clean; then
        echo "Cleanup restored macOS SAD/SPD, routes, DNS and virtual IP baseline."
      else
        echo "::error::macOS IPsec state, routes, DNS or virtual IP remained after charon shutdown"
        status=1
      fi
    fi
    if [ -n "$vm_launcher" ]; then
      if wait_until 10 gateway_ready; then
        echo "Cleanup restored the gateway SAD/SPD baseline."
      else
        echo "::error::Gateway IPsec state remained after client shutdown or the gateway stopped responding"
        status=1
      fi
    fi
  fi
  if [ -n "$esp_launcher" ]; then stop_test_process "$esp_launcher" "$esp_pidfile"; fi
  stop_gateway
  if [ -n "$vmnet_launcher" ]; then
    stop_test_process "$vmnet_launcher" "$vmnet_pidfile"
  fi
  if [ -n "$direct_launcher" ]; then
    stop_test_process "$direct_launcher" "$direct_pidfile"
    if [ -n "$direct_interface" ]; then
      if wait_until 10 direct_interface_removed; then
        echo "Cleanup removed the point-to-point utun interface."
      else
        echo "::error::Point-to-point test interface $direct_interface survived cleanup"
        status=1
      fi
    fi
  fi
  if [ "$status" -ne 0 ]; then
    while IFS= read -r file; do
      if sudo test -s "$file"; then
        echo "::group::$(basename "$file")"
        sudo tail -n 250 "$file"
        echo "::endgroup::"
      fi
    done < <(printf '%s\n' "$work/client.out" "$work/client.log" "$work"/gateway-*.log "$work/vmnet.log" "$work/direct-link.log" "$work/esp.log"; sudo find "$work/asan" -type f)
  fi
  sudo rm -rf "$work"
  exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT TERM

sudo mkdir -p "$versions" "$state" "$work/asan"
sudo chmod 700 "$state" "$work/asan"
sudo tar -xzf "$prod_out/engine.tar.gz" -C "$versions"
if [ "$client_out" != "$prod_out" ]; then
  sudo tar -xzf "$client_out/engine.tar.gz" -C "$versions"
fi
sudo chown -R root:wheel "$versions"

wait_until() {
  local timeout="$1" deadline
  shift
  deadline=$((SECONDS + timeout))
  until "$@"; do
    [ "$SECONDS" -lt "$deadline" ] || return 1
    sleep 0.5
  done
}

direct_interface_removed() { ! /sbin/ifconfig "$direct_interface" >/dev/null 2>&1; }

# The host-only layer carries raw IPsec packets. TCG avoids a dependency on
# nested hardware virtualization on hosted ARM64.
start_gateway() {
  local backend="$1" netdev socket_bin vmnet_socket direct_socket net_device=virtio-net-pci,netdev=hostnet
  local -a launch_qemu
  echo "Launching QEMU with TCG and $backend"
  case "$backend" in
    vmnet-host)
      launch_qemu=(sudo "$qemu")
      netdev=vmnet-host,id=hostnet,isolated=on,start-address=192.168.106.1,end-address=192.168.106.10,subnet-mask=255.255.255.0
      ;;
    socket_vmnet)
      if ! brew list --versions socket_vmnet >/dev/null; then
        HOMEBREW_NO_AUTO_UPDATE=1 brew install socket_vmnet
      fi
      socket_bin="$(brew --prefix socket_vmnet)/bin"
      vmnet_socket="$work/vmnet.sock"
      sudo "$socket_bin/socket_vmnet" --vmnet-mode=host --vmnet-gateway=192.168.106.1 \
        --vmnet-dhcp-end=192.168.106.10 --socket-group="$(id -gn)" --pidfile="$vmnet_pidfile" \
        "$vmnet_socket" > "$work/vmnet.log" 2>&1 &
      vmnet_launcher=$!
      wait_until 10 test -S "$vmnet_socket" || { echo "::error::socket_vmnet could not start a host-only network"; exit 1; }
      launch_qemu=("$socket_bin/socket_vmnet_client" "$vmnet_socket" "$qemu")
      netdev=socket,id=hostnet,fd=3
      ;;
    direct-utun)
      direct_socket="$work/direct-link.sock"
      sudo /bin/sh -c 'echo "$$" > "$1"; shift; exec /usr/bin/python3 "$@"' sh \
        "$direct_pidfile" "$(dirname "$0")/vpn-direct-link.py" "$direct_socket" > "$work/direct-link.log" 2>&1 &
      direct_launcher=$!
      wait_until 10 test -S "$direct_socket" || { echo "::error::Direct utun link could not start"; exit 1; }
      launch_qemu=(sudo "$qemu")
      netdev="stream,id=hostnet,server=off,addr.type=unix,addr.path=$direct_socket"
      net_device="$net_device,mac=52:54:00:12:34:56,csum=off,guest_csum=off"
      guest_args="$guest_args swanbar_direct_link=1"
      ;;
    *) echo "::error::Unknown QEMU network backend: $backend"; exit 1 ;;
  esac
  "${launch_qemu[@]}" -machine virt -cpu max -accel tcg,thread=multi -smp 2 -m 512 \
    -nodefaults -display none -serial stdio -no-reboot -pidfile "$vm_pidfile" \
    -kernel "$gateway_out/kernel" -initrd "$gateway_out/initramfs.gz" \
    -append "$guest_args" \
    -netdev "$netdev" -device "$net_device" > "$work/gateway-$backend.log" 2>&1 &
  vm_launcher=$!
}

gateway_status() { get_http "$status_url"; }
gateway_ready() { [ "$(gateway_status 2>/dev/null)" = gateway-ipsec-clean ]; }

wait_for_gateway() {
  local deadline=$((SECONDS + 90))
  until gateway_ready; do
    kill -0 "$vm_launcher" 2>/dev/null && [ "$SECONDS" -lt "$deadline" ] || return 1
    sleep 0.5
  done
}

native_network_failed() {
  local log="$work/gateway-vmnet-host.log"
  grep -Eiq 'vmnet.*(error|fail|denied|permission|not supported|unavailable|not compiled)' "$log" ||
    { grep -Fq 'SwanBar gateway ready' "$log" && ! gateway_status >/dev/null 2>&1; }
}

backend="${SWANBAR_VM_BACKEND:-vmnet-host}"
if [ "${SWANBAR_CI_DIRECT_LINK:-0}" = 1 ]; then backend=direct-utun; fi
sw_vers
start_gateway "$backend"
if ! wait_for_gateway; then
  if [ "$backend" = vmnet-host ] && [ "${SWANBAR_VM_SOCKET_FALLBACK:-0}" = 1 ] && native_network_failed; then
    echo "::warning::Native vmnet-host connectivity failed. Retrying the isolated VM with socket_vmnet."
    tail -30 "$work/gateway-vmnet-host.log"
    stop_gateway
    backend=socket_vmnet
    start_gateway "$backend"
    wait_for_gateway || { echo "::error::Gateway status endpoint not reachable through $backend"; exit 1; }
  else
    echo "::error::Gateway did not boot and restore its baseline through $backend"
    exit 1
  fi
fi
echo "Isolated Linux gateway is reachable through $backend and matches its boot SAD/SPD baseline."
if [ "$backend" = direct-utun ]; then
  guest_interface="$(route -n get "$gateway_host" | awk '$1 == "interface:" { print $2 }')"
  if ! [[ "$guest_interface" =~ ^utun[0-9]+$ ]]; then
    echo "::error::Direct guest route did not use utun: $guest_interface"
    exit 1
  fi
  direct_interface="$guest_interface"
fi

cat > "$work/client.conf" <<CONF
include $client/etc/strongswan.conf
charon {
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
# The same shape SwanctlConfigRenderer writes, using the host-only VM as the test peer.
client_conf() { # xauth secret
  cat <<CONF
connections {
  ci {
    version = 1
    aggressive = yes
    encap = $encap
    proposals = aes256-sha256-modp2048
    rekey_time = 3600s
    remote_addrs = $gateway_host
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
      id = gw.swanbar.test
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
    id-1 = gw.swanbar.test
    id-2 = ci-user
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

asan_env=()
if [ "$client_out" != "$prod_out" ]; then
  asan_env=(
    "ASAN_OPTIONS=detect_leaks=0:abort_on_error=1:halt_on_error=1:detect_stack_use_after_return=1:strict_string_checks=1:log_path=$work/asan/asan"
    "UBSAN_OPTIONS=print_stacktrace=1:halt_on_error=1:log_path=$work/asan/ubsan"
  )
fi
client_started=1
sudo env "STRONGSWAN_CONF=$work/client.conf" ${asan_env[@]+"${asan_env[@]}"} \
  "$client/libexec/ipsec/charon" > "$work/client.out" 2>&1 &
client_ready() { client_swanctl --stats >/dev/null 2>&1; }
wait_until 20 client_ready || { echo "::error::macOS charon did not start"; exit 1; }

plugins="$(client_swanctl --stats | sed -n 's/^loaded plugins: //p')"
echo "macOS charon plugins: $plugins"
for plugin in $(cat "$client/share/required-plugins"); do
  case " $plugins " in *" $plugin "*) ;; *) echo "::error::plugin $plugin isn't loaded"; exit 1 ;; esac
done

expect() {
  local description="$1"; shift
  if "$@"; then
    echo "ok: $description"
  else
    echo "::error::$description"
    exit 1
  fi
}

installed_child() {
  local old="$1"
  awk -v mode="$child_mode" -v old="$old," '
    $1 == "net:" && $3 == "reqid" && $2 != old && index($0, ", INSTALLED, " mode ", ") {
      id = $2
      sub(/,$/, "", id)
      print id
      exit
    }
  '
}

# swanctl reports cumulative kernel counters on each child. Match the specific
# installed child ID so traffic on an overlapping, retiring SA cannot pass.
child_counters() {
  local id="$1"
  awk -v id="$id," '
    $3 == "reqid" { child = ($1 == "net:" && $2 == id) }
    child && $1 == "in" && $4 == "bytes," && $6 ~ /^packets,?$/ { rx = $3; rx_packets = $5 }
    child && $1 == "out" && $4 == "bytes," && $6 ~ /^packets,?$/ { tx = $3; tx_packets = $5 }
    END {
      if (rx ~ /^[0-9]+$/ && tx ~ /^[0-9]+$/ && rx_packets ~ /^[0-9]+$/ && tx_packets ~ /^[0-9]+$/) {
        print rx, tx, rx_packets, tx_packets
      } else { exit 1 }
    }
  '
}

read_children() {
  local old_client="${1:-}" old_gateway="${2:-}" client_sas gateway_sas
  client_sas="$(client_swanctl --list-sas --ike ci)" || return 1
  gateway_sas="$(gateway_status)" || return 1
  client_child="$(installed_child "$old_client" <<< "$client_sas")"
  gateway_child="$(installed_child "$old_gateway" <<< "$gateway_sas")"
  [ -n "$client_child" ] && [ -n "$gateway_child" ]
}

route_snapshot() {
  # macOS can clone a host route on first use. The destination label in the
  # lookup then changes even though packets still use the same path.
  route -n get "$gateway_inner" 2>/dev/null | awk '/interface:|gateway:/'
}

dns_clean() {
  local dns
  dns="$(scutil --dns)" || return 1
  ! grep -Fqw "$gateway_inner" <<< "$dns"
}

mac_ipsec_snapshot() {
  local sad spd
  # setkey can report key material and lifetime counters. Keep only stable
  # selectors and SA identifiers, and never print the unfiltered SAD.
  sad="$(sudo setkey -D | awk '
    /^[^[:space:]]/ && !/^No / { endpoints = $0 }
    /[[:space:]]spi=/ {
      for (i = 1; i <= NF; i++) {
        if ($i ~ /^(mode|spi|reqid)=/) printf "%s ", $i
      }
      print endpoints, $1
    }
  ' | LC_ALL=C sort)" || return 1
  spd="$(sudo setkey -DP | awk '
    /^[^[:space:]]/ && !/^No / { selectors = $0; policy = "" }
    $1 ~ /^(in|out|fwd)$/ { policy = selectors " " $0; print policy }
    $1 ~ /^(esp|ah|ipcomp)\// { print policy " " $0 }
  ' | LC_ALL=C sort)" || return 1
  printf '%s\n' "$sad" '--- SPD ---' "$spd"
}

endpoints_clean() {
  local sas
  sas="$(client_swanctl --list-sas --ike ci)" || return 1
  [ -z "$sas" ] && gateway_ready && network_clean
}

network_clean() {
  local ipsec
  ipsec="$(mac_ipsec_snapshot)" || return 1
  [ "$ipsec" = "$initial_ipsec" ] && dns_clean &&
    [ "$(route_snapshot)" = "$initial_route" ] &&
    ! ifconfig | grep -Eq 'inet 10\.99\.0\.'
}

diagnose_network_state() {
  local ipsec current_route
  if ipsec="$(mac_ipsec_snapshot)" && [ "$ipsec" != "$initial_ipsec" ]; then
    printf 'macOS SAD/SPD baseline:\n%s\nCurrent macOS SAD/SPD:\n%s\n' "$initial_ipsec" "$ipsec"
  fi
  current_route="$(route_snapshot || true)"
  if [ "$current_route" != "$initial_route" ]; then
    printf 'macOS route baseline:\n%s\nCurrent route:\n%s\n' "$initial_route" "$current_route"
  fi
  dns_clean || echo "The tunnel DNS server is still present in macOS DNS configuration."
  ifconfig | awk '/inet 10\.99\.0\./ { print "Remaining tunnel virtual address:", $2 }'
  if ! gateway_ready; then
    echo "The gateway did not report its boot SAD/SPD baseline."
    gateway_status || true
  fi
  if [ "${pre_rekey_esp+x}" ]; then
    printf 'macOS ESP statistics before rekey:\n%s\nCurrent macOS ESP statistics:\n' "$pre_rekey_esp"
    netstat -s -p ipsec || true
    printf 'VM bridge counters before rekey:\n%s\nCurrent VM bridge counters:\n' "${pre_rekey_bridge:-}"
    netstat -I "$gateway_interface" -b -d || true
  fi
}

no_direct_traffic() {
  ! curl --noproxy '*' --silent --max-time 3 --output /dev/null "$traffic_url"
}

counter_growth() {
  local prior="$1" current="$2" prev_rx prev_tx prev_rx_pkts prev_tx_pkts rx tx rx_pkts tx_pkts
  read -r prev_rx prev_tx prev_rx_pkts prev_tx_pkts <<< "$prior"
  read -r rx tx rx_pkts tx_pkts <<< "$current"
  [ "$rx" -gt "$prev_rx" ] && [ "$tx" -gt "$prev_tx" ] &&
    [ "$rx_pkts" -gt "$prev_rx_pkts" ] && [ "$tx_pkts" -gt "$prev_tx_pkts" ]
}

read_counters() {
  local client_sas gateway_sas
  client_sas="$(client_swanctl --list-sas --ike ci)" || return 1
  gateway_sas="$(gateway_status)" || return 1
  client_counters="$(child_counters "$client_child" <<< "$client_sas")" || return 1
  gateway_counters="$(child_counters "$gateway_child" <<< "$gateway_sas")"
}

tunnel_traffic() {
  local vip="$1" payload http_status=0 before_client before_gateway
  read_counters || return 1
  before_client="$client_counters"
  before_gateway="$gateway_counters"
  payload="$(get_http --interface "$vip" "$traffic_url")" || http_status=$?
  read_counters || return 1
  echo "CHILD_SA counters (rx bytes, tx bytes, rx packets, tx packets):"
  echo "  client $client_child: $before_client -> $client_counters"
  echo "  gateway $gateway_child: $before_gateway -> $gateway_counters"
  [ "$http_status" -eq 0 ] && [ "$payload" = swanbar-ci-tunnel ] &&
    counter_growth "$before_client" "$client_counters" &&
    counter_growth "$before_gateway" "$gateway_counters"
}

request_rekey() {
  if [ "$rekey_peer" = client ]; then
    client_swanctl --rekey --child net
  else
    local reply
    reply="$(get_http -X POST "http://$gateway_host:8080/cgi-bin/rekey")" || return 1
    [ "$reply" = gateway-rekey-accepted ]
  fi
}

# Control and data paths are distinct. Establish that the payload cannot be
# reached via ordinary routing, then observe packet and byte growth on both peers.
expect "tunnel payload unreachable before IPsec connected" no_direct_traffic
initial_route="$(route_snapshot || true)"
initial_ipsec="$(mac_ipsec_snapshot)"
expect "both endpoints match their initial state before connecting" endpoints_clean

echo "::group::Wrong XAuth password is refused"
client_swanctl --load-all --clear --noprompt --file "$work/client-wrong.swanctl.conf"
wrong_status=0
wrong_output="$(client_swanctl --initiate --child net --ike ci --timeout 20 2>&1)" || wrong_status=$?
printf '%s\n' "$wrong_output"
expect "the connection with the wrong password failed" test "$wrong_status" -ne 0
expect "the peer rejected XAuth" grep -Fq "XAuth authentication of 'ci-user' (myself) failed" <<< "$wrong_output"
client_swanctl --terminate --ike ci --force --timeout 10 >/dev/null 2>&1 || true
expect "failed authentication left both endpoints clean" wait_until 20 endpoints_clean
echo "::endgroup::"

echo "::group::Connect, pass traffic, rekey, pass traffic and disconnect (x3)"
echo "VICI rekey initiator: $rekey_peer; expected ESP transport: $esp_transport"
gateway_interface="$(route -n get "$gateway_host" | awk '$1 == "interface:" { print $2 }')"
# Capture only ESP metadata on the VM link. No IPsec keys or payload dumps.
# On UDP/4500, exclude NAT keepalives and the zero marker for IKE messages.
capture_filter="host $gateway_host and (ip proto 50 or (udp port 4500 and udp[4:2] >= 16 and udp[8:4] != 0))"
sudo /bin/sh -c 'echo "$$" > "$1"; shift; exec /usr/sbin/tcpdump "$@"' sh "$esp_pidfile" \
  -l -nn -i "$gateway_interface" -s 96 "$capture_filter" > "$work/esp.log" 2>&1 &
esp_launcher=$!
client_swanctl --load-all --clear --noprompt --file "$work/client.swanctl.conf"
for round in 1 2 3; do
  expect "round $round: initiate" client_swanctl --initiate --child net --ike ci --timeout 30
  sas="$(client_swanctl --list-sas --ike ci)"
  echo "$sas"
  expect "round $round: IKE SA established" grep -q ESTABLISHED <<< "$sas"
  vip="$(sed -nE 's/.*\[(10\.99\.0\.[0-9]+)\]$/\1/p' <<< "$sas")"
  expect "round $round: virtual IP from mode config" test -n "$vip"
  expect "round $round: both CHILD_SAs installed with $esp_transport transport" wait_until 20 read_children
  expect "round $round: HTTP increased counters on both CHILD_SAs" tunnel_traffic "$vip"
  old_client="$client_child"
  old_gateway="$gateway_child"
  pre_rekey_esp="$(netstat -s -p ipsec 2>&1 || true)"
  pre_rekey_bridge="$(netstat -I "$gateway_interface" -b -d 2>&1 || true)"
  expect "round $round: $rekey_peer requested CHILD_SA rekey through VICI" request_rekey
  expect "round $round: both replaced their CHILD_SA with $esp_transport transport" wait_until 20 read_children "$old_client" "$old_gateway"
  echo "macOS SAD/SPD after rekey (selectors and SA identifiers only):"
  mac_ipsec_snapshot
  client_swanctl --list-sas --ike ci
  gateway_status
  expect "round $round: HTTP increased counters on both replacement CHILD_SAs" tunnel_traffic "$vip"
  expect "round $round: terminate" client_swanctl --terminate --ike ci --timeout 20
  expect "round $round: both SAD/SPD baselines and macOS network state restored" wait_until 30 endpoints_clean
  expect "round $round: tunnel payload unreachable after disconnect" no_direct_traffic
done
echo "::endgroup::"

expect "macOS charon still running" sudo kill -0 "$(sudo cat "$state/charon.pid")"
expect "macOS charon stopped gracefully" stop_client
expect "macOS networking remained clean after shutdown" wait_until 10 network_clean
client_started=0

if [ "$client_out" != "$prod_out" ]; then
  reports="$(sudo find "$work/asan" -type f -print)"
  expect "no sanitizer report files" test -z "$reports"
  if grep -E "AddressSanitizer|UndefinedBehaviorSanitizer|runtime error:" "$work/client.out"; then
    echo "::error::sanitizer output from charon"
    exit 1
  fi
  echo "Engine under ASan/UBSan completed IKEv1, protected traffic, VICI rekey and cleanup."
else
  echo "Production engine completed IKEv1, protected traffic, VICI rekey and cleanup."
fi
