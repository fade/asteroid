-- SPDX-License-Identifier: AGPL-3.0-or-later
-- Shared registration budgets: one fixed row, no client-address tracking.
CREATE TABLE IF NOT EXISTS asteroid_signup_admission (
    singleton SMALLINT PRIMARY KEY CHECK (singleton = 1),
    view_started BIGINT NOT NULL DEFAULT 0 CHECK (view_started >= 0),
    view_count INTEGER NOT NULL DEFAULT 0 CHECK (view_count >= 0),
    submit_started BIGINT NOT NULL DEFAULT 0 CHECK (submit_started >= 0),
    submit_count INTEGER NOT NULL DEFAULT 0 CHECK (submit_count >= 0),
    hour_started BIGINT NOT NULL DEFAULT 0 CHECK (hour_started >= 0),
    hour_count INTEGER NOT NULL DEFAULT 0 CHECK (hour_count >= 0)
);
INSERT INTO asteroid_signup_admission (singleton) VALUES (1)
ON CONFLICT (singleton) DO NOTHING;
