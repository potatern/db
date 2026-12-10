WITH object AS (
    INSERT INTO journaling_object (object_type) VALUES ('employee') RETURNING object_id
)
INSERT INTO employee (employee_id, position_id, firstname, lastname, birthdate, working_place)
SELECT object_id, 2, 'Idle', 'Dispatcher', DATE '1990-01-01', 'North Airport'
FROM object;

INSERT INTO airplane_master (airplane_id, employee_id, started_at, ended_at) VALUES
    (7, 15, '2026-10-31 23:59:00+00', NULL),
    (7, 15, '2026-11-01 00:00:00+00', NULL),
    (8, 15, '2026-11-04 12:00:00+00', '2026-11-04 12:01:00+00'),
    (8, 15, '2026-11-04 11:58:00+00', '2026-11-04 12:00:00+00'),
    (9, 15, '2026-11-04 12:01:00+00', NULL),
    (9, 16, '2026-12-01 00:00:00+00', NULL);

INSERT INTO runway_usage (line_id, flight_id, operation_type, assigned_at, occupied_at, released_at) VALUES
    (23, 1, 'takeoff', '2026-11-01 00:00:00+00', '2026-11-01 00:00:00+00', '2026-11-01 00:10:00+00'),
    (23, 1, 'takeoff', '2026-11-01 00:00:00+00', '2026-11-01 00:00:00+00', '2026-11-01 00:02:00+00'),
    (23, 1, 'takeoff', '2026-11-01 00:03:00+00', '2026-11-01 00:03:00+00', '2026-11-01 00:05:00+00'),
    (23, 1, 'takeoff', '2026-11-01 00:08:00+00', '2026-11-01 00:08:00+00', '2026-11-01 00:15:00+00'),
    (23, 1, 'takeoff', '2026-11-01 00:15:00+00', '2026-11-01 00:15:00+00', '2026-11-01 00:20:00+00'),
    (23, 1, 'takeoff', '2026-11-01 00:30:00+00', '2026-11-01 00:30:00+00', '2026-11-01 00:31:00+00'),
    (23, 1, 'takeoff', '2026-11-01 00:40:00+00', '2026-11-01 00:40:00+00', NULL),
    (24, 1, 'takeoff', '2026-11-01 00:45:00+00', NULL, NULL);

INSERT INTO landing (flight_id, line_id, landing_time) VALUES
    (1, NULL, '2026-11-01 00:00:00+00');
