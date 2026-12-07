 --  _____           _     __
 -- |  __ \         | |   /_ |  _
 -- | |__) |_ _ _ __| |_   | | (_)
 -- |  ___/ _` | '__| __|  | |
 -- | |  | (_| | |  | |_   | |  _
 -- |_|___\__,_|_|   \__|  |_| (_)           _   _               _____                  _        __  __                         _
 -- |_   _|     | |                         | | (_)             |  __ \                (_)      |  \/  |                       | |
 --   | |  _ __ | |_ ___ _ __ _ __  _ __ ___| |_ _ _ __   __ _  | |__) |___ _ __   __ _ _ _ __  | \  / | __ _ _ __  _   _  __ _| |___
 --   | | | '_ \| __/ _ \ '__| '_ \| '__/ _ \ __| | '_ \ / _` | |  _  // _ \ '_ \ / _` | | '__| | |\/| |/ _` | '_ \| | | |/ _` | / __|
 --  _| |_| | | | ||  __/ |  | |_) | | |  __/ |_| | | | | (_| | | | \ \  __/ |_) | (_| | | |    | |  | | (_| | | | | |_| | (_| | \__ \
 -- |_____|_| |_|\__\___|_|  | .__/|_|  \___|\__|_|_| |_|\__, | |_|  \_\___| .__/ \__,_|_|_|    |_|  |_|\__,_|_| |_|\__,_|\__,_|_|___/
 --                          | |                          __/ |            | |
 --                          |_|                         |___/             |_|

----------------------------------------------------------------------
-- Setup: warehouse, database, schema, stage (same as initial_setup.sql)
-- If you already ran this and uploaded the manuals, start at ALTER STAGE REPAIR_MANUALS REFRESH below:
-- re-running this section replaces the stage and deletes the uploaded files.
----------------------------------------------------------------------
USE ROLE ACCOUNTADMIN;

CREATE OR REPLACE ADAPTIVE WAREHOUSE AD_WH
    WITH MAX_QUERY_PERFORMANCE_LEVEL = MEDIUM
         QUERY_THROUGHPUT_MULTIPLIER = 2
    AUTO_SUSPEND = 300;

-- Adaptive Warehouses need Enterprise Edition (or higher) in a supported region.
-- Otherwise, use a standard warehouse instead:
-- CREATE OR REPLACE WAREHOUSE AD_WH WAREHOUSE_SIZE = MEDIUM AUTO_SUSPEND = 300;

CREATE OR REPLACE DATABASE LLM;
CREATE OR REPLACE SCHEMA RAG;

USE LLM.RAG;

-- AI_PARSE_DOCUMENT reads files from a stage with a directory table and server-side encryption
CREATE OR REPLACE STAGE REPAIR_MANUALS
    DIRECTORY = (ENABLE = TRUE)
    ENCRYPTION = (TYPE = 'SNOWFLAKE_SSE');

--Upload the four repair manuals via Snowsight (Data > Databases > LLM > RAG > Stages > REPAIR_MANUALS > + Files)
--then refresh the directory table so it sees the new files
USE LLM.RAG;
USE WAREHOUSE AD_WH;

ALTER STAGE REPAIR_MANUALS REFRESH;

SELECT relative_path, size FROM DIRECTORY(@REPAIR_MANUALS);

----------------------------------------------------------------------
-- Parse each PDF into Markdown, one row per page
----------------------------------------------------------------------
CREATE OR REPLACE TABLE repair_manuals_parsed AS
SELECT
    relative_path AS file_name,
    AI_PARSE_DOCUMENT(
        TO_FILE('@REPAIR_MANUALS', relative_path),
        {'mode': 'LAYOUT', 'page_split': TRUE}
    ) AS parsed
FROM DIRECTORY(@REPAIR_MANUALS)
WHERE relative_path ILIKE '%.pdf';

CREATE OR REPLACE TABLE repair_manuals_pages AS
SELECT
    file_name,
    p.value:index::INT + 1 AS page_number,
    p.value:content::STRING AS page_content
FROM repair_manuals_parsed,
    LATERAL FLATTEN(input => parsed:pages) p;

--Validate
SELECT file_name, COUNT(*) AS pages FROM repair_manuals_pages GROUP BY file_name;

----------------------------------------------------------------------
-- Chunk each page into ~1500 character chunks with 250 characters of overlap
----------------------------------------------------------------------
CREATE OR REPLACE TABLE repair_manuals_chunks AS
SELECT
    file_name,
    page_number,
    c.index + 1 AS chunk_number,
    c.value::STRING AS chunk_text,
    CONCAT('Repair manual [', file_name, '], page ', page_number, ': ', c.value::STRING) AS search_text
FROM repair_manuals_pages,
    LATERAL FLATTEN(input => SNOWFLAKE.CORTEX.SPLIT_TEXT_RECURSIVE_CHARACTER(page_content, 'markdown', 1500, 250)) c
WHERE LENGTH(page_content) > 0;

--Validate
SELECT * FROM repair_manuals_chunks LIMIT 10;

----------------------------------------------------------------------
-- Create a Cortex Search Service over the manual chunks
-- (it embeds the text, builds a hybrid vector + keyword index, and refreshes on TARGET_LAG)
----------------------------------------------------------------------
CREATE OR REPLACE CORTEX SEARCH SERVICE repair_manuals_search
    ON search_text
    ATTRIBUTES file_name
    WAREHOUSE = AD_WH
    TARGET_LAG = '1 hour'
    AS (
        SELECT search_text, chunk_text, file_name, page_number, chunk_number
        FROM repair_manuals_chunks
    );

----------------------------------------------------------------------
-- Test retrieval: which manual pages best match the question?
----------------------------------------------------------------------
SET prompt = 'OTTO 1500 agv is not driving straight.  How do I troubleshoot and resolve this issue?';

-- SEARCH_PREVIEW needs a constant request, so build the JSON request once into a session variable
SET manuals_request = (SELECT OBJECT_CONSTRUCT('query', $prompt, 'columns', ['file_name', 'page_number', 'chunk_text'], 'limit', 5)::STRING);

SELECT
    r.value:file_name::STRING AS file_name,
    r.value:page_number::INT AS page_number,
    r.value:chunk_text::STRING AS chunk_text
FROM TABLE(FLATTEN(PARSE_JSON(SNOWFLAKE.CORTEX.SEARCH_PREVIEW(
    'LLM.RAG.REPAIR_MANUALS_SEARCH',
    $manuals_request
))['results'])) r;

----------------------------------------------------------------------
-- Create a table to represent equipment repair logs
----------------------------------------------------------------------
CREATE OR REPLACE TABLE repair_logs (
    date_reported datetime,
    equipment_model string,
    equipment_id string,
    problem_reported string,
    resolution_notes string
);

----------------------------------------------------------------------
-- Load (simulated) repair logs.
----------------------------------------------------------------------
INSERT INTO repair_logs (date_reported, equipment_model, equipment_id, problem_reported, resolution_notes) VALUES
('2026-03-23 08:42:48', 'Otto Forklift', 'AGV-010', 'Vision System Calibration Error', 'Recalibrated the vision system and replaced damaged image sensors. Tested object recognition accuracy.'),
('2026-09-30 04:42:47', 'Otto 100', 'AGV-011', 'Wireless Receiver Malfunction', 'Replaced faulty wireless receiver and updated communication protocols. Ensured robust signal reception.'),
('2026-09-27 05:01:16', 'Otto Forklift', 'AGV-006', 'Inadequate Lifting Force', 'Adjusted the hydraulic pressure settings and replaced weak hydraulic pistons. Tested lifting capacity with maximum load.'),
('2026-02-16 09:42:31', 'Otto 1500', 'AGV-001', 'Hydraulic System Overpressure', 'Adjusted hydraulic system and replaced faulty pressure valves. Ensured safe and stable operation.'),
('2026-10-29 23:44:57', 'Otto 600', 'AGV-003', 'Erratic Forklift Movement', 'Repaired damaged forklift steering components and recalibrated steering controls. Ensured smooth and accurate movement.'),
('2026-11-21 18:35:09', 'Otto 600', 'AGV-002', 'Motor Torque Fluctuations', 'Replaced worn motor brushes and serviced motor components. Calibrated motor for consistent torque output.'),
('2026-07-04 14:22:33', 'Otto Forklift', 'AGV-005', 'Control Software Hangs', 'Diagnosed software hanging issue, optimized system resources, and applied software updates. Conducted stress tests for reliability.'),
('2026-11-13 21:16:49', 'Otto 1500', 'AGV-004', 'Path Deviation in Navigation', 'Updated navigation algorithms and recalibrated wheel encoders. Performed path accuracy tests in different layouts.'),
('2026-08-10 10:55:43', 'Otto 100', 'AGV-012', 'Steering Response Delay', 'Diagnosed and fixed the delay in steering response. Calibrated the steering system for immediate and accurate response.'),
('2026-05-15 16:11:28', 'Otto Forklift', 'AGV-009', 'Unresponsive Touch Panel', 'Replaced the touch panel and updated the interface software. Tested for user interaction and responsiveness.'),
('2026-08-31 02:54:20', 'Otto 100', 'AGV-003', 'Charging System Inefficiency', 'Upgraded the charging system components and optimized charging algorithms for faster and more efficient charging.'),
('2026-10-05 20:24:19', 'Otto Forklift', 'AGV-008', 'Payload Sensor Inaccuracy', 'Calibrated payload sensors and replaced defective units. Ensured accurate load measurement and handling.'),
('2026-02-19 22:29:24', 'Otto 1500', 'AGV-009', 'Cooling Fan Malfunction', 'Replaced malfunctioning cooling fans and cleaned air vents. Tested under load to ensure effective heat dissipation.'),
('2026-05-29 15:09:15', 'Otto 100', 'AGV-011', 'Drive Motor Overheating', 'Serviced drive motors and replaced worn components. Improved motor cooling and monitored temperature during operation.'),
('2026-04-30 01:03:03', 'Otto 600', 'AGV-002', 'Laser Scanner Inaccuracy', 'Calibrated laser scanners and updated scanning software. Ensured precise environmental mapping and obstacle detection.'),
('2026-03-14 13:15:52', 'Otto Forklift', 'AGV-006', 'Conveyor Belt Misalignment', 'Realigned the conveyor belt and adjusted tension settings. Conducted operational tests for smooth and consistent movement.'),
('2026-11-14 08:11:58', 'Otto 1500', 'AGV-012', 'Forklift Sensor Misalignment', 'Realigned forklift sensors and calibrated for precise object positioning and handling.'),
('2026-11-24 22:35:13', 'Otto 600', 'AGV-008', 'Erratic Forklift Movement', 'Repaired damaged forklift steering components and recalibrated steering controls. Ensured smooth and accurate movement.'),
('2026-09-20 08:08:16', 'Otto 100', 'AGV-007', 'Hydraulic System Overpressure', 'Adjusted hydraulic system pressure settings and replaced faulty pressure valves. Ensured safe and stable operation.'),
('2026-10-20 00:37:29', 'Otto 600', 'AGV-003', 'Forklift Sensor Misalignment', 'Performed alignment on forklift sensors and calibrated for precise object positioning and handling.'),
('2026-08-20 12:49:44', 'Otto 1500', 'AGV-008', 'Control Software Hangs', 'Diagnosed software hanging issue, optimized system resources, and applied software updates. Conducted stress tests for reliability.'),
('2026-07-08 03:37:26', 'Otto 1500', 'AGV-002', 'Wireless Receiver Malfunction', 'Replaced faulty wireless receiver and updated communication protocols. Ensured robust signal reception.'),
('2026-10-12 09:05:07', 'Otto 1500', 'AGV-001', 'Laser Scanner Inaccuracy', 'Calibrated laser scanners and updated scanning software. Ensured precise environmental mapping and obstacle detection.'),
('2026-03-12 19:28:34', 'Otto 1500', 'AGV-008', 'Hydraulic System Overpressure', 'Adjusted hydraulic system pressure settings and replaced faulty pressure valves. Ensured safe and stable operation.'),
('2026-01-19 23:10:03', 'Otto 600', 'AGV-006', 'Inconsistent Conveyor Speed', 'Repaired gearbox in conveyor attachment and adjusted speed control settings. Verified consistent conveyor operation.'),
('2026-06-29 20:02:38', 'Otto 600', 'AGV-002', 'Battery Overheating', 'Replaced faulty battery cells and improved battery ventilation system. Monitored temperature during charging and operation.'),
('2026-05-09 23:19:03', 'Otto 600', 'AGV-011', 'Inconsistent Conveyor Speed', 'Repaired gearbox in conveyor attachment and adjusted speed control settings. Verified consistent conveyor operation.'),
('2026-06-09 17:56:51', 'Otto Forklift', 'AGV-002', 'Motor Torque Fluctuations', 'Replaced worn motor brushes and serviced motor components. Calibrated motor for consistent torque output.'),
('2026-03-02 09:21:22', 'Otto 1500', 'AGV-004', 'Payload Sensor Inaccuracy', 'Calibrated payload sensors and replaced defective units. Ensured accurate load measurement and handling.'),
('2026-07-16 00:00:54', 'Otto 1500', 'AGV-003', 'Drive Motor Overheating', 'Serviced drive motors and replaced worn components. Improved motor cooling and monitored temperature during operation.'),
('2026-02-28 12:48:29', 'Otto 600', 'AGV-001', 'Inadequate Lifting Force', 'Adjusted the hydraulic pressure settings and replaced weak hydraulic pistons. Tested lifting capacity with maximum load.'),
('2026-10-10 23:04:35', 'Otto Forklift', 'AGV-010', 'Unresponsive Touch Panel', 'Replaced the touch panel and updated the interface software. Tested for user interaction and responsiveness.'),
('2026-08-01 13:37:16', 'Otto 600', 'AGV-004', 'Cooling Fan Malfunction', 'Replaced malfunctioning cooling fans and cleaned air vents. Tested under load to ensure effective heat dissipation.'),
('2026-05-10 17:48:27', 'Otto Forklift', 'AGV-005', 'Battery Overheating', 'Replaced faulty battery cells and improved battery ventilation system. Monitored temperature during charging and operation.'),
('2026-02-05 12:37:50', 'Otto Forklift', 'AGV-010', 'Charging System Inefficiency', 'Upgraded the charging system components and optimized charging algorithms for faster and more efficient charging.'),
('2026-08-24 15:29:05', 'Otto 600', 'AGV-012', 'Inconsistent Conveyor Speed', 'Repaired gearbox in conveyor attachment and adjusted speed control settings. Verified consistent conveyor operation.'),
('2026-03-28 02:59:06', 'Otto Forklift', 'AGV-011', 'Inadequate Lifting Force', 'Adjusted the hydraulic pressure settings and replaced weak hydraulic pistons. Tested lifting capacity with maximum load.'),
('2026-08-07 20:55:21', 'Otto 600', 'AGV-007', 'Cooling Fan Malfunction', 'Replaced malfunctioning cooling fans and cleaned air vents. Tested under load to ensure effective heat dissipation.'),
('2026-05-24 15:45:35', 'Otto 600', 'AGV-008', 'Charging System Inefficiency', 'Upgraded the charging system components and optimized charging algorithms for faster and more efficient charging.'),
('2026-08-06 21:27:28', 'Otto Forklift', 'AGV-008', 'Path Deviation in Navigation', 'Updated navigation algorithms and recalibrated wheel encoders. Performed path accuracy tests in different layouts.'),
('2026-02-18 15:41:59', 'Otto 1500', 'AGV-002', 'Battery Overheating', 'Replaced faulty battery cells and improved battery ventilation system. Monitored temperature during charging and operation.'),
('2026-08-11 11:55:51', 'Otto Forklift', 'AGV-003', 'Charging System Inefficiency', 'Upgraded the charging system components and optimized charging algorithms for faster and more efficient charging.'),
('2026-11-11 14:43:55', 'Otto 100', 'AGV-001', 'Charging System Inefficiency', 'Upgraded the charging system components and optimized charging algorithms for faster and more efficient charging.'),
('2026-02-17 09:23:34', 'Otto 600', 'AGV-001', 'Control Software Hangs', 'Diagnosed software hanging issue, optimized system resources, and applied software updates. Conducted stress tests for reliability.'),
('2026-03-13 18:19:47', 'Otto 100', 'AGV-011', 'Path Deviation in Navigation', 'Updated navigation algorithms and recalibrated wheel encoders. Performed path accuracy tests in different layouts.'),
('2026-12-02 02:13:06', 'Otto 1500', 'AGV-001', 'Drive Motor Overheating', 'Serviced drive motors and replaced worn components. Improved motor cooling and monitored temperature during operation.');

--Validate
SELECT * FROM repair_logs;

----------------------------------------------------------------------
-- Create a Cortex Search Service over the repair logs.
-- New logs inserted into repair_logs are picked up automatically within TARGET_LAG.
----------------------------------------------------------------------
CREATE OR REPLACE CORTEX SEARCH SERVICE repair_logs_search
    ON combined_text
    ATTRIBUTES equipment_model
    WAREHOUSE = AD_WH
    TARGET_LAG = '1 hour'
    AS (
        SELECT
            CONCAT(
                'The following Problem was Reported for a ', equipment_model,
                ' AGV.\n\nProblem:\n', problem_reported,
                '\n\nResolution:\n', resolution_notes
            ) AS combined_text,
            date_reported,
            equipment_model,
            equipment_id,
            problem_reported,
            resolution_notes
        FROM repair_logs
    );

----------------------------------------------------------------------
-- Test the repair logs: which past repairs best match the question?
----------------------------------------------------------------------
SET logs_request = (SELECT OBJECT_CONSTRUCT('query', $prompt, 'columns', ['equipment_model', 'problem_reported', 'resolution_notes'], 'limit', 10)::STRING);

SELECT
    r.value:equipment_model::STRING AS equipment_model,
    r.value:problem_reported::STRING AS problem_reported,
    r.value:resolution_notes::STRING AS resolution_notes
FROM TABLE(FLATTEN(PARSE_JSON(SNOWFLAKE.CORTEX.SEARCH_PREVIEW(
    'LLM.RAG.REPAIR_LOGS_SEARCH',
    $logs_request
))['results'])) r;

----------------------------------------------------------------------
-- Create a Cortex Agent that searches both the repair manuals and the repair logs
----------------------------------------------------------------------
USE LLM.RAG;

CREATE OR REPLACE AGENT LLM.RAG.repair_assistant
    COMMENT = 'AI-guided equipment repair assistant for OTTO AMRs'
    PROFILE = '{"display_name": "AI-Guided Equipment Repair"}'
    FROM SPECIFICATION
    $$
    models:
      orchestration: auto

    orchestration:
      budget:
        seconds: 60
        tokens: 32000

    instructions:
      response: "You are helping an equipment maintenance technician. Give concise, numbered troubleshooting steps. Cite the repair manual file name and page number for every step that comes from a manual, and mention the equipment model for steps that come from past repair logs. If the sources do not cover the question, say so instead of guessing."
      orchestration: "For every troubleshooting question, search BOTH the repair manuals and the repair logs, then combine the results into one plan. Use the repair manuals for the manufacturer's procedures and the repair logs for fixes that have worked before."
      sample_questions:
        - question: "OTTO 1500 agv is not driving straight. How do I troubleshoot and resolve this issue?"
        - question: "The OTTO 600 has erratic forklift movement. What has fixed this before?"
        - question: "How do I run the drive test with the pendant on the OTTO 1500?"

    tools:
      - tool_spec:
          type: "cortex_search"
          name: "RepairManuals"
          description: "Searches the OTTO repair and maintenance manuals (OTTO 100, OTTO 600, OTTO 1500 and OTTO Lifter). Use it for manufacturer procedures, troubleshooting tables and specifications."
      - tool_spec:
          type: "cortex_search"
          name: "RepairLogs"
          description: "Searches past repair logs written by maintenance technicians: the reported problem and the resolution that worked. Use it to find fixes that have worked before on similar problems."

    tool_resources:
      RepairManuals:
        search_service: "LLM.RAG.REPAIR_MANUALS_SEARCH"
        max_results: "5"
        title_column: "file_name"
      RepairLogs:
        search_service: "LLM.RAG.REPAIR_LOGS_SEARCH"
        max_results: "10"
        title_column: "problem_reported"
    $$;

----------------------------------------------------------------------
-- Test the agent from SQL
----------------------------------------------------------------------
SELECT SNOWFLAKE.CORTEX.DATA_AGENT_RUN(
    'LLM.RAG.REPAIR_ASSISTANT',
    '{"messages":[{"role":"user","content":[{"type":"text","text":"OTTO 1500 agv is not driving straight. How do I troubleshoot and resolve this issue?"}]}],"stream":false}'
) AS response;

----------------------------------------------------------------------
-- Make the agent available in Snowflake CoWork (https://ai.snowflake.com)
-- Add the agent to Snowflake CoWork so your users can see it.
-- Users need USAGE on the agent and the objects it uses.
----------------------------------------------------------------------
USE ROLE ACCOUNTADMIN;

-- Role your technicians use in Snowflake CoWork. PUBLIC lets everyone in the account use it;
-- change it to a narrower role to restrict access.
SET cowork_role = 'PUBLIC';

GRANT USAGE ON DATABASE LLM TO ROLE IDENTIFIER($cowork_role);
GRANT USAGE ON SCHEMA LLM.RAG TO ROLE IDENTIFIER($cowork_role);
GRANT USAGE ON CORTEX SEARCH SERVICE LLM.RAG.REPAIR_MANUALS_SEARCH TO ROLE IDENTIFIER($cowork_role);
GRANT USAGE ON CORTEX SEARCH SERVICE LLM.RAG.REPAIR_LOGS_SEARCH TO ROLE IDENTIFIER($cowork_role);
GRANT USAGE ON AGENT LLM.RAG.REPAIR_ASSISTANT TO ROLE IDENTIFIER($cowork_role);

-- If your account has a Snowflake CoWork object, CoWork lists only the agents added to it,
-- so add this agent and grant USAGE on the object. Without the object, CoWork already lists
-- every agent your users can access, so this block does nothing. It never creates the object:
-- creating one would hide every other agent in the account from CoWork.
EXECUTE IMMEDIATE $$
DECLARE
    si_name STRING;
BEGIN
    SHOW SNOWFLAKE INTELLIGENCES;
    SELECT MAX("name") INTO :si_name FROM TABLE(RESULT_SCAN(LAST_QUERY_ID()));
    IF (si_name IS NULL) THEN
        RETURN 'No Snowflake CoWork object in this account: skipped. CoWork lists every agent your users can access.';
    END IF;
    BEGIN
        EXECUTE IMMEDIATE 'ALTER SNOWFLAKE INTELLIGENCE "' || si_name || '" ADD AGENT LLM.RAG.REPAIR_ASSISTANT';
    EXCEPTION
        WHEN STATEMENT_ERROR THEN
            IF (NOT CONTAINS(SQLERRM, 'already present')) THEN
                RAISE;
            END IF;
    END;
    EXECUTE IMMEDIATE 'GRANT USAGE ON SNOWFLAKE INTELLIGENCE "' || si_name || '" TO ROLE IDENTIFIER(''' || $cowork_role || ''')';
    RETURN 'Added LLM.RAG.REPAIR_ASSISTANT to ' || si_name || ' and granted USAGE to ' || $cowork_role;
END;
$$;
