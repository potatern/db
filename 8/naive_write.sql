UPDATE public.line SET is_free = false
WHERE line_id = (SELECT line_id FROM public.runway_usage WHERE usage_id = :usage_id);
UPDATE public.runway_usage
SET occupied_at = GREATEST(clock_timestamp(), assigned_at)
WHERE usage_id = :usage_id;
COMMIT;
