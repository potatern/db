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
period_employees AS (
    SELECT DISTINCT m.employee_id
    FROM airplane_master AS m
    CROSS JOIN report_period AS r
    WHERE m.started_at >= r.starts_at AND m.started_at < r.ends_at AND m.started_at <= r.as_of
),
unassigned_dispatchers AS (
    SELECT e.employee_id
    FROM employee AS e
    JOIN employee_position AS p ON p.position_id = e.position_id
    LEFT JOIN period_employees AS m ON m.employee_id = e.employee_id
    WHERE p.name = 'dispatcher' AND m.employee_id IS NULL
),
dispatcher_stats AS (
    SELECT e.employee_id,
        CONCAT_WS(' ', e.lastname, e.firstname, e.middle_name) AS full_name,
        e.working_place AS airport,
        COUNT(DISTINCT m.airplane_id) FILTER (
            WHERE m.started_at <= r.as_of
                AND (m.ended_at IS NULL OR m.ended_at > r.as_of)
        ) AS active_airplanes,
        COUNT(m.assignment_id) FILTER (
            WHERE m.started_at >= r.starts_at AND m.started_at < r.ends_at AND m.started_at <= r.as_of
        ) AS assignments_in_period,
        AVG(m.ended_at - m.started_at) FILTER (
            WHERE m.started_at >= r.starts_at
                AND m.started_at < r.ends_at AND m.started_at <= r.as_of
                AND m.ended_at <= r.as_of
        ) AS avg_tracking_time,
        MAX(m.started_at) FILTER (WHERE m.started_at <= r.as_of) AS last_assignment_at
    FROM employee AS e
    JOIN employee_position AS p ON p.position_id = e.position_id
    CROSS JOIN report_period AS r
    LEFT JOIN airplane_master AS m ON m.employee_id = e.employee_id
    WHERE p.name = 'dispatcher'
    GROUP BY e.employee_id, e.lastname, e.firstname, e.middle_name, e.working_place
),
airport_load AS (
    SELECT d.*, AVG(active_airplanes) OVER (PARTITION BY airport) AS avg_active_airplanes
    FROM dispatcher_stats AS d
)
SELECT d.employee_id, full_name, airport, active_airplanes, assignments_in_period,
    u.employee_id IS NOT NULL AS no_assignments_in_period,
    avg_tracking_time, last_assignment_at,
    ROUND(avg_active_airplanes, 2) AS airport_avg_active_airplanes,
    ROUND(100 * active_airplanes / NULLIF(avg_active_airplanes, 0), 2) AS load_pct_of_airport_avg
FROM airport_load AS d
LEFT JOIN unassigned_dispatchers AS u ON u.employee_id = d.employee_id
ORDER BY airport, active_airplanes DESC, d.employee_id;
