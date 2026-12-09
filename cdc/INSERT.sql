INSERT INTO demodb.flows.flow_control (
    SOURCE_APPLICATION, FLOW_NAME, DATABASE_TYPE, IMPORT_TYPE, SQL_QUERY,
    SOURCE_SCHEMA, SOURCE_TABLE, TARGET_DATABASE, TARGET_SCHEMA, TARGET_TABLE,
    OPERATION_TYPE, ACCOUNT_LOCATOR, DEPLOYMENT, RUNTIME, INCREMENTAL_COLUMN,
    MAX_RETRIES, STALE_HOURS, TIMEZONE, JOB_NAME, ID, DESCRIPTION
)
VALUES (
    'TEST',                                   -- SOURCE_APPLICATION
    'ORACLE_TEST1',                           -- FLOW_NAME
    'ORACLE',                                 -- DATABASE_TYPE
    'FULL',                                   -- IMPORT_TYPE
    'SELECT * FROM DEMO.PRODUCTS',            -- SQL_QUERY
    'FREEPDB1',                               -- SOURCE_SCHEMA
    'DEMO.PRODUCTS',                          -- SOURCE_TABLE
    'RAW_DATA',                               -- TARGET_DATABASE
    'ORACLE',                                 -- TARGET_SCHEMA
    'PRODUCTS',                               -- TARGET_TABLE
    'REPLACE',                                -- OPERATION_TYPE
    NULL,                                     -- ACCOUNT_LOCATOR
    'TEST',                                   -- DEPLOYMENT
    'DEMO',                                   -- RUNTIME
    NULL,                                     -- INCREMENTAL_COLUMN
    3,                                        -- MAX_RETRIES
    6,                                        -- STALE_HOURS
    'Europe/Berlin',                          -- TIMEZONE
    'Oracle_products',                        -- JOB_NAME
    '3c9a1f52-7e4b-4d8a-9b61-2f0e5c7d8a14',   -- ID
    'Oracle Products table'                   -- DESCRIPTION
);
