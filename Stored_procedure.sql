-- FUNCTION TO AUTOMATICALLY DETECT THE PARTITIONING COLUMN
CREATE OR REPLACE FUNCTION detect_partition_column(
    p_schema_name TEXT,
    p_table_name TEXT
) RETURNS TEXT
LANGUAGE plpgsql
AS $$
DECLARE
    partition_column TEXT;
    check_constraint_rec RECORD;
    constraint_text TEXT;
    possible_columns TEXT[] := ARRAY['created_date', 'created_at', 'creation_date', 'date_created', 'fecha_creacion', 'fecha'];
    col_name TEXT;
BEGIN
    RAISE NOTICE '  Detecting partition column for %.%', p_schema_name, p_table_name;
    
    -- Method 1: Search in CHECK constraints (traditional inheritance)
    FOR check_constraint_rec IN 
        SELECT 
            pc.conname as constraint_name,
            pg_get_constraintdef(pc.oid) as constraint_def
        FROM pg_constraint pc
        JOIN pg_class c ON c.oid = pc.conrelid
        JOIN pg_namespace n ON n.oid = c.relnamespace
        WHERE n.nspname = p_schema_name
        AND c.relname = p_table_name
        AND pc.contype = 'c'
        AND (pc.conname LIKE '%created_date%' OR pc.conname LIKE '%date%')
    LOOP
        constraint_text := check_constraint_rec.constraint_def;
        
        -- Search for common patterns in constraints
        IF constraint_text ~ 'created_date' THEN
            partition_column := 'created_date';
            RAISE NOTICE '  ✓ Column detected by constraint: %', partition_column;
            RETURN partition_column;
        ELSIF constraint_text ~ 'created_at' THEN
            partition_column := 'created_at';
            RAISE NOTICE '  ✓ Column detected by constraint: %', partition_column;
            RETURN partition_column;
        END IF;
    END LOOP;
    
    -- Method 2: Search in common column names
    FOR col_name IN SELECT unnest(possible_columns)
    LOOP
        IF EXISTS (
            SELECT 1 
            FROM information_schema.columns 
            WHERE table_schema = p_schema_name 
            AND table_name = p_table_name 
            AND column_name = col_name
        ) THEN
            partition_column := col_name;
            RAISE NOTICE '  ✓ Column detected by common name: %', partition_column;
            RETURN partition_column;
        END IF;
    END LOOP;
    
    -- Method 3: Search for date type columns
    SELECT column_name INTO partition_column
    FROM information_schema.columns 
    WHERE table_schema = p_schema_name 
    AND table_name = p_table_name 
    AND data_type IN ('date', 'timestamp without time zone', 'timestamp with time zone')
    ORDER BY 
        CASE 
            WHEN column_name LIKE '%create%' THEN 1
            WHEN column_name LIKE '%date%' THEN 2
            ELSE 3
        END,
        ordinal_position
    LIMIT 1;
    
    IF partition_column IS NOT NULL THEN
        RAISE NOTICE '  ✓ Column detected by date type: %', partition_column;
        RETURN partition_column;
    END IF;
    
    -- Method 4: Search in child table names (common pattern)
    SELECT 
        CASE 
            WHEN EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema = p_schema_name AND table_name = p_table_name AND column_name = 'created_date') THEN 'created_date'
            WHEN EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema = p_schema_name AND table_name = p_table_name AND column_name = 'fecha_creacion') THEN 'fecha_creacion'
            ELSE NULL
        END INTO partition_column;
    
    IF partition_column IS NOT NULL THEN
        RAISE NOTICE '  ✓ Column detected by common pattern: %', partition_column;
        RETURN partition_column;
    END IF;
    
    RAISE EXCEPTION 'Could not automatically detect partition column for table %.%', p_schema_name, p_table_name;
    RETURN NULL;
    
EXCEPTION WHEN others THEN
    RAISE WARNING '  ✗ Error detecting partition column: %', SQLERRM;
    RETURN NULL;
END;
$$;


-- FUNCTION TO VERIFY AND SYNCHRONIZE COLUMNS BETWEEN PARENT AND CHILDREN
CREATE OR REPLACE FUNCTION verify_and_sync_columns(
    p_schema_name TEXT,
    p_parent_table TEXT,
    p_child_table TEXT
) RETURNS BOOLEAN
LANGUAGE plpgsql
AS $$
DECLARE
    sql_text TEXT;
    parent_columns TEXT[];
    child_columns TEXT[];
    missing_in_child TEXT[];
    missing_in_parent TEXT[];
    extra_in_child TEXT[];
    column_def TEXT;
    col_rec RECORD;
    sync_needed BOOLEAN := FALSE;
    data_count INTEGER;
BEGIN
    RAISE NOTICE '  Verifying column synchronization between % and %', p_parent_table, p_child_table;
    
    -- Get parent table columns
    SELECT ARRAY_AGG(column_name ORDER BY ordinal_position)
    INTO parent_columns
    FROM information_schema.columns
    WHERE table_schema = p_schema_name
    AND table_name = p_parent_table;
    
    -- Get child table columns
    SELECT ARRAY_AGG(column_name ORDER BY ordinal_position)
    INTO child_columns
    FROM information_schema.columns
    WHERE table_schema = p_schema_name
    AND table_name = p_child_table;
    
    -- Find missing columns in child
    SELECT ARRAY_AGG(col)
    INTO missing_in_child
    FROM unnest(parent_columns) AS col
    WHERE col NOT IN (SELECT unnest(child_columns));
    
    -- Find missing columns in parent
    SELECT ARRAY_AGG(col)
    INTO missing_in_parent
    FROM unnest(child_columns) AS col
    WHERE col NOT IN (SELECT unnest(parent_columns));
    
    -- Find extra columns in child (not in parent)
    SELECT ARRAY_AGG(col)
    INTO extra_in_child
    FROM unnest(child_columns) AS col
    WHERE col NOT IN (SELECT unnest(parent_columns));
    
    -- Show differences
    IF array_length(missing_in_child, 1) > 0 THEN
        RAISE WARNING '  ⚠️ Missing columns in child: %', missing_in_child;
        sync_needed := TRUE;
    END IF;
    
    IF array_length(missing_in_parent, 1) > 0 THEN
        RAISE WARNING '  ⚠️ Missing columns in parent: %', missing_in_parent;
        -- For migration, we focus on synchronizing child with parent
    END IF;
    
    IF array_length(extra_in_child, 1) > 0 THEN
        RAISE WARNING '  ⚠️ Extra columns in child: %', extra_in_child;
        sync_needed := TRUE;
    END IF;
    
    -- If no differences
    IF NOT sync_needed THEN
        RAISE NOTICE '  ✓ Columns synchronized correctly';
        RETURN TRUE;
    END IF;
    
    -- SYNCHRONIZE COLUMNS
    RAISE NOTICE '  Synchronizing columns...';
    
    -- 1. Add missing columns to child
    IF array_length(missing_in_child, 1) > 0 THEN
        RAISE NOTICE '  Adding missing columns to child...';
        
        FOR col_rec IN 
            SELECT 
                c.column_name,
                c.data_type,
                c.character_maximum_length,
                c.numeric_precision,
                c.numeric_scale,
                c.is_nullable,
                c.column_default
            FROM information_schema.columns c
            WHERE c.table_schema = p_schema_name
            AND c.table_name = p_parent_table
            AND c.column_name = ANY(missing_in_child)
            ORDER BY c.ordinal_position
        LOOP
            BEGIN
                -- Build column definition
                column_def := format('%I %s', 
                    col_rec.column_name, 
                    col_rec.data_type
                );
                
                -- Add length for character types
                IF col_rec.character_maximum_length IS NOT NULL THEN
                    column_def := column_def || format('(%s)', col_rec.character_maximum_length);
                ELSIF col_rec.numeric_precision IS NOT NULL THEN
                    IF col_rec.numeric_scale IS NOT NULL THEN
                        column_def := column_def || format('(%s,%s)', col_rec.numeric_precision, col_rec.numeric_scale);
                    ELSE
                        column_def := column_def || format('(%s)', col_rec.numeric_precision);
                    END IF;
                END IF;
                
                -- Add NOT NULL if applicable
                IF col_rec.is_nullable = 'NO' THEN
                    column_def := column_def || ' NOT NULL';
                END IF;
                
                -- Add DEFAULT if exists
                IF col_rec.column_default IS NOT NULL THEN
                    column_def := column_def || ' DEFAULT ' || col_rec.column_default;
                END IF;
                
                -- Execute ALTER TABLE
                sql_text := format(
                    'ALTER TABLE %I.%I ADD COLUMN %s',
                    p_schema_name, p_child_table, column_def
                );
                
                EXECUTE sql_text;
                RAISE NOTICE '  ✓ Column added: %', col_rec.column_name;
                
            EXCEPTION WHEN others THEN
                RAISE WARNING '  ✗ Error adding column %: %', col_rec.column_name, SQLERRM;
            END;
        END LOOP;
    END IF;
    
    -- 2. Remove extra columns from child (with caution)
    IF array_length(extra_in_child, 1) > 0 THEN
        RAISE NOTICE '  Verifying extra columns in child...';
        
        FOREACH column_def IN ARRAY extra_in_child
        LOOP
            -- Check if column has data before deleting it
            EXECUTE format(
                'SELECT COUNT(*) FROM %I.%I WHERE %I IS NOT NULL',
                p_schema_name, p_child_table, column_def
            ) INTO data_count;
            
            IF data_count > 0 THEN
                RAISE WARNING '  ⚠️ Column % has % records with data, cannot delete', column_def, data_count;
            ELSE
                BEGIN
                    sql_text := format(
                        'ALTER TABLE %I.%I DROP COLUMN %I',
                        p_schema_name, p_child_table, column_def
                    );
                    
                    EXECUTE sql_text;
                    RAISE NOTICE '  ✓ Column deleted: %', column_def;
                    
                EXCEPTION WHEN others THEN
                    RAISE WARNING '  ✗ Error deleting column %: %', column_def, SQLERRM;
                END;
            END IF;
        END LOOP;
    END IF;
    
    RAISE NOTICE '  ✅ Column synchronization completed';
    RETURN TRUE;
    
EXCEPTION WHEN others THEN
    RAISE WARNING '  ✗ Error in column synchronization: %', SQLERRM;
    RETURN FALSE;
END;
$$;


-- IMPROVED FUNCTION TO EXTRACT DATA WITH CHECK CONSTRAINT HANDLING
CREATE OR REPLACE FUNCTION extract_out_of_range_data_simple(
    p_schema_name TEXT,
    p_child_table TEXT,
    p_temp_table TEXT,
    p_start_date DATE,
    p_end_date DATE,
    p_partition_column TEXT
) RETURNS VOID
LANGUAGE plpgsql
AS $$
DECLARE
    sql_text TEXT;
    out_of_range_count BIGINT;
    constraint_name TEXT;
BEGIN
    RAISE NOTICE '  Extracting out-of-range data from % to % (column: %)', 
        p_child_table, p_temp_table, p_partition_column;
    
    -- Step 1: Count out-of-range records
    EXECUTE format(
        'SELECT COUNT(*) FROM %I.%I WHERE %I < %L OR %I >= %L',
        p_schema_name, p_child_table, 
        p_partition_column, p_start_date,
        p_partition_column, p_end_date
    ) INTO out_of_range_count;
    
    RAISE NOTICE '  Out-of-range records: %', out_of_range_count;
    
    IF out_of_range_count > 0 THEN
        -- Step 2: Create temporary table WITHOUT CHECK constraints
        sql_text := format(
            'CREATE TABLE %I.%I AS TABLE %I.%I WITH NO DATA',
            p_schema_name, p_temp_table,
            p_schema_name, p_child_table
        );
        EXECUTE sql_text;
        
        -- Step 3: Remove CHECK constraints from temporary table if they exist
        FOR constraint_name IN 
            SELECT conname 
            FROM pg_constraint 
            WHERE conrelid = (SELECT oid FROM pg_class WHERE relname = p_temp_table AND relnamespace = (SELECT oid FROM pg_namespace WHERE nspname = p_schema_name))
            AND contype = 'c'
        LOOP
            BEGIN
                EXECUTE format(
                    'ALTER TABLE %I.%I DROP CONSTRAINT %I',
                    p_schema_name, p_temp_table, constraint_name
                );
                RAISE NOTICE '  ✓ CHECK constraint removed: %', constraint_name;
            EXCEPTION WHEN others THEN
                RAISE NOTICE '  ℹ️ Could not remove constraint: %', constraint_name;
            END;
        END LOOP;
        
        -- Step 4: Insert out-of-range data into temporary table
        sql_text := format(
            'INSERT INTO %I.%I 
             SELECT * FROM %I.%I 
             WHERE %I < %L OR %I >= %L',
            p_schema_name, p_temp_table,
            p_schema_name, p_child_table,
            p_partition_column, p_start_date,
            p_partition_column, p_end_date
        );
        EXECUTE sql_text;
        
        -- Step 5: Delete out-of-range data from original
        sql_text := format(
            'DELETE FROM %I.%I 
             WHERE %I < %L OR %I >= %L',
            p_schema_name, p_child_table,
            p_partition_column, p_start_date,
            p_partition_column, p_end_date
        );
        EXECUTE sql_text;
        
        RAISE NOTICE '  ✓ Extracted % out-of-range records', out_of_range_count;
    ELSE
        RAISE NOTICE '  ℹ️ No out-of-range data';
    END IF;
    
EXCEPTION WHEN others THEN
    RAISE WARNING '  ✗ Error in simple extraction: %', SQLERRM;
END;
$$;


-- CORRECTED FUNCTION - INSERT OUT-OF-RANGE DATA AFTER ALL PARTITIONS
CREATE OR REPLACE FUNCTION reinsert_out_of_range_data_simple(
    p_schema_name TEXT,
    p_parent_table TEXT,
    p_temp_table TEXT
) RETURNS VOID
LANGUAGE plpgsql
AS $$
DECLARE
    sql_text TEXT;
    inserted_count BIGINT;
    total_count BIGINT;
    fallback_table TEXT;
BEGIN
    RAISE NOTICE '  Inserting out-of-range data into parent table %', p_parent_table;
    
    -- Count records in temporary table
    EXECUTE format('SELECT COUNT(*) FROM %I.%I', p_schema_name, p_temp_table) INTO total_count;
    
    IF total_count = 0 THEN
        RAISE NOTICE '  ℹ️ No out-of-range data to insert';
        -- Delete empty temporary table
        BEGIN
            EXECUTE format('DROP TABLE IF EXISTS %I.%I', p_schema_name, p_temp_table);
        EXCEPTION WHEN others THEN
            NULL;
        END;
        RETURN;
    END IF;
    
    RAISE NOTICE '  ℹ️ Attempting to insert % out-of-range records into parent table...', total_count;
    
    -- NOW attempt direct insertion - after all partitions are attached
    -- the parent table should be able to handle any date range
    BEGIN
        sql_text := format(
            'INSERT INTO %I.%I SELECT * FROM %I.%I',
            p_schema_name, p_parent_table,
            p_schema_name, p_temp_table
        );
        
        EXECUTE sql_text;
        GET DIAGNOSTICS inserted_count = ROW_COUNT;
        RAISE NOTICE '  ✓ Inserted % out-of-range records into parent table', inserted_count;
        
        -- Delete temporary table after successful insertion
        BEGIN
            EXECUTE format('DROP TABLE IF EXISTS %I.%I', p_schema_name, p_temp_table);
            RAISE NOTICE '  ✓ Temporary table deleted';
        EXCEPTION WHEN others THEN
            RAISE NOTICE '  ℹ️ Could not delete temporary table: %', SQLERRM;
        END;
        
    EXCEPTION WHEN others THEN
        RAISE WARNING '  ✗ Error inserting out-of-range data: %', SQLERRM;
        RAISE NOTICE '  ℹ️ Out-of-range data does not match any existing partition range';
        
        -- Create backup table for manual inspection
        fallback_table := p_temp_table || '_manual_review';
        BEGIN
            EXECUTE format('ALTER TABLE %I.%I RENAME TO %I', p_schema_name, p_temp_table, fallback_table);
            RAISE NOTICE '  ✓ Problematic data saved for manual review: %', fallback_table;
        EXCEPTION WHEN others THEN
            RAISE WARNING '  ✗ Error creating backup table: %', SQLERRM;
            -- If cannot rename, at least keep the temporary table
        END;
    END;
END;
$$;


-- IMPROVED FUNCTION TO CREATE INDEXES WITH SHORT NAMES
CREATE OR REPLACE FUNCTION create_index_safely(
    p_schema_name TEXT,
    p_table_name TEXT,
    p_index_name TEXT,
    p_index_def TEXT,
    p_is_unique BOOLEAN,
    p_partition_column TEXT
) RETURNS BOOLEAN
LANGUAGE plpgsql
AS $$
DECLARE
    new_index_name TEXT;
    short_index_name TEXT;
    sql_text TEXT;
    max_length CONSTANT INTEGER := 63; -- PostgreSQL limit for identifiers
    index_columns TEXT;
    using_clause TEXT;
    where_clause TEXT;
BEGIN
    -- Generate base name for index
    IF position(p_table_name in p_index_name) > 0 THEN
        new_index_name := REPLACE(p_index_name, p_table_name, p_table_name || '_idx');
    ELSE
        new_index_name := p_table_name || '_idx_' || p_index_name;
    END IF;
    
    -- Shorten name if too long
    IF length(new_index_name) > max_length THEN
        -- Create hash of original name to maintain uniqueness
        short_index_name := left(new_index_name, max_length - 9) || '_' || substr(md5(new_index_name), 1, 8);
        RAISE NOTICE '  ℹ️ Index name truncated: % → %', new_index_name, short_index_name;
        new_index_name := short_index_name;
    END IF;
    
    -- Check if index already exists
    IF EXISTS (
        SELECT 1 FROM pg_indexes 
        WHERE schemaname = p_schema_name 
        AND indexname = new_index_name
    ) THEN
        RAISE NOTICE '  ℹ️ Index already exists: %', new_index_name;
        RETURN TRUE;
    END IF;
    
    -- Extract index definition components
    index_columns := substring(p_index_def from '\([^)]+\)');
    using_clause := substring(p_index_def from 'USING [^\(]+');
    where_clause := substring(p_index_def from 'WHERE .+$');
    
    -- Build SQL statement to create index
    IF p_is_unique THEN
        -- For unique indexes, include partition column
        sql_text := format('CREATE UNIQUE INDEX %I ON %I.%I %s', 
                          new_index_name, p_schema_name, p_table_name, using_clause);
        
        IF index_columns IS NOT NULL THEN
            -- Remove existing parentheses and add partition column
            sql_text := sql_text || ' (' || trim(both '()' from index_columns) || ', ' || p_partition_column || ')';
        ELSE
            sql_text := sql_text || ' (' || p_partition_column || ')';
        END IF;
    ELSE
        -- For non-unique indexes, use original definition
        sql_text := format('CREATE INDEX %I ON %I.%I %s %s %s', 
                          new_index_name, p_schema_name, p_table_name, 
                          using_clause, index_columns, 
                          COALESCE(where_clause, ''));
    END IF;
    
    -- Clean extra spaces
    sql_text := regexp_replace(sql_text, '\s+', ' ', 'g');
    sql_text := trim(sql_text);
    
    -- Execute index creation
    BEGIN
        EXECUTE sql_text;
        RAISE NOTICE '  ✓ Index created: %', new_index_name;
        RETURN TRUE;
    EXCEPTION WHEN others THEN
        RAISE WARNING '  ✗ Error creating index %: %', new_index_name, SQLERRM;
        RAISE NOTICE '  SQL: %', sql_text;
        RETURN FALSE;
    END;
END;
$$;


-- IMPROVED FUNCTION TO ATTACH PARTITIONS - WITHOUT IMMEDIATE REINSERTION
CREATE OR REPLACE FUNCTION attach_partition_to_table(
    p_schema_name TEXT,
    p_table_name TEXT,
    p_target_table TEXT,
    p_child_table TEXT
) RETURNS VOID
LANGUAGE plpgsql
AS $$
DECLARE
    sql_text TEXT;
    year_month TEXT;
    start_date DATE;
    end_date DATE;
    v_child_oid OID;
    v_92_parent_oid OID;
    v_inherits_count INTEGER;
    parent_rec RECORD;
    v_is_orphaned BOOLEAN;
    out_of_range_count BIGINT;
    temp_table_name TEXT;
    columns_synced BOOLEAN := FALSE;
    partition_column TEXT;
    constraint_rec RECORD;
BEGIN
    BEGIN
        RAISE NOTICE 'Processing child table: %', p_child_table;
        
        -- AUTOMATICALLY DETECT PARTITION COLUMN
        partition_column := detect_partition_column(p_schema_name, p_target_table);
        
        IF partition_column IS NULL THEN
            RAISE EXCEPTION 'Could not detect partition column';
        END IF;
        
        RAISE NOTICE '  Partition column detected: %', partition_column;
        
        -- VERIFY AND SYNCHRONIZE COLUMNS FIRST
        columns_synced := verify_and_sync_columns(
            p_schema_name,
            p_target_table,
            p_child_table
        );
        
        IF NOT columns_synced THEN
            RAISE WARNING '  ❌ Could not synchronize columns, skipping partition';
            RETURN;
        END IF;
        
        -- Get OIDs for precise verification
        SELECT oid INTO v_child_oid 
        FROM pg_class 
        WHERE relname = p_child_table 
        AND relnamespace = (SELECT oid FROM pg_namespace WHERE nspname = p_schema_name);
        
        SELECT oid INTO v_92_parent_oid 
        FROM pg_class 
        WHERE relname = p_table_name || '_92' 
        AND relnamespace = (SELECT oid FROM pg_namespace WHERE nspname = p_schema_name);
        
        -- Check if it's an orphaned table (has no inheritances)
        IF v_child_oid IS NOT NULL THEN
            SELECT COUNT(*) INTO v_inherits_count
            FROM pg_inherits 
            WHERE inhrelid = v_child_oid;
            
            v_is_orphaned := (v_inherits_count = 0);
            
            IF NOT v_is_orphaned THEN
                RAISE NOTICE '  Table has % inheritance(s), removing...', v_inherits_count;
                
                -- Remove ALL inheritances from this table
                FOR parent_rec IN 
                    SELECT 
                        (SELECT nspname FROM pg_namespace WHERE oid = c.relnamespace) as parent_schema,
                        c.relname as parent_table
                    FROM pg_inherits i
                    JOIN pg_class c ON i.inhparent = c.oid
                    WHERE i.inhrelid = v_child_oid
                LOOP
                    BEGIN
                        sql_text := format(
                            'ALTER TABLE %I.%I NO INHERIT %I.%I',
                            p_schema_name,
                            p_child_table,
                            parent_rec.parent_schema,
                            parent_rec.parent_table
                        );
                        EXECUTE sql_text;
                        RAISE NOTICE '  ✓ Removed inheritance from: %.%', 
                            parent_rec.parent_schema, parent_rec.parent_table;
                    EXCEPTION WHEN others THEN
                        RAISE WARNING '  ✗ Error removing inheritance: %', SQLERRM;
                    END;
                END LOOP;
            END IF;
        END IF;
        
        -- REMOVE CHECK CONSTRAINTS FROM CHILD TABLE BEFORE CONTINUING
        FOR constraint_rec IN 
            SELECT conname 
            FROM pg_constraint 
            WHERE conrelid = (SELECT oid FROM pg_class WHERE relname = p_child_table AND relnamespace = (SELECT oid FROM pg_namespace WHERE nspname = p_schema_name))
            AND contype = 'c'
            AND (conname LIKE '%partition_check%' OR conname LIKE '%created_date%' OR conname LIKE '%' || partition_column || '%')
        LOOP
            BEGIN
                EXECUTE format(
                    'ALTER TABLE %I.%I DROP CONSTRAINT %I',
                    p_schema_name, p_child_table, constraint_rec.conname
                );
                RAISE NOTICE '  ✓ CHECK constraint removed: %', constraint_rec.conname;
            EXCEPTION WHEN others THEN
                RAISE NOTICE '  ℹ️ Could not remove constraint: %', constraint_rec.conname;
            END;
        END LOOP;
        
        -- Set partition column as not null ONLY if it isn't already
        BEGIN
            IF EXISTS (
                SELECT 1 
                FROM information_schema.columns 
                WHERE table_schema = p_schema_name 
                AND table_name = p_child_table 
                AND column_name = partition_column
                AND is_nullable = 'YES'
            ) THEN
                sql_text := format(
                    'ALTER TABLE %I.%I ALTER COLUMN %I SET NOT NULL',
                    p_schema_name, 
                    p_child_table,
                    partition_column
                );
                EXECUTE sql_text;
                RAISE NOTICE '  ✓ Column % set as NOT NULL', partition_column;
            ELSE
                RAISE NOTICE '  ℹ️ Column % is already NOT NULL', partition_column;
            END IF;
        EXCEPTION WHEN others THEN
            RAISE NOTICE '  ℹ️ Could not modify %: %', partition_column, SQLERRM;
        END;

        -- Drop PK if exists
        BEGIN
            sql_text := format(
                'ALTER TABLE %I.%I DROP CONSTRAINT IF EXISTS %I_pkey',
                p_schema_name, 
                p_child_table,
                p_child_table
            );
            EXECUTE sql_text;
            RAISE NOTICE '  ✓ PK dropped (if existed)';
        EXCEPTION WHEN others THEN
            RAISE NOTICE '  ℹ️ Could not drop PK: %', SQLERRM;
        END;
        
        -- Attach as native partition
        IF p_child_table ~ '[0-9]{4}_[0-9]{2}' THEN
            year_month := (regexp_matches(p_child_table, '([0-9]{4}_[0-9]{2})'))[1];
            start_date := to_date(replace(year_month, '_', '-') || '-01', 'YYYY-MM-DD');
            end_date := start_date + INTERVAL '1 month';
            
            RAISE NOTICE '  Attaching partition: % → % to %', 
                p_child_table, start_date, end_date;
            
            -- CHECK IF THERE IS OUT-OF-RANGE DATA
            EXECUTE format(
                'SELECT COUNT(*) FROM %I.%I WHERE %I < %L OR %I >= %L',
                p_schema_name, p_child_table, 
                partition_column, start_date,
                partition_column, end_date
            ) INTO out_of_range_count;
            
            IF out_of_range_count > 0 THEN
                RAISE WARNING '  ⚠️ Found % records out of range [%, %)', 
                             out_of_range_count, start_date, end_date;
                
                -- Create temporary table for out-of-range data
                temp_table_name := 'temp_out_of_range_' || replace(p_child_table, '.', '_');
                
                -- Extract out-of-range data to temporary table
                BEGIN
                    PERFORM extract_out_of_range_data_simple(
                        p_schema_name,
                        p_child_table,
                        temp_table_name,
                        start_date,
                        end_date,
                        partition_column
                    );
                    RAISE NOTICE '  ✓ Out-of-range data extracted to temporary table: %', temp_table_name;
                    
                    -- NOTE: We do NOT attempt to reinsert here immediately.
                    -- Out-of-range data will be handled after all 
                    -- partitions are attached
                    
                EXCEPTION WHEN others THEN
                    RAISE WARNING '  ✗ Error extracting out-of-range data: %', SQLERRM;
                END;
            END IF;
            
            -- Attempt to attach partition
            sql_text := format(
                'ALTER TABLE %I.%I ATTACH PARTITION %I.%I FOR VALUES FROM (%L) TO (%L)',
                p_schema_name, p_target_table,
                p_schema_name, p_child_table,
                start_date, end_date
            );
            
            BEGIN
                EXECUTE sql_text;
                RAISE NOTICE '  ✓ ATTACH PARTITION completed';
                
                -- NOTE: We do not attempt to reinsert out-of-range data here
                -- It will be handled after all partitions are attached
                
            EXCEPTION WHEN others THEN
                RAISE WARNING '  ✗ Error in ATTACH PARTITION: %', SQLERRM;
            END;
        ELSE
            RAISE WARNING '  ✗ Name format not recognized: %', p_child_table;
        END IF;
        
        RAISE NOTICE '  ✅ Partition % processed', p_child_table;
        
    EXCEPTION WHEN others THEN
        RAISE WARNING '  ✗ Error processing child table %: %', p_child_table, SQLERRM;
    END;
END;
$$;


-- FUNCTION TO RECOVER ORPHANED TABLES WITH AUTOMATIC DETECTION
CREATE OR REPLACE FUNCTION recover_orphaned_partition(
    p_schema_name TEXT,
    p_table_name TEXT,
    p_child_table TEXT
) RETURNS VOID
LANGUAGE plpgsql
AS $$
DECLARE
    sql_text TEXT;
    year_month TEXT;
    start_date DATE;
    end_date DATE;
    v_null_count INTEGER;
    out_of_range_count BIGINT;
    temp_table_name TEXT;
    extract_success BOOLEAN := FALSE;
    columns_synced BOOLEAN := FALSE;
    partition_column TEXT;
BEGIN
    RAISE NOTICE '  Recovering orphaned table: %', p_child_table;
    
    -- DETECT PARTITION COLUMN
    partition_column := detect_partition_column(p_schema_name, p_table_name);
    
    IF partition_column IS NULL THEN
        RAISE EXCEPTION 'Could not detect partition column';
    END IF;
    
    RAISE NOTICE '  Partition column detected: %', partition_column;
    
    -- VERIFY AND SYNCHRONIZE COLUMNS FIRST
    columns_synced := verify_and_sync_columns(
        p_schema_name,
        p_table_name,
        p_child_table
    );
    
    IF NOT columns_synced THEN
        RAISE EXCEPTION 'Could not synchronize columns for orphaned table %', p_child_table;
    END IF;
    
    -- 1. Verify that partition column is NOT NULL
    BEGIN
        IF EXISTS (
            SELECT 1 
            FROM information_schema.columns 
            WHERE table_schema = p_schema_name 
            AND table_name = p_child_table 
            AND column_name = partition_column
            AND is_nullable = 'YES'
        ) THEN
            EXECUTE format(
                'SELECT COUNT(*) FROM %I.%I WHERE %I IS NULL',
                p_schema_name, p_child_table, partition_column
            ) INTO v_null_count;
            
            IF v_null_count = 0 THEN
                sql_text := format(
                    'ALTER TABLE %I.%I ALTER COLUMN %I SET NOT NULL',
                    p_schema_name, p_child_table, partition_column
                );
                EXECUTE sql_text;
                RAISE NOTICE '  ✓ Column % set as NOT NULL', partition_column;
            ELSE
                RAISE EXCEPTION 'Cannot set NOT NULL: there are % NULL values in %', v_null_count, partition_column;
            END IF;
        ELSE
            RAISE NOTICE '  ℹ️ Column % is already NOT NULL', partition_column;
        END IF;
    EXCEPTION WHEN others THEN
        RAISE WARNING '  ⚠️ Could not verify %: %', partition_column, SQLERRM;
    END;

    -- 2. Verify it doesn't have conflicting PK
    BEGIN
        sql_text := format(
            'ALTER TABLE %I.%I DROP CONSTRAINT IF EXISTS %I_pkey',
            p_schema_name, p_child_table, p_child_table
        );
        EXECUTE sql_text;
        RAISE NOTICE '  ✓ PK dropped (if existed)';
    EXCEPTION WHEN others THEN
        RAISE NOTICE '  ℹ️ Could not drop PK: %', SQLERRM;
    END;
    
    -- 3. Attach as native partition
    IF p_child_table ~ '[0-9]{4}_[0-9]{2}' THEN
        year_month := (regexp_matches(p_child_table, '([0-9]{4}_[0-9]{2})'))[1];
        start_date := to_date(replace(year_month, '_', '-') || '-01', 'YYYY-MM-DD');
        end_date := start_date + INTERVAL '1 month';
        
        RAISE NOTICE '  Attaching orphaned partition: % → % to %', 
            p_child_table, start_date, end_date;
        
        -- CHECK IF THERE IS OUT-OF-RANGE DATA
        EXECUTE format(
            'SELECT COUNT(*) FROM %I.%I WHERE %I < %L OR %I >= %L',
            p_schema_name, p_child_table, 
            partition_column, start_date,
            partition_column, end_date
        ) INTO out_of_range_count;
        
        IF out_of_range_count > 0 THEN
            RAISE WARNING '  ⚠️ Found % records out of range [%, %)', 
                         out_of_range_count, start_date, end_date;
            
            -- Create temporary table for out-of-range data
            temp_table_name := 'temp_out_of_range_' || replace(p_child_table, '.', '_');
            
            -- Extract out-of-range data to temporary table
            BEGIN
                PERFORM extract_out_of_range_data_simple(
                    p_schema_name,
                    p_child_table,
                    temp_table_name,
                    start_date,
                    end_date,
                    partition_column
                );
                extract_success := TRUE;
                RAISE NOTICE '  ✓ Out-of-range data extracted to temporary table';
            EXCEPTION WHEN others THEN
                RAISE WARNING '  ✗ Error extracting out-of-range data: %', SQLERRM;
                extract_success := FALSE;
            END;
        END IF;
        
        sql_text := format(
            'ALTER TABLE %I.%I ATTACH PARTITION %I.%I FOR VALUES FROM (%L) TO (%L)',
            p_schema_name, p_table_name,
            p_schema_name, p_child_table,
            start_date, end_date
        );
        
        BEGIN
            EXECUTE sql_text;
            RAISE NOTICE '  ✓ ATTACH PARTITION completed for orphaned table';
            
            -- If there is out-of-range data and it was extracted successfully, insert it into parent table
            IF out_of_range_count > 0 AND extract_success THEN
                RAISE NOTICE '  Inserting out-of-range data into parent table...';
                PERFORM reinsert_out_of_range_data_simple(
                    p_schema_name,
                    p_table_name,
                    temp_table_name
                );
            END IF;
            
        EXCEPTION WHEN others THEN
            RAISE EXCEPTION 'Error in ATTACH PARTITION for orphaned table: %', SQLERRM;
        END;
    ELSE
        RAISE EXCEPTION 'Name format not recognized for orphaned table: %', p_child_table;
    END IF;
    
    RAISE NOTICE '  ✅ Orphaned table % recovered successfully', p_child_table;
END;
$$;


-- FUNCTION TO COMPLETE PARTIAL MIGRATION WITH ORPHAN DETECTION
CREATE OR REPLACE FUNCTION complete_partial_migration(
    p_schema_name TEXT,
    p_table_name TEXT,
    p_child_tables TEXT[]
) RETURNS VOID
LANGUAGE plpgsql
AS $$
DECLARE
    sql_text TEXT;
    child_table_name TEXT;
    attached_count INTEGER := 0;
    total_count INTEGER := 0;
    orphaned_count INTEGER := 0;
    v_child_oid OID;
    v_parent_oid OID;
    v_92_parent_oid OID;
    v_inherits_count INTEGER;
    v_is_partition BOOLEAN;
BEGIN
    RAISE NOTICE 'Completing migration for: %.%', p_schema_name, p_table_name;
    
    -- Get parent table OIDs
    SELECT oid INTO v_parent_oid 
    FROM pg_class 
    WHERE relname = p_table_name 
    AND relnamespace = (SELECT oid FROM pg_namespace WHERE nspname = p_schema_name);
    
    SELECT oid INTO v_92_parent_oid 
    FROM pg_class 
    WHERE relname = p_table_name || '_92' 
    AND relnamespace = (SELECT oid FROM pg_namespace WHERE nspname = p_schema_name);
    
    -- Check which partitions are already attached and detect orphans
    RAISE NOTICE '--- CHECKING PARTITION STATUS ---';
    
    FOREACH child_table_name IN ARRAY p_child_tables
    LOOP
        total_count := total_count + 1;
        
        -- Get child table OID
        SELECT oid INTO v_child_oid 
        FROM pg_class 
        WHERE relname = child_table_name 
        AND relnamespace = (SELECT oid FROM pg_namespace WHERE nspname = p_schema_name);
        
        IF v_child_oid IS NOT NULL THEN
            -- Check if it's native partition
            SELECT EXISTS (
                SELECT 1 FROM pg_inherits 
                WHERE inhrelid = v_child_oid
                AND inhparent = v_parent_oid
            ) INTO v_is_partition;
            
            IF v_is_partition THEN
                RAISE NOTICE '✓ Partition already attached: %', child_table_name;
            ELSE
                -- Check if it still inherits from _92 table (migration in progress)
                IF EXISTS (
                    SELECT 1 FROM pg_inherits 
                    WHERE inhrelid = v_child_oid
                    AND inhparent = v_92_parent_oid
                ) THEN
                    -- This partition still inherits from _92, needs to be processed
                    RAISE NOTICE 'Processing pending partition: %', child_table_name;
                    PERFORM attach_partition_to_table(
                        p_schema_name,
                        p_table_name,
                        p_table_name, -- The temporary table already has the original name
                        child_table_name
                    );
                    attached_count := attached_count + 1;
                ELSE
                    -- ORPHANED TABLE: Doesn't inherit from _92 nor is native partition
                    RAISE WARNING '⚠️ Orphaned table detected: %', child_table_name;
                    RAISE NOTICE '  Recovering orphaned table...';
                    
                    -- Attempt to attach directly without removing inheritances (it doesn't have them anymore)
                    BEGIN
                        -- Only apply necessary steps for orphaned table
                        PERFORM recover_orphaned_partition(
                            p_schema_name,
                            p_table_name,
                            child_table_name
                        );
                        orphaned_count := orphaned_count + 1;
                        attached_count := attached_count + 1;
                    EXCEPTION WHEN others THEN
                        RAISE WARNING '  ✗ Could not recover orphaned table %: %', child_table_name, SQLERRM;
                    END;
                END IF;
            END IF;
        ELSE
            RAISE WARNING '⚠️ Could not find OID for: %', child_table_name;
        END IF;
    END LOOP;
    
    RAISE NOTICE '--- COMPLETION SUMMARY ---';
    RAISE NOTICE 'Partitions attached: %', attached_count;
    RAISE NOTICE 'Orphaned tables recovered: %', orphaned_count;
    RAISE NOTICE 'Existing partitions: %', total_count - attached_count - orphaned_count;
    RAISE NOTICE 'Total partitions: %', total_count;
END;
$$;


-- NEW FUNCTION TO PROCESS ALL OUT-OF-RANGE DATA AFTER MIGRATION
CREATE OR REPLACE FUNCTION process_all_out_of_range_data(
    p_schema_name TEXT,
    p_table_name TEXT
) RETURNS VOID
LANGUAGE plpgsql
AS $$
DECLARE
    sql_text TEXT;
    temp_table_rec RECORD;
    total_tables INTEGER := 0;
    processed_tables INTEGER := 0;
    total_records BIGINT := 0;
    inserted_records BIGINT := 0;
BEGIN
    RAISE NOTICE '=== PROCESSING ALL OUT-OF-RANGE DATA FOR %.% ===', p_schema_name, p_table_name;
    
    -- Count temporary tables with out-of-range data
    SELECT COUNT(*) INTO total_tables
    FROM information_schema.tables 
    WHERE table_schema = p_schema_name 
    AND table_name LIKE 'temp_out_of_range_%';
    
    IF total_tables = 0 THEN
        RAISE NOTICE '  ℹ️ No temporary tables with out-of-range data';
        RETURN;
    END IF;
    
    RAISE NOTICE '  ℹ️ Found % temporary tables with out-of-range data', total_tables;
    
    -- Process each temporary table
    FOR temp_table_rec IN 
        SELECT table_name 
        FROM information_schema.tables 
        WHERE table_schema = p_schema_name 
        AND table_name LIKE 'temp_out_of_range_%'
    LOOP
        BEGIN
            -- Count records in temporary table
            EXECUTE format('SELECT COUNT(*) FROM %I.%I', p_schema_name, temp_table_rec.table_name) INTO total_records;
            
            IF total_records > 0 THEN
                RAISE NOTICE '  Processing table % with % records...', temp_table_rec.table_name, total_records;
                
                -- Attempt to insert into parent table (now with all partitions attached)
                sql_text := format(
                    'INSERT INTO %I.%I SELECT * FROM %I.%I',
                    p_schema_name, p_table_name,
                    p_schema_name, temp_table_rec.table_name
                );
                
                BEGIN
                    EXECUTE sql_text;
                    GET DIAGNOSTICS inserted_records = ROW_COUNT;
                    RAISE NOTICE '  ✓ Inserted % records from %', inserted_records, temp_table_rec.table_name;
                    
                    -- Delete temporary table after successful insertion
                    EXECUTE format('DROP TABLE %I.%I', p_schema_name, temp_table_rec.table_name);
                    
                EXCEPTION WHEN others THEN
                    RAISE WARNING '  ✗ Error inserting from %: %', temp_table_rec.table_name, SQLERRM;
                    RAISE NOTICE '  ℹ️ Keeping table % for manual inspection', temp_table_rec.table_name;
                END;
            ELSE
                -- Delete empty temporary table
                EXECUTE format('DROP TABLE %I.%I', p_schema_name, temp_table_rec.table_name);
                RAISE NOTICE '  ℹ️ Table % was empty, deleted', temp_table_rec.table_name;
            END IF;
            
            processed_tables := processed_tables + 1;
            
        EXCEPTION WHEN others THEN
            RAISE WARNING '  ✗ Error processing table %: %', temp_table_rec.table_name, SQLERRM;
        END;
    END LOOP;
    
    RAISE NOTICE '=== OUT-OF-RANGE DATA SUMMARY ===';
    RAISE NOTICE 'Tables processed: %/%', processed_tables, total_tables;
    RAISE NOTICE '✅ Out-of-range data processing completed';
END;
$$;


-- FUNCTION FOR COMPLETE MIGRATION (WITH FINAL OUT-OF-RANGE DATA PROCESSING)
CREATE OR REPLACE FUNCTION migrate_table_complete(
    p_schema_name TEXT,
    p_table_name TEXT,
    p_table_oid OID,
    p_child_tables TEXT[]
) RETURNS VOID
LANGUAGE plpgsql
AS $$
DECLARE
    sql_text TEXT;
    temp_table_name TEXT;
    constraint_rec RECORD;
    index_rec RECORD;
    new_index_name TEXT;
    child_table_name TEXT;
    year_month TEXT;
    start_date DATE;
    partition_column TEXT;
    pk_columns TEXT;
    unique_constraint_columns TEXT;
    index_created BOOLEAN;
BEGIN
    temp_table_name := p_table_name || '_temp';
    
    RAISE NOTICE 'Creating temporary table: %', temp_table_name;
    
    -- DETECT PARTITION COLUMN
    partition_column := detect_partition_column(p_schema_name, p_table_name);
    
    IF partition_column IS NULL THEN
        RAISE EXCEPTION 'Could not detect partition column for table %.%', 
            p_schema_name, p_table_name;
    END IF;
    
    RAISE NOTICE 'Partition column detected: %', partition_column;
    
    -- 1. CREATE TEMPORARY TABLE WITH NATIVE PARTITIONING
    WITH column_defs AS (
        SELECT 
            a.attname,
            pg_catalog.format_type(a.atttypid, a.atttypmod) as data_type,
            a.attnotnull,
            a.attidentity,
            a.attnum,
            pg_get_expr(ad.adbin, ad.adrelid) as column_default
        FROM pg_attribute a
        LEFT JOIN pg_attrdef ad ON (a.attrelid = ad.adrelid AND a.attnum = ad.adnum)
        WHERE a.attrelid = p_table_oid
        AND a.attnum > 0 
        AND NOT a.attisdropped
        ORDER BY a.attnum
    )
    SELECT 
        'CREATE TABLE ' || p_schema_name || '.' || temp_table_name || ' (' || E'\n' ||
        string_agg(
            '    ' || attname || ' ' || data_type ||
            CASE WHEN attnotnull THEN ' NOT NULL' ELSE '' END ||
            CASE 
                WHEN attidentity = 'a' THEN ' GENERATED ALWAYS AS IDENTITY'
                WHEN attidentity = 'd' THEN ' GENERATED BY DEFAULT AS IDENTITY' 
                ELSE '' 
            END ||
            CASE 
                WHEN column_default IS NOT NULL THEN ' DEFAULT ' || column_default
                ELSE '' 
            END,
            ',' || E'\n' 
        ) || E'\n' || ') PARTITION BY RANGE (' || partition_column || ');'
    INTO sql_text
    FROM column_defs;
    
    EXECUTE sql_text;
    RAISE NOTICE '✓ Temporary table created with partitioning by: %', partition_column;
    
    -- 2. PRIMARY KEY (CORRECTED - AVOID NULL)
    BEGIN
        -- Get columns from original PK
        SELECT string_agg(pa.attname, ', ') INTO pk_columns
        FROM pg_constraint pc
        JOIN pg_attribute pa ON pa.attrelid = pc.conrelid AND pa.attnum = ANY(pc.conkey)
        WHERE pc.conrelid = p_table_oid AND pc.contype = 'p';
        
        IF pk_columns IS NOT NULL AND pk_columns != '' THEN
            -- Add partition column to PK
            sql_text := format(
                'ALTER TABLE %I.%I ADD CONSTRAINT %I_pkey PRIMARY KEY (%s, %I)',
                p_schema_name, temp_table_name, temp_table_name,
                pk_columns, partition_column
            );
            
            EXECUTE sql_text;
            RAISE NOTICE '✓ Primary Key recreated including %', partition_column;
        ELSE
            RAISE NOTICE 'ℹ️ No Primary Key in original table';
        END IF;
    EXCEPTION WHEN others THEN
        RAISE WARNING '✗ Error creating Primary Key: %', SQLERRM;
    END;
    
    -- 3. FOREIGN KEYS 
    FOR constraint_rec IN 
        SELECT 
            conname,
            pg_get_constraintdef(oid) as constraint_def
        FROM pg_constraint 
        WHERE conrelid = p_table_oid 
        AND contype = 'f'
    LOOP
        BEGIN
            sql_text := 'ALTER TABLE ' || p_schema_name || '.' || temp_table_name ||
                       ' ADD CONSTRAINT ' || constraint_rec.conname || 
                       ' ' || constraint_rec.constraint_def || ';';
            
            EXECUTE sql_text;
            RAISE NOTICE '✓ Foreign Key: %', constraint_rec.conname;
        EXCEPTION WHEN others THEN
            RAISE WARNING '✗ Error with FK %: %', constraint_rec.conname, SQLERRM;
        END;
    END LOOP;
    
    -- 4. UNIQUE constraints (CORRECTED - INCLUDE PARTITION COLUMN)
    FOR constraint_rec IN 
        SELECT 
            conname,
            pg_get_constraintdef(oid) as constraint_def,
            conkey
        FROM pg_constraint 
        WHERE conrelid = p_table_oid 
        AND contype = 'u'
    LOOP
        BEGIN
            -- Extract columns from unique constraint
            SELECT string_agg(pa.attname, ', ') INTO unique_constraint_columns
            FROM pg_attribute pa 
            WHERE pa.attrelid = p_table_oid 
            AND pa.attnum = ANY(constraint_rec.conkey);
            
            IF unique_constraint_columns IS NOT NULL AND unique_constraint_columns != '' THEN
                -- Create unique constraint including partition column
                sql_text := format(
                    'ALTER TABLE %I.%I ADD CONSTRAINT %I UNIQUE (%s, %I)',
                    p_schema_name, temp_table_name, constraint_rec.conname,
                    unique_constraint_columns, partition_column
                );
                
                EXECUTE sql_text;
                RAISE NOTICE '✓ Unique Constraint (modified): %', constraint_rec.conname;
            ELSE
                RAISE WARNING '✗ Could not get columns for Unique Constraint: %', constraint_rec.conname;
            END IF;
            
        EXCEPTION WHEN others THEN
            RAISE WARNING '✗ Error with Unique %: %', constraint_rec.conname, SQLERRM;
        END;
    END LOOP;
    
    -- 5. CHECK constraints (excluding old partitioning ones)
    FOR constraint_rec IN 
        SELECT 
            conname,
            pg_get_constraintdef(oid) as constraint_def
        FROM pg_constraint 
        WHERE conrelid = p_table_oid 
        AND contype = 'c'
        AND conname NOT LIKE '%' || partition_column || '%'
    LOOP
        BEGIN
            sql_text := 'ALTER TABLE ' || p_schema_name || '.' || temp_table_name ||
                       ' ADD CONSTRAINT ' || constraint_rec.conname || 
                       ' ' || constraint_rec.constraint_def || ';';
            
            EXECUTE sql_text;
            RAISE NOTICE '✓ Check Constraint: %', constraint_rec.conname;
        EXCEPTION WHEN others THEN
            RAISE WARNING '✗ Error with Check %: %', constraint_rec.conname, SQLERRM;
        END;
    END LOOP;
    
    -- 6. INDEXES (USING THE NEW IMPROVED FUNCTION)
    FOR index_rec IN 
        SELECT 
            ic.relname as index_name,
            pg_get_indexdef(i.indexrelid) as index_def,
            i.indisunique,
            array_to_string(i.indkey, ' ') as index_columns
        FROM pg_index i
        JOIN pg_class ic ON i.indexrelid = ic.oid
        WHERE i.indrelid = p_table_oid
        AND NOT i.indisprimary
        AND NOT EXISTS ( -- Exclude indexes that are already constraints
            SELECT 1 FROM pg_constraint pc 
            WHERE pc.conname = ic.relname
        )
    LOOP
        BEGIN
            index_created := create_index_safely(
                p_schema_name,
                temp_table_name,
                index_rec.index_name,
                index_rec.index_def,
                index_rec.indisunique,
                partition_column
            );
            
            IF NOT index_created THEN
                RAISE WARNING '✗ Error creating index: %', index_rec.index_name;
            END IF;
            
        EXCEPTION WHEN others THEN
            RAISE WARNING '✗ Error processing index %: %', index_rec.index_name, SQLERRM;
        END;
    END LOOP;
    
    -- 7. PERMISSIONS
    FOR sql_text IN 
        SELECT 
            'GRANT ' || privilege_type || ' ON TABLE ' || 
            p_schema_name || '.' || temp_table_name || 
            ' TO ' || 
            CASE 
                WHEN grantee = 'PUBLIC' THEN 'PUBLIC' 
                ELSE grantee 
            END || ';' as grant_sql
        FROM information_schema.table_privileges
        WHERE table_schema = p_schema_name
        AND table_name = p_table_name
        AND privilege_type IN ('SELECT', 'INSERT', 'UPDATE', 'DELETE', 'TRUNCATE', 'REFERENCES', 'TRIGGER')
    LOOP
        BEGIN
            EXECUTE sql_text;
            RAISE NOTICE '✓ Permission: %', sql_text;
        EXCEPTION WHEN others THEN
            RAISE WARNING '✗ Error with permission: %', SQLERRM;
        END;
    LOOP;
    
    -- 8. REMOVE CHECK CONSTRAINTS FROM PARTITIONS BEFORE ATTACHING
    RAISE NOTICE '--- REMOVING CHECK CONSTRAINTS FROM PARTITIONS ---';
    FOREACH child_table_name IN ARRAY p_child_tables
    LOOP
        BEGIN
            -- Remove CHECK constraints from child partitions
            FOR constraint_rec IN 
                SELECT conname 
                FROM pg_constraint 
                WHERE conrelid = (SELECT oid FROM pg_class WHERE relname = child_table_name AND relnamespace = (SELECT oid FROM pg_namespace WHERE nspname = p_schema_name))
                AND contype = 'c'
                AND (conname LIKE '%partition_check%' OR conname LIKE '%created_date%' OR conname LIKE '%' || partition_column || '%')
            LOOP
                EXECUTE format(
                    'ALTER TABLE %I.%I DROP CONSTRAINT %I',
                    p_schema_name, child_table_name, constraint_rec.conname
                );
                RAISE NOTICE '  ✓ CHECK constraint removed from %: %', child_table_name, constraint_rec.conname;
            END LOOP;
        EXCEPTION WHEN others THEN
            RAISE NOTICE '  ℹ️ Could not remove CHECK constraints from %: %', child_table_name, SQLERRM;
        END;
    END LOOP;
    
    -- 9. PROCESS PARTITIONS (EXTRACTION ONLY, NO REINSERTION)
    RAISE NOTICE '--- PROCESSING PARTITIONS ---';
    FOREACH child_table_name IN ARRAY p_child_tables
    LOOP
        PERFORM attach_partition_to_table(
            p_schema_name,
            p_table_name,
            temp_table_name,
            child_table_name
        );
    END LOOP;

    -- 10. PROCESS ALL ACCUMULATED OUT-OF-RANGE DATA
    RAISE NOTICE '--- PROCESSING ACCUMULATED OUT-OF-RANGE DATA ---';
    PERFORM process_all_out_of_range_data(
        p_schema_name,
        temp_table_name  -- Temporary table with partitions already attached
    );

    -- 11. RENAME TABLES
    sql_text := format(
        'ALTER TABLE %I.%I RENAME TO %I_92',
        p_schema_name, p_table_name,
        p_table_name
    );
    EXECUTE sql_text;
    RAISE NOTICE '✓ Original table renamed to %_92', p_table_name;

    sql_text := format(
        'ALTER TABLE %I.%I RENAME TO %I',
        p_schema_name, temp_table_name,
        p_table_name
    );
    EXECUTE sql_text;
    RAISE NOTICE '✓ Temporary table renamed to %', p_table_name;
END;
$$;


-- FUNCTION TO CREATE PARTITION MANAGEMENT
CREATE OR REPLACE FUNCTION create_partition_management_function() RETURNS VOID
LANGUAGE plpgsql
AS $$
DECLARE
    sql_text TEXT;
BEGIN
    sql_text := '
        CREATE OR REPLACE FUNCTION public.add_next_month_partition_to_all_tables()
        RETURNS VOID 
        LANGUAGE plpgsql 
        AS $FUNC$
        DECLARE
            table_rec RECORD;
            next_month DATE;
            partition_name TEXT;
            start_date DATE;
            end_date DATE;
            created_count INTEGER := 0;
            existing_count INTEGER := 0;
            error_count INTEGER := 0;
        BEGIN
            next_month := DATE_TRUNC(''month'', CURRENT_DATE) + INTERVAL ''1 month'';
            start_date := next_month;
            end_date := next_month + INTERVAL ''1 month'';
            
            RAISE NOTICE ''=== SEARCHING FOR PARTITIONED TABLES ==='';
            
            FOR table_rec IN 
                SELECT 
                    n.nspname as schema_name,
                    c.relname as table_name
                FROM pg_class c
                JOIN pg_namespace n ON c.relnamespace = n.oid
                WHERE c.relkind = ''p''  
                ORDER BY c.relname
            LOOP
                partition_name := table_rec.table_name || ''_p'' || TO_CHAR(next_month, ''YYYY_MM'');
                
                IF NOT EXISTS (
                    SELECT 1 FROM pg_tables 
                    WHERE schemaname = table_rec.schema_name 
                    AND tablename = partition_name
                ) THEN
                    BEGIN
                        EXECUTE format(
                            ''CREATE TABLE %I.%I PARTITION OF %I.%I FOR VALUES FROM (%L) TO (%L)'',
                            table_rec.schema_name,
                            partition_name,
                            table_rec.schema_name,
                            table_rec.table_name,
                            start_date,
                            end_date
                        );
                        
                        created_count := created_count + 1;
                        RAISE NOTICE ''✓ Partition created: %'', partition_name;
                        
                    EXCEPTION WHEN others THEN
                        error_count := error_count + 1;
                        RAISE WARNING ''✗ Error creating partition %: %'', partition_name, SQLERRM;
                    END;
                ELSE
                    existing_count := existing_count + 1;
                    RAISE NOTICE ''═ Existing partition: %'', partition_name;
                END IF;
            END LOOP;
            
            RAISE NOTICE ''=== SUMMARY ==='';
            RAISE NOTICE ''Partitions created: %'', created_count;
            RAISE NOTICE ''Existing partitions: %'', existing_count;
            RAISE NOTICE ''Errors: %'', error_count;
            RAISE NOTICE ''Total tables processed: %'', created_count + existing_count + error_count;
        END;
        $FUNC$;
    ';
    
    EXECUTE sql_text;
    RAISE NOTICE '✓ Function public.add_next_month_partition_to_all_tables() created successfully';
END;
$$;


-- MAIN PROCEDURE
CREATE OR REPLACE PROCEDURE public.migrate_inheritance_to_native_partitioning()
LANGUAGE plpgsql
AS $$
DECLARE
    parent_rec RECORD;
    sql_text TEXT;
    temp_table_name TEXT;
    constraint_rec RECORD;
    trigger_rec RECORD;
    index_rec RECORD;
    new_index_name TEXT;
    child_table_name TEXT;
    year_month TEXT;
    start_date DATE;
    counter INTEGER := 0;
    total_tables INTEGER := 0;
    success_count INTEGER := 0;
    error_count INTEGER := 0;
    v_current_schema TEXT;
    v_current_table TEXT;
    v_table_exists BOOLEAN;
    v_92_table_exists BOOLEAN;
    v_migration_state TEXT; -- 'NOT_STARTED', 'IN_PROGRESS', 'COMPLETED'
BEGIN
    -- Count tables to process
    SELECT COUNT(*) INTO total_tables
    FROM (
        SELECT 
            n.nspname AS schema_name,
            REPLACE(c.relname, '_92', '')  AS table_name,
            c.oid AS table_oid,
            CASE 
                WHEN c.relkind = 'p' THEN 'NATIVE PARTITIONING'
                WHEN c.oid IN (SELECT inhparent FROM pg_inherits) THEN 'INHERITANCE PARTITIONING'
                ELSE 'NORMAL TABLE'
            END AS partitioning_type,
            (SELECT COUNT(*) FROM pg_inherits WHERE inhparent = c.oid) AS partition_count,
            (
                SELECT COUNT(*) 
                FROM pg_class child 
                JOIN pg_namespace n2 ON child.relnamespace = n2.oid 
                WHERE n2.nspname = n.nspname 
                AND child.relname LIKE REPLACE(c.relname, '_92', '') || '_p20%'
                AND child.relkind NOT IN ('i')
            ) AS number_of_children,
            (
                SELECT ARRAY_AGG(child.relname)
                FROM pg_class child 
                JOIN pg_namespace n2 ON child.relnamespace = n2.oid 
                WHERE n2.nspname = n.nspname 
                AND child.relname LIKE REPLACE(c.relname, '_92', '') || '_p20%'
                AND child.relkind NOT IN ('i')
            ) AS child_tables
        FROM pg_class c
        JOIN pg_namespace n ON n.oid = c.relnamespace
        WHERE c.relkind IN ('r', 'p') and (SELECT COUNT(*) FROM pg_inherits WHERE inhparent = c.oid) > 0
        AND EXISTS (
            SELECT 1 FROM pg_class child 
            JOIN pg_namespace n2 ON child.relnamespace = n2.oid 
            WHERE n2.nspname = n.nspname 
            AND child.relname LIKE REPLACE(c.relname, '_92', '') || '_p20%'
            AND child.relkind NOT IN ('i')
        )
    ) AS partitioned_tables;
    RAISE NOTICE '================================================================';
    RAISE NOTICE 'STARTING MIGRATION FROM INHERITANCE TO NATIVE PARTITIONING';
    RAISE NOTICE 'Total tables to process: %', total_tables;
    RAISE NOTICE '================================================================';

    -- Process each table individually
    FOR parent_rec IN 
         SELECT 
            n.nspname AS schema_name,
            REPLACE(c.relname, '_92', '')  AS table_name,
            c.oid AS table_oid,
            CASE 
                WHEN c.relkind = 'p' THEN 'NATIVE PARTITIONING'
                WHEN c.oid IN (SELECT inhparent FROM pg_inherits) THEN 'INHERITANCE PARTITIONING'
                ELSE 'NORMAL TABLE'
            END AS partitioning_type,
            (SELECT COUNT(*) FROM pg_inherits WHERE inhparent = c.oid) AS partition_count,
            (
                SELECT COUNT(*) 
                FROM pg_class child 
                JOIN pg_namespace n2 ON child.relnamespace = n2.oid 
                WHERE n2.nspname = n.nspname 
                AND child.relname LIKE REPLACE(c.relname, '_92', '') || '_p20%'
                AND child.relkind NOT IN ('i')
            ) AS number_of_children,
            (
                SELECT ARRAY_AGG(child.relname)
                FROM pg_class child 
                JOIN pg_namespace n2 ON child.relnamespace = n2.oid 
                WHERE n2.nspname = n.nspname 
                AND child.relname LIKE REPLACE(c.relname, '_92', '') || '_p20%'
                AND child.relkind NOT IN ('i')
            ) AS child_tables
        FROM pg_class c
        JOIN pg_namespace n ON n.oid = c.relnamespace
        WHERE c.relkind IN ('r', 'p') and (SELECT COUNT(*) FROM pg_inherits WHERE inhparent = c.oid) > 0
        AND EXISTS (
            SELECT 1 FROM pg_class child 
            JOIN pg_namespace n2 ON child.relnamespace = n2.oid 
            WHERE n2.nspname = n.nspname 
            AND child.relname LIKE REPLACE(c.relname, '_92', '') || '_p20%'
            AND child.relkind NOT IN ('i')
        )
        ORDER BY partitioning_type, schema_name, table_name -- offset 100 limit 100
    LOOP
        BEGIN
            -- Save current context
            v_current_schema := parent_rec.schema_name;
            v_current_table := parent_rec.table_name;
            
            counter := counter + 1;
            temp_table_name := parent_rec.table_name || '_temp';
            
            RAISE NOTICE '================================================================';
            RAISE NOTICE '[%/%] Processing parent table: %.%', counter, total_tables, parent_rec.schema_name, parent_rec.table_name;
            
            -- DETERMINE CURRENT MIGRATION STATUS
            SELECT EXISTS (
                SELECT 1 FROM information_schema.tables 
                WHERE table_schema = v_current_schema 
                AND table_name = v_current_table || '_92'
            ) INTO v_92_table_exists;
            
            IF v_92_table_exists THEN
                -- Migration already started but not completed
                RAISE NOTICE 'ℹ️ MIGRATION IN PROGRESS - Recovering state...';
                RAISE NOTICE '   Original table was previously renamed to: %_92', v_current_table;
                
                -- Check if temporary table exists (should have original name now)
                SELECT EXISTS (
                    SELECT 1 FROM information_schema.tables 
                    WHERE table_schema = v_current_schema 
                    AND table_name = v_current_table
                ) INTO v_table_exists;
                
                IF v_table_exists THEN
                    RAISE NOTICE '   Native partitioned table exists: %', v_current_table;
                    v_migration_state := 'IN_PROGRESS';
                ELSE
                    RAISE NOTICE '   ❌ Native partitioned table does NOT exist. Inconsistent state.';
                    v_migration_state := 'INCONSISTENT';
                END IF;
            ELSE
                -- Migration hasn't started
                v_migration_state := 'NOT_STARTED';
                RAISE NOTICE 'ℹ️ Migration not started for this table';
            END IF;
            
            RAISE NOTICE 'Partitioning type: %', parent_rec.partitioning_type;
            RAISE NOTICE 'Number of children: %', parent_rec.number_of_children;
            RAISE NOTICE 'Child tables: %', parent_rec.child_tables;
            
            -- HANDLE DIFFERENT MIGRATION STATES
            CASE v_migration_state
                WHEN 'NOT_STARTED' THEN
                    -- NORMAL MIGRATION (FULL START)
                    RAISE NOTICE '--- STARTING COMPLETE MIGRATION ---';
                    PERFORM migrate_table_complete(
                        parent_rec.schema_name,
                        parent_rec.table_name,
                        parent_rec.table_oid,
                        parent_rec.child_tables
                    );
                    
                WHEN 'IN_PROGRESS' THEN
                    -- COMPLETE EXISTING MIGRATION
                    RAISE NOTICE '--- COMPLETING EXISTING MIGRATION ---';
                    PERFORM complete_partial_migration(
                        parent_rec.schema_name,
                        parent_rec.table_name,
                        parent_rec.child_tables
                    );
                    
                WHEN 'INCONSISTENT' THEN
                    -- INCONSISTENT STATE - REQUIRES MANUAL INTERVENTION
                    RAISE WARNING '--- INCONSISTENT STATE DETECTED ---';
                    RAISE NOTICE 'Table %_92 exists but % (native) does not exist.', 
                        v_current_table, v_current_table;
                    RAISE NOTICE 'Manual intervention required to recover state.';
                    CONTINUE;
            END CASE;
            
            success_count := success_count + 1;
            RAISE NOTICE '✅ MIGRATION COMPLETED: %', parent_rec.table_name;

        EXCEPTION WHEN others THEN
            error_count := error_count + 1;
            RAISE WARNING '❌ ERROR MIGRATING %.%: %', v_current_schema, v_current_table, SQLERRM;
            RAISE NOTICE 'Error detail: %', SQLERRM;
            CONTINUE;
        END;
    END LOOP;

    -- Create function for partition management
    PERFORM create_partition_management_function();

    -- FINAL SUMMARY
    RAISE NOTICE '================================================================';
    RAISE NOTICE 'PROCESS COMPLETED';
    RAISE NOTICE 'Tables processed successfully: %', success_count;
    RAISE NOTICE 'Tables with errors: %', error_count;
    RAISE NOTICE 'Total tables: %', total_tables;
    
    IF error_count > 0 THEN
        RAISE WARNING 'Some tables had errors. Check the logs.';
    END IF;
    
    RAISE NOTICE '================================================================';
END;
$$;
