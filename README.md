How to run:
==========

1. Build the image

`docker build -t backups . --build-arg HOUR_OF_DAY=23`

2. Run the image

```
docker run -idt backups --env MYSQL_USERNAME=<> --env MYSQL_PASSWORD=<> --env SERVER=<> --env DB_NAME=<> --env BUCKET=<abc.bucket.com> --env AWS_ACCESS_KEY_ID=<> --env AWS_SECRET_ACCESS_KEY=<>
```

3. Connect to the network of your DB container (Only when DB is in another container)

`docker network connect <network_name> <backup_container>`

4. Verify backups manually

`docker exec -it <backup_container> bash script.sh`


How to run (docker-compose):
==========================

Add the below section to your docker compose:

```
  backups:
    build:
      context: ./backups
    depends_on:
      - <"db">
    networks:
      - <db>
    environment:
      - BUCKET_NAME=<abc.bucket.com>
      # Only when backing up MYSQL / MariaDB
      - MYSQL_USERNAME=
      - MYSQL_PASSWORD=
      - SERVER=
      # Leave empty to back up every database except mysql, sys, information_schema and performance_schema
      - DB_NAME=
      # Optional, MySQL / MariaDB only
      - MYSQL_PORT=                # defaults to 3306
      - MYSQL_AUTH=                # specify iam or defaults to use MYSQL_PASSWORD
      - AWS_REGION=                # required when using MYSQL_AUTH=iam
      - MYSQL_SSL_CA=              # CA file: connect over verified TLS (with MYSQL_AUTH=iam, defaults to the RDS bundle)
      - MYSQLDUMP_OPTIONS=         # extra mysqldump options, e.g. --routines --events
      - DB_REQUIRE_TABLE=          # with DB_NAME empty: only backup databases that have this table
      - DB_EXCLUDE=                # with DB_NAME empty: databases to skip, comma separated
      - MYSQL_CONCURRENCY=         # with DB_NAME empty: parallel database backups; defaults to 1
      - DUMP_TIMEOUT_MINUTES=      # stop a dump running longer than this; others continue
      # Only when backing up MongoDB
      - MONGODB_URI=
      - MONGO_DATABASES=
      # Specify backup hour of day, defaults to 23
      - HOUR_OF_DAY=      
      # Specify AWS credentials or skip if using AWS IAM roles 
      - AWS_ACCESS_KEY_ID=
      - AWS_SECRET_ACCESS_KEY=   
      # Local folder for the MySQL dump before upload, defaults to /opt/backup/
      - FILE_PATH=
      # Specify only if you want the backups stored in a specific folder
      - S3_PREFIX=
      # Specify only if you want the backup objects tagged. Value may be left empty
      - S3_TAG_KEY=
      - S3_TAG_VALUE=
      # Specify only when backups need to be disabled
      - BACKUPS_DISABLED=TRUE
    restart: always
```

### NOTE

Backups are always enabled by default. If you wish to disable backups, you can set the BACKUPS_DISABLED environment variable as `TRUE` or `true`.

When `MYSQL_USERNAME` is set and `DB_NAME` is not, every database on `SERVER` is backed up except `mysql`, `sys`, `information_schema` and `performance_schema` (and narrowed by `DB_REQUIRE_TABLE` and `DB_EXCLUDE`), `MYSQL_CONCURRENCY` at a time. Each one is stored as `<S3_PREFIX><database>/<FILE_NAME>.tar.gz`. A failed database doesn't stop the others, but the run then exits with an error.

Every run ends with one line per backup and a summary line, for log-based alerts (alert on `BACKUP_RESULT status=failed`, and on a day without `BACKUP_RESULT`):

```
RESULT db_1 ok uploaded s3://bucket/backups/db_1/backup.tar.gz
RESULT db_2 ok unchanged s3://bucket/backups/db_2/backup.tar.gz
RESULT db_3 failed mysqldump: Got error: 1045: "Access denied ..." when trying to connect
BACKUP_RESULT status=failed databases=3 failed=1 reason="not backed up: db_3"
```

### RDS IAM authentication

With `MYSQL_AUTH=iam` the container logs in to RDS (MySQL, MariaDB, Aurora) with a token from `aws rds generate-db-auth-token` instead of a password: a new one for each connection, as a token is valid for 15 minutes. It connects over TLS, verified against the RDS CA bundle of `AWS_REGION` unless `MYSQL_SSL_CA` is set. RDS sometimes refuses a valid token, so a refused login is retried twice with a new token, 30 seconds apart.

The instance needs IAM authentication enabled, and a user that logs in with it:

```sql
CREATE USER backup IDENTIFIED VIA AWSAuthenticationPlugin USING 'RDS';  -- MySQL: IDENTIFIED WITH AWSAuthenticationPlugin AS 'RDS'
GRANT SELECT, SHOW VIEW, TRIGGER, EVENT ON *.* TO backup;                -- MariaDB 10.11+: also SHOW CREATE ROUTINE, for routines
```

The container's AWS credentials (an ECS task role, say) need `rds-db:connect` on `arn:aws:rds-db:<region>:<account>:dbuser:<DbiResourceId>/<MYSQL_USERNAME>`.

Setting `S3_TAG_KEY` tags every uploaded backup object (MySQL and MongoDB) with `S3_TAG_KEY=S3_TAG_VALUE`. `S3_TAG_VALUE` is optional, the tag is then created with an empty value. Tagging requires the `s3:PutObjectTagging` permission on the bucket.

Using [Dockerhub](https://hub.docker.com/r/fundwave/s3-db-backup-cron)? Replace `build:` with `image: fundwave/s3-db-backup-cron:latest`

### Tests

`test/run.sh [image]` builds the image (or takes one) and runs `script.sh` against MariaDB over verified TLS, with `aws`, `curl` and `mongodump` stubbed, so it needs only Docker and openssl. It covers all-databases and single-database backups, IAM tokens and retries, concurrency, filters, timeouts, Mongo, bad settings and the summary lines.
