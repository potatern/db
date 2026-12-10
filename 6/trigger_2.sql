-- защита статуса полосы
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

-- проверка изменения статуса полосы
CREATE OR REPLACE TRIGGER runway_status_guard
BEFORE UPDATE OF is_free ON line
FOR EACH ROW EXECUTE FUNCTION guard_runway_status();

-- синхронизация статуса полосы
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
        -- считаются записи, где полосу уже заняли, но еще не освободили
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

-- обновление статуса при изменении использования
CREATE OR REPLACE TRIGGER runway_usage_status
AFTER INSERT OR UPDATE OR DELETE ON runway_usage
FOR EACH ROW EXECUTE FUNCTION sync_runway_status();

-- проверка условий освобождения полосы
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

-- вызов проверки освобождения
CREATE OR REPLACE FUNCTION check_runway_release()
RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
    PERFORM release_airplane_runway(NEW.airplane_id);
    RETURN NULL;
END;
$$;

-- проверка при смене состояния
CREATE OR REPLACE TRIGGER airplane_runway_release
AFTER UPDATE OF status_id ON airplane
FOR EACH ROW
WHEN (OLD.status_id IS DISTINCT FROM NEW.status_id)
EXECUTE FUNCTION check_runway_release();

-- проверка при изменении позиции
CREATE OR REPLACE TRIGGER position_runway_release
AFTER INSERT OR UPDATE OF altitude, time_utc ON plane_positions
FOR EACH ROW EXECUTE FUNCTION check_runway_release();

-- проверка при изменении времени рейса
CREATE OR REPLACE TRIGGER flight_runway_release
AFTER UPDATE OF actual_takeoff_time, actual_land_time ON flight
FOR EACH ROW EXECUTE FUNCTION check_runway_release();
