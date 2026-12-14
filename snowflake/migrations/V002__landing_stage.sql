-- External stage over the GCS landing zone. The storage integration SRP_<ENV>_GCS_INT is
-- created by Terraform, which also grants USAGE on it to SRP_<ENV>_OWNER.
-- The directory table lets the load procedure see which files exist without LIST (LIST is
-- not allowed in owner's rights Snowflake Scripting procedures). It is refreshed manually
-- by OPS.SP_LOAD_SOURCE; AUTO_REFRESH would need a second notification channel.
USE ROLE SRP_<% env %>_OWNER;
USE DATABASE SRP_<% env %>;

CREATE STAGE IF NOT EXISTS RAW.LANDING_STAGE
    URL = 'gcs://<% gcs_bucket %>/landing/'
    STORAGE_INTEGRATION = SRP_<% env %>_GCS_INT
    DIRECTORY = (ENABLE = TRUE)
    COMMENT = 'GCS landing zone (spec section 2). Read-only for Snowflake.';
