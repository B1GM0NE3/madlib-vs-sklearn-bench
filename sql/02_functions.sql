CREATE OR REPLACE FUNCTION u(i bigint, k int) RETURNS double precision
LANGUAGE sql IMMUTABLE PARALLEL SAFE AS
$$ SELECT ('x' || substr(md5(i::text || ':' || k::text), 1, 8))::bit(32)::bigint
         / 4294967296.0 $$;