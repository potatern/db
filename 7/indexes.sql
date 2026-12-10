CREATE INDEX lab7_positions_time_idx ON plane_positions (time_utc DESC);

CREATE INDEX lab7_usage_completed_idx
    ON runway_usage (line_id, occupied_at, usage_id)
    INCLUDE (released_at)
    WHERE released_at IS NOT NULL;
