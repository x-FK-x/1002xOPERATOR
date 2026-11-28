#!/bin/bash
set -uo pipefail

SYSCTL_DROPIN="/etc/sysctl.d/99-1002xoperator.conf"
BACKUP_DIR=""
LAN_IF=""
ORIG_LAN_ADDRS=()

log()  { echo "[INFO] $1"; }
warn() { echo "[WARN] $1"; }

# Restores the live LAN address state captured before any changes were made
restore_live_lan() {
    [[ -n $LAN_IF ]] || return 0
    (( ${#ORIG_LAN_ADDRS[@]} > 0 )) || return 0
    ip -4 addr flush dev "$LAN_IF" 2>/dev/null || true
    local a
    for a in "${ORIG_LAN_ADDRS[@]}"; do
        [[ -n $a ]] && ip addr add "$a" dev "$LAN_IF" 2>/dev/null || true
    done
    warn "Restored original live IPv4 addresses on $LAN_IF."
}

error() {
    echo "[ERROR] $1" >&2
    if [[ -n $BACKUP_DIR && -d $BACKUP_DIR ]]; then
        warn "Restoring configuration files from $BACKUP_DIR"
        [[ -f $BACKUP_DIR/interfaces ]] && cp "$BACKUP_DIR/interfaces" /etc/network/interfaces
        [[ -f $BACKUP_DIR/dhcpd.conf ]] && cp "$BACKUP_DIR/dhcpd.conf" /etc/dhcp/dhcpd.conf
        [[ -f $BACKUP_DIR/isc-dhcp-server ]] && cp "$BACKUP_DIR/isc-dhcp-server" /etc/default/isc-dhcp-server
        if [[ -f $BACKUP_DIR/99-1002xoperator.conf.absent ]]; then
            rm -f "$SYSCTL_DROPIN"
        elif [[ -f $BACKUP_DIR/99-1002xoperator.conf ]]; then
            cp "$BACKUP_DIR/99-1002xoperator.conf" "$SYSCTL_DROPIN"
        fi
        restore_live_lan
        warn "Firewall rules are not reverted automatically. Check with: iptables -t nat -S; iptables -S FORWARD"
    fi
    exit 1
}

[[ $EUID -eq 0 ]] || { echo "[ERROR] Please run this script as root." >&2; exit 1; }

BACKUP_DIR="/etc/1002xOPERATOR/backup/firstrun-$(date +%Y%m%d-%H%M%S)"
mkdir -p "$BACKUP_DIR" || error "Cannot create backup directory $BACKUP_DIR"
for f in /etc/network/interfaces /etc/dhcp/dhcpd.conf /etc/default/isc-dhcp-server /etc/sysctl.conf; do
    [[ -f $f ]] && cp "$f" "$BACKUP_DIR/$(basename "$f")"
done
if [[ -f $SYSCTL_DROPIN ]]; then
    cp "$SYSCTL_DROPIN" "$BACKUP_DIR/99-1002xoperator.conf"
else
    touch "$BACKUP_DIR/99-1002xoperator.conf.absent"
fi
log "Backup of current configuration: $BACKUP_DIR"

valid_ipv4() {
    local ip=$1 o
    [[ $ip =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]] || return 1
    for o in "${BASH_REMATCH[@]:1}"; do
        (( 10#$o <= 255 )) || return 1
    done
    return 0
}

valid_dns_list() {
    local ip
    local -a ips
    IFS=',' read -ra ips <<< "$1"
    (( ${#ips[@]} > 0 )) || return 1
    for ip in "${ips[@]}"; do
        valid_ipv4 "$ip" || return 1
    done
    return 0
}

ip2int() {
    local a b c d
    IFS=. read -r a b c d <<< "$1"
    echo $(( (a << 24) | (b << 16) | (c << 8) | d ))
}

int2ip() {
    echo "$(( ($1 >> 24) & 255 )).$(( ($1 >> 16) & 255 )).$(( ($1 >> 8) & 255 )).$(( $1 & 255 ))"
}

iface_ipv4()    { ip -4 -o addr show dev "$1" scope global 2>/dev/null | awk '{print $4}' | head -n1; }
gateway_for()   { ip -4 route show default dev "$1" 2>/dev/null | awk '{print $3; exit}'; }
iface_is_wlan() { [[ $1 =~ ^wl ]]; }

strip_iface_config() {
    awk -v ifc="$1" '
        BEGIN { mb = "# BEGIN 1002xOPERATOR LAN " ifc; me = "# END 1002xOPERATOR LAN " ifc }
        $0 == mb                             { inmark = 1; next }
        inmark                               { if ($0 == me) inmark = 0; next }
        $0 == "# Configuration for " ifc     { next }
        $0 ~ "^allow-hotplug[ \t]+" ifc "$"  { next }
        $0 ~ "^auto[ \t]+" ifc "$"           { next }
        $0 ~ "^iface[ \t]+" ifc "[ \t]"      { skip = 1; next }
        skip && /^[ \t]/                     { next }
        { skip = 0; print }
    ' /etc/network/interfaces 2>/dev/null
}

# --- Required tools: install before any system change ---
export DEBIAN_FRONTEND=noninteractive
NEED_PKGS=()
command -v nmcli                >/dev/null || NEED_PKGS+=(network-manager)
command -v whiptail             >/dev/null || NEED_PKGS+=(whiptail)
command -v dhcpd                >/dev/null || NEED_PKGS+=(isc-dhcp-server)
command -v netfilter-persistent >/dev/null || NEED_PKGS+=(iptables-persistent)
command -v dhclient             >/dev/null || NEED_PKGS+=(isc-dhcp-client)
command -v ifup                 >/dev/null || NEED_PKGS+=(ifupdown)
command -v iptables             >/dev/null || NEED_PKGS+=(iptables)
command -v rfkill               >/dev/null || NEED_PKGS+=(rfkill)

if (( ${#NEED_PKGS[@]} > 0 )); then
    log "Installing missing packages: ${NEED_PKGS[*]}"
    echo "iptables-persistent iptables-persistent/autosave_v4 boolean true" | debconf-set-selections
    echo "iptables-persistent iptables-persistent/autosave_v6 boolean false" | debconf-set-selections
    apt-get update -y || error "apt-get update failed"
    apt-get install -y "${NEED_PKGS[@]}" || error "Package installation failed"
fi

for tool in ip iptables netfilter-persistent dhclient systemctl whiptail nmcli; do
    command -v "$tool" >/dev/null || error "Required tool '$tool' is still missing after installation."
done
[[ -w /proc/sys/net/ipv4/ip_forward ]] || error "/proc/sys/net/ipv4/ip_forward is not writable."

systemctl enable --now NetworkManager >/dev/null 2>&1 || error "Could not start NetworkManager"

# --- Interface selection ---
log "Detecting network interfaces..."
mapfile -t INTERFACES < <(ip -o link show | awk -F': ' '{print $2}' | sed 's/@.*//' | grep -vx 'lo')
(( ${#INTERFACES[@]} >= 2 )) || error "At least two network interfaces are required."

echo "Available interfaces:"
for i in "${!INTERFACES[@]}"; do
    printf "  [%d] %s\n" "$i" "${INTERFACES[$i]}"
done
echo
while true; do
    read -rp "Select the LAN interface by number: " LAN_INDEX
    if [[ $LAN_INDEX =~ ^[0-9]+$ ]] && (( LAN_INDEX < ${#INTERFACES[@]} )); then
        break
    fi
    warn "Invalid selection."
done
LAN_IF="${INTERFACES[$LAN_INDEX]}"

WAN_IFS=()
for i in "${!INTERFACES[@]}"; do
    (( i != LAN_INDEX )) && WAN_IFS+=("${INTERFACES[$i]}")
done
log "LAN interface: $LAN_IF"
log "WAN interfaces: ${WAN_IFS[*]}"

# Capture the live LAN addresses so a failed run can restore them
mapfile -t ORIG_LAN_ADDRS < <(ip -4 -o addr show dev "$LAN_IF" scope global 2>/dev/null | awk '{print $4}')

prepare_interface() {
    local IF="$1" role="$2"
    if iface_is_wlan "$IF"; then
        nmcli radio wifi on >/dev/null 2>&1 || true
        rfkill unblock wifi 2>/dev/null || true
        if rfkill list wifi 2>/dev/null | grep -q "Hard blocked: yes"; then
            if [[ $role == "LAN" ]]; then
                error "WLAN interface $IF is hard-blocked (hardware switch or BIOS). Enable wireless and run again."
            fi
            warn "WAN WLAN $IF is hard-blocked and will be skipped for now."
            return 0
        fi
    fi
    ip link set "$IF" up 2>/dev/null || warn "Could not bring up $IF"
}

configure_wlan_client() {
    local ssid hidden pw
    local -a hidden_opt=()
    warn "WAN WLAN $1 has no IPv4 address. Starting WLAN client setup."
    local wlan_ans
    read -rp "Configure WAN WLAN $1 now? [y/N]: " wlan_ans
    if [[ ! $wlan_ans =~ ^[yY]$ ]]; then
        log "Skipping WLAN client setup for $1."
        return 1
    fi
    nmcli device wifi rescan ifname "$1" >/dev/null 2>&1 || true
    nmcli -f SSID,SIGNAL,SECURITY device wifi list ifname "$1" 2>/dev/null || true
    echo
    read -rp "SSID for WAN WLAN $1: " ssid
    [[ -n $ssid ]] || { warn "No SSID entered for $1."; return 1; }
    read -rp "Is the SSID hidden? [y/N]: " hidden
    [[ $hidden =~ ^[yY]$ ]] && hidden_opt=(hidden yes)
    read -rsp "Password for '$ssid': " pw
    echo
    if ! nmcli device wifi connect "$ssid" password "$pw" "${hidden_opt[@]}" ifname "$1"; then
        warn "Could not connect $1 to '$ssid'."
        return 1
    fi
}

SKIPPED_WAN=()
is_skipped() {
    local x
    for x in "${SKIPPED_WAN[@]:-}"; do
        [[ -n $x && $x == "$1" ]] && return 0
    done
    return 1
}

# Waits up to $2 seconds for a link (carrier) on interface $1
wait_carrier() {
    local i
    for i in $(seq 1 "$2"); do
        [[ $(cat "/sys/class/net/$1/carrier" 2>/dev/null) == "1" ]] && return 0
        sleep 1
    done
    return 1
}

# Requests an address via dhclient (one attempt, 20 s timeout)
request_dhcp() {
    command -v dhclient >/dev/null || { warn "dhclient not available, cannot request an address for $1."; return 1; }
    log "WAN $1 has no IPv4 address, requesting one via dhclient..."
    dhclient -1 -timeout 20 "$1" >/dev/null 2>&1 || true
    [[ -n $(iface_ipv4 "$1") ]]
}

# --- Step 1: prepare interfaces and WAN WLAN client setup ---
prepare_interface "$LAN_IF" "LAN"
for WAN in "${WAN_IFS[@]}"; do
    prepare_interface "$WAN" "WAN"
done

for WAN in "${WAN_IFS[@]}"; do
    iface_is_wlan "$WAN" || continue
    if rfkill list wifi 2>/dev/null | grep -q "Hard blocked: yes"; then
        warn "Skipping hard-blocked WAN WLAN $WAN"
        SKIPPED_WAN+=("$WAN")
        continue
    fi
    if [[ -z $(iface_ipv4 "$WAN") ]]; then
        configure_wlan_client "$WAN" || SKIPPED_WAN+=("$WAN")
    fi
done

# --- Step 2: WAN interfaces without an address get one via dhclient ---
WAN_OK=()
for WAN in "${WAN_IFS[@]}"; do
    is_skipped "$WAN" && continue
    if [[ -z $(iface_ipv4 "$WAN") ]]; then
        if ! wait_carrier "$WAN" 5; then
            warn "WAN interface $WAN has no link, skipping it."
            continue
        fi
        request_dhcp "$WAN" || true
    fi
    if [[ -n $(iface_ipv4 "$WAN") ]]; then
        log "WAN $WAN: address $(iface_ipv4 "$WAN")"
        WAN_OK+=("$WAN")
    else
        warn "WAN interface $WAN has no IPv4 address, skipping it."
    fi
done
(( ${#WAN_OK[@]} > 0 )) || error "No WAN interface has an IPv4 address."
WAN_IFS=("${WAN_OK[@]}")
log "Usable WAN interfaces: ${WAN_IFS[*]}"

# --- Step 3: LAN addressing ---
while true; do
    SUBNET_INPUT=$(whiptail --title "LAN Subnet" --inputbox \
        "Enter the subnet (e.g. 192.168.1.0/24 or 10.2.0.0/16). Allowed: /8 to /30" \
        9 70 "192.168.1.0/24" 3>&1 1>&2 2>&3) || error "No subnet entered."
    SUBNET_INPUT=${SUBNET_INPUT// /}
    if [[ $SUBNET_INPUT =~ ^([0-9.]+)/([0-9]{1,2})$ ]]; then
        SUB_BASE=${BASH_REMATCH[1]}
        SUB_CIDR=$((10#${BASH_REMATCH[2]}))
        if valid_ipv4 "$SUB_BASE" && (( SUB_CIDR >= 8 && SUB_CIDR <= 30 )); then
            break
        fi
    fi
    whiptail --msgbox "Invalid subnet: $SUBNET_INPUT" 8 60
done

MASK=$(( (0xFFFFFFFF << (32 - SUB_CIDR)) & 0xFFFFFFFF ))
NET=$(( $(ip2int "$SUB_BASE") & MASK ))
BCAST=$(( NET | (~MASK & 0xFFFFFFFF) ))
LAN_SUBNET=$(int2ip "$NET")
LAN_NETMASK=$(int2ip "$MASK")
log "LAN subnet: $LAN_SUBNET/$SUB_CIDR (netmask $LAN_NETMASK)"

while true; do
    LAN_IP=$(whiptail --title "LAN IP Address" --inputbox \
        "Enter the IP address for the LAN ($LAN_IF):" 8 60 "$(int2ip $((NET + 1)))" \
        3>&1 1>&2 2>&3) || error "No LAN IP entered."
    LAN_IP=${LAN_IP// /}
    if valid_ipv4 "$LAN_IP"; then
        LAN_INT=$(ip2int "$LAN_IP")
        if (( (LAN_INT & MASK) == NET && LAN_INT != NET && LAN_INT != BCAST )); then
            break
        fi
    fi
    whiptail --msgbox "Invalid LAN IP for $LAN_SUBNET/$SUB_CIDR (not the network or broadcast address)." 8 70
done

DEF_START=$(( LAN_INT + 1 ))
DEF_END=$(( LAN_INT + 50 ))
(( DEF_END > BCAST - 1 )) && DEF_END=$(( BCAST - 1 ))

while true; do
    RANGE_INPUT=$(whiptail --title "DHCP Range" --inputbox \
        "Enter the DHCP range START-END (must be inside $LAN_SUBNET/$SUB_CIDR and must not contain $LAN_IP):" \
        9 70 "$(int2ip $DEF_START)-$(int2ip $DEF_END)" 3>&1 1>&2 2>&3) || error "No DHCP range entered."
    RANGE_INPUT=${RANGE_INPUT// /}
    if [[ $RANGE_INPUT =~ ^([0-9.]+)-([0-9.]+)$ ]]; then
        RS=${BASH_REMATCH[1]}
        RE=${BASH_REMATCH[2]}
        if valid_ipv4 "$RS" && valid_ipv4 "$RE"; then
            S=$(ip2int "$RS")
            E=$(ip2int "$RE")
            if (( (S & MASK) == NET && (E & MASK) == NET && S > NET && E < BCAST && S <= E )) \
               && (( LAN_INT < S || LAN_INT > E )); then
                break
            fi
        fi
    fi
    whiptail --msgbox "Invalid DHCP range. Both addresses must be inside $LAN_SUBNET/$SUB_CIDR, start must not exceed end, and the range must not contain $LAN_IP." 10 70
done
DHCP_START=$RS
DHCP_END=$RE
log "DHCP range: $DHCP_START - $DHCP_END"

while true; do
    DNS_SERVERS=$(whiptail --title "DNS Servers" --inputbox \
        "Enter DNS servers, comma separated (e.g. 8.8.8.8,8.8.4.4):" 8 60 "8.8.8.8,8.8.4.4" \
        3>&1 1>&2 2>&3) || error "No DNS servers entered."
    DNS_SERVERS=${DNS_SERVERS// /}
    valid_dns_list "$DNS_SERVERS" && break
    whiptail --msgbox "Invalid DNS list. Use comma separated IPv4 addresses." 8 60
done
DNS_SERVERS=${DNS_SERVERS//,/, }

# --- Step 4: apply LAN configuration ---
configure_lan_ethernet() {
    whiptail --title "Apply LAN configuration" --yesno \
        "The LAN address $LAN_IP/$SUB_CIDR will be set on $LAN_IF now. Connections through $LAN_IF will drop briefly. Continue?" \
        10 70 || error "Cancelled by user."

    local tmp
    tmp=$(mktemp) || error "Cannot create temporary file"
    {
        strip_iface_config "$LAN_IF"
        cat <<EOF

# BEGIN 1002xOPERATOR LAN $LAN_IF
auto $LAN_IF
iface $LAN_IF inet static
    address $LAN_IP
    netmask $LAN_NETMASK
# END 1002xOPERATOR LAN $LAN_IF
EOF
    } > "$tmp"
    cat "$tmp" > /etc/network/interfaces
    rm -f "$tmp"
    log "Saved LAN configuration to /etc/network/interfaces"

    ip -4 addr flush dev "$LAN_IF"
    ip addr add "$LAN_IP/$SUB_CIDR" dev "$LAN_IF" || error "Failed to set $LAN_IP on $LAN_IF"
    ip link set "$LAN_IF" up
    log "LAN interface $LAN_IF configured with $LAN_IP/$SUB_CIDR"
}

configure_lan_hotspot() {
    local ssid pw con tmp
    log "LAN interface $LAN_IF is WLAN. Creating access point via NetworkManager."
    read -rp "SSID for LAN WLAN: " ssid
    [[ -n $ssid ]] || error "SSID missing for LAN WLAN."
    read -rsp "Password for LAN WLAN (8-63 characters): " pw
    echo
    (( ${#pw} >= 8 && ${#pw} <= 63 )) || error "WPA2 password must be 8 to 63 characters."

    con="LAN-$ssid"
    nmcli con delete "$con" >/dev/null 2>&1 || true
    nmcli dev wifi hotspot ifname "$LAN_IF" con-name "$con" ssid "$ssid" password "$pw" \
        || error "Failed to create the access point."

    nmcli con modify "$con" ipv4.method manual ipv4.addresses "$LAN_IP/$SUB_CIDR" \
        ipv4.never-default yes ipv6.method disabled \
        || error "Failed to set the static address on the access point."
    nmcli con down "$con" >/dev/null 2>&1 || true
    nmcli con up "$con" || error "Failed to bring up the access point."

    tmp=$(mktemp) || error "Cannot create temporary file"
    strip_iface_config "$LAN_IF" > "$tmp"
    cat "$tmp" > /etc/network/interfaces
    rm -f "$tmp"
    log "Access point '$ssid' is up on $LAN_IF with $LAN_IP/$SUB_CIDR"
}

if iface_is_wlan "$LAN_IF"; then
    configure_lan_hotspot
else
    configure_lan_ethernet
fi

# --- Step 5: kernel settings (no sysctl binary needed) ---
cat > "$SYSCTL_DROPIN" <<'EOF'
net.ipv4.ip_forward=1
net.ipv4.conf.all.rp_filter=0
net.ipv4.conf.default.rp_filter=0
EOF
log "Wrote $SYSCTL_DROPIN (applied at boot)"

echo 1 > /proc/sys/net/ipv4/ip_forward                || error "Failed to enable IP forwarding"
echo 0 > /proc/sys/net/ipv4/conf/all/rp_filter        || error "Failed to set rp_filter (all)"
echo 0 > /proc/sys/net/ipv4/conf/default/rp_filter    || error "Failed to set rp_filter (default)"
log "IP forwarding and rp_filter settings applied"

# --- Step 6: NAT and forwarding ---
for WAN in "${WAN_IFS[@]}"; do
    iptables -t nat -C POSTROUTING -o "$WAN" -j MASQUERADE 2>/dev/null \
        || iptables -t nat -A POSTROUTING -o "$WAN" -j MASQUERADE \
        || error "NAT rule for $WAN failed"
    iptables -C FORWARD -i "$LAN_IF" -o "$WAN" -j ACCEPT 2>/dev/null \
        || iptables -A FORWARD -i "$LAN_IF" -o "$WAN" -j ACCEPT \
        || error "FORWARD rule LAN -> $WAN failed"
    iptables -C FORWARD -i "$WAN" -o "$LAN_IF" -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT 2>/dev/null \
        || iptables -A FORWARD -i "$WAN" -o "$LAN_IF" -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT \
        || error "FORWARD rule $WAN -> LAN failed"
    log "NAT and forwarding configured for $WAN"
done
netfilter-persistent save >/dev/null 2>&1 || error "Could not save firewall rules"

# --- Step 7: DHCP server ---
DHCPD_TMP=$(mktemp) || error "Cannot create temporary dhcpd config"
cat > "$DHCPD_TMP" <<EOF
authoritative;

subnet $LAN_SUBNET netmask $LAN_NETMASK {
    range $DHCP_START $DHCP_END;
    option routers $LAN_IP;
    option domain-name-servers $DNS_SERVERS;
}
EOF
install -m 644 "$DHCPD_TMP" /etc/dhcp/dhcpd.conf
rm -f "$DHCPD_TMP"
log "Wrote /etc/dhcp/dhcpd.conf"

DHCP_DEFAULTS=/etc/default/isc-dhcp-server
if grep -q '^INTERFACESv4=' "$DHCP_DEFAULTS" 2>/dev/null; then
    sed -i "s|^INTERFACESv4=.*|INTERFACESv4=\"$LAN_IF\"|" "$DHCP_DEFAULTS"
else
    echo "INTERFACESv4=\"$LAN_IF\"" >> "$DHCP_DEFAULTS"
fi

systemctl enable isc-dhcp-server >/dev/null 2>&1
systemctl restart isc-dhcp-server || error "Failed to restart the DHCP server (see: journalctl -u isc-dhcp-server)"
systemctl is-active --quiet isc-dhcp-server || error "DHCP server is not active after restart"
log "DHCP server is active and serving $LAN_IF"

# --- Summary ---
echo
log "=== Summary ==="
echo "  LAN:     $LAN_IF  $LAN_IP/$SUB_CIDR"
echo "  DHCP:    $DHCP_START - $DHCP_END"
echo "  DNS:     $DNS_SERVERS"
echo "  WAN:     ${WAN_IFS[*]}"
echo "  Backup:  $BACKUP_DIR"
log "Network configuration completed successfully."

# =========================
# Install and run check.sh (multi-WAN priority, failover, forwarding, UFW)
# =========================
CHECK_DST="/etc/1002xOPERATOR/dhcp/check.sh"
CHECK_SRC="$(dirname "$(readlink -f "$0")")/check.sh"
mkdir -p /etc/1002xOPERATOR/dhcp/settings || warn "Cannot create /etc/1002xOPERATOR/dhcp/settings"
if [[ $CHECK_SRC -ef $CHECK_DST ]]; then
    log "check.sh already in place at $CHECK_DST"
elif [[ -f $CHECK_SRC ]]; then
    install -m 755 "$CHECK_SRC" "$CHECK_DST" && log "Installed check.sh to $CHECK_DST" \
        || warn "Could not install check.sh to $CHECK_DST"
else
    warn "check.sh not found next to firstrun.sh ($CHECK_SRC)."
fi

echo
echo "=== Multi-WAN check ==="
read -rp "Type YES to run the multi-WAN check now: " CONFIRM
if [[ $CONFIRM == "YES" && -x $CHECK_DST ]]; then
    bash "$CHECK_DST"
else
    log "Check skipped. Run it later with: sudo bash $CHECK_DST"
fi

exit 0
