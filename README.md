# PostgreSQL Inheritance to Native Partitioning Migration Tool

This repository contains a comprehensive PostgreSQL script to migrate tables from inheritance-based partitioning to native partitioning.

## Overview

The script automates the conversion of PostgreSQL tables from traditional inheritance-based partitioning to modern native partitioning, including:

- Automatic detection of partition columns
- Column synchronization between parent and child tables
- Handling of out-of-range data
- Preservation of indexes, constraints, and permissions
- Recovery of orphaned partitions
- Completion of partial migrations

## Features

### 🎯 Automatic Detection
- **Partition Column Detection**: Automatically identifies partitioning columns using multiple methods:
  - CHECK constraint analysis
  - Common column name patterns (`created_date`, `created_at`, `creation_date`, etc.)
  - Date-type column detection
  - Child table name pattern matching

### 🔄 Smart Synchronization
- **Column Verification**: Ensures parent and child tables have identical column structures
- **Automatic Synchronization**: Adds missing columns and removes extra columns safely
- **Data Preservation**: Checks for data before dropping columns

### 🛡️ Safe Data Handling
- **Out-of-Range Data Management**: Extracts and temporarily stores data that doesn't fit partition ranges
- **Batch Processing**: Processes all out-of-range data after migration completion
- **Fallback Protection**: Saves problematic data for manual review if automatic insertion fails

### 🔧 Complete Schema Migration
- **Primary Keys**: Recreates PKs including partition column
- **Foreign Keys**: Preserves all foreign key relationships
- **Unique Constraints**: Modifies unique constraints to include partition column
- **Indexes**: Recreates indexes with safe name generation
- **Check Constraints**: Preserves non-partitioning check constraints
- **Permissions**: Maintains all table-level permissions

## Prerequisites

- PostgreSQL 11+ (native partitioning support required)
- Sufficient disk space for temporary operations
- Appropriate permissions (table owner or superuser)

## Usage

### Basic Migration

Execute the complete migration for all inheritance-partitioned tables:

```sql
CALL public.migrate_inheritance_to_native_partitioning();
```

### Individual Table Migration

For specific table migration, use the complete function:

```sql
SELECT migrate_table_complete(
    'your_schema',
    'your_table',
    table_oid,
    ARRAY['child_table_1', 'child_table_2', ...]
);
```

### Partial Migration Completion

If a migration was interrupted, complete it:

```sql
SELECT complete_partial_migration(
    'your_schema',
    'your_table',
    ARRAY['child_table_1', 'child_table_2', ...]
);
```

### Orphaned Table Recovery

Recover tables that lost their inheritance relationships:

```sql
SELECT recover_orphaned_partition(
    'your_schema',
    'parent_table',
    'orphaned_child_table'
);
```

## Functions Overview

### Core Functions

1. **`detect_partition_column(p_schema_name, p_table_name)`**
   - Automatically detects the partitioning column

2. **`verify_and_sync_columns(p_schema_name, p_parent_table, p_child_table)`**
   - Synchronizes columns between parent and child tables

3. **`attach_partition_to_table(p_schema_name, p_table_name, p_target_table, p_child_table)`**
   - Attaches child tables as native partitions

4. **`migrate_table_complete(p_schema_name, p_table_name, p_table_oid, p_child_tables)`**
   - Complete migration for a single table

### Support Functions

- **`extract_out_of_range_data_simple()`**: Extracts data outside partition ranges
- **`reinsert_out_of_range_data_simple()`**: Reinserts extracted data after migration
- **`create_index_safely()`**: Safely recreates indexes with proper naming
- **`process_all_out_of_range_data()`**: Processes all accumulated out-of-range data

## Migration Process

1. **Analysis Phase**
   - Detects partition columns
   - Verifies table structures
   - Identifies migration state

2. **Preparation Phase**
   - Creates temporary native-partitioned table
   - Synchronizes columns
   - Removes conflicting constraints

3. **Migration Phase**
   - Attaches partitions to new table
   - Handles out-of-range data
   - Recreates indexes and constraints

4. **Completion Phase**
   - Processes accumulated out-of-range data
   - Swaps table names
   - Cleans up temporary objects

## Monitoring

The script provides detailed progress information through `RAISE NOTICE` statements:

- ✅ Success operations
- ⚠️ Warnings for non-critical issues
- ✗ Error details for failures
- 📊 Progress counters and summaries

## Post-Migration

After migration, use the created management function:

```sql
-- Create next month's partitions for all partitioned tables
SELECT public.add_next_month_partition_to_all_tables();
```

## Error Handling

The script includes comprehensive error handling:

- **Graceful Failure**: Continues processing other tables if one fails
- **State Recovery**: Detects and recovers from partial migrations
- **Manual Fallback**: Saves problematic data for manual intervention
- **Detailed Logging**: Provides clear error messages and context

## Important Notes

### ⚠️ Warnings

1. **Backup**: Always backup your database before running migrations
2. **Downtime**: The migration requires exclusive table access
3. **Testing**: Test thoroughly in a non-production environment first
4. **Rollback**: The original tables are renamed with `_92` suffix for recovery

### 🔧 Customization

You may need to modify:
- Partition column detection patterns in `detect_partition_column()`
- Date format patterns if using non-standard naming
- Index naming conventions in `create_index_safely()`

## Support

For issues or questions:
1. Check the migration logs for detailed error information
2. Verify table structures meet the expected patterns
3. Ensure sufficient permissions and disk space
