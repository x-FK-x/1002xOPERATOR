#!/bin/bash

awk '
/^lease /          { ip=$2; mac="-"; host="-"; state="-"; ends="-" }
/hardware ethernet/ { gsub(/;/, "", $3); mac=$3 }
/client-hostname/   { gsub(/[";]/, "", $2); host=$2 }
/binding state/     { gsub(/;/, "", $3); state=$3 }
/ends /             { gsub(/;/, "", $4); ends=$3" "$4 }
/^}/                { if (ip) l[ip] = ip "\t" mac "\t" host "\t" state "\t" ends; ip="" }
END                 { for (i in l) print l[i] }
' /var/lib/dhcp/dhcpd.leases | sort -V | (echo -e "IP\tMAC\tHOSTNAME\tSTATE\tEXPIRES"; cat) | column -t -s $'\t'
