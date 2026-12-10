BEGIN;

CREATE TEMP TABLE lab6_demo ON COMMIT DROP AS
SELECT p.airplane_id, f.flight_id, f.destination_airport_id AS airport_id
FROM airplane p JOIN flight_status s ON s.status_id=p.status_id
JOIN flight f ON f.airplane_id=p.airplane_id
WHERE s.status='in flight' AND f.actual_takeoff_time IS NOT NULL AND f.actual_land_time IS NULL
AND NOT EXISTS (SELECT 1 FROM runway_usage u WHERE u.flight_id=f.flight_id AND u.released_at IS NULL)
ORDER BY p.airplane_id LIMIT 1;

DO $$
DECLARE
    d record;
BEGIN
    SELECT * INTO d FROM lab6_demo;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'No suitable airplane for demo; use a separate database with 4/seed.sql';
    END IF;
    CALL assign_dispatcher(d.airplane_id,d.airport_id);
END;
$$;

SELECT m.* FROM airplane_master m JOIN lab6_demo d USING(airplane_id);

SELECT p.airplane_id,s.status FROM airplane p JOIN flight_status s USING(status_id)
JOIN lab6_demo d USING(airplane_id);

INSERT INTO plane_positions(airplane_id,latitude,longitude,altitude,pitch,direction,speed,time_utc)
SELECT d.airplane_id,a.latitude,a.longitude,a.altitude+500,0,0,200,
    GREATEST(clock_timestamp(),COALESCE((SELECT max(time_utc)+interval '1 second'
    FROM plane_positions WHERE airplane_id=d.airplane_id),clock_timestamp()))
FROM lab6_demo d JOIN airport a ON a.airport_id=d.airport_id;

SELECT p.airplane_id,s.status FROM airplane p JOIN flight_status s USING(status_id)
JOIN lab6_demo d USING(airplane_id);

DO $$
DECLARE
    d record;
BEGIN
    SELECT * INTO STRICT d FROM lab6_demo;
    CALL assign_runway(d.airplane_id,d.airport_id,'landing');
END;
$$;

SELECT u.* FROM runway_usage u JOIN lab6_demo d USING(flight_id);

UPDATE runway_usage u SET occupied_at=clock_timestamp()
FROM lab6_demo d WHERE u.flight_id=d.flight_id AND u.operation_type='landing' AND u.released_at IS NULL;

SELECT l.line_id,l.is_free FROM line l JOIN runway_usage u USING(line_id)
JOIN lab6_demo d USING(flight_id) WHERE u.operation_type='landing';

UPDATE flight f SET actual_land_time=clock_timestamp()
FROM lab6_demo d WHERE f.flight_id=d.flight_id;

UPDATE airplane p SET status_id=(SELECT status_id FROM flight_status WHERE status='waiting checking')
FROM lab6_demo d WHERE p.airplane_id=d.airplane_id;

SELECT u.usage_id,u.operation_type,u.occupied_at,u.released_at,l.is_free
FROM runway_usage u JOIN line l USING(line_id) JOIN lab6_demo d USING(flight_id);

SELECT j.* FROM journal j WHERE j.object_id IN (
    SELECT airplane_id FROM lab6_demo UNION
    SELECT u.line_id FROM runway_usage u JOIN lab6_demo d USING(flight_id)
) ORDER BY journal_id;

ROLLBACK;
