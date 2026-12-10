-- назначаем диспетчера
CREATE OR REPLACE PROCEDURE assign_dispatcher(p_airplane_id bigint, p_airport_id bigint)
LANGUAGE plpgsql
AS $$
DECLARE
    v_airport_name text;
    v_employee_id bigint;
    v_time timestamptz;
BEGIN
    -- блокируем параллельные назначения
    PERFORM pg_advisory_xact_lock(600600);
    -- проверяем самолёт
    PERFORM 1 FROM airplane WHERE airplane_id = p_airplane_id FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Airplane % not found', p_airplane_id;
    END IF;
    -- находим аэропорт
    SELECT name INTO STRICT v_airport_name FROM airport WHERE airport_id = p_airport_id;
    -- проверяем уникальность названия
    IF (SELECT count(*) FROM airport WHERE name = v_airport_name) <> 1 THEN
        RAISE EXCEPTION 'Airport name % is ambiguous in employee.working_place', v_airport_name;
    END IF;
    v_time := clock_timestamp();
    -- выбираем наименее загруженного диспетчера
    SELECT e.employee_id INTO v_employee_id
    FROM employee e JOIN employee_position ep ON ep.position_id = e.position_id
    LEFT JOIN airplane_master m ON m.employee_id = e.employee_id
        AND m.started_at <= v_time AND (m.ended_at IS NULL OR m.ended_at > v_time)
    WHERE ep.name = 'dispatcher' AND e.working_place = v_airport_name
    GROUP BY e.employee_id
    ORDER BY count(m.assignment_id), e.employee_id LIMIT 1;
    -- проверяем наличие диспетчеров
    IF NOT FOUND THEN
        RAISE EXCEPTION 'No dispatchers available in airport %', p_airport_id;
    END IF;
    -- завершаем прежнее назначение
    UPDATE airplane_master SET ended_at = GREATEST(v_time, started_at + interval '1 microsecond')
    WHERE airplane_id = p_airplane_id AND started_at <= v_time
        AND (ended_at IS NULL OR ended_at > v_time);
    -- сохраняем новое назначение
    INSERT INTO airplane_master (airplane_id, employee_id, started_at)
    VALUES (p_airplane_id, v_employee_id, v_time);
    -- записываем событие
    INSERT INTO journal (airport_id, object_id, action_time, action_description)
    VALUES (p_airport_id, p_airplane_id, v_time,
        format('Dispatcher assigned: %s; source: assign_dispatcher', v_employee_id));
    RAISE NOTICE 'Dispatcher % assigned to airplane %', v_employee_id, p_airplane_id;
END;
$$;









-- назначаем полосу
CREATE OR REPLACE PROCEDURE assign_runway(p_airplane_id bigint, p_airport_id bigint, p_operation_type text)
LANGUAGE plpgsql
AS $$
DECLARE
    v_flight_id bigint;
    v_line_id bigint;
    v_status airplane_states;
    v_time timestamptz;
BEGIN
    -- проверяем тип операции
    IF p_operation_type IS NULL OR p_operation_type NOT IN ('takeoff', 'landing') THEN
        RAISE EXCEPTION 'Operation must be takeoff or landing';
    END IF;
    -- блокируем параллельные назначения
    PERFORM pg_advisory_xact_lock(600600);
    -- получаем состояние самолёта
    SELECT s.status INTO v_status FROM airplane p
    JOIN flight_status s ON s.status_id = p.status_id
    WHERE p.airplane_id = p_airplane_id FOR UPDATE OF p;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Airplane % not found', p_airplane_id;
    END IF;
    -- проверяем аэропорт
    PERFORM 1 FROM airport WHERE airport_id = p_airport_id;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Airport % not found', p_airport_id;
    END IF;
    -- проверяем состояние самолёта
    IF (p_operation_type = 'takeoff' AND v_status <> 'ready to takeoff')
        OR (p_operation_type = 'landing' AND v_status <> 'ready to land') THEN
        RAISE EXCEPTION 'Airplane state % does not match operation %', v_status, p_operation_type;
    END IF;
    v_time := clock_timestamp();
    -- находим подходящий рейс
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
    -- проверяем незавершённое назначение
    IF EXISTS (SELECT 1 FROM runway_usage u JOIN flight f ON f.flight_id = u.flight_id
        WHERE f.airplane_id = p_airplane_id AND u.released_at IS NULL) THEN
        RAISE EXCEPTION 'Airplane % already has an unfinished runway assignment', p_airplane_id;
    END IF;
    -- выбираем наименее загруженную полосу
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
    -- сохраняем назначение полосы
    INSERT INTO runway_usage (line_id, flight_id, operation_type, assigned_at)
    VALUES (v_line_id, v_flight_id, p_operation_type, v_time);
    -- обновляем полосу вылета
    IF p_operation_type = 'takeoff' THEN
        UPDATE flight SET takeoff_line_id = v_line_id WHERE flight_id = v_flight_id;
    END IF;
    -- записываем событие
    INSERT INTO journal (airport_id, object_id, action_time, action_description)
    VALUES (p_airport_id, p_airplane_id, v_time,
        format('Runway assigned: %s; operation: %s; flight_id: %s; source: assign_runway',
            v_line_id, p_operation_type, v_flight_id));
    RAISE NOTICE 'Runway % assigned to airplane % for %', v_line_id, p_airplane_id, p_operation_type;
END;
$$;
