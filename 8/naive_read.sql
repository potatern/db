BEGIN ISOLATION LEVEL READ COMMITTED;
SELECT l.is_free
FROM public.runway_usage u
JOIN public.line l ON l.line_id = u.line_id
WHERE u.usage_id = :usage_id
  AND u.occupied_at IS NULL AND u.released_at IS NULL;
