#!/usr/bin/env bash
# Runs supabase/test/app_distribution_test.sql on a throwaway Postgres 17 in
# Docker. The container is always removed, pass or fail.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
script="$root/supabase/app_distribution.sql"
name="app-distribution-sql-test-$$"

# `init` copies the script into an app's migrations with the bucket literal
# replaced, so the default name must appear once, as that literal: anywhere
# else (a comment, a policy name) it would be left behind, or replaced where
# it should not be.
if [ "$(grep -o downloads_app "$script" | wc -l)" != 1 ] || ! grep -q "'downloads_app'" "$script"; then
  echo "supabase/app_distribution.sql must name the bucket once, as 'downloads_app'" >&2
  exit 1
fi

trap 'docker rm -f "$name" >/dev/null 2>&1 || true' EXIT

docker run -d --name "$name" -e POSTGRES_PASSWORD=postgres postgres:17-alpine >/dev/null
# docker cp, not a bind mount: no SELinux relabelling of the checkout.
docker cp "$root/supabase" "$name:/work"
# The script as `init` writes it for another bucket.
sed "s/'downloads_app'/'release_builds'/" "$script" | docker exec -i "$name" sh -c 'cat > /work/renamed.sql'

# The image's init runs a temporary server on the socket only; TCP answering
# means the real one is up.
for _ in $(seq 60); do
  if docker exec "$name" pg_isready -q -h 127.0.0.1 -U postgres; then
    break
  fi
  sleep 1
done

# Each pass in a new database: with the default grants of older Supabase
# projects and the script as shipped, then without the grants, like new
# projects, and with the bucket renamed.
for pass in "on downloads_app app_distribution.sql" "off release_builds renamed.sql"; do
  read -r grants bucket file <<<"$pass"
  docker exec "$name" createdb -h 127.0.0.1 -U postgres "grants_$grants"
  docker exec "$name" psql -X -q -h 127.0.0.1 -U postgres -v ON_ERROR_STOP=1 \
    -v default_grants="$grants" -v bucket="$bucket" -v script="/work/$file" \
    -v private_script=/work/app_distribution_private_channels.sql \
    -d "grants_$grants" -f /work/test/app_distribution_test.sql
done
