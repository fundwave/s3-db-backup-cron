#!/bin/bash

set -e

MYSQL_USERNAME=${1}
MYSQL_PASSWORD=${2:-$MYSQL_PASSWORD}
SERVER=${3:-'db'}
DATABASE=${4}
FILENAME=${5:-'backup'}
FILE_PATH=${6:-'/opt/backup/'}

rm -f "${FILE_PATH}${FILENAME}.sql" "${FILE_PATH}${FILENAME}.tar.gz"

# MYSQLDUMP_OPTIONS is split on spaces on purpose: it holds several options
read -ra EXTRA_OPTIONS <<< "${MYSQLDUMP_OPTIONS}"
TLS_OPTIONS=()
[ -n "${MYSQL_SSL_CA}" ] && TLS_OPTIONS=(--ssl-ca="${MYSQL_SSL_CA}" --ssl-verify-server-cert)
TIMEOUT=()
[ -n "${DUMP_TIMEOUT_MINUTES}" ] && TIMEOUT=(timeout "${DUMP_TIMEOUT_MINUTES}m")

STATUS=0
# The password goes in the environment, not the command line, where any process could read it
MYSQL_PWD="${MYSQL_PASSWORD}" "${TIMEOUT[@]}" mysqldump -h "${SERVER}" --port="${MYSQL_PORT:-3306}" "${TLS_OPTIONS[@]}" --skip-dump-date --single-transaction --quick \
  --user="${MYSQL_USERNAME}" "${EXTRA_OPTIONS[@]}" -- "${DATABASE}" > "${FILE_PATH}${FILENAME}.sql" || STATUS=$?
if [ "$STATUS" -eq 124 ] && [ -n "${DUMP_TIMEOUT_MINUTES}" ] ; then
  echo "Error: mysqldump timed out after ${DUMP_TIMEOUT_MINUTES}m." 1>&2; exit 1;
fi
[ "$STATUS" -eq 0 ] || { echo "Error: Failed to backup mysql database." 1>&2; exit 1; }

echo "Done backing up the database to a file."
echo "Starting compression..."
tar czf "${FILE_PATH}${FILENAME}.tar.gz" "${FILE_PATH}${FILENAME}.sql" || { echo "Error: Failed to compress the backup file." 1>&2; exit 1; }
echo "Done compressing the backup file."
