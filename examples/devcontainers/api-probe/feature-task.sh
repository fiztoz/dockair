#!/bin/sh
set -eu
{
    printf '%s\n' '__DOCKAIR_CHALLENGE__' "$(id -u)" "$(id -un)" "$(uname -m)" "$PWD"
    cat /usr/local/share/dockair-order/sequence /usr/local/share/dockair-order/consumer
} > "$1"
