CREATE EXTENSION IF NOT EXISTS plpython3u;

CREATE OR REPLACE FUNCTION bench_peak_mb() RETURNS double precision
LANGUAGE plpython3u AS $$
import resource
return resource.getrusage(resource.RUSAGE_SELF).ru_maxrss / 1024.0
$$;