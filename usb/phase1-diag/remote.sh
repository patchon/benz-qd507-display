#!/bin/sh
# Client for gemn_auto.sh's remote shell. Run on a PC whose Wi-Fi is joined to
# the car hotspot. Sends the token, the commands and "exit"; prints the output.
#
# usage: sh usb/phase1-diag/remote.sh 'commands'
# The token is in usb/secrets/remote_token (gitignored; the same file goes on
# the stick as remote_token). -w 30: a command silent for 30 s is cut off.

TOKEN_FILE="${REMOTE_TOKEN_FILE:-${0%/*}/../secrets/remote_token}"
token=$(tr -d ' \r\n' < "$TOKEN_FILE") || exit 2
{ echo "$token"; printf '%s\n' "$1"; echo exit; } |
	nc -w 30 "${REMOTE_ADDR:-192.168.0.1}" "${REMOTE_PORT:-5299}"
