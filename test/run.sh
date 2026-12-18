#!/bin/bash
# Runs script.sh in the image against MariaDB over verified TLS, with aws, curl and mongodump stubbed.
# Usage: test/run.sh [image]. Without an image it builds one from the repo. Needs docker and openssl.
set -u

REPO=$(cd "$(dirname "$0")/.." && pwd)
IMAGE=${1:-}
NET=backup-test-$$
DB=backup-test-db-$$
TMP=$(mktemp -d)
CERTS=$TMP/certs S3=$TMP/s3
FAILURES=0

cleanup() {
  docker rm -f "$DB" >/dev/null 2>&1
  docker network rm "$NET" >/dev/null 2>&1
  docker run --rm -v "$TMP:/tmp/t" alpine rm -rf /tmp/t/s3 >/dev/null 2>&1
  rm -rf "$TMP"
}
trap cleanup EXIT

if [ -z "$IMAGE" ]; then
  IMAGE=s3-db-backup-cron:test
  docker build -q -t "$IMAGE" "$REPO" >/dev/null || { echo "image build failed"; exit 1; }
fi

pass() { echo "  ok: $1"; }
fail() { echo "  FAIL: $1"; FAILURES=$((FAILURES + 1)); }
# <description> <regex>: the last run's output has a line matching regex
expect() { if grep -qE "$2" <<< "$OUT"; then pass "$1"; else fail "$1"; fi; }
# <description> <regex>: the last run's output has no line matching regex
reject() { if grep -qE "$2" <<< "$OUT"; then fail "$1"; else pass "$1"; fi; }
dump() { tar -xzOf "$S3/bucket/backups/$1/backup.tar.gz"; }

mkdir -p "$CERTS" "$S3"
openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj /CN=testca -keyout "$CERTS/ca.key" -out "$CERTS/ca.pem" 2>/dev/null
openssl req -newkey rsa:2048 -nodes -subj "/CN=$DB" -keyout "$CERTS/key.pem" -out "$CERTS/csr" 2>/dev/null
openssl x509 -req -in "$CERTS/csr" -CA "$CERTS/ca.pem" -CAkey "$CERTS/ca.key" -CAcreateserial -days 1 \
  -extfile <(echo "subjectAltName=DNS:$DB") -out "$CERTS/cert.pem" 2>/dev/null
chmod 644 "$CERTS"/*

# A long token with URL-encoded characters, like a real RDS IAM token
TOKEN="$DB:3306/?Action=connect&DBUser=backup&X-Amz-Security-Token=$(head -c 900 /dev/zero | tr '\0' 'A')%2F%3D"

docker network create "$NET" >/dev/null
docker run -d --name "$DB" --network "$NET" -v "$CERTS:/certs:ro" -e MARIADB_ROOT_PASSWORD=root mariadb:11.8 \
  --ssl-cert=/certs/cert.pem --ssl-key=/certs/key.pem --ssl-ca=/certs/ca.pem >/dev/null
SQL="docker exec -i $DB mariadb --skip-ssl -uroot -proot"
for _ in $(seq 90); do $SQL -e 'SELECT 1' >/dev/null 2>&1 && break; sleep 1; done
$SQL <<SQL || { echo "database setup failed"; exit 1; }
CREATE USER backup@'%' IDENTIFIED BY '$TOKEN' REQUIRE SSL;
CREATE USER app@'%' IDENTIFIED BY 'app-password';
GRANT SELECT, SHOW VIEW, TRIGGER, EVENT, SHOW CREATE ROUTINE ON *.* TO backup@'%', app@'%';
CREATE DATABASE team_a; USE team_a;
CREATE SEQUENCE s; CREATE TABLE fund (id INT PRIMARY KEY DEFAULT nextval(s), name VARCHAR(20), b VARBINARY(4));
INSERT INTO fund (name, b) VALUES ('abc', 0x00FF10AB);
CREATE PROCEDURE p() SELECT 1; CREATE EVENT e ON SCHEDULE EVERY 1 DAY DO SELECT 1;
CREATE DATABASE team_b; CREATE TABLE team_b.fund (id INT);
CREATE DATABASE \`team c\`; CREATE TABLE \`team c\`.fund (id INT);
CREATE DATABASE settings; CREATE TABLE settings.config (id INT);
CREATE DATABASE team_x; CREATE TABLE team_x.fund (id INT);
SQL

# [docker run options]: runs script.sh with the IAM all-databases settings, which the options can override
run() {
  OUT=$(docker run --rm --network "$NET" -v "$REPO/test/stub:/stub:ro" -v "$CERTS:/certs:ro" -v "$S3:/s3" \
    -e PATH=/stub:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin -e TOKEN="$TOKEN" -e LOGIN_RETRY_SECONDS=1 \
    -e BUCKET_NAME=bucket -e S3_PREFIX=backups -e S3_TAG_KEY=BACKUP_TYPE -e S3_TAG_VALUE=mariadb \
    -e SERVER="$DB" -e MYSQL_USERNAME=backup -e MYSQL_AUTH=iam -e AWS_REGION=us-west-2 \
    -e MYSQLDUMP_OPTIONS="--routines --events --hex-blob --skip-add-locks --default-character-set=utf8mb4" \
    -e DB_REQUIRE_TABLE=fund -e DB_EXCLUDE=team_x "$@" "$IMAGE" bash /opt/backup/script.sh 2>&1)
  STATUS=$?
  TOKENS=$(wc -l < "$S3/tokens.log" | tr -d ' ')
  : > "$S3/tokens.log"
}
exit_code() { if [ "$STATUS" -eq "$1" ]; then pass "exits $1"; else fail "exits $1, got $STATUS"; fi; }

echo "IAM, all databases, 2 at a time"
: > "$S3/tokens.log"
run -e MYSQL_CONCURRENCY=2
exit_code 0
if [ "$TOKENS" -eq 4 ]; then pass "a token for the listing and each dump"; else fail "4 tokens, got $TOKENS"; fi
expect "backs up 3 databases" '^Backing up 3 databases, 2 at a time$'
for db in team_a team_b "team c"; do
  expect "$db uploaded" "^RESULT $db ok uploaded s3://bucket/backups/$db/backup.tar.gz$"
done
reject "skips a database without the required table" '^RESULT settings '
reject "skips an excluded database" '^RESULT team_x '
expect "summary" '^BACKUP_RESULT status=succeeded databases=3 failed=0$'
if grep -q 'BACKUP_TYPE=mariadb' "$S3/bucket/backups/team_a/backup.tar.gz.meta"; then pass "tagged"; else fail "tagged"; fi
if [ "$(dump team_a | grep -c '^LOCK TABLES')" -eq 0 ]; then pass "no LOCK TABLES"; else fail "no LOCK TABLES"; fi
if dump team_a | grep -q 'CREATE.*PROCEDURE'; then pass "routines dumped"; else fail "routines dumped"; fi
if dump team_a | grep -q 'CREATE.*EVENT'; then pass "events dumped"; else fail "events dumped"; fi
if dump team_a | grep -q '0x00FF10AB'; then pass "binary as hex"; else fail "binary as hex"; fi

echo "Rerun without changes"
run -e MYSQL_CONCURRENCY=2
exit_code 0
for db in team_a team_b "team c"; do expect "$db unchanged" "^RESULT $db ok unchanged "; done

echo "Refused tokens are retried"
run -e REFUSE="1 3"
exit_code 0
expect "says it retries" 'Login refused, retrying with a new token'
expect "summary" '^BACKUP_RESULT status=succeeded databases=3 failed=0$'

echo "Listing refused 3 times"
run -e REFUSE="1 2 3"
exit_code 1
expect "summary" '^BACKUP_RESULT status=failed databases=0 failed=0 reason="couldn.t list the databases on '

echo "One database at a time out"
$SQL -e "CREATE DATABASE slow; CREATE TABLE slow.fund (id INT); INSERT INTO slow.fund VALUES (1);"
docker exec -d "$DB" mariadb --skip-ssl -uroot -proot -e "LOCK TABLES slow.fund WRITE; SELECT SLEEP(150);"
sleep 2
run -e DUMP_TIMEOUT_MINUTES=1 -e MYSQL_CONCURRENCY=3 -e DB_EXCLUDE=team_x,team_b
exit_code 1
expect "slow failed" '^RESULT slow failed Error: mysqldump timed out after 1m\.$'
expect "others still backed up" '^RESULT team_a ok '
expect "summary" '^BACKUP_RESULT status=failed databases=3 failed=1 reason="not backed up: slow"$'
$SQL -e "DROP DATABASE slow;"

echo "Password, one database"
run -e MYSQL_AUTH= -e MYSQL_USERNAME=app -e MYSQL_PASSWORD=app-password -e MYSQL_SSL_CA=/certs/ca.pem -e DB_NAME=team_b -e S3_PREFIX=single
exit_code 0
expect "uploaded" '^RESULT team_b ok uploaded s3://bucket/single/backup.tar.gz$'
expect "done message" '^Done MYSQL team_b$'
expect "summary" '^BACKUP_RESULT status=succeeded databases=1 failed=0$'

echo "Password, wrong password"
run -e MYSQL_AUTH= -e MYSQL_USERNAME=app -e MYSQL_PASSWORD=wrong -e DB_NAME=team_b
exit_code 1
expect "reason" '^RESULT team_b failed .*1045'
expect "summary" '^BACKUP_RESULT status=failed databases=1 failed=1 reason="not backed up: team_b"$'
reject "password not printed" 'app-password'

echo "Mongo"
run -e MYSQL_USERNAME= -e MONGODB_URI=mongodb://mongo:27017
exit_code 0
expect "uploaded" '^RESULT mongo ok uploaded s3://bucket/backups/mongo-backup/mongobackup.tar.gz$'
expect "summary" '^BACKUP_RESULT status=succeeded databases=1 failed=0$'
run -e MYSQL_USERNAME= -e MONGODB_URI=mongodb://unreachable:27017
exit_code 1
expect "failed" '^RESULT mongo failed '
expect "summary" '^BACKUP_RESULT status=failed databases=1 failed=1 reason="not backed up: mongo"$'

echo "Settings"
run -e BACKUPS_DISABLED=true
exit_code 0
expect "disabled" '^BACKUP_RESULT status=succeeded databases=0 failed=0 reason="BACKUPS_DISABLED is set"$'
run -e BUCKET_NAME=
exit_code 1
expect "no bucket" 'reason="BUCKET_NAME is not set"$'
run -e MYSQL_CONCURRENCY=x
expect "bad concurrency" 'reason="MYSQL_CONCURRENCY is not a number"$'
run -e DUMP_TIMEOUT_MINUTES=0
expect "bad timeout" 'reason="DUMP_TIMEOUT_MINUTES is not a number"$'
run -e "DB_REQUIRE_TABLE=fund' OR '1"
expect "bad table name" 'reason="DB_REQUIRE_TABLE is not a table name"$'
run -e MYSQL_AUTH=token
expect "bad auth" 'reason="MYSQL_AUTH is not iam or password"$'
run -e AWS_REGION=
expect "IAM without a region" 'reason="MYSQL_AUTH=iam needs AWS_REGION"$'
run -e DB_REQUIRE_TABLE=missing
expect "nothing to back up" 'reason="no databases to back up on '

echo
if [ "$FAILURES" -eq 0 ]; then echo "All tests passed"; else echo "$FAILURES failed"; exit 1; fi
