USE ROLE ACCOUNTADMIN;

-- If your account has a Snowflake CoWork object and the agent was added to it, remove it first.
-- Without the object there is nothing to remove, and this block skips it.
EXECUTE IMMEDIATE $$
DECLARE
    si_name STRING;
BEGIN
    SHOW SNOWFLAKE INTELLIGENCES;
    SELECT MAX("name") INTO :si_name FROM TABLE(RESULT_SCAN(LAST_QUERY_ID()));
    IF (si_name IS NULL) THEN
        RETURN 'No Snowflake CoWork object in this account: nothing to remove.';
    END IF;
    EXECUTE IMMEDIATE 'ALTER SNOWFLAKE INTELLIGENCE "' || si_name || '" DROP AGENT LLM.RAG.REPAIR_ASSISTANT';
    RETURN 'Removed LLM.RAG.REPAIR_ASSISTANT from ' || si_name;
EXCEPTION
    WHEN STATEMENT_ERROR THEN
        RETURN 'Skipped removing the agent from Snowflake CoWork: ' || SQLERRM;
END;
$$;

DROP DATABASE IF EXISTS LLM;
DROP WAREHOUSE IF EXISTS AD_WH;
