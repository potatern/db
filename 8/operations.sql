CREATE SCHEMA lab8;

CREATE FUNCTION lab8.occupy_locked(p_usage_id bigint)
RETURNS boolean
LANGUAGE plpgsql
AS $$
DECLARE
    v_line_id bigint;
    v_free boolean;
BEGIN
    SELECT line_id INTO v_line_id
    FROM public.runway_usage
    WHERE usage_id = p_usage_id AND occupied_at IS NULL AND released_at IS NULL
    FOR UPDATE;
    IF NOT FOUND THEN
        RETURN false;
    END IF;

    SELECT is_free INTO v_free
    FROM public.line WHERE line_id = v_line_id FOR UPDATE;
    IF v_free IS DISTINCT FROM true THEN
        RETURN false;
    END IF;

    UPDATE public.line SET is_free = false WHERE line_id = v_line_id;
    UPDATE public.runway_usage
    SET occupied_at = GREATEST(clock_timestamp(), assigned_at)
    WHERE usage_id = p_usage_id;
    RETURN true;
END;
$$;

CREATE FUNCTION lab8.occupy_atomic(p_usage_id bigint)
RETURNS boolean
LANGUAGE plpgsql
AS $$
DECLARE
    v_line_id bigint;
    v_claimed_id bigint;
BEGIN
    SELECT line_id INTO v_line_id
    FROM public.runway_usage
    WHERE usage_id = p_usage_id AND occupied_at IS NULL AND released_at IS NULL
    FOR UPDATE;
    IF NOT FOUND THEN
        RETURN false;
    END IF;

    UPDATE public.line SET is_free = false
    WHERE line_id = v_line_id AND is_free
    RETURNING line_id INTO v_claimed_id;
    IF NOT FOUND THEN
        RETURN false;
    END IF;

    UPDATE public.runway_usage
    SET occupied_at = GREATEST(clock_timestamp(), assigned_at)
    WHERE usage_id = p_usage_id;
    RETURN true;
END;
$$;
