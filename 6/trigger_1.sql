-- проверка приближения к аэропорту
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

-- запуск при изменении позиции
CREATE OR REPLACE TRIGGER airplane_approach
AFTER INSERT OR UPDATE OF latitude, longitude, time_utc ON plane_positions
FOR EACH ROW
EXECUTE FUNCTION check_airplane_approach();
