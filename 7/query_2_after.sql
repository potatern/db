WITH report_snapshot AS (
    SELECT COALESCE(MAX(time_utc), CURRENT_TIMESTAMP) AS as_of
    FROM plane_positions
),
report_period AS (
    SELECT DATE_TRUNC('month', as_of AT TIME ZONE 'UTC') AT TIME ZONE 'UTC' AS starts_at,
        (DATE_TRUNC('month', as_of AT TIME ZONE 'UTC') + INTERVAL '1 month') AT TIME ZONE 'UTC' AS ends_at,
        as_of
    FROM report_snapshot
),
assignment_stats AS (
    SELECT m.employee_id,
        COUNT(DISTINCT m.airplane_id) FILTER (
            WHERE m.ended_at IS NULL OR m.ended_at > r.as_of
        ) AS active_airplanes,
        COUNT(*) FILTER (
            WHERE m.started_at >= r.starts_at AND m.started_at < r.ends_at
        ) AS assignments_in_period,
        AVG(m.ended_at - m.started_at) FILTER (
            WHERE m.started_at >= r.starts_at AND m.started_at < r.ends_at
                AND m.ended_at <= r.as_of
        ) AS avg_tracking_time,
        MAX(m.started_at) AS last_assignment_at
    FROM airplane_master AS m
    CROSS JOIN report_period AS r
    JOIN employee AS e ON e.employee_id = m.employee_id
    JOIN employee_position AS p ON p.position_id = e.position_id AND p.name = 'dispatcher'
    WHERE m.started_at <= r.as_of
    GROUP BY m.employee_id
),
dispatcher_stats AS (
    SELECT e.employee_id,
        CONCAT_WS(' ', e.lastname, e.firstname, e.middle_name) AS full_name,
        e.working_place AS airport,
        COALESCE(m.active_airplanes, 0) AS active_airplanes,
        COALESCE(m.assignments_in_period, 0) AS assignments_in_period,
        m.avg_tracking_time, m.last_assignment_at
    FROM employee AS e
    JOIN employee_position AS p ON p.position_id = e.position_id
    LEFT JOIN assignment_stats AS m ON m.employee_id = e.employee_id
    WHERE p.name = 'dispatcher'
),
airport_load AS (
    SELECT d.*, AVG(active_airplanes) OVER (PARTITION BY airport) AS avg_active_airplanes
    FROM dispatcher_stats AS d
)
SELECT employee_id, full_name, airport, active_airplanes, assignments_in_period,
    assignments_in_period = 0 AS no_assignments_in_period,
    avg_tracking_time, last_assignment_at,
    ROUND(avg_active_airplanes, 2) AS airport_avg_active_airplanes,
    ROUND(100 * active_airplanes / NULLIF(avg_active_airplanes, 0), 2) AS load_pct_of_airport_avg
FROM airport_load
ORDER BY airport, active_airplanes DESC, employee_id;
