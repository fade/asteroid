#!/bin/sh
# SPDX-License-Identifier: AGPL-3.0-or-later
set -eu

refuse() {
    printf '%s\n' "$1" >&2
    exit 2
}

xml_escape() {
    remaining=$1
    while [ -n "$remaining" ]; do
        char=${remaining%"${remaining#?}"}
        remaining=${remaining#?}
        case "$char" in
            '&') printf '&amp;' ;;
            '<') printf '&lt;' ;;
            '>') printf '&gt;' ;;
            *) printf '%s' "$char" ;;
        esac
    done
}

[ "$#" -eq 1 ] || refuse "Usage: configure-icecast TEMPLATE"
password=${ICECAST_ADMIN_PASSWORD-}
user=${ICECAST_ADMIN_USER-admin}
[ -n "$password" ] || refuse "ICECAST_ADMIN_PASSWORD must be set"
case "$user" in
    ''|*:*|*[[:cntrl:]]*) refuse "Invalid Icecast admin credential configuration" ;;
esac
case "$password" in
    *[[:cntrl:]]*) refuse "Invalid Icecast admin credential configuration" ;;
esac
escaped_user=$(xml_escape "$user")
escaped_password=$(xml_escape "$password")
user_count=0
password_count=0
while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
        *'__ICECAST_ADMIN_USER__'*)
            user_count=$((user_count + 1))
            printf '%s%s%s\n' "${line%%__ICECAST_ADMIN_USER__*}" \
                "$escaped_user" "${line#*__ICECAST_ADMIN_USER__}"
            ;;
        *'__ICECAST_ADMIN_PASSWORD__'*)
            password_count=$((password_count + 1))
            printf '%s%s%s\n' "${line%%__ICECAST_ADMIN_PASSWORD__*}" \
                "$escaped_password" "${line#*__ICECAST_ADMIN_PASSWORD__}"
            ;;
        *) printf '%s\n' "$line" ;;
    esac
done < "$1"
[ "$user_count" -eq 1 ] && [ "$password_count" -eq 1 ] ||
    refuse "Icecast template must contain one admin user and password marker"
