BEGIN;

CREATE OR REPLACE FUNCTION check_airplane_approach()
RETURNS trigger
LANGUAGE plpgsql
AS $$
DECLARE
    v_airport_id bigint;
    v_latitude double precision;
    v_longitude double precision;
    v_distance_km double precision;
    v_ready_status_id bigint;
BEGIN
    PERFORM 1
    FROM airplane
    WHERE airplane_id = NEW.airplane_id
    FOR UPDATE;

    IF EXISTS (
        SELECT 1
        FROM plane_positions
        WHERE airplane_id = NEW.airplane_id
          AND (time_utc, position_id) > (NEW.time_utc, NEW.position_id)
    ) THEN
        RETURN NULL;
    END IF;

    SELECT a.airport_id, radians(a.latitude::double precision),
           radians(a.longitude::double precision)
    INTO v_airport_id, v_latitude, v_longitude
    FROM flight AS f
    JOIN airport AS a ON a.airport_id = f.destination_airport_id
    WHERE f.airplane_id = NEW.airplane_id
      AND f.actual_takeoff_time <= NEW.time_utc
      AND f.actual_land_time IS NULL
    ORDER BY f.actual_takeoff_time DESC, f.flight_id DESC
    LIMIT 1;

    IF NOT FOUND THEN
        RETURN NULL;
    END IF;

    v_distance_km := 2 * 6371 * asin(sqrt(LEAST(1.0, GREATEST(0.0,
        power(sin((v_latitude - radians(NEW.latitude::double precision)) / 2), 2)
        + cos(radians(NEW.latitude::double precision)) * cos(v_latitude)
        * power(sin((v_longitude - radians(NEW.longitude::double precision)) / 2), 2)
    ))));

    IF v_distance_km >= 20 THEN
        RETURN NULL;
    END IF;

    SELECT status_id
    INTO STRICT v_ready_status_id
    FROM flight_status
    WHERE status = 'ready to land';

    UPDATE airplane AS p
    SET status_id = v_ready_status_id
    FROM flight_status AS s
    WHERE p.airplane_id = NEW.airplane_id
      AND s.status_id = p.status_id
      AND s.status = 'in flight';

    IF FOUND THEN
        INSERT INTO journal (
            airport_id, object_id, action_time, action_description
        )
        VALUES (
            v_airport_id,
            NEW.airplane_id,
            clock_timestamp(),
            format(
                'in flight -> ready to land; source: %s; distance_km: %s; position_id: %s',
                TG_NAME, v_distance_km, NEW.position_id
            )
        );
    END IF;

    RETURN NULL;
END;
$$;

CREATE OR REPLACE TRIGGER airplane_approach
AFTER INSERT OR UPDATE OF latitude, longitude, time_utc ON plane_positions
FOR EACH ROW
EXECUTE FUNCTION check_airplane_approach();


CREATE OR REPLACE FUNCTION guard_runway_status()
RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
    IF NEW.is_free IS DISTINCT FROM OLD.is_free THEN
        IF pg_trigger_depth() < 2 OR NEW.is_free IS DISTINCT FROM NOT EXISTS (
            SELECT 1 FROM runway_usage
            WHERE line_id = NEW.line_id AND occupied_at IS NOT NULL AND released_at IS NULL
        ) THEN
            RAISE EXCEPTION 'Runway status is maintained automatically';
        END IF;
    END IF;
    RETURN NEW;
END;
$$;

CREATE OR REPLACE TRIGGER runway_status_guard
BEFORE UPDATE OF is_free ON line
FOR EACH ROW EXECUTE FUNCTION guard_runway_status();

CREATE OR REPLACE FUNCTION sync_runway_status()
RETURNS trigger
LANGUAGE plpgsql
AS $$
DECLARE
    v_line_id bigint;
BEGIN
    FOR v_line_id IN
        SELECT DISTINCT x FROM unnest(ARRAY[
            CASE WHEN TG_OP <> 'INSERT' THEN OLD.line_id END,
            CASE WHEN TG_OP <> 'DELETE' THEN NEW.line_id END
        ]) AS ids(x) WHERE x IS NOT NULL ORDER BY x
    LOOP
        PERFORM 1 FROM line WHERE line_id = v_line_id FOR UPDATE;
        IF (SELECT count(*) FROM runway_usage WHERE line_id = v_line_id
            AND occupied_at IS NOT NULL AND released_at IS NULL) > 1 THEN
            RAISE EXCEPTION 'Runway % is already occupied', v_line_id;
        END IF;
        UPDATE line SET is_free = NOT EXISTS (
            SELECT 1 FROM runway_usage WHERE line_id = v_line_id
            AND occupied_at IS NOT NULL AND released_at IS NULL
        ) WHERE line_id = v_line_id;
    END LOOP;
    RETURN NULL;
END;
$$;

CREATE OR REPLACE TRIGGER runway_usage_status
AFTER INSERT OR UPDATE OR DELETE ON runway_usage
FOR EACH ROW EXECUTE FUNCTION sync_runway_status();

CREATE OR REPLACE FUNCTION release_airplane_runway(p_airplane_id bigint)
RETURNS void
LANGUAGE plpgsql
AS $$
DECLARE
    v_usage record;
    v_status airplane_states;
    v_position record;
    v_time timestamptz;
BEGIN
    SELECT s.status INTO v_status FROM airplane p
    JOIN flight_status s ON s.status_id = p.status_id
    WHERE p.airplane_id = p_airplane_id FOR UPDATE OF p;

    SELECT u.*, f.actual_takeoff_time, f.actual_land_time, l.altitude, l.airport_id
    INTO v_usage FROM runway_usage u
    JOIN flight f ON f.flight_id = u.flight_id
    JOIN line l ON l.line_id = u.line_id
    WHERE f.airplane_id = p_airplane_id AND u.released_at IS NULL
    ORDER BY u.assigned_at DESC, u.usage_id DESC LIMIT 1 FOR UPDATE OF u;

    IF NOT FOUND OR v_usage.occupied_at IS NULL THEN
        RETURN;
    END IF;

    IF v_usage.operation_type = 'takeoff' THEN
        SELECT altitude, time_utc INTO v_position FROM plane_positions
        WHERE airplane_id = p_airplane_id
        ORDER BY time_utc DESC, position_id DESC LIMIT 1;
        IF NOT FOUND OR v_status <> 'in flight'
            OR v_usage.actual_takeoff_time IS NULL
            OR v_position.time_utc < v_usage.actual_takeoff_time
            OR v_position.altitude - v_usage.altitude < 100 THEN
            RETURN;
        END IF;
    ELSIF v_status <> 'waiting checking' OR v_usage.actual_land_time IS NULL THEN
        RETURN;
    END IF;

    v_time := GREATEST(clock_timestamp(), v_usage.occupied_at + interval '1 microsecond');
    UPDATE runway_usage SET released_at = v_time WHERE usage_id = v_usage.usage_id;
    INSERT INTO journal (airport_id, object_id, action_time, action_description)
    VALUES (v_usage.airport_id, v_usage.line_id, v_time,
        format('Runway released; airplane_id: %s; usage_id: %s; source: release_airplane_runway',
            p_airplane_id, v_usage.usage_id));
END;
$$;

CREATE OR REPLACE FUNCTION check_runway_release()
RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
    PERFORM release_airplane_runway(NEW.airplane_id);
    RETURN NULL;
END;
$$;

CREATE OR REPLACE TRIGGER airplane_runway_release
AFTER UPDATE OF status_id ON airplane
FOR EACH ROW
WHEN (OLD.status_id IS DISTINCT FROM NEW.status_id)
EXECUTE FUNCTION check_runway_release();

CREATE OR REPLACE TRIGGER position_runway_release
AFTER INSERT OR UPDATE OF altitude, time_utc ON plane_positions
FOR EACH ROW EXECUTE FUNCTION check_runway_release();

CREATE OR REPLACE TRIGGER flight_runway_release
AFTER UPDATE OF actual_takeoff_time, actual_land_time ON flight
FOR EACH ROW EXECUTE FUNCTION check_runway_release();


CREATE OR REPLACE PROCEDURE assign_dispatcher(p_airplane_id bigint, p_airport_id bigint)
LANGUAGE plpgsql
AS $$
DECLARE
    v_airport_name text;
    v_employee_id bigint;
    v_time timestamptz;
BEGIN
    PERFORM pg_advisory_xact_lock(600600);
    PERFORM 1 FROM airplane WHERE airplane_id = p_airplane_id FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Airplane % not found', p_airplane_id;
    END IF;
    SELECT name INTO STRICT v_airport_name FROM airport WHERE airport_id = p_airport_id;
    IF (SELECT count(*) FROM airport WHERE name = v_airport_name) <> 1 THEN
        RAISE EXCEPTION 'Airport name % is ambiguous in employee.working_place', v_airport_name;
    END IF;
    v_time := clock_timestamp();
    SELECT e.employee_id INTO v_employee_id
    FROM employee e JOIN employee_position ep ON ep.position_id = e.position_id
    LEFT JOIN airplane_master m ON m.employee_id = e.employee_id
        AND m.started_at <= v_time AND (m.ended_at IS NULL OR m.ended_at > v_time)
    WHERE ep.name = 'dispatcher' AND e.working_place = v_airport_name
    GROUP BY e.employee_id
    ORDER BY count(m.assignment_id), e.employee_id LIMIT 1;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'No dispatchers available in airport %', p_airport_id;
    END IF;
    UPDATE airplane_master SET ended_at = GREATEST(v_time, started_at + interval '1 microsecond')
    WHERE airplane_id = p_airplane_id AND started_at <= v_time
        AND (ended_at IS NULL OR ended_at > v_time);
    INSERT INTO airplane_master (airplane_id, employee_id, started_at)
    VALUES (p_airplane_id, v_employee_id, v_time);
    INSERT INTO journal (airport_id, object_id, action_time, action_description)
    VALUES (p_airport_id, p_airplane_id, v_time,
        format('Dispatcher assigned: %s; source: assign_dispatcher', v_employee_id));
    RAISE NOTICE 'Dispatcher % assigned to airplane %', v_employee_id, p_airplane_id;
END;
$$;

CREATE OR REPLACE PROCEDURE assign_runway(p_airplane_id bigint, p_airport_id bigint, p_operation_type text)
LANGUAGE plpgsql
AS $$
DECLARE
    v_flight_id bigint;
    v_line_id bigint;
    v_status airplane_states;
    v_time timestamptz;
BEGIN
    IF p_operation_type IS NULL OR p_operation_type NOT IN ('takeoff', 'landing') THEN
        RAISE EXCEPTION 'Operation must be takeoff or landing';
    END IF;
    PERFORM pg_advisory_xact_lock(600600);
    SELECT s.status INTO v_status FROM airplane p
    JOIN flight_status s ON s.status_id = p.status_id
    WHERE p.airplane_id = p_airplane_id FOR UPDATE OF p;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Airplane % not found', p_airplane_id;
    END IF;
    PERFORM 1 FROM airport WHERE airport_id = p_airport_id;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Airport % not found', p_airport_id;
    END IF;
    IF (p_operation_type = 'takeoff' AND v_status <> 'ready to takeoff')
        OR (p_operation_type = 'landing' AND v_status <> 'ready to land') THEN
        RAISE EXCEPTION 'Airplane state % does not match operation %', v_status, p_operation_type;
    END IF;
    v_time := clock_timestamp();
    SELECT f.flight_id INTO v_flight_id FROM flight f
    JOIN line l ON l.line_id = f.takeoff_line_id
    WHERE f.airplane_id = p_airplane_id AND f.actual_land_time IS NULL
      AND ((p_operation_type = 'takeoff' AND f.actual_takeoff_time IS NULL
            AND l.airport_id = p_airport_id)
        OR (p_operation_type = 'landing' AND f.actual_takeoff_time <= v_time
            AND f.destination_airport_id = p_airport_id))
    ORDER BY CASE WHEN p_operation_type = 'takeoff' THEN f.planned_takeoff_time END,
        f.actual_takeoff_time DESC, f.flight_id LIMIT 1 FOR UPDATE OF f;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'No suitable flight for airplane % at airport %', p_airplane_id, p_airport_id;
    END IF;
    IF EXISTS (SELECT 1 FROM runway_usage u JOIN flight f ON f.flight_id = u.flight_id
        WHERE f.airplane_id = p_airplane_id AND u.released_at IS NULL) THEN
        RAISE EXCEPTION 'Airplane % already has an unfinished runway assignment', p_airplane_id;
    END IF;
    SELECT l.line_id INTO v_line_id FROM line l
    LEFT JOIN runway_usage u ON u.line_id = l.line_id AND u.released_at IS NULL
    LEFT JOIN flight f ON f.flight_id = u.flight_id
    LEFT JOIN airplane p ON p.airplane_id = f.airplane_id
    LEFT JOIN flight_status s ON s.status_id = p.status_id
    WHERE l.airport_id = p_airport_id
    GROUP BY l.line_id
    ORDER BY count(DISTINCT p.airplane_id) FILTER (
        WHERE s.status IN ('ready to takeoff', 'ready to land')), l.line_id LIMIT 1;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'No runways in airport %', p_airport_id;
    END IF;
    INSERT INTO runway_usage (line_id, flight_id, operation_type, assigned_at)
    VALUES (v_line_id, v_flight_id, p_operation_type, v_time);
    IF p_operation_type = 'takeoff' THEN
        UPDATE flight SET takeoff_line_id = v_line_id WHERE flight_id = v_flight_id;
    END IF;
    INSERT INTO journal (airport_id, object_id, action_time, action_description)
    VALUES (p_airport_id, p_airplane_id, v_time,
        format('Runway assigned: %s; operation: %s; flight_id: %s; source: assign_runway',
            v_line_id, p_operation_type, v_flight_id));
    RAISE NOTICE 'Runway % assigned to airplane % for %', v_line_id, p_airplane_id, p_operation_type;
END;
$$;


COMMIT;
