#!/bin/sh
# CI VM only. The QEMU host-only network carries IKE/ESP and status requests.
set -eu
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
trap 'echo "SwanBar gateway init failed"; poweroff -f' EXIT

outer=192.168.106.20
inner=10.199.0.53
mkdir -p /proc /sys /dev /run
mount -t proc proc /proc
mount -t sysfs sysfs /sys
mount -t devtmpfs devtmpfs /dev
modprobe virtio_pci
modprobe virtio_net
modprobe xfrm_user
modprobe esp4
ip link set lo up
ip link set eth0 up
ip addr add "$outer/24" dev eth0
ip addr add "$inner/32" dev lo
if grep -qw swanbar_direct_link=1 /proc/cmdline; then
    # The point-to-point peer has a static address and needs no ARP relay.
    ip neigh replace 192.168.106.1 lladdr 02:00:00:00:00:01 nud permanent dev eth0
fi

cat > /run/strongswan.conf <<'CONF'
charon {
    i_dont_care_about_security_and_use_aggressive_mode_psk = yes
    load_modular = yes
    plugins {
        include /etc/strongswan.d/charon/*.conf
        bypass-lan {
            load = no
        }
    }
    filelog {
        stderr {
            default = 1
            ike = 2
            knl = 2
        }
    }
}
CONF
cat > /etc/swanctl/swanctl.conf <<CONF
connections {
    gw {
        version = 1
        aggressive = yes
        local_addrs = $outer
        proposals = aes256-sha256-modp2048
        pools = ci-pool
        local-1 {
            auth = psk
            id = gw.swanbar.test
        }
        remote-1 {
            auth = psk
            id = ci-user
        }
        remote-2 {
            auth = xauth
            xauth_id = ci-user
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
        dns = $inner
    }
}
secrets {
    ike-ci {
        id-1 = gw.swanbar.test
        id-2 = ci-user
        secret = swanbar-ci-psk
    }
    xauth-ci {
        id-1 = ci-user
        secret = swanbar-ci-pass
    }
}
CONF

charon="$(find /usr/lib /usr/libexec -name charon -type f -print 2>/dev/null | head -n 1)"
test -n "$charon"
STRONGSWAN_CONF=/run/strongswan.conf "$charon" &
for attempt in $(seq 1 40); do
    if swanctl --stats > /run/stats 2>/dev/null; then break; fi
    sleep 0.25
done
grep -q 'loaded plugins:.*kernel-netlink' /run/stats
swanctl --load-all --noprompt
# Capture the kernel state with the gateway listening but before it can accept
# a host test connection. Sockets may already have XFRM bypass policies.
ip xfrm state list nokeys > /run/baseline.sad
ip xfrm policy list > /run/baseline.spd

# A static payload is reachable only at the protected address. Status CGI scripts
# are bound to the outer address and expose only connection/cleanup assertions.
mkdir -p /run/traffic /run/status/cgi-bin
printf '%s\n' swanbar-ci-tunnel > /run/traffic/proof
cat > /run/status/cgi-bin/status <<'CGI'
#!/bin/sh
set -eu
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
sas="$(swanctl --list-sas --ike gw)"
states="$(ip xfrm state list nokeys)"
policies="$(ip xfrm policy list)"
printf 'Content-Type: text/plain\r\n\r\n'
if [ -z "$sas" ] && [ "$states" = "$(cat /run/baseline.sad)" ] && [ "$policies" = "$(cat /run/baseline.spd)" ]; then
    printf '%s\n' gateway-ipsec-clean
else
    printf '%s\n' "$sas"
fi
CGI
chmod 755 /run/status/cgi-bin/status
# The diagnostic variant accepts only a fixed rekey request from the CI Mac
# over the host-only interface. The protected HTTP server has no control CGI.
if grep -qw swanbar_rekey_peer=gateway /proc/cmdline; then
    cat > /run/status/cgi-bin/rekey <<'CGI'
#!/bin/sh
set -eu
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
if [ "${REQUEST_METHOD:-}" != POST ] || [ "${REMOTE_ADDR:-}" != 192.168.106.1 ]; then
    printf 'Status: 403 Forbidden\r\nContent-Type: text/plain\r\n\r\nForbidden\n'
elif swanctl --rekey --child net --ike gw >/dev/console 2>&1; then
    printf 'Content-Type: text/plain\r\n\r\ngateway-rekey-accepted\n'
else
    printf 'Status: 500 Internal Server Error\r\nContent-Type: text/plain\r\n\r\nRekey failed\n'
fi
CGI
    chmod 755 /run/status/cgi-bin/rekey
fi
busybox-extras httpd -p "$inner:8080" -h /run/traffic
busybox-extras httpd -p "$outer:8080" -h /run/status
echo "SwanBar gateway ready"
# Keep PID 1 alive. The host ends the disposable VM after the assertions.
while :; do sleep 60; done
