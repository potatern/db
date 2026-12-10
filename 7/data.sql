BEGIN;

DO $$
BEGIN
    IF (SELECT COUNT(*) FROM flight) <> 4
        OR (SELECT COUNT(*) FROM airplane_master) <> 4
        OR (SELECT COUNT(*) FROM plane_positions) <> 11
        OR (SELECT COUNT(*) FROM runway_usage) <> 5 THEN
        RAISE EXCEPTION 'Load 4/create.sql and 4/seed.sql into an empty database first';
    END IF;
END $$;

INSERT INTO flight (
    airplane_id, employee_id, takeoff_line_id, destination_airport_id,
    planned_takeoff_time, actual_takeoff_time, planned_land_time, actual_land_time
)
SELECT 12, 14, 19, 2,
    TIMESTAMPTZ '2020-01-01 09:00:00+00' + g * INTERVAL '30 minutes',
    TIMESTAMPTZ '2020-01-01 09:00:00+00' + g * INTERVAL '30 minutes',
    TIMESTAMPTZ '2020-01-01 10:00:00+00' + g * INTERVAL '30 minutes',
    TIMESTAMPTZ '2020-01-01 10:00:00+00' + g * INTERVAL '30 minutes'
FROM generate_series(1, 100000) AS g;

INSERT INTO landing (flight_id, line_id, landing_time)
SELECT flight_id, 21, actual_land_time
FROM flight
WHERE flight_id > 4;

INSERT INTO runway_usage (line_id, flight_id, operation_type, assigned_at, occupied_at, released_at)
SELECT takeoff_line_id, flight_id, 'takeoff',
    actual_takeoff_time - INTERVAL '3 minutes',
    actual_takeoff_time - INTERVAL '1 minute',
    actual_takeoff_time + INTERVAL '30 seconds'
FROM flight
WHERE flight_id > 4;

INSERT INTO runway_usage (line_id, flight_id, operation_type, assigned_at, occupied_at, released_at)
SELECT 21, flight_id, 'landing',
    actual_land_time - INTERVAL '3 minutes',
    actual_land_time - INTERVAL '30 seconds',
    actual_land_time + INTERVAL '1 minute'
FROM flight
WHERE flight_id > 4;

INSERT INTO airplane_master (airplane_id, employee_id, started_at, ended_at)
SELECT 12, 15, actual_takeoff_time - INTERVAL '5 minutes',
    actual_takeoff_time + INTERVAL '2 minutes'
FROM flight
WHERE flight_id > 4;

INSERT INTO airplane_master (airplane_id, employee_id, started_at, ended_at)
SELECT 12, 16, actual_land_time - INTERVAL '5 minutes',
    actual_land_time + INTERVAL '1 minute'
FROM flight
WHERE flight_id > 4;

INSERT INTO plane_positions (airplane_id, latitude, longitude, altitude, pitch, direction, speed, time_utc)
SELECT 12, 55, 37, 2500, 0, 90, 100,
    TIMESTAMPTZ '2020-01-01 00:00:00+00' + g * INTERVAL '30 seconds'
FROM generate_series(1, 400000) AS g;

COMMIT;
