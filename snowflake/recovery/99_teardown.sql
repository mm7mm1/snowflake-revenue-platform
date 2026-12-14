-- Recovery lab teardown. Drops only the lab databases of this lab_id.
-- Run: snow sql -f snowflake/recovery/99_teardown.sql -D env=DEV -D lab_id=20261214T120000Z
-- Retention is set to 0 first so the dropped lab does not stay in Time Travel; permanent
-- databases still spend 7 days in Fail-safe (storage of the lab's changed partitions only).
USE ROLE SYSADMIN;

SELECT *
FROM SRP_<% env %>_RECOVERY_LAB_<% lab_id %>.LAB_META.VALIDATION_RESULTS
ORDER BY VALIDATED_AT;

ALTER DATABASE IF EXISTS SRP_<% env %>_RECOVERY_LAB_<% lab_id %>_PIT SET DATA_RETENTION_TIME_IN_DAYS = 0;
DROP DATABASE IF EXISTS SRP_<% env %>_RECOVERY_LAB_<% lab_id %>_PIT;

ALTER DATABASE IF EXISTS SRP_<% env %>_RECOVERY_LAB_<% lab_id %> SET DATA_RETENTION_TIME_IN_DAYS = 0;
DROP DATABASE IF EXISTS SRP_<% env %>_RECOVERY_LAB_<% lab_id %>;

-- Leftovers from earlier exercises (drop them with their own lab_id).
SHOW DATABASES LIKE 'SRP\\_%\\_RECOVERY\\_LAB\\_%';
