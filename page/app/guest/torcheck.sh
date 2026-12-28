#!/bin/sh
# cn-torvm (guest): is this VM's network Tor? Asks check.torproject.org.
R="$(curl -fsS --max-time 90 https://check.torproject.org/api/ip 2>/dev/null)" || { echo "torcheck: no answer (Tor may still be starting; the VM has no other network)"; exit 2; }
case "$R" in
  *'"IsTor":true'*) echo "torcheck: this is Tor. Exit address: $(printf '%s' "$R" | sed -n 's/.*"IP":"\([^"]*\)".*/\1/p')" ;;
  *) echo "torcheck: THIS IS NOT TOR. Stop using this VM and tell the operator. ($R)"; exit 1 ;;
esac
