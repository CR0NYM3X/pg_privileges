DO $$
DECLARE
    -- =========================================================================
    -- ZONA DE MANDO: CONFIGURACIÓN DE PARÁMETROS OPERATIVOS
    -- =========================================================================
    v_dbs_to_include TEXT[] := ARRAY['all'];  
    v_dbs_to_exclude TEXT[] := ARRAY['template0', 'template1']; 
    
    -- Usuario objetivo a auditar (Usa 'ALL' para auditar a todos los roles)
    v_target_user    TEXT := 'user_test'; 
    
    -- Ruta donde el servidor PostgreSQL guardará el CSV (el usuario SO postgres debe tener permisos)
    v_csv_path       TEXT := '/tmp/auditoria_permisos_pg.csv';

    -- =========================================================================
    -- VARIABLES DE INFRAESTRUCTURA 
    -- =========================================================================
    v_db             TEXT;
    v_socket         TEXT;
    v_port           TEXT;
    v_conn_str       TEXT;
    v_db_conn_name   TEXT := 'audit_permisos_conn';
    v_error_msg      TEXT;
    v_created_dblink BOOLEAN := FALSE;
    v_audit_query    TEXT;
    v_copy_sql       TEXT;
BEGIN
    SET client_min_messages = notice;
    RAISE NOTICE '=========================================================================';
    RAISE NOTICE 'INICIANDO BARRIDO DE AUDITORÍA DE PERMISOS -> %', v_csv_path;
    RAISE NOTICE '=========================================================================';

    -- 1. Gestión dinámica de dblink
    IF NOT EXISTS (SELECT 1 FROM pg_extension WHERE extname = 'dblink') THEN
        CREATE EXTENSION dblink;
        v_created_dblink := TRUE;
        RAISE NOTICE '>> [ENTORNO] Extensión dblink instalada temporalmente.';
    ELSE
        RAISE NOTICE '>> [ENTORNO] Extensión dblink ya existía. Se conservará al finalizar.';
    END IF;

    -- 2. Resolver dirección de sockets locales y puerto activo
    -- split_part asegura tomar solo el primer directorio si hay múltiples separados por coma
    SELECT split_part(replace(setting, ' ', ''), ',', 1) INTO v_socket 
    FROM pg_settings WHERE name = 'unix_socket_directories';
    SELECT setting INTO v_port FROM pg_settings WHERE name = 'port';

    -- 3. Tabla temporal para recolectar el barrido global
    DROP TABLE IF EXISTS tmp_audit_permisos;
    CREATE TEMP TABLE tmp_audit_permisos (
        base_datos    TEXT,
        rol           TEXT,
        nivel_objeto  TEXT,
        esquema       TEXT,
        objeto        TEXT,
        permiso       TEXT
    );

    -- 4. Query de auditoría que se ejecutará dentro de cada DB remota
    -- Valida: Permisos de Conexión a DB, Uso de Esquemas y Privilegios en Tablas/Vistas
    v_audit_query := format($QUERY$
        -- Permiso a nivel Base de Datos (CONNECT)
        SELECT 
            current_database()::TEXT,
            r.rolname::TEXT,
            'DATABASE'::TEXT,
            ''::TEXT,
            current_database()::TEXT,
            'CONNECT'::TEXT
        FROM pg_roles r
        WHERE has_database_privilege(r.rolname, current_database(), 'CONNECT')
          AND (%L = 'ALL' OR r.rolname = %L)

        UNION ALL

        -- Permisos a nivel Esquema (USAGE)
        SELECT 
            current_database()::TEXT,
            r.rolname::TEXT,
            'SCHEMA'::TEXT,
            n.nspname::TEXT,
            n.nspname::TEXT,
            'USAGE'::TEXT
        FROM pg_namespace n
        CROSS JOIN pg_roles r
        WHERE n.nspname NOT IN ('pg_catalog', 'information_schema', 'pg_toast')
          AND has_schema_privilege(r.rolname, n.nspname, 'USAGE')
          AND (%L = 'ALL' OR r.rolname = %L)

        UNION ALL

        -- Permisos a nivel Tablas / Vistas (SELECT, INSERT, UPDATE, DELETE, etc.)
        SELECT 
            table_catalog::TEXT,
            grantee::TEXT,
            'TABLE/VIEW'::TEXT,
            table_schema::TEXT,
            table_name::TEXT,
            privilege_type::TEXT
        FROM information_schema.role_table_grants
        WHERE table_schema NOT IN ('pg_catalog', 'information_schema')
          AND (%L = 'ALL' OR grantee = %L)
    $QUERY$, v_target_user, v_target_user, v_target_user, v_target_user, v_target_user, v_target_user);

    -- 5. Iteración por cada Base de Datos
    FOR v_db IN 
        SELECT datname 
        FROM pg_database 
        WHERE datallowconn = true
            AND (EXISTS (SELECT 1 FROM unnest(v_dbs_to_include) i WHERE LOWER(i) = 'all') OR datname = ANY(v_dbs_to_include))
            AND NOT (datname = ANY(v_dbs_to_exclude) AND NOT EXISTS (SELECT 1 FROM unnest(v_dbs_to_exclude) e WHERE LOWER(e) = 'none'))
    LOOP
        v_conn_str := format('dbname=%L host=%s port=%s user=postgres', v_db, v_socket, v_port);
        
        BEGIN
            PERFORM dblink_connect(v_db_conn_name, v_conn_str);
            
            -- Extracción de datos hacia nuestra tabla temporal
            INSERT INTO tmp_audit_permisos (base_datos, rol, nivel_objeto, esquema, objeto, permiso)
            SELECT * FROM dblink(v_db_conn_name, v_audit_query) AS t(
                base_datos   TEXT,
                rol          TEXT,
                nivel_objeto TEXT,
                esquema      TEXT,
                objeto       TEXT,
                permiso      TEXT
            );
            
            PERFORM dblink_disconnect(v_db_conn_name);
            RAISE NOTICE '>> [ÉXITO] Permisos extraídos de: %', v_db;
            
        EXCEPTION WHEN OTHERS THEN
            GET STACKED DIAGNOSTICS v_error_msg = MESSAGE_TEXT;
            RAISE WARNING '>> [ERROR] Fallo en "%" | Razón: %', v_db, v_error_msg;
            
            IF dblink_get_connections() @> ARRAY[v_db_conn_name] THEN
                PERFORM dblink_disconnect(v_db_conn_name);
            END IF;
        END;
    END LOOP;

    -- 6. Exportación a CSV (Solo si hay registros)
    v_copy_sql := format(
        'COPY (SELECT * FROM tmp_audit_permisos ORDER BY base_datos, rol, nivel_objeto, esquema, objeto) TO %L WITH CSV HEADER',
        v_csv_path
    );
    EXECUTE v_copy_sql;
    RAISE NOTICE '>> [CSV] Archivo generado exitosamente en: %', v_csv_path;

    -- 7. Limpieza de tabla temporal y extensión dblink (Zero Residues)
    DROP TABLE IF EXISTS tmp_audit_permisos;

    IF v_created_dblink THEN
        DROP EXTENSION dblink;
        RAISE NOTICE '>> [ENTORNO] Extensión dblink temporal removida.';
    END IF;

    RAISE NOTICE '=========================================================================';
    RAISE NOTICE 'AUDITORÍA COMPLETADA';
    RAISE NOTICE '=========================================================================';

EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS v_error_msg = MESSAGE_TEXT;
    
    -- Limpieza de emergencia de la conexión
    BEGIN
        PERFORM dblink_disconnect(v_db_conn_name);
    EXCEPTION WHEN OTHERS THEN NULL;
    END;
    
    -- Limpieza de emergencia de la extensión si nosotros la creamos
    IF v_created_dblink THEN
        DROP EXTENSION IF EXISTS dblink;
        RAISE NOTICE '>> [EMERGENCIA] Extensión dblink temporal removida tras fallo.';
    END IF;
    
    RAISE EXCEPTION 'CRÍTICO: Fallo estructural en la auditoría: %', v_error_msg;
END $$;
