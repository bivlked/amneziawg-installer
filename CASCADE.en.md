# Two-server cascade: split exit for Russian and foreign traffic

[Русская версия](CASCADE.md) · [Documentation](README.en.md) · [Project site](https://bivlked.github.io/amneziawg-installer/) · [Cascade on the site](https://bivlked.github.io/amneziawg-installer/cascade/)

This guide turns two `amneziawg-installer` setups into a cascade: a client connects to one server, Russian traffic goes out directly from that server, and everything else exits through a second server abroad. Russian sites then open from a Russian IP without a detour through another country, and foreign traffic uses a clean foreign exit.

> The scheme was proposed by [@glfenix](https://github.com/glfenix) in [discussion #120](https://github.com/bivlked/amneziawg-installer/discussions/120). I tested it on a stand, fixed a few things, and wrote it up. Thanks for the breakdown.

> This is a setup for people who specifically need a split exit. It is more involved than a normal single-box install and is not part of the installer itself: a multi-server cascade is a different scale and does not belong inside one script. Hence this separate step-by-step guide.

<a id="toc"></a>
## Contents

- [What it gives you and when to use it](#what)
- [How it works](#how)
- [What you need](#prereq)
- [Step 1. Install the package on both servers](#step1)
- [Step 2. AWG1 (exit): a client for the link](#step2)
- [Step 3. AWG0 (entry): the tunnel to the exit](#step3)
- [Step 4. The routing script](#step4)
- [Step 5. Autostart after reboot](#step5)
- [Verification](#verify)
- [Speed optimization and latency tuning](#optimization)
- [Updating the list of Russian networks](#update)
- [Three servers: entry, middle and exit](#three-hop)
- [Own addresses for entry, exit and tunnel](#own-addresses)
- [If the exit gets blocked](#replace-exit)
- [Troubleshooting](#trouble)
- [Security](#security)
- [Removing the cascade](#uninstall)
- [Limitations and notes](#limits)

<a id="what"></a>
## What it gives you and when to use it

A normal install sends all client traffic into the tunnel - both foreign and Russian. Russian sites then open from a foreign IP through an extra detour, and some of them refuse foreign addresses entirely.

A cascade splits traffic by destination:

- traffic to Russian networks exits directly from the entry server (Russian sites see a Russian IP and open fast);
- everything else goes through the second server abroad (foreign sites see a foreign IP).

When this helps: you want both fast access to Russian resources from a Russian address and a foreign exit for everything else, all from a single connection on the client.

When you do not need it: if a plain single-server install is enough, or if per-destination routing is simpler to set on the client itself via the `AllowedIPs` list ([split-tunnel in ADVANCED.en.md](ADVANCED.en.md#allowedips-adv)). A cascade is worth it when you want to keep the split on the server and identical for all clients.

<a id="how"></a>
## How it works

```mermaid
flowchart LR
    C["Client (AmneziaWG)"] -->|"all traffic"| A0["AWG0 server - RU, entry"]
    A0 -->|"to Russian networks - direct"| RU["Russian sites\nsee AWG0 IP"]
    A0 -->|"everything else - via awg1 tunnel"| A1["AWG1 server - abroad, exit"]
    A1 --> WORLD["Foreign sites\nsee AWG1 IP"]
```

- **AWG0 (entry)** - the server clients connect to. It also decides where each flow goes. All cascade logic lives here.
- **AWG1 (exit)** - a normal server abroad. AWG0 connects to it as a client (the `awg1` tunnel).
- The list of Russian networks comes from the [ipdeny](https://www.ipdeny.com/ipblocks/) zone and is loaded into an `ipset`. Traffic to addresses in that list goes direct; the rest is marked and sent into the `awg1` tunnel. Individual addresses can be turned around by hand: `EXTRA_RU_NETS` sends them direct, `EXTRA_FOREIGN_NETS` through the exit, even when they are in the list.

Clients are added on AWG0 as usual (`manage add name`) - no special setup on the client side, the split is entirely on the server.

<a id="prereq"></a>
## What you need

- **Two VPS** on clean Debian 13 or Ubuntu 24.04 LTS / 26.04, with root access. Debian 12 is supported too, but it is past regular support and is not a good pick for new servers.
  - AWG0 (entry) - in Russia, so Russian sites see a Russian address and open without a detour. A server just across the border already has a foreign address.
  - AWG1 (exit) - abroad, a normal VPS.
- **One protocol generation on both servers.** The installer sets up AmneziaWG 3.1 by default, but on a stock Debian 12 (kernel 6.1) and on 32-bit ARM it installs 2.0 by itself. AWG0 connects to AWG1 as a client, so its module and tools have to understand the generation of AWG1: take both servers on x86_64 or ARM64 with Debian 13 or Ubuntu 24.04/26.04 (where the installer issues 3.1), or install both with `--protocol=2.0`. Either way, compare the generation in the final report of both servers: the installer also switches to 2.0 by itself, for example with old `awg` tools. Clients connecting to AWG0 need an app that supports its generation.
- `amneziawg-installer` installed on both (see below).
- **A real public IP on both VPS** (not behind NAT/CGNAT). The routing script builds the path to the exit through the default gateway, so a server behind provider NAT usually will not work. Quick check: the external address from `curl -s ifconfig.me` matches the address on the interface (`ip -4 addr`) - i.e. the public IP is on the server itself. A red flag is specifically a private address on the interface itself (`10.x`, `100.64.x`) that differs from your external one: that is provider NAT and the cascade entry will be unreachable from outside. A public `/32` with a private gateway (as on Hetzner) is fine - the script handles that case via `onlink` (see [Troubleshooting](#trouble)).
- IPv6 disabled **on the server** (the installer does this by default). The cascade works over IPv4; with the server's IPv6 on, that traffic would bypass the split. IPv6 on the client device is a separate matter, see [Limitations](#limits).
- On AWG0 also the `curl` and `ipset` packages (a minimal image may lack them).

The two servers must use different subnets. In the examples: AWG0 is `172.16.17.1/24`, AWG1 is `172.16.61.1/24`.

<a id="step1"></a>
## Step 1. Install the package on both servers

Download the installer on each server as described in the [Installation guide](README.en.md#quickstart) (the English build is `install_amneziawg_en.sh`), then run it with your own subnets:

```bash
# on AWG1 (exit)
bash install_amneziawg_en.sh --yes --disallow-ipv6 --route-all --subnet=172.16.61.1/24

# on AWG0 (entry)
bash install_amneziawg_en.sh --yes --disallow-ipv6 --route-all --subnet=172.16.17.1/24
```

The install reboots the server twice (with `--yes`, without asking). After each reboot run the same command again; it ends with a success message. The final report names the protocol generation (the "Protocol generation" line): it has to be the same on both servers.

The installer sets up forwarding and NAT itself (`iptables -I FORWARD -i awg0 -j ACCEPT` and `MASQUERADE` on the external interface), and UFW allows return traffic by connection state. So you do not need to edit the `awg0.conf` server config later - the cascade script adds only what is missing.

On AWG0, install the missing packages:

```bash
apt update && apt install -y curl ipset
```

<a id="step2"></a>
## Step 2. AWG1 (exit): a client for the link

On AWG1, create a client that AWG0 will use to connect:

```bash
bash /root/awg/manage_amneziawg.sh add ru_host
```

The script creates `/root/awg/ru_host.conf`. Copy this file to AWG0 by any convenient means (`scp`, clipboard). It looks like this:

```ini
[Interface]
PrivateKey = ...
Address = 172.16.61.4/32
DNS = 1.1.1.1, 1.0.0.1
MTU = 1280
Jc = ... (obfuscation parameters; a 3.1 server adds HeaderProtectionKey and ContentPaddingAddition)

[Peer]
PublicKey = ...
Endpoint = AWG1_PUBLIC_IP:AWG1_PORT
AllowedIPs = 0.0.0.0/0, ::/0
PersistentKeepalive = 33
```

The port in `Endpoint` is the one the final install report of AWG1 named: since v6.3.0 a new install without `--port` takes a random port, and servers installed earlier without it listen on 39743. Note the AWG1 public IP from `Endpoint`: you will need it in the routing script.

<a id="step3"></a>
## Step 3. AWG0 (entry): the tunnel to the exit

On AWG0, save the config from AWG1 as `/etc/amnezia/amneziawg/awg1.conf`, add the line `Table = off` to the `[Interface]` section, and remove the `DNS = ...` line (it is not needed on a server and pulls in an extra dependency). `Table = off` tells `awg-quick` not to add routes automatically - the script will handle routing. Copy the rest as a whole instead of retyping it: `S1`-`S4` and `H1`-`H4` (and, on a 3.1 server, `HeaderProtectionKey`) have to match AWG1, and without them the tunnel does not come up.

```ini
[Interface]
PrivateKey = ...
Address = 172.16.61.4/32
MTU = 1280
Table = off
Jc = ... (obfuscation parameters; a 3.1 server adds HeaderProtectionKey and ContentPaddingAddition)

[Peer]
PublicKey = ...
Endpoint = AWG1_PUBLIC_IP:AWG1_PORT
AllowedIPs = 0.0.0.0/0, ::/0
PersistentKeepalive = 33
```

Leave `::/0` as it is: with `Table = off` it adds no routes.

Lock down permissions and check that the tunnel comes up:

```bash
chmod 600 /etc/amnezia/amneziawg/awg1.conf
systemctl start awg-quick@awg1
awg show awg1
```

A `latest handshake` line in `awg show awg1` means the link to AWG1 is up. A plain `ping 172.16.61.1` from AWG0 does not work, now or after the next step, and that is fine: with `Table = off` AWG0 has no route to that address, and the table from step 4 only handles client traffic. To ping the other end of the tunnel, send the ping through the interface: `ping -I awg1 172.16.61.1`.

<a id="step4"></a>
## Step 4. The routing script

Save `/root/awg/awg-routing.sh` on AWG0. The script is idempotent - you can run it repeatedly (it also refreshes the list of Russian networks).

```bash
#!/bin/bash
# awg-routing.sh - cascade split-routing on the AWG0 (entry) server.
# Client traffic to RU networks goes directly via WAN, everything else - through the awg1 tunnel to AWG1.
# The script is idempotent: it can be run repeatedly (e.g. on a schedule to refresh the RU list).
set -euo pipefail

# ===== settings (adjust to your install) =====
CLIENT_SUBNET="172.16.17.0/24"          # AWG0 client subnet (see Address in /etc/amnezia/amneziawg/awg0.conf)
AWG1_IF="awg1"                           # name of the tunnel interface to the exit server
AWG1_ENDPOINT="CHANGE_ME"               # external IP of AWG1 (Endpoint from awg1.conf, without the port)
AWG1_SRC=""                             # optional: an AWG0 address of your own to hold the tunnel to AWG1 from
                                        # (empty = the main address; see "Own addresses for entry, exit and tunnel")
LOCAL_DNS=""                            # optional: local DNS address on AWG0 (e.g. "172.16.17.1")
                                        # to redirect client DNS queries to the entry server (see "Optimization")
TABLE_ID=100                            # routing table number for "to the exit" traffic
FWMARK="0x1"                            # mark for traffic leaving via awg1
RULE_PRIO=10000                        # ip rule priority (uncommon, to avoid collisions)
RU_ZONE_URL="https://www.ipdeny.com/ipblocks/data/aggregated/ru-aggregated.zone"
RU_ZONE_FALLBACK_URL="https://raw.githubusercontent.com/bivlked/amneziawg-installer/v6.8.0/cascade/ru.zone"
AWG_DIR="/root/awg"
EXTRA_RU_NETS=""                        # your own addresses/networks to route through Russia (space
                                        # separated), e.g. "203.0.113.7 198.51.100.0/24". Useful for
                                        # .ru sites behind a foreign CDN or hybrid video CDNs (Kinescope, etc.)
EXTRA_FOREIGN_NETS=""                   # your own addresses/networks to route through the exit (space
                                        # separated) even when they are in the RU list. Useful for YouTube
                                        # and Google caches inside Russian ISP networks. An address in both
                                        # lists goes abroad
# =============================================

RU_ZONE="$AWG_DIR/ru.zone"
mkdir -p "$AWG_DIR"

# Locking: two simultaneous runs get in each other's way. Both race to replace the same ru set through
# ru_tmp, and the loser fails with "The set with the given name does not exist"; on top of that both
# write to a shared "$RU_ZONE.tmp", and the trap of the first one deletes the file of the second. The
# usual case is the awg-routing unit finishing its boot run while you start the script by hand
# (issue #212). Here the second instance WAITS instead of breaking.
exec 9>"$AWG_DIR/awg-routing.lock"
flock -w 300 9 || { echo "ERROR: another awg-routing.sh instance did not finish within 5 minutes - aborting" >&2; exit 1; }

trap 'rm -f "$RU_ZONE.tmp"' EXIT         # do not leave the temp list file behind on exit/interrupt

[ "$AWG1_ENDPOINT" != "CHANGE_ME" ] || { echo "ERROR: set AWG1_ENDPOINT (external IP of AWG1)" >&2; exit 1; }

# Derive the egress to AWG1 from the route to the endpoint itself (more robust than parsing the default
# route - works on on-link/point-to-point/multi-homed). On the first run this is the path via WAN.
EP_ROUTE="$(ip -4 route get "$AWG1_ENDPOINT" 2>/dev/null | head -1)"
WAN_IF="$(printf '%s' "$EP_ROUTE" | grep -oP '\bdev \K\S+' || true)"
WAN_GW="$(printf '%s' "$EP_ROUTE" | grep -oP '\bvia \K\S+' || true)"
{ [ -n "$WAN_IF" ] && [ "$WAN_IF" != "$AWG1_IF" ]; } \
    || { echo "ERROR: could not determine the WAN interface to AWG1 (or it points into the tunnel)" >&2; exit 1; }
# The address is matched against the field after "inet": usually "A/24", on point-to-point "A peer B/32".
if [ -n "$AWG1_SRC" ] && ! ip -4 -o addr show dev "$WAN_IF" \
        | awk -v a="$AWG1_SRC" '{for (i = 1; i < NF; i++) if ($i == "inet") { split($(i + 1), p, "/"); if (p[1] == a) f = 1 }} END {exit !f}'; then
    echo "ERROR: the address AWG1_SRC=$AWG1_SRC is not on the interface $WAN_IF (see ip -4 addr)" >&2; exit 1
fi

# IPv6 warning: this scheme is IPv4-only; with IPv6 enabled, that traffic bypasses the split.
if [ "$(cat /proc/sys/net/ipv6/conf/all/disable_ipv6 2>/dev/null || echo 1)" = "0" ] \
   && ip -6 route show default 2>/dev/null | grep -q .; then
    echo "WARN: IPv6 is enabled - IPv6 traffic will bypass the cascade. Disable IPv6 (installer: --disallow-ipv6)." >&2
fi

# 1) Refresh the RU list. Sources in order: ipdeny (current) -> the snapshot bundled in the repository
#    (if ipdeny is unreachable) -> whatever local list is already there. Replace the working file only on
#    a successful, non-empty download, so a failed fetch never wipes the previous list.
fetch_ru_zone() {                                # $1 = URL; downloads and VALIDATES the body, 0 on success
    # Timeouts are mandatory: the script runs from a unit at boot, and the unit has a time budget.
    # Without them a stalled download would eat all of it and systemd would kill the unit before
    # the rules are applied. --retry-max-time bounds the SUM of the attempts: otherwise three
    # retries of 30 s each add up to 93 s per URL.
    curl -fsS --retry 2 --retry-max-time 45 --connect-timeout 10 --max-time 30 \
        -o "$RU_ZONE.tmp" "$1" || return 1
    # 🔴 The CONTENT has to be checked, not just that the file is non-empty. curl -f only rejects
    # codes >= 400, so a provider stub page, a DPI interception page or a captcha served with 200
    # would pass as a valid list, overwrite the working file and break the split until someone
    # intervenes by hand.
    local valid total
    valid=$(grep -cE '^[0-9]{1,3}(\.[0-9]{1,3}){3}/[0-9]{1,2}$' "$RU_ZONE.tmp" || true)
    # Count NON-EMPTY lines rather than all of them: otherwise a missing trailing newline or a
    # blank line at the end would reject a perfectly good list, which the loader below tolerates.
    total=$(grep -c '[^[:space:]]' "$RU_ZONE.tmp" || true)
    if [ "$valid" -lt 1000 ] || [ "$valid" -ne "$total" ]; then
        echo "WARN: $1 did not return a list of RU networks ($valid valid lines out of $total) - not taking it" >&2
        return 1
    fi
}
if fetch_ru_zone "$RU_ZONE_URL"; then
    mv -f "$RU_ZONE.tmp" "$RU_ZONE"
elif fetch_ru_zone "$RU_ZONE_FALLBACK_URL"; then
    mv -f "$RU_ZONE.tmp" "$RU_ZONE"
    echo "WARN: ipdeny unreachable - using the RU snapshot bundled in the repository (may lag slightly behind the live list)" >&2
else
    echo "WARN: could not download the list from ipdeny or the repository - keeping the previous local one" >&2
fi
# Do not continue without a list: an empty ipset would send ALL traffic abroad (the split silently breaks).
[ -s "$RU_ZONE" ] || { echo "ERROR: the RU network list is empty and was not found anywhere - aborting to avoid breaking the split" >&2; exit 1; }

# 2) Load RU networks into ipset via a temp set (atomic swap, no empty window).
ipset create ru hash:net -exist
ipset create ru_tmp hash:net -exist
ipset flush ru_tmp
while read -r net; do
    [ -n "$net" ] && ipset add ru_tmp "$net" -exist
done < "$RU_ZONE"
# Add your own addresses to the same temp set BEFORE the swap, so they survive a run of the script.
# Appending them to the live ru set is pointless: the next run rebuilds it and wipes the additions.
# set -f disables globbing: without it an asterisk in the variable would expand to file names.
# A malformed entry does NOT abort the script: from the boot unit that would leave the server with
# no split at all, whereas this way only the exception itself is lost, and the warning says so.
extra_total=0; extra_bad=0
set -f
for net in $EXTRA_RU_NETS; do
    extra_total=$((extra_total + 1))
    ipset add ru_tmp "$net" -exist || {
        echo "WARN: EXTRA_RU_NETS: did not add '$net' - expected an address, a CIDR network or a host name" >&2
        extra_bad=$((extra_bad + 1))
    }
done
set +f
ipset swap ru_tmp ru
ipset destroy ru_tmp

# 2a) Your own addresses for the exit go into a separate set, also through a temp set. An exception
#     inside ru (nomatch) does not do: it fails when your network is wider than the network in the
#     list. The rule for this set sits above RETURN (step 5), so it beats ru at any prefix length.
#     The set is created even when empty: the rule always refers to it.
ipset create extra_foreign hash:net -exist
ipset create extra_foreign_tmp hash:net -exist
ipset flush extra_foreign_tmp
foreign_total=0; foreign_bad=0
set -f
for net in $EXTRA_FOREIGN_NETS; do
    foreign_total=$((foreign_total + 1))
    ipset add extra_foreign_tmp "$net" -exist || {
        echo "WARN: EXTRA_FOREIGN_NETS: did not add '$net' - expected an address, a CIDR network or a host name" >&2
        foreign_bad=$((foreign_bad + 1))
    }
done
set +f
ipset swap extra_foreign_tmp extra_foreign
ipset destroy extra_foreign_tmp

# 3) Table + rule: marked traffic leaves via awg1 (by table number, no rt_tables needed).
#    The unreachable route with a high metric is a fallback: restarting awg-quick@awg1 removes the route
#    through awg1, and without the fallback marked traffic would take the main table and leave directly
#    from this server's address.
ip route replace unreachable default metric 65535 table "$TABLE_ID"
ip route replace default dev "$AWG1_IF" table "$TABLE_ID"
ip rule del fwmark "$FWMARK" table "$TABLE_ID" 2>/dev/null || true
ip rule add fwmark "$FWMARK" table "$TABLE_ID" priority "$RULE_PRIO"

# 4) Keep the route to AWG1 itself outside the tunnel (otherwise packets to it loop into awg1). replace = idempotent.
if [ -n "$WAN_GW" ]; then
    # On a VPS whose gateway is outside the server's subnet (e.g. Hetzner, a /32 interface) a plain
    # replace fails with "Nexthop has invalid gateway" - then retry with onlink (gateway is on the link).
    ip route replace "$AWG1_ENDPOINT" via "$WAN_GW" dev "$WAN_IF" ${AWG1_SRC:+src "$AWG1_SRC"} 2>/dev/null \
        || ip route replace "$AWG1_ENDPOINT" via "$WAN_GW" dev "$WAN_IF" onlink ${AWG1_SRC:+src "$AWG1_SRC"}
else
    ip route replace "$AWG1_ENDPOINT" dev "$WAN_IF" ${AWG1_SRC:+src "$AWG1_SRC"}
fi

# 4a) The tunnel to AWG1 from an address of your own (only when AWG1_SRC is set). The installer's
#     general MASQUERADE would rewrite it to the main address, so the tunnel packets to AWG1 are kept
#     out of NAT. awg1 comes up before this script and remembers the main address: setting the
#     endpoint again makes it pick the address by the route above.
if [ -n "$AWG1_SRC" ]; then
    iptables -t nat -C POSTROUTING -s "$AWG1_SRC" -d "$AWG1_ENDPOINT" -j ACCEPT 2>/dev/null \
        || iptables -t nat -I POSTROUTING 1 -s "$AWG1_SRC" -d "$AWG1_ENDPOINT" -j ACCEPT
    awg show "$AWG1_IF" endpoints | while read -r pk ep; do
        [ "$ep" = "(none)" ] || awg set "$AWG1_IF" peer "$pk" endpoint "$ep"
    done
fi

# Forwarding (FORWARD) and NAT for direct RU traffic (-o WAN) are already set by the installer in awg0.conf,
# and UFW passes return traffic by RELATED,ESTABLISHED. So here we add only marking and NAT towards awg1.

# 5) Mark client-subnet traffic entering via awg0: RU networks go direct (RETURN), the rest is marked.
#    -s CLIENT_SUBNET - so other traffic is not touched if you later add another subnet/peer.
#    RETURN must precede the general MARK; -I ... 1 puts it at the top, -C makes the step idempotent.
iptables -t mangle -C PREROUTING -i awg0 -s "$CLIENT_SUBNET" -m set --match-set ru dst -j RETURN 2>/dev/null \
    || iptables -t mangle -I PREROUTING 1 -i awg0 -s "$CLIENT_SUBNET" -m set --match-set ru dst -j RETURN
#    Your own addresses for the exit are marked even higher than RETURN: the mark is set before RETURN
#    lets the packet out of the chain, so such an address leaves via awg1 even when it is in the ru set.
iptables -t mangle -C PREROUTING -i awg0 -s "$CLIENT_SUBNET" -m set --match-set extra_foreign dst -j MARK --set-mark "$FWMARK" 2>/dev/null \
    || iptables -t mangle -I PREROUTING 1 -i awg0 -s "$CLIENT_SUBNET" -m set --match-set extra_foreign dst -j MARK --set-mark "$FWMARK"
iptables -t mangle -C PREROUTING -i awg0 -s "$CLIENT_SUBNET" -j MARK --set-mark "$FWMARK" 2>/dev/null \
    || iptables -t mangle -A PREROUTING -i awg0 -s "$CLIENT_SUBNET" -j MARK --set-mark "$FWMARK"

# 5b) Block QUIC (UDP 443) with REJECT icmp-port-unreachable for immediate browser fallback to TCP TLS.
#     This rule must precede the general ACCEPT (-i awg0 -j ACCEPT) that awg0.conf PostUp inserts at the top of FORWARD.
#     On awg0 restart, PostUp inserts ACCEPT at position 1, pushing REJECT down. A plain -C would still find REJECT
#     deeper in the chain and wouldn't restore its priority on rerun. Thus, delete old rule first, then insert at position 1.
iptables -D FORWARD -i awg0 -p udp --dport 443 -j REJECT --reject-with icmp-port-unreachable 2>/dev/null || true
iptables -I FORWARD 1 -i awg0 -p udp --dport 443 -j REJECT --reject-with icmp-port-unreachable

# 6) NAT for client traffic leaving via awg1 (direct RU NAT -o WAN is already provided by the installer).
iptables -t nat -C POSTROUTING -s "$CLIENT_SUBNET" -o "$AWG1_IF" -j MASQUERADE 2>/dev/null \
    || iptables -t nat -A POSTROUTING -s "$CLIENT_SUBNET" -o "$AWG1_IF" -j MASQUERADE

# 6b) Redirect client DNS queries to AWG0 local resolver (if LOCAL_DNS is set).
if [ -n "$LOCAL_DNS" ]; then
    iptables -t nat -C PREROUTING -i awg0 -s "$CLIENT_SUBNET" -p udp --dport 53 -j DNAT --to-destination "$LOCAL_DNS:53" 2>/dev/null \
        || iptables -t nat -A PREROUTING -i awg0 -s "$CLIENT_SUBNET" -p udp --dport 53 -j DNAT --to-destination "$LOCAL_DNS:53"
    iptables -t nat -C PREROUTING -i awg0 -s "$CLIENT_SUBNET" -p tcp --dport 53 -j DNAT --to-destination "$LOCAL_DNS:53" 2>/dev/null \
        || iptables -t nat -A PREROUTING -i awg0 -s "$CLIENT_SUBNET" -p tcp --dport 53 -j DNAT --to-destination "$LOCAL_DNS:53"
fi

# The final line must not lie: if some of your own addresses did not make it, they will leave
# through the far leg, and a silent "OK" would send the investigation the wrong way.
if [ "$extra_bad" -gt 0 ]; then
    echo "OK WITH A CAVEAT: cascade applied, but $extra_bad of $extra_total EXTRA_RU_NETS entries were not added - those addresses will go through the foreign leg" >&2
fi
if [ "$foreign_bad" -gt 0 ]; then
    echo "OK WITH A CAVEAT: cascade applied, but $foreign_bad of $foreign_total EXTRA_FOREIGN_NETS entries were not added - those addresses will follow the general list" >&2
fi
if [ $((extra_bad + foreign_bad)) -eq 0 ]; then
    echo "OK: cascade routing applied (WAN=$WAN_IF, gw=${WAN_GW:-on-link}, exit=$AWG1_IF, table=$TABLE_ID)"
fi
```

Set your `CLIENT_SUBNET` and `AWG1_ENDPOINT` at the top, make the file executable, and run it. `CLIENT_SUBNET` is the network (ending in zero), not the server address: if `awg0.conf` has `Address = 172.16.17.1/24`, then `CLIENT_SUBNET="172.16.17.0/24"`. `AWG1_ENDPOINT` is the AWG1 public IP (from `Endpoint` in `awg1.conf`, without the port).

`LOCAL_DNS` is the local DNS address on AWG0 (e.g. `172.16.17.1`). Empty (disabled) by default. When set, the script redirects client DNS queries to the gateway so they resolve locally and remain available even if the foreign exit fails (see [Speed optimization and latency tuning](#optimization)).

`EXTRA_RU_NETS` is optional. It exists for individual addresses you want routed through the Russian leg against what the list says. The typical case is a site in the `.ru` zone sitting behind a foreign CDN: by destination address it looks foreign, so it leaves through the far leg. Keep such addresses here, because adding them to the live `ru` set by hand achieves nothing - the next run of the script rebuilds the set and wipes them.

`EXTRA_FOREIGN_NETS` is the opposite case: addresses that should leave through the foreign exit even though they are in the Russian list. The typical example is YouTube. Part of the video is served by Google caches that sit right inside Russian ISP networks: by address that is Russia, so without this variable they go direct from AWG0. If an address is in both lists, `EXTRA_FOREIGN_NETS` wins. It works with IPv4 only, like the whole cascade. How to find the cache addresses is described [after the script steps](#foreign-nets).

In both variables you can give a host name instead of an address, for example `2ip.io`: `ipset` resolves it by itself. Keep three limits in mind. The name is resolved once, when the script runs: at boot and at the scheduled list update, if you set one up. If the site changes its address, the set keeps the old one until the next run. Only the first address from the DNS answer goes into the set, and sites behind a CDN usually have several, so the rest follow the general rule. And the name is resolved by the server's own DNS, while the client may have got a different address. For a site with one stable address this works; for domains behind a CDN it is safer to list their networks. Masks like `*.com` do not work: the cascade splits traffic by address, not by domain. A name that does not resolve is skipped with a `WARN: EXTRA_RU_NETS: did not add ...` warning (or `EXTRA_FOREIGN_NETS`), and the run ends with an `OK WITH A CAVEAT` line.

```bash
chmod +x /root/awg/awg-routing.sh
bash /root/awg/awg-routing.sh
```

What the script does, step by step:

0. Takes a lock on `/root/awg/awg-routing.lock`. If the script is already running (for example the `awg-routing` unit is finishing its boot run), the second instance waits up to 5 minutes and runs afterwards instead of breaking halfway through.
1. Downloads the list of Russian networks into a temp file and swaps the working file only on a successful download. Sources are tried in order: ipdeny (the current list), then the snapshot bundled in this repository (`cascade/ru.zone`) if ipdeny is unreachable, then whatever local list is already there. A failed download will not wipe the already-loaded list.
2. Loads the networks into `ipset` through a temp set, adds your `EXTRA_RU_NETS` to the same set, and atomically swaps the working one (`ipset swap`) - with no window where the set is empty. Your `EXTRA_FOREIGN_NETS` are loaded the same way into a separate set, `extra_foreign`.
3. Creates a routing table for marked traffic and an `ip rule` by mark. The table is addressed by number, so no `rt_tables` file is needed. The same table gets a fallback `unreachable` route: while `awg1` restarts, marked traffic is dropped instead of going out directly.
4. Lays a route to AWG1 itself outside the tunnel, otherwise packets to it would loop. With `AWG1_SRC` set, it moves the tunnel to AWG1 onto that address (see [Own addresses for entry, exit and tunnel](#own-addresses)).
5. Marks traffic: to your `EXTRA_FOREIGN_NETS` - marked first, to Russian networks - direct (`RETURN`), the rest - marked to leave via `awg1`. In the `FORWARD` chain (step 5b) blocks outgoing QUIC (UDP 443) with `icmp-port-unreachable` to prevent browser cold-start timeouts.
6. Adds NAT for traffic leaving via `awg1`. If `LOCAL_DNS` is set (step 6b), redirects client DNS queries to the local resolver on AWG0.

<a id="foreign-nets"></a>
**How to find addresses for `EXTRA_FOREIGN_NETS`.** The list works by address, not by domain, and every ISP has its own cache addresses, so you have to find yours. Close YouTube on the client, turn on byte accounting in conntrack on AWG0 (it only sees new connections), then start a YouTube video on the client and let it play for a minute. Replace `172.16.17.2` with the client's address from its config (`Address`):

```bash
apt install -y conntrack
sysctl -w net.netfilter.nf_conntrack_acct=1     # byte accounting, lasts until reboot
# start the video on the client here and wait a minute
conntrack -L -s 172.16.17.2 2>/dev/null \
  | awk '{d = ""; b = 0; n = 0
          for (i = 1; i <= NF; i++) {
              if ($i ~ /^dst=/ && d == "") d = substr($i, 5)
              if ($i ~ /^bytes=/ && ++n == 2) b = substr($i, 7)
          }
          if (d != "") s[d] += b}
       END {for (d in s) print s[d], d}' | sort -rn \
  | while read -r b ip; do
        ipset test ru "$ip" 2>/dev/null && ! ipset test extra_foreign "$ip" 2>/dev/null && echo "$b $ip"
    done | head -20
```

The command prints the addresses that go direct right now (they are in the `ru` set and not in `extra_foreign`), with the bytes the client received, largest first. A video brings megabytes, so the YouTube cache ends up in the top lines. But these are only candidates: the output also has connections of other apps, including background and already closed ones, a banking app for example. Such an address should not go abroad, so take only the lines with a large volume that showed up together with the video. Put those addresses into `EXTRA_FOREIGN_NETS`, space separated, and run the script again: `systemctl restart awg-routing` or, without the unit from [step 5](#step5), `bash /root/awg/awg-routing.sh`. If over time the addresses change within one network, you can put in the whole network, for example `198.51.100.0/24`. You can turn byte accounting off afterwards: `sysctl -w net.netfilter.nf_conntrack_acct=0`.

Connections to these addresses that are already open will hang after the script runs again: they stay bound to the direct exit. Restart the video or drop them, one command per address: `conntrack -D -d 198.51.100.7`. The same happens when you take an address off the list.

<a id="step5"></a>
## Step 5. Autostart after reboot

The installer starts and enables the `awg0` server itself. The `awg1` tunnel (`awg-quick@awg1`) and the routing script are yours, and they are enabled here. What is left is to run the routing script after both tunnels. A single oneshot unit tied to both tunnels does this - it starts strictly after them, so no separate ordering between `awg0` and `awg1` is needed.

Create `/etc/systemd/system/awg-routing.service`:

```ini
[Unit]
Description=Cascade split-routing for AWG0
After=awg-quick@awg0.service awg-quick@awg1.service network-online.target
Requires=awg-quick@awg0.service awg-quick@awg1.service
PartOf=awg-quick@awg0.service
Wants=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/root/awg/awg-routing.sh
# TimeoutStartSec is deliberately NOT set here. For Type=oneshot the start timeout is disabled
# by default (verified: systemctl show -p TimeoutStartUSec on such a unit returns infinity, while
# a Type=simple unit shows the manager default of 90 seconds). So a lock wait of up to 5 minutes
# and a slow list load on a weak box do not kill the unit, whereas any finite value would
# introduce a kill mid-run and leave the split half applied.

[Install]
WantedBy=multi-user.target
```

The `PartOf=awg-quick@awg0.service` line links lifecycles: if `awg0` restarts, systemd automatically restarts `awg-routing` right after it, restoring rule order in the `FORWARD` chain (the QUIC REJECT rule is placed back above the general ACCEPT).

Enable autostart and start the unit right away (`awg-quick@awg0` is already enabled by the installer):

```bash
systemctl daemon-reload
systemctl enable --now awg-quick@awg1 awg-routing
```

Keep `--now`: it starts the unit right away. The script runs once more, which is safe, and from then on the unit restarts together with `awg1`. Without `--now` the unit stays inactive until the first reboot. If you restart `awg-quick@awg1` in that time, the script does not run, table 100 keeps only the `unreachable` route, and nothing opens for the clients, Russian sites included: the default DNS in their configs (1.1.1.1) is abroad. I ran into exactly this on a test server. If you already enabled the unit without `--now`, run `systemctl start awg-routing` once; after that `systemctl is-active awg-routing` should answer `active`.

`Requires` here is hard: if `awg1` fails to come up at boot, the routing script will not run (clients still connect to `awg0`, but without the split exit - all traffic goes direct). If `awg1` fails to come up after a restart of a cascade that was already running, the rules from the previous run stay, and foreign sites do not open for the clients until the tunnel works. After a reboot the tunnels and routing come up on their own, nothing needs to be touched by hand.

<a id="verify"></a>
## Verification

On AWG0, confirm the rule, table, and list are in place:

```bash
ip rule show | grep fwmark
# 10000:  from all fwmark 0x1 lookup 100

ip route show table 100
# default dev awg1 scope link
# unreachable default metric 65535

ipset list ru | grep "Number of entries"
# Number of entries: 8600+   (number of Russian networks)

# the Russian address really is in the set
ipset test ru 77.88.55.242
# Warning: 77.88.55.242 is in set ru.

# your own EXTRA_RU_NETS addresses are checked the same way, one by one
ipset test ru 203.0.113.7

# EXTRA_FOREIGN_NETS addresses live in their own set
ipset test extra_foreign 198.51.100.7
```

If instead of the entry count you see `ipset v7.17: The set with the given name does not exist`, the `ru` set is not in the kernel, and without it the split does not work. The command only tells you the set is missing right now, not why: it may have failed to appear because a run of the script was cut short, or it may never have been created because the `awg-routing` unit did not start after a reboot. A cut-short run costs more than it looks: the `ipset` block runs before the routing part, so in that run neither the table nor the marking nor the NAT were applied. `ip rule` and `ip route show table 100` can still look correct, because they persist in the kernel from an earlier successful run and say nothing about the current state. Check the unit (`systemctl status awg-routing`), run the script again, and read its output to the end. A successful run ends with `OK: cascade routing applied`. If some of your `EXTRA_RU_NETS` or `EXTRA_FOREIGN_NETS` addresses were not accepted, the output ends with an `OK WITH A CAVEAT` line and the count of rejected entries, one line per list. The cascade is applied, but rejected `EXTRA_RU_NETS` addresses will go through the foreign leg, and rejected `EXTRA_FOREIGN_NETS` addresses will follow the general list.

Check that traffic splits correctly:

```bash
# to a Russian address (Yandex) - direct via the external interface (the "via GATEWAY" part depends on the host)
ip route get 77.88.55.242
# 77.88.55.242 via GATEWAY dev eth0 ...

# to a foreign address with the mark - via the awg1 tunnel
ip route get 1.1.1.1 mark 0x1
# 1.1.1.1 dev awg1 table 100 ...
```

The clearest check uses the counters. Zero them, then from a client connected to AWG0 generate both kinds of traffic and compare:

```bash
# on AWG0: zero the counters
iptables -t mangle -Z PREROUTING

# on the client: a foreign site (via the AWG1 exit) and a Russian one (direct)
curl https://ifconfig.me          # shows AWG1_PUBLIC_IP (the exit server)
ping -c3 77.88.55.242             # a Russian address (Yandex)

# on AWG0: the counters show the split itself
iptables -t mangle -L PREROUTING -n -v
# MARK   ... match-set extra_foreign dst MARK set 0x1   <- your EXTRA_FOREIGN_NETS (via awg1)
#                                  if such an address is also in ru, RETURN below goes up too, but the mark is already set
# RETURN ... match-set ru dst    <- packets to RU went up (direct)
# MARK   ... MARK set 0x1        <- the rest went up (via awg1)
```

<a id="optimization"></a>
## Speed optimization and latency tuning

A cascading setup is particularly sensitive to latency because client requests are split between two distinct egress paths. Below are verified optimizations that eliminate cold-start browser freezes, video buffering, and client dependency on the foreign leg for Russian services.

### 1. Local DNS and disabling IPv6 AAAA queries

By default, client configurations specify `DNS = 1.1.1.1`. This means **all** DNS queries are sent across the foreign `awg1` tunnel:
- If the foreign exit briefly blinks, flaps, or fails, clients completely lose DNS resolution - even Russian banking, government, and educational websites fail to open.
- Modern web browsers query DNS for both IPv4 (`A`) and IPv6 (`AAAA`) records in parallel. Since the cascade is IPv4-only, client attempts to connect via IPv6 trigger the Happy Eyeballs fallback algorithm (RFC 8305), causing an initial 2-5 second stall on every new domain ("cold start").

The solution is to run a local caching resolver on AWG0 using system `systemd-resolved` (standard on Ubuntu/Debian) and immediately reject AAAA queries.

Create `/etc/systemd/resolved.conf.d/awg.conf`:

```ini
[Resolve]
DNS=77.88.8.8 1.1.1.1
FallbackDNS=8.8.8.8 77.88.8.1
DNSStubListener=yes
DNSStubListenerExtra=172.16.17.1
RefuseRecordTypes=AAAA
```

Restart the resolver:

```bash
systemctl restart systemd-resolved
```

If UFW is active on AWG0, permit DNS traffic from the client subnet (default `172.16.17.0/24`):

```bash
ufw allow in on awg0 from 172.16.17.0/24 to 172.16.17.1 port 53 proto udp
ufw allow in on awg0 from 172.16.17.0/24 to 172.16.17.1 port 53 proto tcp
```

Set `LOCAL_DNS="172.16.17.1"` at the top of `/root/awg/awg-routing.sh` and apply: `systemctl restart awg-routing`. All client DNS requests are transparently redirected to the gateway: Russian domains resolve with minimum latency via Yandex.DNS (77.88.8.8), results are cached locally, AAAA lookups return immediate denial without timeouts, and any foreign tunnel outage will no longer break domestic internet access.

### 2. Immediate fallback from throttled QUIC (HTTP/3) to TCP TLS

In Russian ISP networks, QUIC (UDP 443) traffic is frequently throttled or silently dropped by censorship middleboxes. When a browser attempts to connect over HTTP/3, it waits several seconds for UDP handshake timeouts before falling back to TCP TLS.

The `awg-routing.sh` script includes:

```bash
iptables -D FORWARD -i awg0 -p udp --dport 443 -j REJECT --reject-with icmp-port-unreachable 2>/dev/null || true
iptables -I FORWARD 1 -i awg0 -p udp --dport 443 -j REJECT --reject-with icmp-port-unreachable
```

When UDP 443 traffic enters `awg0`, the kernel immediately replies with an ICMP "Port Unreachable" packet. The browser skips the timeout and establishes a standard TCP TLS connection within milliseconds.

This rule must reside at position 1 in the `FORWARD` chain (above the general `iptables -I FORWARD -i awg0 -j ACCEPT` rule inserted by `PostUp` in `awg0.conf` on interface startup). The `-D ... || true` preceding `-I ... 1` ensures that rerunning the script restores rule priority rather than leaving it shadowed under `ACCEPT`. In addition, `PartOf=awg-quick@awg0.service` in `awg-routing.service` ensures automatic re-execution whenever `awg0` restarts.

### 3. Video streaming and hybrid CDNs (Kinescope, etc.)

Many educational platforms, webinars, and LMS systems (such as `lab.karpov.courses`) use hybrid CDNs like Kinescope. The main website and authorization endpoints reside on Russian IPs, while the video chunks (HLS/DASH, DRM) are served from European edge nodes.

Because cascade split routing routes purely by destination IP:
1. API and web requests go directly via the Russian entrance.
2. Video segment downloads get routed through the foreign exit `awg1`.

This route divergence causes erratic buffer stalls, session desynchronization, and bitrate drops.

To ensure smooth playback, add the video CDN IP ranges to `EXTRA_RU_NETS` in `/root/awg/awg-routing.sh`:

```bash
# Kinescope CDN subnets
EXTRA_RU_NETS="46.102.104.0/24 193.238.45.0/24 193.238.46.0/23 193.238.47.0/24 193.162.139.0/24"
```

Then reload the routing script:

```bash
systemctl restart awg-routing
```

### 4. Linux kernel TCP stack tuning for cascaded tunnels

On the entry server AWG0, transit traffic is processed through double encapsulation. Create `/etc/sysctl.d/99-vpn-optimization.conf` with:

```ini
# BBR congestion control and Fair Queueing
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr

# Prevent TCP congestion window collapse after idle periods (crucial for video chunks and web browsing)
net.ipv4.tcp_slow_start_after_idle = 0

# Protect against Path MTU blackholes during encapsulation (PLPMTUD)
net.ipv4.tcp_mtu_probing = 1

# TCP Fast Open
net.ipv4.tcp_fastopen = 3

# Expanded socket buffers for high-speed transit
net.core.rmem_max = 16777216
net.core.wmem_max = 16777216
net.ipv4.tcp_rmem = 4096 87380 16777216
net.ipv4.tcp_wmem = 4096 65536 16777216
```

Apply the parameters:

```bash
sysctl --system
```

### 5. Preventing route flapping during exit failover

If you implement redundant foreign exits with an automated healthcheck script:
- Always enforce hysteresis: switch to the backup exit only after 3-5 consecutive probe failures, and switch back to primary only after 3-5 consecutive stable successes.
- Rapid flapping clears conntrack tables and resets active TCP connections, breaking live video streams and voice calls.

<a id="update"></a>
## Updating the list of Russian networks

The list of Russian networks changes over time. The script re-reads it on every run, so it is enough to restart it periodically. For example, weekly via cron:

```bash
echo '0 5 * * 1 root systemctl restart awg-routing' > /etc/cron.d/awg-routing-refresh
```

A scheduled run overlapping a manual one is no longer a concern: the script takes a lock, and whoever arrives second waits for its turn.

### Alternative: a systemd timer

> Suggested by [@MrSokol](https://github.com/MrSokol) in [discussion #120](https://github.com/bivlked/amneziawg-installer/discussions/120).

If you would rather not keep cron on the server, a systemd timer does the same job. It is neither better nor worse than the cron line, the schedule just lives next to the unit.

🔴 **One mandatory change, without which the refresh will never happen.** In `awg-routing.service`, change `RemainAfterExit=yes` to `RemainAfterExit=no`. A timer starts its unit with `start`, and systemd treats `start` on an already active unit as done and runs nothing. With `RemainAfterExit=yes` the unit stays `active (exited)` for good after its very first run, so the timer fires into the void, and does it invisibly: `systemctl list-timers` shows a fresh `LAST`, while the journal holds not a single line from the moment it fired (checked on systemd 255).

Create `/etc/systemd/system/awg-routing.timer`:

```ini
[Unit]
Description=Periodic refresh of the Russian network list

[Timer]
OnCalendar=*-*-* 01:00:00
RandomizedDelaySec=15m
Persistent=false
Unit=awg-routing.service

[Install]
WantedBy=timers.target
```

Apply and enable:

```bash
systemctl daemon-reload
systemctl restart awg-routing
systemctl enable --now awg-routing.timer
systemctl list-timers awg-routing.timer
```

The `systemctl restart awg-routing` in the middle is not decoration. If the cascade was already running, the unit is `active (exited)` right now, and `daemon-reload` does not change that: it re-reads the file but leaves the state of an already started unit alone. So without an explicit restart the timer keeps firing into the void until the next reboot, exactly as described above. The restart also refreshes the list straight away, so you see the thing work instead of waiting for the small hours.

`Persistent=false` is deliberate, there is no missed run to catch up. The `awg-routing` unit is enabled at boot (`WantedBy=multi-user.target`, you enabled it together with `awg-quick@awg1`), so the list refreshes on every boot before any timer gets involved. With `Persistent` on you would get an extra unscheduled run right after boot on top of that, meaning one more hit on the list source. Thanks to [@MrSokol](https://github.com/MrSokol) for the correction.

If you enabled only the timer and never added the service to autostart, add it first: without the boot run a missed firing really is lost, and that is the case where `Persistent` would matter. Note as well that `Requires=` on both tunnels is hard: if `awg1` fails to come up at boot, there is no boot run either, and neither the timer nor `Persistent` helps there.

`RandomizedDelaySec` spreads the requests out in time, so that everyone who followed this guide does not hit the list source in the same second.

One thing to expect: with `RemainAfterExit=no`, `systemctl status awg-routing` shows `inactive (dead)` between runs. That is normal, a oneshot unit that has finished does not stay active, and the routes are in place. Look at the last-run line in the same output, or at `systemctl list-timers`. The other side of it: an inactive unit is not restarted together with the tunnel. After `systemctl restart awg-quick@awg1` the route through `awg1` does not come back until the timer fires, and all that time foreign sites do not open for the clients, or with a script that has no `unreachable` line (item 3 of [If the exit gets blocked](#replace-exit)) foreign traffic goes out directly from the AWG0 address (checked on systemd 255). So after every restart of the tunnel run `systemctl start awg-routing`.

<a id="three-hop"></a>
## Three servers: entry, middle and exit

In the two-server setup, a site or app that reports visitor addresses "to the right people" sees the address of the AWG1 exit, and that address can end up on a blocklist. Put one more foreign server between the entry and the exit, and the entry only ever talks to the middle, while the outside world sees only the exit. If the exit lands on a list, replace it and the tunnel config on the middle; the entry and the clients are not affected.

It is easier to name the servers by their place in the chain: `awg-in` (the entry, AWG0 from the steps above), `awg-mid` (the middle) and `awg-out` (the exit, AWG1). Set the name on each server with its own command, for example `hostnamectl set-hostname awg-mid`; after you log in again it shows right in the shell prompt.

```mermaid
flowchart LR
    C["Client (AmneziaWG)"] --> IN["awg-in - RU, entry"]
    IN -->|"to Russian networks - direct"| RU["Russian sites\nsee awg-in IP"]
    IN -->|"everything else - awg1 tunnel"| MID["awg-mid - middle"]
    MID -->|"everything - awg1 tunnel"| OUT["awg-out - exit"]
    OUT --> WORLD["Foreign sites\nsee awg-out IP"]
```

The middle does not split anything: whatever arrives from awg-in, it sends into the tunnel to awg-out. The split between Russian and foreign traffic stays on awg-in, as before. All three servers use different subnets. It is easiest to build from the exit back to the entry:

1. **awg-out.** Install it as AWG1 in [step 1](#step1) and issue a client for the middle on it:

   ```bash
   bash /root/awg/manage_amneziawg.sh add mid_host
   ```

2. **awg-mid.** Install it the same way as in step 1, with its own subnet, for example `--subnet=172.16.62.1/24`. Put `mid_host.conf` from awg-out on it as `/etc/amnezia/amneziawg/awg1.conf`, exactly as in [step 3](#step3): with `Table = off` and without the `DNS` line. Add two more lines to the `[Interface]` section:

   ```ini
   PostUp = ip rule del iif awg0 lookup 100 priority 10000 2>/dev/null || true; ip rule add iif awg0 lookup 100 priority 10000; ip route replace default dev awg1 table 100; iptables -t nat -C POSTROUTING -o awg1 -j MASQUERADE 2>/dev/null || iptables -t nat -A POSTROUTING -o awg1 -j MASQUERADE
   PostDown = ip rule del iif awg0 lookup 100 priority 10000 || true; ip route flush table 100 || true; iptables -t nat -D POSTROUTING -o awg1 -j MASQUERADE || true
   ```

   The commands are safe to repeat: if the previous `PostDown` did not run and the rule is still there, `PostUp` does not fail on it but sets the rule again. With a failed `PostUp` the `awg1` tunnel would not come up at all.

   Then bring the tunnel up:

   ```bash
   chmod 600 /etc/amnezia/amneziawg/awg1.conf
   systemctl enable --now awg-quick@awg1
   awg show awg1
   ```

   The `awg show awg1` output should show a `latest handshake` line.

3. **awg-in.** On awg-mid issue a client for the entry (`bash /root/awg/manage_amneziawg.sh add ru_host`), and set up awg-in by steps 1-5 with no changes. There is one difference: `awg1.conf` and `AWG1_ENDPOINT` in the routing script now come from awg-mid, not from awg-out.

The `iif awg0` rule sends into `awg1` only the traffic that reached awg-mid from its clients, that is from awg-in. awg-mid's own traffic, including the packets of the tunnel to awg-out itself, follows the main table, so there is no loop.

Check on awg-mid:

```bash
ip rule | grep 'iif awg0'
# 10000:  from all iif awg0 lookup 100
ip route show table 100
# default dev awg1 scope link
```

From a client, `curl -s ifconfig.me` should return the address of awg-out. If the chain does not come up, post the output of `ip rule`, `ip route show table 100` and `awg show awg1` from awg-mid in [#120](https://github.com/bivlked/amneziawg-installer/discussions/120).

**An important caveat.** The rule for the middle is set by the `PostUp` of the `awg1` tunnel. While `awg-quick@awg1` runs, traffic from the entry goes only toward the exit: if awg-out is unreachable, the packets go into the tunnel and are lost. But if `awg-quick@awg1` itself is stopped or failed to come up after a reboot, the rule is not there, and traffic from the entry goes out to the internet from the address of awg-mid, the very address this setup hides. The same happens in the first seconds after boot, before `awg1` is up. After a reboot and after any work on the middle, check `systemctl is-active awg-quick@awg1` (it should say `active`) and `ip rule | grep 'iif awg0'`.

Two more downsides. Each server connects to the next one as a client, so its module and tools have to understand the generation of the next one (see [What you need](#prereq)), and the simplest is one generation (2.0 or 3.1) on all three. And the latency gains the leg between the two foreign servers, so pick them close to each other.

Take the middle apart last: while awg-in still sends traffic to it, stopping `awg1` on awg-mid lets that traffic out through awg-mid's address right away.

- **Back to two servers.** On awg-out issue a client for the entry (`bash /root/awg/manage_amneziawg.sh add ru_host`). On awg-in replace `/etc/amnezia/amneziawg/awg1.conf` with it, as in [step 3](#step3), set the awg-out address as `AWG1_ENDPOINT` in `/root/awg/awg-routing.sh`, and run `systemctl restart awg-quick@awg1`, `ip route del AWG_MID_EXTERNAL_IP` and `bash /root/awg/awg-routing.sh`. Make sure `awg show awg1` on awg-in shows a `latest handshake`, and only then take the middle apart.
- **Remove the whole cascade.** Take the entry apart first, as in [Removing the cascade](#uninstall), then the middle. The last step of that section (`remove ru_host` on the entry's exit server) runs on awg-mid in the three-server setup, so skip that command below in this case.

The middle itself comes apart like this: on awg-mid `systemctl disable --now awg-quick@awg1`, `rm /etc/amnezia/amneziawg/awg1.conf` (`PostDown` removes the rule and the NAT by itself) and `bash /root/awg/manage_amneziawg.sh remove ru_host`, and on awg-out `bash /root/awg/manage_amneziawg.sh remove mid_host`.

The three-server setup was checked by [@stromnov](https://github.com/stromnov) in [#120](https://github.com/bivlked/amneziawg-installer/discussions/120): three VPS on Ubuntu 24.04 and 26.04 with the 3.1 profile, and the chain came up on the first try. I have not built it on my own servers: it is the two-server recipe plus one routing rule on the middle. Compared with the version that was checked, I only made the `PostUp` and `PostDown` commands safe to repeat.

<a id="own-addresses"></a>
## Own addresses for entry, exit and tunnel

If AWG0 has several public IPv4 addresses, each role can get an address of its own. The setup from [#384](https://github.com/bivlked/amneziawg-installer/issues/384): clients connect to the first address, Russian sites see the second, and the tunnel to AWG1 runs from the third. If one of them gets blocked, only that one changes and the rest stays as it is.

- **Entry**, the address clients connect to: `--endpoint=<IPv4>` when installing AWG0.
- **Direct exit** for Russian traffic: `--exit-ip=<IPv4>` at install time or `bash /root/awg/manage_amneziawg.sh exit-ip <IPv4>` on a running server (since v6.3.0). Details are in [ADVANCED.en.md](ADVANCED.en.md#exit-ip-adv).
- **Tunnel to AWG1**: `AWG1_SRC` at the top of `/root/awg/awg-routing.sh`, then `bash /root/awg/awg-routing.sh`. Empty means the tunnel runs from the main address, as before.

All the addresses have to be on the external interface of AWG0 (`ip -4 addr`); if the `AWG1_SRC` address is not there, the script stops with an error. A source in the route is not enough for the tunnel, so the script does two more things. The installer's general `MASQUERADE` would rewrite the address of the tunnel packets to the main one, and the script keeps them out of NAT with a rule of its own. And `awg1` comes up before the script and remembers the main address, so the script sets the AWG1 endpoint in it again, and the tunnel picks the address to send from anew.

Check on AWG1: `awg show awg0 endpoints` should show the `AWG1_SRC` address for the `ru_host` client.

To change the tunnel address or move it back to the main one: first remove the rule of the old address, `iptables -t nat -D POSTROUTING -s <old AWG1_SRC> -d <AWG1_ENDPOINT> -j ACCEPT`, or it stays in the table. Then set the new `AWG1_SRC` (or clear it) and run `systemctl restart awg-quick@awg1` and `bash /root/awg/awg-routing.sh`.

Checked on a stand: Ubuntu 24.04, the 3.1 profile, the entry on the main address, the direct exit (`--exit-ip`) and the tunnel on the second one, including after two reboots of AWG0. Without the NAT rule or without setting the endpoint again the tunnel did not stay on the second address: in the first case `MASQUERADE` rewrote it, in the second it stayed on the main address after a reboot.

<a id="replace-exit"></a>
## If the exit gets blocked

The address of the foreign exit server can get blocked from Russia. Then `awg show awg1` on AWG0 stops showing a fresh `latest handshake`. To tell an address block from a block of the protocol itself, try `ping` and `ssh` to AWG1 from AWG0: if they fail too, the address is blocked, and the recipe below is for exactly that case. While the exit is down, the clients' foreign traffic is lost in the tunnel and does not go around it. But the clients' DNS (`1.1.1.1` in their configs) goes through the exit too, so Russian sites stop opening for them as well.

The fix is a new exit server. The clients are not affected: they connect to AWG0, and their configs stay the same.

1. Set up the new server as AWG1 with [step 1](#step1), using the same `--subnet` as the old exit (it has to differ from the AWG0 subnet), and issue a client for the entry on it, as in [step 2](#step2): `bash /root/awg/manage_amneziawg.sh add ru_host`.
2. On AWG0, replace `/etc/amnezia/amneziawg/awg1.conf` with the new `ru_host.conf`, as in [step 3](#step3): with `Table = off`, without the `DNS` line, then `chmod 600 /etc/amnezia/amneziawg/awg1.conf`.
3. In `/root/awg/awg-routing.sh`, set `AWG1_ENDPOINT` to the address of the new server. If `AWG1_SRC` is set, first remove the rule of the old address: `iptables -t nat -D POSTROUTING -s <AWG1_SRC> -d <old AWG1_ENDPOINT> -j ACCEPT`. Check the `# 3)` block too: a script set up earlier may have no `ip route replace unreachable default metric 65535 table "$TABLE_ID"` line. Without it, during the restart in item 4 the clients' foreign traffic goes out directly from the AWG0 address, so add it before `ip route replace default dev ...` and run it once by hand before item 4: `ip route replace unreachable default metric 65535 table 100` (your own number if you changed `TABLE_ID`).
4. Restart the tunnel and remove the route to the old exit:

   ```bash
   systemctl restart awg-quick@awg1
   ip route del OLD_AWG1_IP
   ```

The `awg-routing` unit from [step 5](#step5) is bound to `awg1` and, while it is active, restarts together with it, so the routing script runs by itself, already with the new `AWG1_ENDPOINT`. If the unit is not enabled, run `bash /root/awg/awg-routing.sh` by hand. If it is enabled but `systemctl is-active awg-routing` answers `inactive` (it was enabled without `--now` and the server has not rebooted since), run `systemctl start awg-routing`. If you moved the unit to the [timer](#update) with `RemainAfterExit=no`, it does not restart together with the tunnel: run `systemctl start awg-routing`.

Check: `awg show awg1` shows a `latest handshake`, `systemctl is-active awg-routing` answers `active`, and `curl -s ifconfig.me` on a client returns the address of the new exit.

While the script applies the rules again (10-15 seconds in my tests), foreign sites do not open for the clients: the traffic is dropped and does not go out directly. If that matters, change the exit when the clients are idle.

If the hoster just gave the exit a new address and the server itself is fine, you do not need a new server: change the address in the `Endpoint` line of `awg1.conf` and do items 3 and 4.

With [three servers](#three-hop), only the address of the middle is visible from Russia. If that one is blocked, build a new middle with item 2 of that section (issue a new `mid_host` client for it on awg-out) and do items 2-4 on awg-in with its `ru_host.conf`. If the address of the exit awg-out lands on a list, set up a new exit, issue `mid_host` on it and use it to replace `awg1.conf` on awg-mid, keeping `Table = off` and the `PostUp` and `PostDown` lines in it. Then run `chmod 600 /etc/amnezia/amneziawg/awg1.conf` and `systemctl restart awg-quick@awg1` on awg-mid and check `ip rule | grep 'iif awg0'`. While `awg1` on the middle restarts, traffic from the entry leaves from the awg-mid address for a few seconds (see the caveat in that section). The entry and the clients are not affected.

Checked on a stand with the 3.1 profile: the exit was reinstalled from scratch (new keys, port and parameters), and the entry's client worked again without any change to its config. I have not repeated a change of the exit address or a replacement in the three-server setup on a stand.

<a id="trouble"></a>
## Troubleshooting

- **Initial 2-5 second delay when opening websites ("cold start").** Browsers query both IPv4 (A) and IPv6 (AAAA) records. In an IPv4 cascade, IPv6 connection attempts stall until timeout (Happy Eyeballs RFC 8305). Furthermore, attempts to connect via QUIC (UDP 443) are frequently silently dropped by middleboxes. Fix: enable `RefuseRecordTypes=AAAA` in `systemd-resolved` and verify the UDP 443 REJECT rule is active in `awg-routing.sh` (see [Speed optimization and latency tuning](#optimization)).
- **Video on educational platforms (LMS, karpov.courses, webinars) buffers or freezes.** Many platforms use hybrid CDNs (e.g. Kinescope). Authentication runs on Russian IPs, while video stream HLS segments are served from European edge nodes. The split sends video through the foreign exit, creating delay asymmetry and connection resets. Fix: add CDN subnets to `EXTRA_RU_NETS` (see [Speed optimization and latency tuning](#optimization)).
- **When the foreign exit goes down or flaps, Russian sites (banking, government services) stop opening.** By default, client DNS resolves via the foreign exit (`awg1`). Set up a local resolver on AWG0 with `systemd-resolved` and specify `LOCAL_DNS` in `awg-routing.sh` (see [Speed optimization and latency tuning](#optimization)).
- **All sites, including Russian ones, go through the foreign exit.** Check that the list loaded: `ipset list ru | grep "Number of entries"` should be non-zero. If `www.ipdeny.com` is blocked on your provider, the script falls back to the snapshot bundled in the repository (`cascade/ru.zone`) - its output will mention the repository. Zero entries means no source worked: check access to `www.ipdeny.com` and `raw.githubusercontent.com`, then run the script again.
- **The tunnel to AWG1 does not come up** (`awg show awg1` has no `latest handshake`). Check the `Endpoint` in `awg1.conf`, that the AWG1 port is open, and that the service on AWG1 is running (`systemctl status awg-quick@awg0` on AWG1).
- **The tunnel to AWG1 works, but foreign sites do not open for the clients or see the AWG0 address.** Most likely the route through `awg1` is gone from table 100. The kernel removes it together with the interface, and only the script puts it back. After `systemctl restart awg-quick@awg1` the `awg-routing` unit runs the script (except in the timer setup with `RemainAfterExit=no`, and except a unit enabled without `--now` that has never been started), but after `systemctl stop` and then `start` of the tunnel, `ip link set awg1 down` and `up` or a manual `awg-quick down` and `up` the route does not come back by itself. A new run of the script brings it back: `systemctl restart awg-routing` (without the unit from [step 5](#step5), `bash /root/awg/awg-routing.sh`), and a rerun is safe. Before that make sure `awg1` is up: in the output of `ip link show awg1` the flags in angle brackets must include `UP`, otherwise the script stops with `Device for nexthop is not up`. If there is no such interface at all, see "The tunnel to AWG1 does not come up". What exactly happened is shown by `ip rule show | grep fwmark` and `ip route show table 100`:
  - no rule, and instead of the table there may be the error `FIB table does not exist`: the script did not run after boot, see "The cascade does not work after a reboot";
  - the table holds only `unreachable default metric 65535`: the traffic is dropped and does not go out directly;
  - the rule is there and the table is empty: the script was set up before the `ip route replace unreachable default metric 65535 table "$TABLE_ID"` line appeared, and foreign traffic goes out directly from the AWG0 address. Before running the script, add the line as described in item 3 of [If the exit gets blocked](#replace-exit);
  - the table has `default dev awg1`: the route is fine, look for the cause with the counters from [Verification](#verify).
- **The cascade does not work after a reboot.** Check autostart: `systemctl is-enabled awg-quick@awg1 awg-routing` (both `enabled`) and that the `awg-routing.service` unit ran after the reboot (`systemctl status awg-routing`).
- **A specific Russian site still opens through the foreign exit.** It is most likely not hosted on a Russian IP (common for sites behind Cloudflare and foreign CDNs). The split is by destination IP, so such a site goes into the tunnel - this is expected.
- **YouTube buffers and stalls, Google Play won't download apps, and Google services serve Russian results - even though your cascade exit is abroad.** Some of Google's and YouTube's nodes - their caches and CDN - sit on Russian IPs and land in the RU list. The split is by destination address, so a connection to such a node goes directly via the entry, and Google sees a Russian address. Changing DNS does not reliably help here: Google's networks are largely shared and announced from many places, and some addresses still count as Russian. To send such nodes through the foreign exit, put their addresses into `EXTRA_FOREIGN_NETS` (how to find them is in [step 4](#foreign-nets)) and run the script again. There is no ready-made list: GGC cache nodes live in ISP networks, not only in AS15169, and every ISP has its own. Dropping addresses from the `ru` set by hand is pointless, the next run of the script rebuilds it.
- **A Russian site opens from a Russian address and still behaves as if you were on a VPN.** A site can learn your address from a script on the page rather than from the connection: the script asks a third-party IP lookup service. That service is almost certainly not in the `ru` set, so the request to it leaves through the foreign exit and the script reports AWG1's address to the site. The site then holds two different addresses, and the mismatch alone is a signal. Your home address is not exposed - both addresses are your own servers, unless the device's IPv6 is going around the tunnel (see [Limitations](#limits)). Adding lookup services to the `ru` set is an unreliable path: their addresses depend on the resolver and change on their own. The numbers are in [ADVANCED.en.md](ADVANCED.en.md#split-detect-adv).
- **Upload is much slower than download.** If download is fine but upload drops to almost nothing, the cause is usually not MTU (it caps segments in both directions, so download would suffer too) and not the CPU (it would slow both directions at once). A healthy download proves that the entry server AWG0 can send to the client at full speed; the bottleneck is the AWG0 -> AWG1 leg that carries the upload outward (download does not use it). Candidates: the entry host shaping outbound traffic towards AWG1, poor peering to the exit network, or an inbound limit on AWG1 itself. Measure that leg directly. The installer does not put `iperf3` on the servers, so install it on both (`apt update && apt install -y iperf3`). The installer's UFW on AWG1 blocks the test port, so open it for AWG0 only: `ufw allow from <AWG0 IP> to any port 5201 proto tcp`. Run `iperf3 -s` on AWG1, and from AWG0 run `iperf3 -c <AWG1 IP>` (upload AWG0 -> AWG1) and `iperf3 -c <AWG1 IP> -R` (download). A low first number with a normal second confirms that the AWG0 -> AWG1 leg is the choke, not the servers themselves. When you are done, stop `iperf3 -s` and close the port: `ufw delete allow from <AWG0 IP> to any port 5201 proto tcp`.
- **Video in the cascade freezes now and then for 10-60 seconds and recovers on its own, and SSH to AWG1 through the tunnel stalls at the same moments.** Most likely these are bursts of loss on the AWG1 -> AWG0 leg, not AmneziaWG and not QUIC: that was the case in the [D#415 investigation](https://github.com/bivlked/amneziawg-installer/discussions/415), where the freezes went away after the exit moved from Frankfurt to Helsinki. Short checks miss such bursts: `iperf3` and a three-probe `traceroute` only see constant limits. You need a long `mtr` from AWG1 to the public address of AWG0, outside the tunnel: `mtr -n -r -c 600 <AWG0 IP>` (10 minutes, `apt install mtr-tiny` if it is missing). Run it from the exit: the AWG1 -> AWG0 direction carries everything clients download, and its loss is not visible from AWG0. The route between the same pair of servers can change, so do not trust a single short measurement. Interface counters show the direction and size of the loss: take `ip -s link show awg0` on AWG1 and `ip -s link show awg1` on AWG0 before and after a burst, and compare the growth of sent packets (TX) on one side with the growth of received packets (RX) on the other. If the loss shows up outside the tunnel too, the problem is the path between the sites, and only another host or another exit location will help.
- **The `awg-routing.sh` script fails with `Error: Nexthop has invalid gateway`.** It means the default gateway sits outside the server's subnet: the interface has a `/32` address and the gateway is somewhere off it - the kernel does not treat such a gateway as on-link and rejects the route. The current version of the script already handles this: on that error it retries adding the route with the `onlink` flag, so on a VPS like Hetzner (a real public IP on a `/32` and a private gateway such as `172.31.1.1`) the cascade just works - update `awg-routing.sh` from the guide if your copy is old. But first make sure the server really has a public IP: the address from `ip -4 addr` should match `curl -s ifconfig.me`. If the interface has a private address (`10.x`, `100.64.x` CGNAT) that differs from your external IP, the server is behind provider NAT - then the cascade entry is unreachable from outside and you need a real public IP on both servers (see [What you need](#prereq)).

<a id="security"></a>
## Security

- Do not disable UFW entirely (`ufw disable`) for speed - the firewall has a negligible effect on throughput; the heavy load comes from encryption and forwarding. Keep a minimum: forwarding and the needed ports, everything else closed.
- The entry server AWG0 sees all client traffic before it leaves through `awg1` - this is a trust point, keep access to it under control.

<a id="uninstall"></a>
## Removing the cascade

On AWG0, fill in your own values from the top of `/root/awg/awg-routing.sh`: `CLIENT_SUBNET` and `AWG1_ENDPOINT`, plus `AWG1_IF`, `AWG1_SRC`, `TABLE_ID` and `FWMARK` if you changed them. Then run:

```bash
CLIENT_SUBNET="172.16.17.0/24"
AWG1_IF="awg1"
AWG1_ENDPOINT="AWG1_PUBLIC_IP"
AWG1_SRC=""
LOCAL_DNS=""
TABLE_ID=100
FWMARK="0x1"

systemctl disable --now awg-routing.timer 2>/dev/null
systemctl disable --now awg-routing 2>/dev/null
systemctl disable --now "awg-quick@$AWG1_IF"
rm -f /etc/systemd/system/awg-routing.service /etc/systemd/system/awg-routing.timer /etc/cron.d/awg-routing-refresh
systemctl daemon-reload

iptables -D FORWARD -i awg0 -p udp --dport 443 -j REJECT --reject-with icmp-port-unreachable 2>/dev/null || true
[ -z "$LOCAL_DNS" ] || iptables -t nat -D PREROUTING -i awg0 -s "$CLIENT_SUBNET" -p udp --dport 53 -j DNAT --to-destination "$LOCAL_DNS:53" 2>/dev/null || true
[ -z "$LOCAL_DNS" ] || iptables -t nat -D PREROUTING -i awg0 -s "$CLIENT_SUBNET" -p tcp --dport 53 -j DNAT --to-destination "$LOCAL_DNS:53" 2>/dev/null || true
iptables -t mangle -D PREROUTING -i awg0 -s "$CLIENT_SUBNET" -m set --match-set extra_foreign dst -j MARK --set-mark "$FWMARK" 2>/dev/null
iptables -t mangle -D PREROUTING -i awg0 -s "$CLIENT_SUBNET" -m set --match-set ru dst -j RETURN
iptables -t mangle -D PREROUTING -i awg0 -s "$CLIENT_SUBNET" -j MARK --set-mark "$FWMARK"
iptables -t nat -D POSTROUTING -s "$CLIENT_SUBNET" -o "$AWG1_IF" -j MASQUERADE
[ -z "$AWG1_SRC" ] || iptables -t nat -D POSTROUTING -s "$AWG1_SRC" -d "$AWG1_ENDPOINT" -j ACCEPT
ip rule del fwmark "$FWMARK" table "$TABLE_ID" 2>/dev/null
ip route del default dev "$AWG1_IF" table "$TABLE_ID" 2>/dev/null
ip route del unreachable default metric 65535 table "$TABLE_ID" 2>/dev/null
ip route del "$AWG1_ENDPOINT" 2>/dev/null
ipset destroy ru_tmp 2>/dev/null
ipset destroy ru
ipset destroy extra_foreign_tmp 2>/dev/null
ipset destroy extra_foreign 2>/dev/null

rm -f "/etc/amnezia/amneziawg/$AWG1_IF.conf" /root/awg/awg-routing.sh /root/awg/ru.zone /root/awg/ru.zone.tmp /root/awg/awg-routing.lock
```

The `iptables` rules go before `ipset destroy`: a set cannot be removed while a rule still refers to it. The `ru_tmp` and `extra_foreign_tmp` lines remove the temporary sets in case the script was ever interrupted halfway. The `extra_foreign` lines are harmless if your script is older and you do not have that set. The timer and cron lines are harmless if you only used one of the two, and the `awg-routing` unit line if you never created the unit. If you added rules of your own on top of the script, for example for Google following an earlier version of [Troubleshooting](#trouble), remove those too.

On AWG1, remove the client you issued for AWG0:

```bash
bash /root/awg/manage_amneziawg.sh remove ru_host
```

If you are going to remove the installer itself afterwards (`--uninstall`), do the steps above first. The installer only stops `awg0` and knows nothing about `awg1` or the cascade unit and timer, while it deletes `/etc/amnezia` and `/root/awg` as a whole. While `awg1` is up the module will not unload, and after a reboot the enabled cascade units would be left without their files.

<a id="limits"></a>
## Limitations and notes

- The cascade is not part of the installer and is not managed by it - it is a separate manual setup on top of two normal installs.
- The scheme works over IPv4: the list of Russian networks holds no IPv6 entries at all. Keep IPv6 disabled on the server (the installer does so by default), otherwise the server's IPv6 traffic would bypass the split. IPv6 on the client device is a separate layer that the installer never touches. Installed with exactly the flags from [step 1](#step1) (full tunnel, no `--allow-ipv6-tunnel`) it goes into the tunnel along with everything else and never leaves outside it, whereas with split routing on the client it would go around, carrying its real address. To check from the device: `curl -6 ifconfig.co` - if your home address comes back, IPv6 is going around the tunnel. Details in [ADVANCED.en.md](ADVANCED.en.md#split-detect-adv).
- Splitting by destination is visible from outside: a site can compare the connection's address with whatever a script on its page reports and spot the mismatch. That is a property of any split, not a defect of the cascade - see [Troubleshooting](#trouble) and the write-up in [ADVANCED.en.md](ADVANCED.en.md#split-detect-adv).
- No separate MTU tuning is needed: the double encapsulation fits within the standard size, and large transfers go through without loss (measured on 2.0 servers; for 3.1 with its extra padding this holds by calculation, it has not been measured separately yet).
- By default, client DNS queries go through the foreign exit. This is safe, but introduces a single point of failure: if the foreign exit server encounters an issue, Russian websites stop resolving as well. For maximum resilience and performance, configure a local resolver on AWG0 via `LOCAL_DNS` (see [Speed optimization and latency tuning](#optimization)).
- Reinstalling with `--force` does not break the cascade: its logic lives in `/root/awg/awg-routing.sh` and the `awg-routing` unit, not in `awg0.conf`. Step 7 does restart `awg-quick@awg0` though, and step 4 re-applies the UFW rules, so run `bash /root/awg/awg-routing.sh` once more afterwards (that is why it is idempotent) and check `ip rule`. Any UFW rules you added by hand are worth re-checking at the same time.
- A `--force` reinstall does not change the protocol generation: that takes `--uninstall` and a new install, and the keys change along with it. If AWG1 is rebuilt that way, issue `ru_host` again ([step 2](#step2)) and replace `awg1.conf` on AWG0 ([step 3](#step3)). If AWG0 is rebuilt, also issue the profiles of all its clients again and go through steps 3-5 once more.

---

The scheme was proposed by [@glfenix](https://github.com/glfenix) in [#120](https://github.com/bivlked/amneziawg-installer/discussions/120). Questions and improvements - there, or in [Issues](https://github.com/bivlked/amneziawg-installer/issues).
