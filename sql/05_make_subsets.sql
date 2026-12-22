DO $$
DECLARE n BIGINT;
BEGIN
    FOREACH n IN ARRAY ARRAY[10000, 100000, 1000000, 2000000, 3000000] LOOP
        EXECUTE format('DROP TABLE IF EXISTS train_%s', n);
        EXECUTE format('DROP TABLE IF EXISTS test_%s', n);
        EXECUTE format('CREATE TABLE train_%s AS SELECT * FROM features_full WHERE id <= %s AND split = ''train''', n, n);
        EXECUTE format('CREATE TABLE test_%s  AS SELECT * FROM features_full WHERE id <= %s AND split = ''test''', n, n);
        EXECUTE format('ANALYZE train_%s', n);
        EXECUTE format('ANALYZE test_%s', n);
    END LOOP;
END $$;