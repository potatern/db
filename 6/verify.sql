BEGIN;

CREATE FUNCTION pg_temp.check_result(p_ok boolean, p_message text)
RETURNS void LANGUAGE plpgsql AS $$
BEGIN
    IF p_ok IS DISTINCT FROM true THEN
        RAISE EXCEPTION 'FAILED: %', p_message;
    END IF;
    RAISE NOTICE 'OK: %', p_message;
END;
$$;

DO $$
DECLARE
    a1 bigint;
    a2 bigint;
    a3 bigint;
    p1 bigint;
    p2 bigint;
    e1 bigint;
    e2 bigint;
    pilot bigint;
    r1 bigint;
    r2 bigint;
    r3 bigint;
    f1 bigint;
    f2 bigint;
    u1 bigint;
    u2 bigint;
    role_id bigint;
    s_flight bigint;
    s_takeoff bigint;
    s_land bigint;
    s_wait bigint;
    n bigint;
    t timestamptz := clock_timestamp();
    airport_name text := 'pepe-' || txid_current();
BEGIN
    -- получаем состояния самолёта
    SELECT status_id INTO STRICT s_flight FROM flight_status WHERE status = 'in flight';
    SELECT status_id INTO STRICT s_takeoff FROM flight_status WHERE status = 'ready to takeoff';
    SELECT status_id INTO STRICT s_land FROM flight_status WHERE status = 'ready to land';
    SELECT status_id INTO STRICT s_wait FROM flight_status WHERE status = 'waiting checking';
    -- находим должность диспетчера
    SELECT position_id INTO STRICT role_id FROM employee_position WHERE name = 'dispatcher';
    -- создаём тестовые аэропорты
    INSERT INTO airport(latitude,longitude,altitude,airspace_radius,city,country,name)
    VALUES(0,0,150,100,'Test','Test',airport_name) RETURNING airport_id INTO a1;
    INSERT INTO airport(latitude,longitude,altitude,airspace_radius,city,country,name)
    VALUES(1,1,200,100,'Test','Test',airport_name || '-destination') RETURNING airport_id INTO a2;
    INSERT INTO airport(latitude,longitude,altitude,airspace_radius,city,country,name)
    VALUES(2,2,0,100,'Test','Test',airport_name || '-empty') RETURNING airport_id INTO a3;
    -- создаём объекты сотрудников
    INSERT INTO journaling_object(object_type) VALUES('employee') RETURNING object_id INTO e1;
    INSERT INTO journaling_object(object_type) VALUES('employee') RETURNING object_id INTO e2;
    -- добавляем диспетчеров
    INSERT INTO employee(employee_id,position_id,firstname,lastname,birthdate,working_place)
    VALUES(e1,role_id,'One','Dispatcher','1990-01-01',airport_name),
        (e2,role_id,'Two','Dispatcher','1990-01-01',airport_name);
    -- находим пилота
    SELECT e.employee_id INTO pilot FROM employee e JOIN employee_position ep USING(position_id)
    WHERE ep.name='pilot' ORDER BY e.employee_id LIMIT 1;
    -- создаём объекты полос
    INSERT INTO journaling_object(object_type) VALUES('line') RETURNING object_id INTO r1;
    INSERT INTO journaling_object(object_type) VALUES('line') RETURNING object_id INTO r2;
    INSERT INTO journaling_object(object_type) VALUES('line') RETURNING object_id INTO r3;
    -- добавляем полосы
    INSERT INTO line(line_id,airport_id,is_free,latitude,longitude,altitude,width,length,direction)
    VALUES(r1,a1,true,0,0,150,40,3000,0),(r2,a1,true,0,0,150,40,3000,0),
        (r3,a2,true,1,1,200,40,3000,0);
    -- создаём объекты самолётов
    INSERT INTO journaling_object(object_type) VALUES('airplane') RETURNING object_id INTO p1;
    INSERT INTO journaling_object(object_type) VALUES('airplane') RETURNING object_id INTO p2;
    -- добавляем самолёты
    INSERT INTO airplane(airplane_id,airport_id,base_airport_id,aircraft_type,status_id,width,length,height)
    VALUES(p1,a1,a1,'Test',s_takeoff,10,10,10),(p2,a1,a1,'Test',s_takeoff,10,10,10);
    -- добавляем рейсы
    INSERT INTO flight(airplane_id,employee_id,takeoff_line_id,destination_airport_id,planned_takeoff_time,planned_land_time)
    VALUES(p1,pilot,r1,a2,t,t+interval '2 hours') RETURNING flight_id INTO f1;
    INSERT INTO flight(airplane_id,employee_id,takeoff_line_id,destination_airport_id,planned_takeoff_time,planned_land_time)
    VALUES(p2,pilot,r1,a2,t,t+interval '2 hours') RETURNING flight_id INTO f2;

    CALL assign_dispatcher(p1,a1);
    CALL assign_dispatcher(p2,a1);
    -- диспетчер с меньшей нагрузкой
    PERFORM pg_temp.check_result((SELECT count(DISTINCT employee_id)=2 FROM airplane_master
        WHERE airplane_id IN(p1,p2) AND ended_at IS NULL),'dispatcher minimum load and zero load');
    CALL assign_dispatcher(p1,a1);
    -- завершение прошлого назначения
    PERFORM pg_temp.check_result((SELECT count(*)=1 FROM airplane_master
        WHERE airplane_id=p1 AND ended_at IS NULL),'previous responsibility period closed');
    BEGIN
        CALL assign_dispatcher(p1,a3);
        RAISE EXCEPTION 'Expected no dispatcher error' USING ERRCODE='XX000';
    EXCEPTION WHEN raise_exception THEN
        -- нет диспетчеров
        PERFORM pg_temp.check_result(SQLERRM LIKE 'No dispatchers%', 'no dispatcher error');
    END;

    CALL assign_runway(p1,a1,'takeoff');
    CALL assign_runway(p2,a1,'takeoff');
    -- полоса с меньшей очередью
    PERFORM pg_temp.check_result((SELECT count(DISTINCT line_id)=2 FROM runway_usage
        WHERE flight_id IN(f1,f2)),'runway minimum queue and zero queue');
    BEGIN
        CALL assign_runway(p1,a1,'takeoff');
        RAISE EXCEPTION 'Expected duplicate assignment error' USING ERRCODE='XX000';
    EXCEPTION WHEN raise_exception THEN
        -- повторное назначение запрещено
        PERFORM pg_temp.check_result(SQLERRM LIKE '%unfinished%', 'duplicate assignment rejected');
    END;
    BEGIN
        CALL assign_runway(p1,a1,'invalid');
        RAISE EXCEPTION 'Expected invalid operation error' USING ERRCODE='XX000';
    EXCEPTION WHEN raise_exception THEN
        -- неверная операция
        PERFORM pg_temp.check_result(SQLERRM LIKE 'Operation must%', 'invalid operation rejected');
    END;
    SELECT usage_id INTO u1 FROM runway_usage WHERE flight_id=f1;
    SELECT usage_id INTO u2 FROM runway_usage WHERE flight_id=f2;
    UPDATE runway_usage SET occupied_at=clock_timestamp() WHERE usage_id=u1;
    -- статус занятой полосы
    PERFORM pg_temp.check_result((SELECT NOT is_free FROM line WHERE line_id=r1),'occupancy updates runway status');
    BEGIN
        UPDATE line SET is_free=true WHERE line_id=r1;
        RAISE EXCEPTION 'Expected manual update error' USING ERRCODE='XX000';
    EXCEPTION WHEN raise_exception THEN
        -- запрет ручного изменения
        PERFORM pg_temp.check_result(SQLERRM LIKE 'Runway status%', 'manual runway status rejected');
    END;
    BEGIN
        UPDATE runway_usage SET line_id=r1,occupied_at=clock_timestamp() WHERE usage_id=u2;
        RAISE EXCEPTION 'Expected occupied runway error' USING ERRCODE='XX000';
    EXCEPTION WHEN raise_exception THEN
        -- запрет двойного занятия
        PERFORM pg_temp.check_result(SQLERRM LIKE 'Runway %already occupied', 'double occupancy rejected');
    END;
    UPDATE runway_usage SET occupied_at=clock_timestamp() WHERE usage_id=u2;
    UPDATE flight SET actual_takeoff_time=t WHERE flight_id IN(f1,f2);
    INSERT INTO plane_positions(airplane_id,latitude,longitude,altitude,pitch,direction,speed,time_utc)
    VALUES(p1,0,0,249,0,0,200,t+interval '1 second'),(p2,0,0,249,0,0,200,t+interval '1 second');
    UPDATE airplane SET status_id=s_flight WHERE airplane_id IN(p1,p2);
    -- полоса занята на высоте 99 м
    PERFORM pg_temp.check_result((SELECT count(*)=2 FROM runway_usage
        WHERE usage_id IN(u1,u2) AND released_at IS NULL),'99 metres does not release');
    UPDATE plane_positions SET altitude=250 WHERE airplane_id IN(p1,p2);
    -- освобождение на высоте 100 м
    PERFORM pg_temp.check_result((SELECT count(*)=2 FROM runway_usage
        WHERE usage_id IN(u1,u2) AND released_at IS NOT NULL),'100 metres releases multiple runways after state change');
    -- статус свободных полос
    PERFORM pg_temp.check_result((SELECT bool_and(is_free) FROM line WHERE line_id IN(r1,r2)), 'runway free flags');
    -- состояние вдали от аэропорта
    PERFORM pg_temp.check_result((SELECT count(*)=2 FROM airplane WHERE airplane_id IN(p1,p2)
        AND status_id=s_flight),'far positions preserve flight state');

    INSERT INTO plane_positions(airplane_id,latitude,longitude,altitude,pitch,direction,speed,time_utc)
    VALUES(p1,1,1,300,0,0,200,t-interval '1 second');
    -- старая позиция игнорируется
    PERFORM pg_temp.check_result((SELECT status_id=s_flight FROM airplane WHERE airplane_id=p1), 'historical position ignored');
    UPDATE plane_positions SET latitude=1+degrees(20.001/6371.0),longitude=1
    WHERE airplane_id IN(p1,p2) AND time_utc=t+interval '1 second';
    -- состояние дальше 20 км
    PERFORM pg_temp.check_result((SELECT count(*)=2 FROM airplane WHERE airplane_id IN(p1,p2)
        AND status_id=s_flight),'20.001 km preserves flight state');
    UPDATE plane_positions SET latitude=1+degrees(19.999/6371.0),longitude=1
    WHERE airplane_id IN(p1,p2) AND time_utc=t+interval '1 second';
    -- приближение нескольких самолётов
    PERFORM pg_temp.check_result((SELECT count(*)=2 FROM airplane WHERE airplane_id IN(p1,p2)
        AND status_id=s_land),'batch approach update');
    SELECT count(*) INTO n FROM journal WHERE object_id IN(p1,p2) AND action_description LIKE '%source: airplane_approach;%';
    UPDATE plane_positions SET latitude=latitude WHERE airplane_id IN(p1,p2);
    -- одна запись на переход
    PERFORM pg_temp.check_result((SELECT count(*)=n AND count(*)=2 FROM journal
        WHERE object_id IN(p1,p2) AND action_description LIKE '%source: airplane_approach;%'), 'approach logged once per transition');

    UPDATE airplane SET status_id=s_flight WHERE airplane_id IN(p1,p2);
    INSERT INTO plane_positions(airplane_id,latitude,longitude,altitude,pitch,direction,speed,time_utc)
    VALUES(p1,1,1,300,0,0,200,t+interval '2 seconds'),(p2,1,1,300,0,0,200,t+interval '2 seconds');
    -- добавление нескольких позиций
    PERFORM pg_temp.check_result((SELECT count(*)=2 FROM airplane WHERE airplane_id IN(p1,p2)
        AND status_id=s_land),'multiple inserted positions trigger approach');
    BEGIN
        UPDATE flight SET destination_airport_id=a3 WHERE flight_id=f2;
        CALL assign_runway(p2,a3,'landing');
        RAISE EXCEPTION 'Expected no runways error' USING ERRCODE='XX000';
    EXCEPTION WHEN raise_exception THEN
        -- нет полос
        PERFORM pg_temp.check_result(SQLERRM LIKE 'No runways%', 'no runways error');
    END;

    CALL assign_runway(p1,a2,'landing');
    SELECT usage_id INTO u1 FROM runway_usage WHERE flight_id=f1 AND operation_type='landing';
    UPDATE runway_usage SET occupied_at=clock_timestamp() WHERE usage_id=u1;
    UPDATE airplane SET status_id=s_wait WHERE airplane_id=p1;
    -- ожидание завершения рейса
    PERFORM pg_temp.check_result((SELECT released_at IS NULL FROM runway_usage WHERE usage_id=u1), 'landing waits for completed flight');
    UPDATE flight SET actual_land_time=t+interval '2 seconds' WHERE flight_id=f1;
    -- освобождение после завершения рейса
    PERFORM pg_temp.check_result((SELECT released_at IS NOT NULL FROM runway_usage WHERE usage_id=u1), 'landing released after flight completion');
    CALL assign_runway(p2,a2,'landing');
    SELECT usage_id INTO u2 FROM runway_usage WHERE flight_id=f2 AND operation_type='landing';
    UPDATE runway_usage SET occupied_at=clock_timestamp() WHERE usage_id=u2;
    UPDATE flight SET actual_land_time=t+interval '2 seconds' WHERE flight_id=f2;
    -- ожидание состояния проверки
    PERFORM pg_temp.check_result((SELECT released_at IS NULL FROM runway_usage WHERE usage_id=u2), 'completed flight waits for checking state');
    UPDATE airplane SET status_id=s_wait WHERE airplane_id=p2;
    -- освобождение после смены состояния
    PERFORM pg_temp.check_result((SELECT released_at IS NOT NULL FROM runway_usage WHERE usage_id=u2), 'landing released after state change');
    -- записи об освобождении полос
    PERFORM pg_temp.check_result((SELECT count(*)=4 FROM journal WHERE object_id IN(r1,r2,r3)
        AND action_description LIKE 'Runway released;%'), 'release journal');
    RAISE NOTICE 'ALL LAB 6 CHECKS PASSED';
END;
$$;

ROLLBACK;
