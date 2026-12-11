#!/bin/sh
# 教材用の DB 初期化（solution）：スーパーユーザー postgres はネットワーク越しにログインできないようにする。
# 管理作業はコンテナの中から Unix ソケットで行う（docker compose exec db psql -U postgres）。
# 初期化の後に PostgreSQL が再起動するときに、この pg_hba.conf が読まれる。
hba="${PGDATA}/pg_hba.conf"
{
  echo "# [solution] superuser login over the network is rejected (local socket only)"
  echo "host    all    postgres    all    reject"
  cat "$hba"
} > "${hba}.new" && mv "${hba}.new" "$hba" || exit 1
