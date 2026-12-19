#!/bin/bash

SERVER=${SERVER:-"db"}
FILE_NAME=${FILE_NAME:-"backup"}
FILE_PATH=${FILE_PATH:-"/opt/backup/"}
FILE_PATH="${FILE_PATH%/}/"
export FILE_PATH
CURRENT_DIR=$(dirname "$0")

BACKUPS_DISABLED=${BACKUPS_DISABLED:-"false"}

# The run's last line, for alerts: BACKUP_RESULT status=<succeeded|failed> databases=<n> failed=<n> [reason="..."]
result() { echo "BACKUP_RESULT status=$1 databases=$2 failed=$3${4:+ reason=\"$4\"}"; }
fail_run() { echo "Error: $1" 1>&2; result failed 0 0 "$1"; exit 1; }

if [ -z ${BUCKET_NAME} ] ; then
  echo "BUCKET_NAME is not set, exiting." 1>&2;
  result failed 0 0 "BUCKET_NAME is not set"
  exit 1;
fi
[[ ${MYSQL_CONCURRENCY:-1} =~ ^[1-9][0-9]*$ ]] || fail_run "MYSQL_CONCURRENCY is not a number"
[[ ${DUMP_TIMEOUT_MINUTES:-1} =~ ^[1-9][0-9]*$ ]] || fail_run "DUMP_TIMEOUT_MINUTES is not a number"
[[ ${DB_REQUIRE_TABLE} =~ ^[A-Za-z0-9_$]*$ ]] || fail_run "DB_REQUIRE_TABLE is not a table name"
[ "${MYSQL_AUTH:-password}" == "password" ] || [ "${MYSQL_AUTH}" == "iam" ] || fail_run "MYSQL_AUTH is not iam or password"
[ "${MYSQL_AUTH}" != "iam" ] || [ -n "${AWS_REGION}" ] || fail_run "MYSQL_AUTH=iam needs AWS_REGION"

WORK_DIR=$(mktemp -d)
trap 'rm -rf "$WORK_DIR"' EXIT
touch "$WORK_DIR/results" "$WORK_DIR/failed"

while [[ "$S3_PREFIX" == /* ]]; do S3_PREFIX="${S3_PREFIX#/}"; done
while [[ "$S3_PREFIX" == */ ]]; do S3_PREFIX="${S3_PREFIX%/}"; done
S3_PREFIX="${S3_PREFIX:+${S3_PREFIX}/}"

if [ -z "${S3_PREFIX}" ] ; then
  echo "S3_PREFIX is not set, backups will be stored in the root of the bucket."
else
  echo "S3_PREFIX is set to ${S3_PREFIX}";
fi
export S3_PREFIX

urlencode() {
  python3 -c 'import sys, urllib.parse; print(urllib.parse.quote(sys.argv[1], safe=""))' "$1"
}

S3_TAGGING=""
if [ -n "${S3_TAG_KEY}" ] ; then
  S3_TAGGING="$(urlencode "$S3_TAG_KEY")=$(urlencode "$S3_TAG_VALUE")"
  echo "Backups will be tagged with ${S3_TAG_KEY}=${S3_TAG_VALUE}"
elif [ -n "${S3_TAG_VALUE}" ] ; then
  echo "S3_TAG_VALUE is set without S3_TAG_KEY, backups will not be tagged." 1>&2;
fi
export S3_TAGGING

if [ $BACKUPS_DISABLED == 'TRUE' ] || [ $BACKUPS_DISABLED == 'true' ]
then
  echo "No backups since BACKUPS_DISABLED is set to $BACKUPS_DISABLED ."
  result succeeded 0 0 "BACKUPS_DISABLED is set"
  exit 0
fi

MYSQL_PORT=${MYSQL_PORT:-3306}
MYSQL_CONCURRENCY=${MYSQL_CONCURRENCY:-1}
LOGIN_RETRY_SECONDS=${LOGIN_RETRY_SECONDS:-30}
export MYSQL_PORT

# Prints a password for one connection: MYSQL_PASSWORD, or with MYSQL_AUTH=iam an RDS IAM token, valid 15 minutes
mysql_password() {
  if [ "${MYSQL_AUTH}" == "iam" ] ; then
    aws rds generate-db-auth-token --hostname "$SERVER" --port "$MYSQL_PORT" --username "$MYSQL_USERNAME" --region "$AWS_REGION"
  else
    echo "$MYSQL_PASSWORD"
  fi
}

# RDS can refuse a valid IAM token (an internal error), so with MYSQL_AUTH=iam a refused login is retried with a new one
login_refused() { [ "${MYSQL_AUTH}" == "iam" ] && grep -q '1045' "$1"; }

run_mysql_backup() {
  local database=$1 errors try status password
  errors=$(mktemp)
  echo "Step 1. Mysqldump"
  for try in 1 2 3; do
    password=$(mysql_password) || { echo "Error: couldn't get an RDS IAM token." 1>&2; rm -f "$errors"; return 1; }
    status=0
    MYSQL_PASSWORD="$password" "$CURRENT_DIR/mysql/mysql-backup.sh" "$MYSQL_USERNAME" "" "$SERVER" "$database" "$FILE_NAME" "$FILE_PATH" 2> "$errors" || status=$?
    cat "$errors" 1>&2
    [ "$status" -ne 0 ] && [ "$try" -lt 3 ] && login_refused "$errors" || break
    echo "Login refused, retrying with a new token in ${LOGIN_RETRY_SECONDS}s." 1>&2
    sleep "$LOGIN_RETRY_SECONDS"
  done
  rm -f "$errors"
  if [ "$status" -ne 0 ] ; then
    echo "MYSQL dump failed, skipping upload and cleanup." 1>&2;
    return 1
  fi

  echo "Step 2. Saving to S3"
  if ! "$CURRENT_DIR/mysql/backup.sh" "$FILE_NAME" "$BUCKET_NAME" ; then
    echo "MYSQL upload failed, skipping cleanup." 1>&2;
    return 1
  fi

  echo "Step 3. Cleaning it up"
  "$CURRENT_DIR/mysql/clean.sh" "$FILE_NAME"
  return 0
}

list_mysql_databases() {
  local query tls=() errors try listing password status=0
  query="SELECT schema_name FROM information_schema.schemata WHERE schema_name NOT IN ('mysql', 'sys', 'information_schema', 'performance_schema')"
  [ -z "${DB_REQUIRE_TABLE}" ] || query="SELECT table_schema FROM information_schema.tables WHERE table_name = '${DB_REQUIRE_TABLE}'
    AND table_schema NOT IN ('mysql', 'sys', 'information_schema', 'performance_schema')"
  [ -z "${MYSQL_SSL_CA}" ] || tls=(--ssl-ca="${MYSQL_SSL_CA}" --ssl-verify-server-cert)
  errors=$(mktemp)
  for try in 1 2 3; do
    password=$(mysql_password) || { echo "Error: couldn't get an RDS IAM token." 1>&2; rm -f "$errors"; return 1; }
    status=0
    listing=$(MYSQL_PWD="$password" mysql -h "$SERVER" --port="$MYSQL_PORT" "${tls[@]}" --user="$MYSQL_USERNAME" -N -B -e "$query ORDER BY 1" 2> "$errors") || status=$?
    cat "$errors" 1>&2
    [ "$status" -ne 0 ] && [ "$try" -lt 3 ] && login_refused "$errors" || break
    sleep "$LOGIN_RETRY_SECONDS"
  done
  rm -f "$errors"
  [ "$status" -eq 0 ] || return 1
  if [ -n "${DB_EXCLUDE}" ] && [ -n "$listing" ] ; then
    grep -vxF -f <(tr ',' '\n' <<< "${DB_EXCLUDE}" | sed '/^$/d') <<< "$listing" || true
  else
    echo "$listing"
  fi
}

# <log>: the line of a failed backup's log that says why
failure_reason() {
  local reason
  reason=$(grep -m1 -E 'Got error|ERROR [0-9]+|timed out|IAM token|Upload failed|Failed to compute|compress' "$1")
  echo "${reason:-see the log}"
}

# <index> <database> <all>: backs up one database, its log to WORK_DIR/<index>.log and its RESULT line to <index>.result
backup_job() {
  local index=$1 database=$2 all=$3 log="$WORK_DIR/$1.log" prefix="$S3_PREFIX" outcome
  printf '%s\n' "$database" > "$WORK_DIR/$index.name"
  [ -z "$all" ] || prefix="${S3_PREFIX}${database}/"
  if ( if [ -n "$all" ] ; then
         mkdir -p "${FILE_PATH}${database}" || exit 1
         export FILE_PATH="${FILE_PATH}${database}/" S3_PREFIX="$prefix"
       fi
       run_mysql_backup "$database" ) > "$log" 2>&1 ; then
    if grep -q "No changes since last upload" "$log" ; then outcome=unchanged; else outcome=uploaded; fi
    echo "RESULT $database ok $outcome s3://$BUCKET_NAME/${prefix}${FILE_NAME}.tar.gz" > "$WORK_DIR/$index.result"
  else
    echo "RESULT $database failed $(failure_reason "$log")" > "$WORK_DIR/$index.result"
    touch "$WORK_DIR/$index.failed"
  fi
}

# <index>: prints a finished job's log, each line prefixed with its database, then its RESULT line
print_job() {
  DATABASE=$(cat "$WORK_DIR/$1.name") awk '{ print ENVIRON["DATABASE"] ": " $0 }' "$WORK_DIR/$1.log"
  cat "$WORK_DIR/$1.result"
  cat "$WORK_DIR/$1.result" >> "$WORK_DIR/results"
  [ ! -f "$WORK_DIR/$1.failed" ] || cat "$WORK_DIR/$1.name" >> "$WORK_DIR/failed"
}

# <all> <database>...: backs up the databases, MYSQL_CONCURRENCY at a time
run_mysql_backups() {
  local all=$1 index=0 pid
  declare -A jobs
  shift
  for database in "$@"; do
    index=$((index + 1))
    backup_job "$index" "$database" "$all" &
    jobs[$!]=$index
    if [ ${#jobs[@]} -ge "$MYSQL_CONCURRENCY" ] ; then
      wait -n -p pid; print_job "${jobs[$pid]}"; unset "jobs[$pid]"
    fi
  done
  while [ ${#jobs[@]} -gt 0 ] ; do
    wait -n -p pid; print_job "${jobs[$pid]}"; unset "jobs[$pid]"
  done
}

run_mongo_backup() {
  echo "Step 1: Mongodump"
  if ! bash "$CURRENT_DIR/mongodb/mongo-backup.sh" ; then
    echo "Mongo dump failed, skipping upload and cleanup." 1>&2;
    return 1
  fi

  echo "Step 2: Saving to S3"
  if ! bash "$CURRENT_DIR/mongodb/s3.sh" ; then
    echo "Mongo upload failed, skipping cleanup." 1>&2;
    return 1
  fi

  echo "Step 3. Cleaning it up"
  bash "$CURRENT_DIR/mongodb/clean.sh"
  return 0
}

if [ -n "${DB_NAME}" ] || [ -n "${MYSQL_USERNAME}" ] ; then
  if [ "${MYSQL_AUTH}" == "iam" ] && [ -z "${MYSQL_SSL_CA}" ] ; then
    MYSQL_SSL_CA="$WORK_DIR/rds-ca.pem"
    curl -sSf --retry 3 -o "$MYSQL_SSL_CA" "https://truststore.pki.rds.amazonaws.com/$AWS_REGION/$AWS_REGION-bundle.pem" \
      || fail_run "couldn't download the RDS CA bundle for $AWS_REGION"
  fi
  export MYSQL_SSL_CA
fi

if [ -n "${DB_NAME}" ] && [ -n "${SERVER}" ] ; then

  echo "MYSQL BACKUP"
  echo "============"

  run_mysql_backups "" "$DB_NAME"
  if [ ! -s "$WORK_DIR/failed" ] ; then
    echo "Done MYSQL $DB_NAME"
  else
    BACKUP_FAILED=true
  fi

elif [ -n "${MYSQL_USERNAME}" ] && [ -n "${SERVER}" ] ; then

  echo "MYSQL BACKUP (all databases)"
  echo "============================"

  listing=$(list_mysql_databases) || fail_run "couldn't list the databases on $SERVER"
  databases=()
  [ -z "$listing" ] || mapfile -t databases <<< "$listing"
  [ ${#databases[@]} -gt 0 ] || fail_run "no databases to back up on $SERVER"
  echo "Backing up ${#databases[@]} databases, $MYSQL_CONCURRENCY at a time"
  run_mysql_backups all "${databases[@]}"
  if [ -s "$WORK_DIR/failed" ] ; then
    BACKUP_FAILED=true
  else
    echo "Done MYSQL"
  fi

fi;

if ! [ -z ${MONGODB_URI} ] ; then 

  echo "MONGO BACKUP"
  echo "============"

  if run_mongo_backup ; then
    echo "Done Mongo"
    echo "RESULT mongo ok uploaded s3://$BUCKET_NAME/${S3_PREFIX}mongo-backup/mongobackup.tar.gz" | tee -a "$WORK_DIR/results"
  else
    BACKUP_FAILED=true
    echo "RESULT mongo failed see the log" | tee -a "$WORK_DIR/results"
    echo mongo >> "$WORK_DIR/failed"
  fi

fi;

total=$(grep -c . "$WORK_DIR/results")
if [ "$BACKUP_FAILED" == "true" ] ; then
  echo "One or more backups failed." 1>&2;
  result failed "$total" "$(grep -c . "$WORK_DIR/failed")" "not backed up: $(paste -sd ' ' "$WORK_DIR/failed")"
  exit 1
fi

echo "Done with all backups"
result succeeded "$total" 0
