#!/bin/sh
set -eu
test "$(id -u)" = 0
printf '%s' "$MESSAGE" > /usr/local/share/dockair-feature-proof
cat > /usr/local/bin/dockair-proof <<'TOOL'
#!/bin/sh
cat /usr/local/share/dockair-feature-proof
TOOL
chmod 755 /usr/local/bin/dockair-proof
