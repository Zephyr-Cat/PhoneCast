#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "$0")/install.sh"

# Ignore Docker interface when eth0 holds the default route.
ip() {
  case "$*" in
    "-4 route get 1.1.1.1")
      echo "1.1.1.1 via 10.0.0.1 dev eth0 src 10.0.0.2 uid 0" ;;
    "-4 -o addr show")
      echo "2: docker0 inet 172.17.0.1/16 scope global docker0"
      echo "3: eth0 inet 10.0.0.2/24 scope global eth0"
      echo "4: eth1 inet 10.0.1.2/24 scope global eth1" ;;
    *) return 1 ;;
  esac
}

curl() {
  case "${!#}" in
    https://api.ipify.org) return 28 ;;
    https://checkip.amazonaws.com) echo '<html>unavailable</html>' ;;
    https://ipv4.icanhazip.com) echo '8.8.8.8' ;;
    *) return 1 ;;
  esac
}

detect_turn_addresses
[[ "$LOCAL_IP" == 10.0.0.2 && "$EXTERNAL_IP" == 8.8.8.8 ]]
for invalid in '' '255.1.1.1' '1.2.3.256' '01.2.3.4' '127.0.0.1' '192.168.1.1' '::1' $'8.8.8.8\ninvalid'; do
  if (parse_args cast.example.com --external-ip "$invalid") 2>/dev/null; then
    echo "Invalid public address accepted" >&2
    exit 1
  fi
done

curl() { return 28; }
EXTERNAL_IP=""
if detect_turn_addresses 2>/dev/null; then
  echo "Unexpected success without a public address" >&2
  exit 1
fi
parse_args cast.example.com --external-ip 1.1.1.1 --local-ip 10.0.1.2
detect_turn_addresses
[[ "$EXTERNAL_IP" == 1.1.1.1 && "$LOCAL_IP" == 10.0.1.2 ]]
LOCAL_IP=10.1.1.1
if detect_turn_addresses 2>/dev/null; then
  echo "Unbound local address accepted" >&2
  exit 1
fi

# Trailing CR from curl output.
LOCAL_IP=""
EXTERNAL_IP=""
MODE="https"
curl() {
  case "${!#}" in
    https://api.ipify.org) printf '8.8.8.8\r\n' ;;
    *) return 1 ;;
  esac
}
detect_turn_addresses
[[ "$LOCAL_IP" == 10.0.0.2 && "$EXTERNAL_IP" == 8.8.8.8 ]]

# HTTP mode skips public IP lookup unless --external-ip is set.
LOCAL_IP=""
EXTERNAL_IP=""
MODE="http"
curl() {
  echo "should not probe in http mode" >&2
  return 99
}
detect_turn_addresses
[[ "$LOCAL_IP" == 10.0.0.2 && -z "$EXTERNAL_IP" ]]

# Explicit --external-ip and --local-ip override auto-detection in HTTP mode.
LOCAL_IP=""
EXTERNAL_IP=""
parse_args --http --external-ip 1.1.1.1 --local-ip 10.0.1.2
detect_turn_addresses
[[ "$EXTERNAL_IP" == 1.1.1.1 && "$LOCAL_IP" == 10.0.1.2 ]]

# Coturn peer rules: HTTPS blocks RFC1918, pure LAN HTTP allows it.
MODE="https"
EXTERNAL_IP="8.8.8.8"
LOCAL_IP="10.0.0.2"
https_rules="$(render_coturn_peer_rules)"
grep -qx 'denied-peer-ip=192.168.0.0-192.168.255.255' <<< "$https_rules"
grep -qx 'denied-peer-ip=10.0.0.0-10.255.255.255' <<< "$https_rules"
grep -qx 'denied-peer-ip=172.16.0.0-172.31.255.255' <<< "$https_rules"
grep -qx 'denied-peer-ip=169.254.0.0-169.254.255.255' <<< "$https_rules"
grep -qx 'allowed-peer-ip=8.8.8.8' <<< "$https_rules"

MODE="http"
EXTERNAL_IP=""
LOCAL_IP="192.168.1.5"
lan_rules="$(render_coturn_peer_rules)"
! grep -qx 'denied-peer-ip=192.168.0.0-192.168.255.255' <<< "$lan_rules"
! grep -qx 'denied-peer-ip=10.0.0.0-10.255.255.255' <<< "$lan_rules"
! grep -qx 'denied-peer-ip=172.16.0.0-172.31.255.255' <<< "$lan_rules"
grep -qx 'denied-peer-ip=127.0.0.0-127.255.255.255' <<< "$lan_rules"
grep -qx 'denied-peer-ip=169.254.0.0-169.254.255.255' <<< "$lan_rules"
grep -qx 'allowed-peer-ip=192.168.1.5' <<< "$lan_rules"
echo "TURN address checks passed"
