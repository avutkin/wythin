"""
Database connection pool and schema helpers.
"""
from __future__ import annotations

import asyncpg
import os
from contextlib import asynccontextmanager

DATABASE_URL = os.getenv(
    "DATABASE_URL",
    "postgresql://postgres:postgres@localhost:5432/justbreathe",
)

_pool: asyncpg.Pool | None = None


async def init_pool() -> None:
    global _pool
    # Pin the session timezone to UTC so timestamp handling never depends on the
    # host's timezone: naive datetimes and date_trunc()/::date bucketing all
    # resolve in UTC, matching the tz-aware UTC values the app uploads. Keeps the
    # data anchored to its own timestamps even if the box's tz ever changes.
    _pool = await asyncpg.create_pool(DATABASE_URL, min_size=2, max_size=10,
                                      server_settings={"timezone": "UTC"})


async def close_pool() -> None:
    if _pool:
        await _pool.close()


def get_pool() -> asyncpg.Pool:
    assert _pool is not None, "DB pool not initialised"
    return _pool


# ---------------------------------------------------------------------------
# Schema creation (run once on startup or via migration)
# ---------------------------------------------------------------------------

SCHEMA_SQL = """
CREATE TABLE IF NOT EXISTS users (
    id           UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    apple_sub    TEXT UNIQUE,
    device_id    TEXT UNIQUE,
    display_name TEXT,
    created_at   TIMESTAMPTZ DEFAULT NOW()
);

CREATE TABLE IF NOT EXISTS sessions (
    id                   UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    user_id              UUID REFERENCES users(id) ON DELETE CASCADE,
    client_session_id    TEXT UNIQUE,           -- UUID from iOS client
    started_at           TIMESTAMPTZ NOT NULL,
    ended_at             TIMESTAMPTZ,
    best_resonance_bpm   REAL,
    avg_rsa_ms           REAL,
    avg_coherence        REAL,
    notes                TEXT,
    created_at           TIMESTAMPTZ DEFAULT NOW()
);

CREATE TABLE IF NOT EXISTS hrv_samples (
    id          BIGSERIAL PRIMARY KEY,
    session_id  UUID REFERENCES sessions(id) ON DELETE CASCADE,
    ts          TIMESTAMPTZ NOT NULL,
    mean_bpm    REAL,
    rmssd       REAL,
    sdnn        REAL,
    pnn50       REAL,
    lf_hf       REAL,
    rsa_ms      REAL,
    rsa_idx     REAL,
    coherence   REAL,
    cbi         REAL,
    breath_bpm  REAL
);

CREATE TABLE IF NOT EXISTS activities (
    id                 UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    user_id            UUID REFERENCES users(id) ON DELETE CASCADE,
    client_activity_id TEXT UNIQUE,           -- UUID from iOS ActivityLog
    activity_type      TEXT NOT NULL,
    activity_subtype   TEXT,
    custom_name        TEXT,
    started_at         TIMESTAMPTZ NOT NULL,
    ended_at           TIMESTAMPTZ,
    is_manual          BOOLEAN DEFAULT FALSE,
    impact_score       INT,
    impact_delta_pct   REAL,
    notes              TEXT,
    -- before / during / after grid, mirroring ActivityLog's stored averages
    before_hr     REAL, during_hr     REAL, after_hr     REAL,
    before_rmssd  REAL, during_rmssd  REAL, after_rmssd  REAL,
    before_sdnn   REAL, during_sdnn   REAL, after_sdnn   REAL,
    before_rsa    REAL, during_rsa    REAL, after_rsa    REAL,
    before_vti    REAL, during_vti    REAL, after_vti    REAL,
    before_lfhf   REAL, during_lfhf   REAL, after_lfhf   REAL,
    before_stress REAL, during_stress REAL, after_stress REAL,
    before_rcmse  REAL, during_rcmse  REAL, after_rcmse  REAL,
    before_pip    REAL, during_pip    REAL, after_pip    REAL,
    before_dc     REAL, during_dc     REAL, after_dc     REAL,
    before_dfa1   REAL, during_dfa1   REAL, after_dfa1   REAL,
    before_breath REAL, during_breath REAL, after_breath REAL,
    -- A recorded night: the app's score, sections, stage minutes, positions
    -- and run-length hypnogram, as uploaded. NULL for every other activity.
    sleep              JSONB,
    created_at         TIMESTAMPTZ DEFAULT NOW()
);

CREATE TABLE IF NOT EXISTS metric_samples (
    user_id     UUID NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    ts          TIMESTAMPTZ NOT NULL,
    received_at TIMESTAMPTZ DEFAULT NOW(),
    mean_bpm REAL, rmssd REAL, sdnn REAL, pnn50 REAL, lf_hf REAL, rsa_ms REAL,
    coherence REAL, cbi REAL, breath_bpm REAL,
    dfa1 REAL, rcmse REAL, pip REAL, dc REAL, vti REAL,
    -- How trustworthy this tick is, read on-device — see server/models.py.
    signal_quality REAL, rr_invalid_rate REAL, ecg_quality_tier SMALLINT,
    PRIMARY KEY (user_id, ts)
);
CREATE INDEX IF NOT EXISTS metric_samples_user_ts ON metric_samples(user_id, ts);

-- Full onboarding profile, incl. contact info, for the admin dashboard.
CREATE TABLE IF NOT EXISTS profiles (
    user_id    UUID PRIMARY KEY REFERENCES users(id) ON DELETE CASCADE,
    first_name TEXT,
    last_name  TEXT,
    phone      TEXT,
    email      TEXT,
    age_range  TEXT,
    gender     TEXT,
    height_cm  INT,
    weight_kg  INT,
    goals      TEXT[],
    practices  TEXT[],
    devices    TEXT[],
    -- Self-reported onboarding baseline, 0-10 each, NULL where skipped.
    state_focus         INT,
    state_anxiety       INT,
    state_energy        INT,
    state_sleep_quality INT,
    state_stress        INT,
    -- Data-sharing consent; absence of an answer is never agreement.
    consent_share_team  BOOLEAN NOT NULL DEFAULT FALSE,
    consent_ai_insights BOOLEAN NOT NULL DEFAULT FALSE,
    updated_at TIMESTAMPTZ DEFAULT NOW()
);

CREATE INDEX IF NOT EXISTS hrv_samples_session_ts ON hrv_samples(session_id, ts);
CREATE INDEX IF NOT EXISTS sessions_user_started   ON sessions(user_id, started_at DESC);
CREATE INDEX IF NOT EXISTS activities_user_started ON activities(user_id, started_at DESC);

CREATE TABLE IF NOT EXISTS api_tokens (
    id           UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    user_id      UUID NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    token_sha256 TEXT UNIQUE NOT NULL,
    name         TEXT,
    scopes       TEXT NOT NULL DEFAULT 'read',
    created_at   TIMESTAMPTZ DEFAULT NOW(),
    last_used_at TIMESTAMPTZ,
    revoked_at   TIMESTAMPTZ
);
CREATE INDEX IF NOT EXISTS api_tokens_user ON api_tokens(user_id) WHERE revoked_at IS NULL;

CREATE TABLE IF NOT EXISTS usage_events (
    id               BIGSERIAL PRIMARY KEY,
    user_id          UUID NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    event_type       TEXT NOT NULL,          -- 'foreground' | 'ecg_recording'
    ts               TIMESTAMPTZ NOT NULL,   -- when the interval started
    duration_ms      BIGINT,                 -- interval length in ms
    client_event_id  TEXT UNIQUE,            -- iOS-generated UUID → idempotent upload
    created_at       TIMESTAMPTZ DEFAULT NOW()
);
CREATE INDEX IF NOT EXISTS usage_events_user_ts ON usage_events(user_id, ts);

-- Raw notification bytes live on a separately mounted archive volume. This
-- table is only an index and integrity manifest, not the signal storage.
CREATE TABLE IF NOT EXISTS raw_chunks (
    user_id    UUID NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    chunk_id   UUID NOT NULL,
    sha256     TEXT NOT NULL,
    byte_count INTEGER NOT NULL,
    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    PRIMARY KEY (user_id, chunk_id)
);
CREATE INDEX IF NOT EXISTS raw_chunks_user_created ON raw_chunks(user_id, created_at, chunk_id);

CREATE TABLE IF NOT EXISTS recording_diagnostics (
    user_id         UUID NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    event_id        UUID NOT NULL,
    installation_id UUID NOT NULL,
    launch_id       UUID NOT NULL,
    launch_sequence BIGINT NOT NULL,
    sequence        BIGINT NOT NULL,
    observed_at     TIMESTAMPTZ NOT NULL,
    received_at     TIMESTAMPTZ NOT NULL DEFAULT statement_timestamp(),
    payload         JSONB NOT NULL,
    PRIMARY KEY (user_id, event_id),
    UNIQUE (user_id, installation_id, launch_sequence, sequence)
);
CREATE INDEX IF NOT EXISTS recording_diagnostics_user_receipt
    ON recording_diagnostics(user_id, received_at DESC, event_id DESC);
CREATE INDEX IF NOT EXISTS recording_diagnostics_receipt ON recording_diagnostics(received_at);

-- Additive migrations. SCHEMA_SQL runs on every boot, and each statement here
-- is idempotent, so this block is safe to re-run and safe to grow. Columns
-- added to a CREATE TABLE body above only reach a database that does not yet
-- exist; existing deployments need them stated here as well.
-- Motion (SD of the ACC vector magnitude, mg). The one channel the sleep
-- pipeline leans on hardest and the only one that never left the phone, so a
-- night that scored wrong could not be examined without the device in hand —
-- and the profiling tools in tools/ were structurally unable to reproduce what
-- the device did. See tools/nights.sql.
ALTER TABLE metric_samples ADD COLUMN IF NOT EXISTS motion REAL;
ALTER TABLE metric_samples ADD COLUMN IF NOT EXISTS hrv_mean_bpm REAL;
ALTER TABLE metric_samples ADD COLUMN IF NOT EXISTS timezone TEXT;
ALTER TABLE metric_samples ADD COLUMN IF NOT EXISTS stress_balance REAL;
ALTER TABLE hrv_samples ADD COLUMN IF NOT EXISTS stress_balance REAL;

-- Matches the app's absolute AutonomicCompute dial, not a raw LF/HF ratio.
-- A ratio can recover the spectral fallback only outside paced breathing.
CREATE OR REPLACE FUNCTION wythin_stress_balance(rmssd REAL, ratio REAL, breath REAL)
RETURNS REAL LANGUAGE SQL IMMUTABLE PARALLEL SAFE AS $$
    SELECT CASE
        WHEN rmssd > 0 AND rmssd < 'Infinity'::real THEN
            (100 * (1 - LEAST(0.95::double precision, GREATEST(0.05::double precision,
                rmssd::double precision / (rmssd::double precision + 40)))))::real
        WHEN ratio >= 0 AND ratio < 'Infinity'::real
             AND (breath IS NULL OR (breath >= 10 AND breath < 'Infinity'::real)) THEN
            (100 * ratio::double precision / (1 + ratio::double precision))::real
        ELSE NULL
    END
$$;

-- Signal-quality telemetry — see server/models.py and docs/superpowers/specs/2026-10-25-signal-quality-design.md.
ALTER TABLE metric_samples ADD COLUMN IF NOT EXISTS signal_quality REAL;
ALTER TABLE metric_samples ADD COLUMN IF NOT EXISTS rr_invalid_rate REAL;
ALTER TABLE metric_samples ADD COLUMN IF NOT EXISTS ecg_quality_tier SMALLINT;
ALTER TABLE activities ADD COLUMN IF NOT EXISTS impact_delta_pct REAL;
-- Breath Rate, the ninth named metric, added once it earned a tile of its own.
ALTER TABLE activities ADD COLUMN IF NOT EXISTS before_breath REAL;
ALTER TABLE activities ADD COLUMN IF NOT EXISTS during_breath REAL;
ALTER TABLE activities ADD COLUMN IF NOT EXISTS after_breath  REAL;
-- The night's own summary — see docs/superpowers/specs/2026-09-06-sleep-night-sync-design.md.
ALTER TABLE activities ADD COLUMN IF NOT EXISTS sleep JSONB;

-- Existing samples predate upload-time tracking; leave their receipt unknown
-- rather than falsely stamping them all with this migration's deployment time.
ALTER TABLE metric_samples ADD COLUMN IF NOT EXISTS received_at TIMESTAMPTZ;
ALTER TABLE metric_samples ALTER COLUMN received_at SET DEFAULT NOW();

-- Onboarding v2: name, body metrics and the self-reported baseline.
ALTER TABLE profiles ADD COLUMN IF NOT EXISTS first_name          TEXT;
ALTER TABLE profiles ADD COLUMN IF NOT EXISTS last_name           TEXT;
ALTER TABLE profiles ADD COLUMN IF NOT EXISTS height_cm           INT;
ALTER TABLE profiles ADD COLUMN IF NOT EXISTS weight_kg           INT;
ALTER TABLE profiles ADD COLUMN IF NOT EXISTS state_focus         INT;
ALTER TABLE profiles ADD COLUMN IF NOT EXISTS state_anxiety       INT;
ALTER TABLE profiles ADD COLUMN IF NOT EXISTS state_energy        INT;
ALTER TABLE profiles ADD COLUMN IF NOT EXISTS state_sleep_quality INT;
ALTER TABLE profiles ADD COLUMN IF NOT EXISTS state_stress        INT;

-- Data-sharing consent. NOT NULL DEFAULT FALSE so an existing row that predates
-- the question is treated as "has not consented" rather than NULL, which a
-- careless `WHERE consent_ai_insights IS NOT FALSE` would let through.
ALTER TABLE profiles ADD COLUMN IF NOT EXISTS consent_share_team  BOOLEAN NOT NULL DEFAULT FALSE;
ALTER TABLE profiles ADD COLUMN IF NOT EXISTS consent_ai_insights BOOLEAN NOT NULL DEFAULT FALSE;

-- The phone's IANA time zone: on the profile as it is now, on each activity
-- as it was when the row was uploaded. The dashboard shows a person's day in
-- their own clock, not the viewer's.
ALTER TABLE profiles   ADD COLUMN IF NOT EXISTS timezone TEXT;
ALTER TABLE activities ADD COLUMN IF NOT EXISTS timezone TEXT;

-- Self check-ins: what the person says they felt, one row per answer. Two
-- kinds share the table — 'moment' (asked while the strap is on) and
-- 'previous_day' (asked on the first open of a day, about yesterday; day_key
-- is that day). Scales are 0-100 and NULL means the slider was never touched;
-- see docs/superpowers/specs/2026-09-13-self-checkin-design.md.
CREATE TABLE IF NOT EXISTS felt_state_logs (
    id            BIGSERIAL PRIMARY KEY,
    user_id       UUID NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    client_id     TEXT UNIQUE NOT NULL,   -- FeltStateLog.id on the phone → idempotent upload
    kind          TEXT NOT NULL DEFAULT 'moment',
    ts            TIMESTAMPTZ NOT NULL,   -- when it was answered
    day_key       TEXT,                   -- local yyyy-MM-dd the answer is about
    timezone      TEXT,
    focus         REAL,
    energy        REAL,
    stress        REAL,
    mood          REAL,
    anxiety       REAL,
    sleep         REAL,
    state_key     TEXT,                   -- the live state the app showed at the time, if any
    worn_minutes  REAL,                   -- how long the strap had been on when asked
    created_at    TIMESTAMPTZ DEFAULT NOW()
);
CREATE INDEX IF NOT EXISTS felt_state_logs_user_ts ON felt_state_logs(user_id, ts DESC);
"""


async def create_schema() -> None:
    from .health.schema import SCHEMA_SQL as HEALTH_SCHEMA_SQL
    async with get_pool().acquire() as conn:
        await conn.execute(SCHEMA_SQL)
        await conn.execute(HEALTH_SCHEMA_SQL)


async def has_ai_insights_consent(device_id: str) -> bool:
    """True only if this device's profile carries an explicit AI-sharing consent.

    Deliberately never creates a user: asking whether someone consented must not
    be the act that brings them into existence. A device with no profile row has
    not answered the question, and an unanswered question is not a yes — so both
    "no such user" and "no profile" return False.
    """
    async with get_pool().acquire() as conn:
        row = await conn.fetchrow(
            "SELECT p.consent_ai_insights "
            "FROM profiles p JOIN users u ON u.id = p.user_id "
            "WHERE u.device_id = $1",
            device_id,
        )
    return bool(row and row["consent_ai_insights"])


async def get_or_create_user(device_id: str, *, conn: asyncpg.Connection | None = None) -> str:
    """Return user UUID for a device_id, creating the user row if needed."""
    if conn is None:
        async with get_pool().acquire() as acquired:
            return await get_or_create_user(device_id, conn=acquired)

    user_id = await conn.fetchval("SELECT id FROM users WHERE device_id = $1", device_id)
    if user_id is None:
        user_id = await conn.fetchval(
            "INSERT INTO users (device_id) VALUES ($1) ON CONFLICT (device_id) DO NOTHING RETURNING id",
            device_id,
        )
        if user_id is None:
            # A concurrent first upload enrolled this device. Read it in a
            # separate statement so the winner is visible at READ COMMITTED.
            user_id = await conn.fetchval("SELECT id FROM users WHERE device_id = $1", device_id)
    return str(user_id)


async def purge_expired_recording_diagnostics() -> None:
    """Expire reports across all users, including inactive installations."""
    pool = get_pool()
    while await pool.fetchval("""
        WITH expired AS (
            SELECT user_id, event_id FROM recording_diagnostics
            WHERE received_at < NOW() - INTERVAL '14 days'
            ORDER BY received_at LIMIT 1000 FOR UPDATE SKIP LOCKED
        ),
        removed AS (
            DELETE FROM recording_diagnostics d USING expired e
            WHERE d.user_id = e.user_id AND d.event_id = e.event_id RETURNING 1
        )
        SELECT COUNT(*) FROM removed
    """) == 1000:
        pass
