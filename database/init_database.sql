-- T4TEK Gatekeeper - Clean local Controller schema
-- Design goal: Controller is a client-side cache/executor. Odoo only tracks
-- Controller, Devices, Employee Sync Status and Attendance Logs.
-- User-to-device status remains local-only in ec_user_device_sync.
-- Employee pull from Odoo is paginated at API/controller level; local DB only stores
-- the merged employee cache and local user-device sync jobs.
-- Employee sync to Device uses batch picking, immediate job status updates, retry_count,
-- and updated_at-based stuck-syncing recovery.

BEGIN;

DROP VIEW IF EXISTS ec_v_pending_summary CASCADE;
DROP VIEW IF EXISTS ec_v_user_device_dashboard CASCADE;
DROP VIEW IF EXISTS ec_v_device_status CASCADE;

DROP TABLE IF EXISTS ec_operation_log CASCADE;
DROP TABLE IF EXISTS ec_attendance_log CASCADE;
DROP TABLE IF EXISTS ec_user_device_sync CASCADE;
DROP TABLE IF EXISTS ec_device CASCADE;
DROP TABLE IF EXISTS ec_employee CASCADE;
DROP TABLE IF EXISTS ec_controller_config CASCADE;

-- Drop legacy tables from previous designs.
DROP TABLE IF EXISTS ec_sync_conflict CASCADE;
DROP TABLE IF EXISTS ec_sync_cursor CASCADE;
DROP TABLE IF EXISTS ec_sync_config CASCADE;
DROP TABLE IF EXISTS ec_device_fingerprint_state CASCADE;
DROP TABLE IF EXISTS ec_user_device_state CASCADE;
DROP TABLE IF EXISTS ec_user_device_assignment CASCADE;
DROP TABLE IF EXISTS ec_user_fingerprint CASCADE;
DROP TABLE IF EXISTS ec_user CASCADE;
DROP TABLE IF EXISTS ec_controller_local_identity CASCADE;
DROP TABLE IF EXISTS ec_sync_inbox CASCADE;
DROP TABLE IF EXISTS ec_sync_outbox CASCADE;
DROP TABLE IF EXISTS ec_schema_version CASCADE;

CREATE OR REPLACE FUNCTION ec_touch_updated_at()
RETURNS TRIGGER AS $$
BEGIN
    NEW.updated_at = now();
    RETURN NEW;
END;
$$ LANGUAGE plpgsql;

CREATE TABLE ec_controller_config (
    id SERIAL PRIMARY KEY,
    controller_uid TEXT NOT NULL,
    secret_key TEXT NULL,
    odoo_base_url TEXT NULL,
    access_token TEXT NULL,
    refresh_token TEXT NULL,
    token_expired_at TIMESTAMPTZ NULL,
    last_auth_at TIMESTAMPTZ NULL,
    last_sync_at TIMESTAMPTZ NULL,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    CONSTRAINT ux_ec_controller_config_uid UNIQUE(controller_uid),
    CONSTRAINT ck_ec_controller_uid_not_blank CHECK (btrim(controller_uid) <> '')
);
CREATE TRIGGER trg_ec_controller_config_touch BEFORE UPDATE ON ec_controller_config
FOR EACH ROW EXECUTE FUNCTION ec_touch_updated_at();

CREATE TABLE ec_employee (
    id SERIAL PRIMARY KEY,
    -- Canonical Odoo HR employee ID. This value is also used as the
    -- ZKTeco device User ID / EnrollNumber when pushing users.
    employee_id TEXT NOT NULL,
    name TEXT NOT NULL,
    -- Device password/PIN. This is not the device user identifier.
    pin TEXT NULL,
    active BOOLEAN NOT NULL DEFAULT TRUE,
    last_synced_at TIMESTAMPTZ NULL,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    CONSTRAINT ux_ec_employee_employee_id UNIQUE(employee_id),
    CONSTRAINT ck_ec_employee_id_not_blank CHECK (btrim(employee_id) <> ''),
    CONSTRAINT ck_ec_employee_name_not_blank CHECK (btrim(name) <> '')
);
CREATE INDEX ix_ec_employee_active ON ec_employee(active, updated_at DESC);
CREATE TRIGGER trg_ec_employee_touch BEFORE UPDATE ON ec_employee
FOR EACH ROW EXECUTE FUNCTION ec_touch_updated_at();

CREATE TABLE ec_device (
    device_id SERIAL PRIMARY KEY,
    serial_number TEXT NOT NULL,
    name TEXT NULL,
    model TEXT NULL,
    firmware_version TEXT NULL,
    ip_address TEXT NOT NULL,
    port INTEGER NOT NULL DEFAULT 4370,
    machine_no INTEGER NOT NULL DEFAULT 1,
    comm_mode TEXT NOT NULL DEFAULT 'tcp' CHECK (comm_mode IN ('tcp','pull','usb','unknown')),
    connection_status TEXT NOT NULL DEFAULT 'offline' CHECK (connection_status IN ('online','offline')),
    active_status TEXT NOT NULL DEFAULT 'active' CHECK (active_status IN ('active','deactive')),
    comm_password TEXT NULL,
    -- Last successful online probe / last time device was actually seen online.
    last_seen_at TIMESTAMPTZ NULL,
    last_online_at TIMESTAMPTZ NULL,
    -- First time the current offline period was detected. This is not updated on every offline poll.
    last_offline_at TIMESTAMPTZ NULL,
    -- Last moment connection_status changed online <-> offline.
    last_status_changed_at TIMESTAMPTZ NULL,
    last_error_message TEXT NULL,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    CONSTRAINT ux_ec_device_serial UNIQUE(serial_number),
    CONSTRAINT ux_ec_device_endpoint UNIQUE(ip_address, port),
    CONSTRAINT ck_ec_device_serial_not_blank CHECK (btrim(serial_number) <> ''),
    CONSTRAINT ck_ec_device_ip_not_blank CHECK (btrim(ip_address) <> '')
);
CREATE INDEX ix_ec_device_active_status ON ec_device(active_status, connection_status, updated_at DESC);
CREATE TRIGGER trg_ec_device_touch BEFORE UPDATE ON ec_device
FOR EACH ROW EXECUTE FUNCTION ec_touch_updated_at();

CREATE TABLE ec_user_device_sync (
    id SERIAL PRIMARY KEY,
    employee_id TEXT NOT NULL REFERENCES ec_employee(employee_id) ON DELETE CASCADE,
    device_id INTEGER NOT NULL REFERENCES ec_device(device_id) ON DELETE CASCADE,
    sync_status TEXT NOT NULL DEFAULT 'pending' CHECK (sync_status IN ('pending','syncing','success','failed','skipped')),
    last_synced_at TIMESTAMPTZ NULL,
    error_message TEXT NULL,
    retry_count INTEGER NOT NULL DEFAULT 0,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    CONSTRAINT ux_ec_user_device_sync UNIQUE(employee_id, device_id)
);
CREATE INDEX ix_ec_user_device_sync_status ON ec_user_device_sync(sync_status, updated_at DESC);
-- Optimized worker picking/retry/recovery indexes for Employee sync to Device.
-- pending/failed are picked by retry policy; syncing older than timeout is recovered by worker.
CREATE INDEX ix_ec_user_device_sync_worker_pick ON ec_user_device_sync(device_id, sync_status, updated_at, retry_count)
WHERE sync_status IN ('pending','failed','syncing');
CREATE INDEX ix_ec_user_device_sync_device_status ON ec_user_device_sync(device_id, sync_status, updated_at DESC);
COMMENT ON TABLE ec_user_device_sync IS 'Local-only Employee sync to Device job table. Controller batches jobs per device and writes users to ZKTeco device.';
COMMENT ON COLUMN ec_user_device_sync.sync_status IS 'pending, syncing, success, failed, skipped. Worker updates status immediately per job.';
COMMENT ON COLUMN ec_user_device_sync.retry_count IS 'Retry counter used with SyncRetryIntervalSec and SyncMaxRetryCount from Controller config.';
COMMENT ON COLUMN ec_user_device_sync.updated_at IS 'Also used to recover stuck syncing jobs after timeout, e.g. 15 minutes.';
CREATE TRIGGER trg_ec_user_device_sync_touch BEFORE UPDATE ON ec_user_device_sync
FOR EACH ROW EXECUTE FUNCTION ec_touch_updated_at();

CREATE TABLE ec_attendance_log (
    id SERIAL PRIMARY KEY,
    device_id INTEGER NOT NULL REFERENCES ec_device(device_id) ON DELETE CASCADE,
    -- Canonical Odoo HR employee ID read back from the device user ID / EnrollNumber.
    employee_id TEXT NOT NULL,
    -- Canonical UTC instant. ZKTeco returns wall-clock time without timezone;
    -- Controller attaches DeviceTimezoneOffset, converts to UTC, and stores here.
    check_time TIMESTAMPTZ NOT NULL,
    -- Device offset used during conversion, for example +07:00.
    device_timezone TEXT NULL,
    check_type TEXT NULL,
    verify_type TEXT NULL,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    push_status TEXT NOT NULL DEFAULT 'pending' CHECK (push_status IN ('pending','sending','success','failed')),
    pushed_at TIMESTAMPTZ NULL,
    error_message TEXT NULL,
    CONSTRAINT ck_ec_attendance_employee_id_not_blank CHECK (btrim(employee_id) <> '')
);
CREATE UNIQUE INDEX ux_ec_attendance_clean ON ec_attendance_log(device_id, employee_id, check_time, COALESCE(check_type,''), COALESCE(verify_type,''));
CREATE INDEX ix_ec_attendance_push_status ON ec_attendance_log(push_status, created_at DESC);
CREATE INDEX ix_ec_attendance_employee_time ON ec_attendance_log(employee_id, check_time DESC);
CREATE INDEX ix_ec_attendance_device_time ON ec_attendance_log(device_id, check_time DESC);

CREATE TABLE ec_operation_log (
    id BIGSERIAL PRIMARY KEY,
    level TEXT NOT NULL DEFAULT 'INFO',
    category TEXT NOT NULL DEFAULT 'general',
    message TEXT NOT NULL,
    detail TEXT NULL,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now()
);
CREATE INDEX ix_ec_operation_log_created ON ec_operation_log(created_at DESC);
CREATE INDEX ix_ec_operation_log_category ON ec_operation_log(category, created_at DESC);

CREATE OR REPLACE VIEW ec_v_device_status AS
SELECT
    device_id,
    serial_number,
    name,
    model,
    firmware_version,
    ip_address,
    port,
    machine_no,
    comm_mode,
    connection_status,
    active_status,
    last_seen_at,
    last_online_at,
    last_offline_at,
    last_status_changed_at,
    last_error_message,
    created_at,
    updated_at
FROM ec_device;

CREATE OR REPLACE VIEW ec_v_user_device_dashboard AS
SELECT
    e.employee_id,
    e.pin,
    e.name,
    e.active,
    d.device_id,
    d.serial_number,
    d.name AS device_name,
    s.sync_status,
    s.last_synced_at,
    s.error_message,
    s.retry_count,
    GREATEST(e.updated_at, COALESCE(d.updated_at, e.updated_at), COALESCE(s.updated_at, e.updated_at)) AS updated_at
FROM ec_employee e
LEFT JOIN ec_user_device_sync s ON s.employee_id = e.employee_id
LEFT JOIN ec_device d ON d.device_id = s.device_id;

CREATE OR REPLACE VIEW ec_v_pending_summary AS
SELECT 'devices_active' AS metric, count(*)::bigint AS value FROM ec_device WHERE active_status = 'active'
UNION ALL SELECT 'devices_offline', count(*)::bigint FROM ec_device WHERE active_status = 'active' AND connection_status = 'offline'
UNION ALL SELECT 'employees_active', count(*)::bigint FROM ec_employee WHERE active = true
UNION ALL SELECT 'user_device_pending', count(*)::bigint FROM ec_user_device_sync WHERE sync_status IN ('pending','failed')
UNION ALL SELECT 'attendance_pending', count(*)::bigint FROM ec_attendance_log WHERE push_status IN ('pending','failed');

COMMIT;
