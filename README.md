# Build Rag Based Equipment Maintenance App Using Snowflake Cortex

Companion code for the Snowflake developer guide
[Build a RAG-Based Equipment Maintenance App Using Snowflake Cortex](https://www.snowflake.com/en/developers/guides/build-rag-based-equipment-maintenance-app-using-snowflake-cortex/).
Follow the guide for the step-by-step walkthrough; this repository holds the files it uses.

The app goes from downloaded maintenance manuals to an interactive assistant that helps technicians troubleshoot equipment, using:

- **AI_PARSE_DOCUMENT** to parse the PDF manuals on a stage into Markdown, page by page
- **SPLIT_TEXT_RECURSIVE_CHARACTER** to chunk the pages for retrieval
- **Cortex Search** to index the manual chunks and the repair logs for hybrid (vector and keyword) search
- **Cortex Agent** that searches both sources and combines them into one answer, used in **Snowflake CoWork**

## Repository contents

| Path | What it is |
|---|---|
| `Ai Maintenance/Repair Manuals/` | The four OTTO repair manuals (PDF) to upload to the `REPAIR_MANUALS` stage |
| `Ai Maintenance/SQL Setup/initial_setup.sql` | Creates the warehouse, database, schema and stage |
| `Ai Maintenance/SQL Setup/Snowflake.sql` | The full pipeline: parse, chunk, search services, repair logs, search tests and the Cortex Agent |
| `Ai Maintenance/SQL Setup/teardown.sql` | Drops the database (with its stage, tables, search services and agent) and the warehouse |

## Quick start

1. Run `initial_setup.sql` in a Snowsight worksheet.
2. Upload the four PDFs from `Repair Manuals/` to the `LLM.RAG.REPAIR_MANUALS` stage.
3. Run `Snowflake.sql` in a Snowsight worksheet using the `ACCOUNTADMIN` role. Start at the `USE LLM.RAG` statement immediately before `USE WAREHOUSE AD_WH` and continue through the rest of the script in that worksheet. Skip the earlier setup statements: they replace the stage and delete the uploaded files.
4. Open [Snowflake CoWork](https://ai.snowflake.com) and chat with the `AI-Guided Equipment Repair` agent. The end of `Snowflake.sql` adds the agent to your account's Snowflake CoWork object (if it has one) and grants access to the role set in `cowork_role`.
5. When you are done, run `teardown.sql`.

If the agent's models are not available in your region, enable [cross-region inference](https://docs.snowflake.com/en/user-guide/snowflake-cortex/cross-region-inference).
