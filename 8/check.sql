SELECT line_id, count(*) AS occupied_count
FROM public.runway_usage
WHERE occupied_at IS NOT NULL AND released_at IS NULL
GROUP BY line_id
HAVING count(*) > 1;

SELECT l.line_id, l.is_free, count(u.usage_id) AS occupied_count
FROM public.line l
LEFT JOIN public.runway_usage u ON u.line_id = l.line_id
    AND u.occupied_at IS NOT NULL AND u.released_at IS NULL
GROUP BY l.line_id, l.is_free
HAVING l.is_free IS DISTINCT FROM (count(u.usage_id) = 0);
