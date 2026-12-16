psql -d postgres -f generate_schema_migration.sql 2>&1 \
  | sed -n 's/^psql:.*NOTICE:  //p; s/^NOTICE:  //p' \
  > migration.sql

