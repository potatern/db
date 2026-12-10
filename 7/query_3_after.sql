WITH runway_events AS (
    SELECT takeoff_line_id AS line_id, COUNT(*) AS takeoff_count,
        0::bigint AS landing_count, MAX(actual_takeoff_time) AS last_operation_at
    FROM flight
    WHERE actual_takeoff_time IS NOT NULL
    GROUP BY takeoff_line_id
    UNION ALL
    SELECT line_id, 0::bigint, COUNT(*), MAX(landing_time)
    FROM landing
    WHERE line_id IS NOT NULL
    GROUP BY line_id
),
event_totals AS (
    SELECT line_id, SUM(takeoff_count)::bigint AS takeoff_count,
        SUM(landing_count)::bigint AS landing_count,
        MAX(last_operation_at) AS last_operation_at
    FROM runway_events
    GROUP BY line_id
),
ordered_usage AS (
    SELECT usage_id, line_id, occupied_at, released_at,
        MAX(released_at) OVER (
            PARTITION BY line_id ORDER BY occupied_at, usage_id
            ROWS BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING
        ) AS previous_end
    FROM runway_usage
    WHERE released_at IS NOT NULL
),
numbered_usage AS (
    SELECT line_id, released_at,
        MAX(CASE WHEN previous_end IS NULL OR occupied_at > previous_end THEN occupied_at END) OVER (
            PARTITION BY line_id ORDER BY occupied_at, usage_id
            ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW
        ) AS group_started_at
    FROM ordered_usage
),
longest_usage AS (
    SELECT line_id, MAX(released_at - group_started_at) AS duration
    FROM numbered_usage
    GROUP BY line_id
),
usage_totals AS (
    SELECT line_id, AVG(released_at - occupied_at) AS avg_duration,
        MAX(occupied_at) AS last_occupied_at
    FROM runway_usage
    GROUP BY line_id
)
SELECT l.line_id, a.name AS airport, l.direction, l.is_free,
    COALESCE(e.takeoff_count, 0) AS takeoff_count,
    COALESCE(e.landing_count, 0) AS landing_count,
    u.avg_duration AS avg_occupancy_time,
    longest.duration AS max_continuous_use_time,
    GREATEST(e.last_operation_at, u.last_occupied_at) AS last_used_at
FROM line AS l
JOIN airport AS a ON a.airport_id = l.airport_id
LEFT JOIN event_totals AS e ON e.line_id = l.line_id
LEFT JOIN usage_totals AS u ON u.line_id = l.line_id
LEFT JOIN longest_usage AS longest ON longest.line_id = l.line_id
ORDER BY a.name, l.line_id;
