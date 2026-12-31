#!/bin/sh

# Generate icecast.xml from base config
# - Substitute hostname (defaults to localhost for dev)
# - If ICECAST_ENABLE_YP=true, insert YP directory blocks

set -eu
umask 077
config=$(mktemp /etc/icecast-config.XXXXXX)
trap 'rm -f "$config"' 0
trap 'exit 1' 1 2 15

# Keep credential values out of command arguments and public temporary files.
/usr/local/bin/configure-icecast /etc/icecast-base.xml > "$config"
mv "$config" /etc/icecast.xml
unset ICECAST_ADMIN_PASSWORD ICECAST_ADMIN_USER

# Set hostname (defaults to localhost if not specified)
ICECAST_HOSTNAME=${ICECAST_HOSTNAME:-localhost}
echo "Icecast hostname: $ICECAST_HOSTNAME"
sed -i "s|<hostname>localhost</hostname>|<hostname>$ICECAST_HOSTNAME</hostname>|" /etc/icecast.xml

if [ "${ICECAST_ENABLE_YP:-false}" = "true" ]; then
    echo "YP directory publishing ENABLED"
    # Insert YP config before closing </icecast> tag
    # Use sed with a temp file to handle multi-line insertion
    head -n -1 /etc/icecast.xml > "$config"
    cat /etc/icecast-yp-snippet.xml >> "$config"
    echo "</icecast>" >> "$config"
    mv "$config" /etc/icecast.xml
else
    echo "YP directory publishing DISABLED (dev mode)"
fi

# Start icecast
exec icecast -c /etc/icecast.xml
