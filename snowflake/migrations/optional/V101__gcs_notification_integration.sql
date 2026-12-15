-- OPTIONAL: only for environments with GCS -> Pub/Sub notifications (Terraform module
-- gcs_landing creates the topic and the pull subscription). Applied only when
-- scripts/deploy_snowflake_sql.sh runs with --with-snowpipe.
-- Created here rather than in Terraform because the provider resource is still preview.
-- Runs as SRP_PROVISIONER, the only platform role with CREATE INTEGRATION.
USE ROLE SRP_PROVISIONER;

-- noqa: disable=LT02
CREATE NOTIFICATION INTEGRATION IF NOT EXISTS SRP_<% env %>_GCS_NOTIFY_INT
    TYPE = QUEUE
    NOTIFICATION_PROVIDER = GCP_PUBSUB
    ENABLED = TRUE
    GCP_PUBSUB_SUBSCRIPTION_NAME = '<% pubsub_subscription %>'
    COMMENT = 'Pub/Sub OBJECT_FINALIZE events for the usage Snowpipe only.';

-- noqa: enable=LT02
-- The pipe owner needs USAGE on the integration.
GRANT USAGE ON INTEGRATION SRP_<% env %>_GCS_NOTIFY_INT TO ROLE SRP_<% env %>_OWNER;

-- GCP_PUBSUB_SERVICE_ACCOUNT from this output must be granted roles/pubsub.subscriber on
-- the subscription and roles/monitoring.viewer on the project (Terraform variable
-- snowflake_pubsub_service_account) before the pipe migration can succeed.
DESC NOTIFICATION INTEGRATION SRP_<% env %>_GCS_NOTIFY_INT;
