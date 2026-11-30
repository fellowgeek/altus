# Database queries with PDO

Altus models and controllers use [DB](../public/ohcrud/DB.php) to open a PDO connection, bind query parameters, and read or update records. DB inherits response and error handling from [Core](Core.md).

## Properties

Use these properties to inspect the connection and query results.

| Property | Type | Description |
| --- | --- | --- |
| `lastInsertId` | integer | Stores the most recently generated auto-increment ID from a successful INSERT query. |
| `config` | array | Configuration settings for the database. |
| `db` | PDO | The PDO database connection instance. |
| `SQL` | string | Stores the last SQL query executed. |

## Methods

Reads place rows in `data`. Call `first()` to take one row, or check `success` and `errors` after a write.

| Method | Description | Return Value |
| --- | --- | --- |
| `run($sql, $bind=array(), ...)` | Executes any SQL query against the database. | `DB` Object |
| `create($table, $data=array())` | Inserts a new record into the database. | `DB` Object |
| `read($table, $where="", ...)` | Reads records from the database. | `DB` Object |
| `update($table, $data, $where, ...)` | Updates records in the database. | `DB` Object |
| `delete($table, $where, ...)` | Deletes records from the database. | `DB` Object |
| `first()` | Returns the first row, or false for an empty result. | Object or false |
| `getPrimaryKeyColumn($table)` | Returns the primary key column name for a given table. | string / null |
| `details($table = '', $returnColumnDetails = false)` | Returns the details of all tables or a specific table. If `$returnColumnDetails` is true, it also returns column details, including auto-detected data types for each column. | Schema object, or controller on error |
