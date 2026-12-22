#!/usr/bin/env bash
set -euo pipefail
docker compose up -d db
echo ">>> ждём готовности БД..."
until docker compose exec -T db pg_isready -U postgres -d mlbench >/dev/null 2>&1; do sleep 2; done
docker compose exec -u postgres db env \
  PGHOST=localhost PGUSER=postgres PGPASSWORD=postgres PGDATABASE=mlbench \
  //usr/local/bin/init-madlib.sh