#!/bin/sh
# Run SQL from stdin in one backend, then print that backend's peak resident memory in kB.
# The backend reads its own pid first, so the script can watch /proc/<pid>/status until the backend exits.
output=$(mktemp)
{ printf 'SELECT pg_backend_pid();\n'; cat; printf 'SELECT pg_sleep(1);\n'; } |
  psql --no-psqlrc --quiet --tuples-only --no-align --username plugin_profile --dbname postgres > "$output" &
sleep 0.3
read -r pid < "$output"
peak=0
while [ -d "/proc/$pid" ]; do
  value=$(awk '/VmHWM/ { print $2 }' "/proc/$pid/status" 2>/dev/null)
  [ -n "$value" ] && peak=$value
  sleep 0.05
done
wait
rm -f "$output"
echo "$peak"
