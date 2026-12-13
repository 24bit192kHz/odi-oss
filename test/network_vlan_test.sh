#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 Andre Ziviani
# SPDX-License-Identifier: GPL-2.0-or-later

#
# rootfs/skeleton/etc/scripts/network.sh vlan (and addr, which applies the
# same): the management VLAN, MGMT_VLAN and MGMT_VLAN_ADDR in odi.conf, off
# the device.
#
# ip is a stub that keeps the VLAN device as a directory under $T/sys (its
# VID and address in files) and logs every call with what the switch
# parameter held at that moment; the parameter is a plain file. What is
# checked: nothing happens without the key; the switch rule goes in before
# the device and out after it; a rerun changes nothing; the dry run changes
# nothing; a new address or VID moves only what changed; every refusal turns
# the VLAN off and says why; a safe-mode boot applies none; a kernel without
# the parameter, and a parameter that refuses the VID, leave no device; a VID
# the OLT provisions for a service (the driver list service_vids, a plain file
# here) is refused, a VID outside every entry of it is not; vlan-status says
# on, off and suspended (mgmt_vlan_clash).
set -u
cd "$(dirname "$0")/.." || exit 1
N=$PWD/rootfs/skeleton/etc/scripts/network.sh
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
pass=0; fail=0
t() {
	if [ "$2" = "$3" ]; then echo "ok    $1"; pass=$((pass + 1))
	else echo "FAIL  $1"; echo "        want [$2]"; echo "        got  [$3]"; fail=$((fail + 1)); fi
}

mkdir -p "$T/if" "$T/sys/br0" "$T/sys/eth0.2"
cat > "$T/ifconfig" <<'STUB'
#!/bin/sh
f="$IFSTATE/$1"
case "${2:-}" in
"")   [ -f "$f" ] || exit 1
      read -r a m < "$f"
      printf '%s  Link encap:Ethernet\n          inet addr:%s  Bcast:0.0.0.0  Mask:%s\n' "$1" "$a" "$m" ;;
down) rm -f "$f" ;;
*)    echo "$2 $4" > "$f" ;;
esac
STUB
cat > "$T/ip" <<'STUB'
#!/bin/sh
d=$SYSNET
echo "$* [switch $(cat "$PARAM" 2>/dev/null)]" >> "$IPLOG"
case "$*" in
"-d link show dev "*)
	[ -d "$d/$5" ] || exit 1
	echo "9: $5@eth0.2: <BROADCAST,MULTICAST,UP> mtu 1500"
	echo "    vlan protocol 802.1Q id $(cat "$d/$5/vid") <REORDER_HDR>" ;;
"-4 -o addr show dev "*)
	[ -d "$d/$6" ] || exit 1
	[ -s "$d/$6/addr" ] && echo "9: $6    inet $(cat "$d/$6/addr") scope global $6" ;;
"link add link "*)
	[ -d "$d/$4" ] && [ ! -d "$d/$6" ] || exit 1
	mkdir "$d/$6" && echo "${10}" > "$d/$6/vid" ;;
"link del "*) [ -d "$d/$3" ] && rm -rf "${d:?}/$3" ;;
"-4 addr flush dev "*) : > "$d/$5/addr" ;;
"-4 addr add "*) echo "$4" > "$d/$6/addr" ;;
"link set "*) [ -d "$d/$3" ] ;;
"-4 route show "*) ;;
*) exit 1 ;;
esac
STUB
# timeout runs its command; with PARAM_FAIL=1 a write of the switch
# parameter fails, as the kernel refusing the VID would.
cat > "$T/timeout" <<'STUB'
#!/bin/sh
shift
if [ "${PARAM_FAIL:-0}" = 1 ] && [ "$1" = sh ]; then
	for a in "$@"; do [ "$a" = "$PARAM" ] && exit 1; done
fi
exec "$@"
STUB
chmod +x "$T/ifconfig" "$T/ip" "$T/timeout"
echo "192.168.1.1 255.255.255.0" > "$T/if/br0"

cat > "$T/cs.xml" <<XML
<Config Name="ROOT">
	<Dir Name="MIB_TABLE">
		<Value Name="LAN_IP_ADDR" Value="192.168.1.1"/>
		<Value Name="LAN_SUBNET" Value="255.255.255.0"/>
		<Value Name="LAN_ENABLE_IP2" Value="0"/>
		<Value Name="LAN_IP_ADDR2" Value="192.168.100.1"/>
		<Value Name="LAN_SUBNET2" Value="255.255.255.0"/>
	</Dir>
</Config>
XML
second() { sed -i.bak "s/LAN_ENABLE_IP2\" Value=\"[01]\"/LAN_ENABLE_IP2\" Value=\"$1\"/" "$T/cs.xml"; }

keys() {   # keys VID ADDR: odi.conf with the two keys, "-" leaves one out
	: > "$T/odi.conf"
	[ "$1" = - ] || echo "MGMT_VLAN=$1" >> "$T/odi.conf"
	[ "$2" = - ] || echo "MGMT_VLAN_ADDR=$2" >> "$T/odi.conf"
}
run() {
	: > "$T/iplog"
	env IFSTATE="$T/if" IFCONFIG="$T/ifconfig" SYSNET="$T/sys" CONF="$T/cs.xml" \
	    HSCONF="$T/hs.xml" OVERRIDE="$T/lan-ip" SAFE_FLAG="$T/safe-mode" \
	    IPROUTE="$T/ip" TIMEOUT="$T/timeout" ODI_CONF="$T/odi.conf" TRIAL="$T/trial" \
	    VLAN_SVC="$T/svc" VLAN_CLASH="$T/clash" \
	    VLAN_PARAM="${PARAM_PATH:-$T/param}" PARAM="${PARAM_PATH:-$T/param}" IPLOG="$T/iplog" \
	    PARAM_FAIL="${PARAM_FAIL:-0}" \
	    sh "$N" "$@" 2>&1
}
dev() { if [ -d "$T/sys/mgmt" ]; then echo "$(cat "$T/sys/mgmt/vid") $(cat "$T/sys/mgmt/addr" 2>/dev/null)"; else echo none; fi; }
param() { cat "$T/param"; }
changes() { grep -c -v -- '-d link show\|-o addr show\|route show' "$T/iplog" | tr -d ' '; }

echo 0 > "$T/param"

# 1. Nothing set, nothing there: silent, no call.
keys - -
out=$(run vlan)
t "no key: says nothing" "" "$out"
t "no key: no ip call" "0" "$(wc -l < "$T/iplog" | tr -d ' ')"
t "no key: the switch left at 0" "0" "$(param)"

# 2. On: the switch rule first, then the device.
keys 4000 192.168.40.2/30
out=$(run vlan)
t "on: the switch holds 4000" "4000" "$(param)"
t "on: the device, its VID and address" "4000 192.168.40.2/30" "$(dev)"
t "on: the rule was in before the device was made" "[switch 4000]" \
  "$(grep '^link add link eth0.2 name mgmt type vlan id 4000 ' "$T/iplog" | sed 's/.* \[/[/')"
t "on: says so" "network: mgmt VLAN 4000 192.168.40.2/30 (management VLAN, on eth0.2)" "$out"
t "on: brought up" "1" "$(grep -c '^link set mgmt up ' "$T/iplog")"

# 3. Again: nothing moves.
out=$(run vlan)
t "rerun keeps it" "network: mgmt keeps VLAN 4000 192.168.40.2/30" "$out"
t "rerun changes nothing" "0" "$(changes)"

# 4. Dry run of a new address.
keys 4000 192.168.40.6/30
out=$(run vlan -n)
t "dry run says what it would do" \
  "network: would set mgmt to VLAN 4000 192.168.40.6/30 (was 4000 192.168.40.2/30)" "$out"
t "dry run changes nothing" "0 4000 192.168.40.2/30" "$(changes) $(dev)"

# 5. A new address: only the address moves.
run vlan > /dev/null
t "new address" "4000 192.168.40.6/30" "$(dev)"
t "the device was not made again" "0" "$(grep -c '^link add\|^link del' "$T/iplog")"

# 6. A new VID: the switch, then the device made again.
keys 300 192.168.40.6/30
run vlan > /dev/null
t "new VID in the switch" "300" "$(param)"
t "new VID on the device" "300 192.168.40.6/30" "$(dev)"
t "the old device went after the switch moved" "[switch 300]" \
  "$(grep '^link del mgmt ' "$T/iplog" | sed 's/.* \[/[/')"

# 7. Off: the device first, then the switch.
keys - -
out=$(run vlan)
t "off: no device" "none" "$(dev)"
t "off: the switch at 0" "0" "$(param)"
t "off: the device went while the rule was still in" "[switch 300]" \
  "$(grep '^link del mgmt ' "$T/iplog" | sed 's/.* \[/[/')"
t "off: says both" "2" "$(echo "$out" | grep -c 'mgmt removed (management VLAN 300)\|management VLAN 300 off in the switch')"
keys 0 192.168.40.2/30
out=$(run vlan)
t "MGMT_VLAN=0 is off, silent" "" "$out"

# 8. Refusals: off, and why; an existing VLAN is taken down.
refuse() {   # refuse LABEL VID ADDR WHY
	keys 4000 192.168.40.2/30
	run vlan > /dev/null
	keys "$2" "$3"
	out=$(run vlan)
	t "refused, $1: says why" "1" "$(echo "$out" | grep -c "MGMT_VLAN off: $4")"
	t "refused, $1: nothing left" "none 0" "$(dev) $(param)"
}
refuse "VID 1" 1 192.168.40.2/30 "MGMT_VLAN=1 is not a VLAN id 2 to 4094"
refuse "VID 4095" 4095 192.168.40.2/30 "MGMT_VLAN=4095 is not a VLAN id"
refuse "VID 04000" 04000 192.168.40.2/30 "MGMT_VLAN=04000 is not a VLAN id"
refuse "VID abc" abc 192.168.40.2/30 "MGMT_VLAN=abc is not a VLAN id"
refuse "no address" 4000 - "MGMT_VLAN_ADDR=(empty) is not a.b.c.d/len"
refuse "no length" 4000 192.168.40.2 "MGMT_VLAN_ADDR=192.168.40.2 is not a.b.c.d/len"
refuse "/31" 4000 192.168.40.2/31 "MGMT_VLAN_ADDR=192.168.40.2/31: the length must be 8 to 30"
refuse "/7" 4000 10.0.0.1/7 "MGMT_VLAN_ADDR=10.0.0.1/7: the length must be 8 to 30"
refuse "network address" 4000 192.168.40.0/30 "MGMT_VLAN_ADDR=192.168.40.0/30 is not a host address"
refuse "broadcast" 4000 192.168.40.3/30 "MGMT_VLAN_ADDR=192.168.40.3/30 is not a host address"
refuse "a bad octet" 4000 192.168.400.2/30 "MGMT_VLAN_ADDR=192.168.400.2/30 is not a host address"
refuse "inside the primary" 4000 192.168.1.50/30 "MGMT_VLAN_ADDR=192.168.1.50/30 overlaps the management address 192.168.1.1"
refuse "around the primary" 4000 192.168.0.1/16 "MGMT_VLAN_ADDR=192.168.0.1/16 overlaps the management address"
second 1
refuse "inside the second" 4000 192.168.100.9/30 "MGMT_VLAN_ADDR=192.168.100.9/30 overlaps the second address 192.168.100.1"
second 0
keys 4000 192.168.100.9/30
run vlan > /dev/null
t "the second subnet is free while LAN_ENABLE_IP2 is 0" "4000 192.168.100.9/30" "$(dev)"
keys - -
run vlan > /dev/null

# 9. A safe-mode boot applies none, and takes one down.
keys 4000 192.168.40.2/30
run vlan > /dev/null
: > "$T/safe-mode"
out=$(run vlan)
t "safe mode: says so" "1" "$(echo "$out" | grep -c 'safe-mode boot, MGMT_VLAN not applied')"
t "safe mode: nothing left" "none 0" "$(dev) $(param)"
rm -f "$T/safe-mode"

# 10. A kernel without the parameter: no device.
keys 4000 192.168.40.2/30
out=$(PARAM_PATH=$T/no-such-param run vlan)
t "no parameter: says so" "1" "$(echo "$out" | grep -c 'MGMT_VLAN off: this kernel has no')"
t "no parameter: no device" "none" "$(dev)"

# 11. A parameter that refuses the VID: no device.
out=$(PARAM_FAIL=1 run vlan)
t "refused by the switch: says so" "1" "$(echo "$out" | grep -c 'the switch did not take VLAN 4000')"
t "refused by the switch: no device" "none 0" "$(dev) $(param)"

# 12. addr applies it too, after the addresses.
out=$(run addr)
t "addr: the VLAN comes up" "4000 192.168.40.2/30" "$(dev)"
t "addr: its line is the last" "network: mgmt VLAN 4000 192.168.40.2/30 (management VLAN, on eth0.2)" \
  "$(echo "$out" | tail -n 1)"
out=$(run addr -n)
t "addr -n: the VLAN kept" "network: mgmt keeps VLAN 4000 192.168.40.2/30" "$(echo "$out" | tail -n 1)"


# 13. A VID the OLT provisions for a service is refused, from a list of VIDs
#     and ranges as the driver prints it; any other VID passes.
: > "$T/svc"; : > "$T/clash"
keys - -
run vlan > /dev/null
echo "2,100-110,4000" > "$T/svc"
refuse "a service VID, the first entry" 2 192.168.40.2/30 "MGMT_VLAN=2: VLAN 2 is used by the OLT for a service"
refuse "inside a service range" 105 192.168.40.2/30 "MGMT_VLAN=105: VLAN 105 is used by the OLT for a service"
refuse "the first of a range" 100 192.168.40.2/30 "MGMT_VLAN=100: VLAN 100 is used by the OLT for a service"
refuse "the last of a range" 110 192.168.40.2/30 "MGMT_VLAN=110: VLAN 110 is used by the OLT for a service"
refuse "the last entry" 4000 192.168.40.2/30 "MGMT_VLAN=4000: VLAN 4000 is used by the OLT for a service"
echo "2,100-110,4001" > "$T/svc"
keys 111 192.168.40.2/30
run vlan > /dev/null
t "just past a range: allowed" "111 192.168.40.2/30" "$(dev)"
keys 4000 192.168.40.2/30
run vlan > /dev/null
t "an entry that is not the VID: allowed" "4000 192.168.40.2/30" "$(dev)"
echo "20" > "$T/svc"
keys 2 192.168.40.2/30
run vlan > /dev/null
t "2 is not 20: allowed" "2 192.168.40.2/30" "$(dev)"
: > "$T/svc"
echo "2" > "$T/svc"
echo 0 > "$T/param"
keys 2 192.168.40.2/30
out=$(run vlan -n)
t "dry run says the same" "1" "$(echo "$out" | grep -c 'MGMT_VLAN off: MGMT_VLAN=2: VLAN 2 is used by the OLT')"
echo "garbage,,x-y" > "$T/svc"
keys 4000 192.168.40.2/30
run vlan > /dev/null
t "a list it cannot read: no refusal" "4000 192.168.40.2/30" "$(dev)"
rm -f "$T/svc"
run vlan > /dev/null
t "no list (an old kernel, nothing said yet): no refusal" "4000 192.168.40.2/30" "$(dev)"

# 14. vlan-status.
: > "$T/svc"; : > "$T/clash"
keys - -
echo 0 > "$T/param"
rm -f "$T/sys/mgmt" 2>/dev/null; rm -rf "$T/sys/mgmt"
t "status, off" "network: management VLAN off" "$(run vlan-status)"
keys 4000 192.168.40.2/30
echo 0 > "$T/param"
t "status, key set but not applied" "network: management VLAN off, though MGMT_VLAN=4000 is set: see the network lines of the services log" "$(run vlan-status)"
run vlan > /dev/null
t "status, on" "network: management VLAN 4000 on (mgmt 4000 192.168.40.2/30)" "$(run vlan-status)"
echo 4000 > "$T/clash"
t "status, suspended" "network: management VLAN 4000 suspended: VLAN 4000 is used by the OLT for a service; MGMT_VLAN stays set and the VLAN comes back when the OLT stops using it" "$(run vlan-status)"
t "status changes nothing" "0" "$(changes)"
: > "$T/clash"

# 15. A suspended VLAN survives the scripts that run network.sh again (addr,
#     vlan, the management address trial and its revert): the VID is in
#     service_vids and in the parameter, so the parameter stays, the VLAN
#     comes back when the OLT lets go, and vlan-status says suspended.
: > "$T/svc"; : > "$T/clash"
rm -rf "$T/sys/mgmt"
keys 4000 192.168.40.2/30
echo 0 > "$T/param"
run vlan > /dev/null
echo 4000 > "$T/svc"; echo 4000 > "$T/clash"
for m in vlan addr; do
	out=$(run $m)
	t "suspended, $m: the parameter keeps the VID" "4000" "$(param)"
	t "suspended, $m: the device stays" "4000 192.168.40.2/30" "$(dev)"
	t "suspended, $m: no refusal line" "0" "$(echo "$out" | grep -c 'MGMT_VLAN off')"
	t "suspended, $m: never wrote the parameter" "0" "$(grep -c 'switch 0' "$T/iplog")"
	t "suspended, $m: status says suspended" "1" "$(run vlan-status | grep -c 'management VLAN 4000 suspended')"
done
# A new address while suspended still reaches the device.
keys 4000 192.168.41.2/30
run vlan > /dev/null
t "suspended, new address: the device takes it" "4000 192.168.41.2/30" "$(dev)"
t "suspended, new address: the parameter keeps the VID" "4000" "$(param)"
# Another VID in the list while the parameter holds a different one is still refused.
keys 4001 192.168.41.2/30
echo "4001" > "$T/svc"
run vlan > /dev/null
t "a different VID in the list: refused as before" "none 0" "$(dev) $(param)"
# The OLT lets go: the next run with the list empty is a plain on.
: > "$T/svc"; : > "$T/clash"
keys 4000 192.168.40.2/30
run vlan > /dev/null
t "released: on again" "4000 192.168.40.2/30 4000" "$(dev) $(param)"
: > "$T/clash"

echo "$pass passed, $fail failed"
[ "$fail" = 0 ]
