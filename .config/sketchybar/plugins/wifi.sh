#!/usr/bin/env sh

# Prefer the primary IPv4 address, with IPv6 as a fallback. A secondary
# utun alone isn't evidence that the default connection is a VPN.
network="$(scutil --nwi 2>/dev/null | awk '
  $2 == ":" && $3 == "flags" { interface = $1 }
  $1 == "address" && $2 == ":" && interface != "" {
    print interface, $3
    exit
  }')"
case "$network" in
  utun*|ppp*|ipsec*) icon= label=VPN ;;
  '') icon= label='Not Connected' ;;
  *)
    # A split-tunnel VPN may leave the primary interface unchanged.
    case "$(scutil --nc list 2>/dev/null)" in
      *'(Connected)'*) icon= label=VPN ;;
      *) icon= label=${network#* } ;;
    esac
    ;;
esac
sketchybar --set "$NAME" icon="$icon" label="$label"
