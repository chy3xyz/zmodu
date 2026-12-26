//! Read-only SQL gate shared by core AI risk review and ops workflows.
//! Kept in core so `ai.risk` does not have to import the ops package.

const std = @import("std");

fn sqlTokenEq(tok: []const u8, keyword: []const u8) bool {
    return std.ascii.eqlIgnoreCase(tok, keyword);
}

/// Read-only SELECT gate shared by `db.query` and `report.generate`.
/// `validateSqlStatement` only bans literals/comments/`;`; a leading SELECT
/// can still be `SELECT … INTO` or a side-effecting function.
pub fn requireReadOnlySelect(sql: []const u8, allow_with: bool) error{ReadOnlyQueryRequired}!void {
    const trimmed = std.mem.trim(u8, sql, " \t\r\n");
    if (trimmed.len == 0) return error.ReadOnlyQueryRequired;
    if (std.mem.indexOfScalar(u8, trimmed, ';') != null) return error.ReadOnlyQueryRequired;
    const starts_select = trimmed.len >= 6 and std.ascii.eqlIgnoreCase(trimmed[0..6], "SELECT") and (trimmed.len == 6 or (!std.ascii.isAlphanumeric(trimmed[6]) and trimmed[6] != '_'));
    const starts_with = allow_with and trimmed.len >= 4 and std.ascii.eqlIgnoreCase(trimmed[0..4], "WITH") and (trimmed.len == 4 or (!std.ascii.isAlphanumeric(trimmed[4]) and trimmed[4] != '_'));
    if (!starts_select and !starts_with) return error.ReadOnlyQueryRequired;

    const banned = [_][]const u8{
        "INSERT",                      "UPDATE",                       "DELETE",                           "REPLACE",                "DROP",
        "ALTER",                       "CREATE",                       "TRUNCATE",                         "GRANT",                  "REVOKE",
        "INTO",                        "MERGE",                        "CALL",                             "EXEC",                   "EXECUTE",
        "COPY",                        "VACUUM",                       "ATTACH",                           "DETACH",                 "PRAGMA",
        "GET_LOCK",                    "RELEASE_LOCK",                 "IS_USED_LOCK",                     "IS_FREE_LOCK",           "SLEEP",
        "BENCHMARK",                   "PG_SLEEP",                     "PG_SLEEP_FOR",                     "PG_ADVISORY_LOCK",       "PG_TRY_ADVISORY_LOCK",
        "PG_ADVISORY_UNLOCK",          "PG_ADVISORY_XACT_LOCK",        "NEXTVAL",                          "SETVAL",                 "PG_READ_FILE",
        "PG_READ_BINARY_FILE",         "PG_LS_DIR",                    "LOAD_FILE",                        "LOAD_EXTENSION",         "LO_IMPORT",
        "LO_EXPORT",                   "LO_GET",                       "LO_UNLINK",                        "LO_CREATE",              "LO_CREAT",
        "LO_FROM_BYTEA",               "LO_PUT",                       "LOWRITE",                          "LOREAD",                 "LO_TRUNCATE",
        "LO_TRUNC",                    "PG_SLEEP_UNTIL",               "PG_TRY_ADVISORY_XACT_LOCK",        "PG_ADVISORY_UNLOCK_ALL", "PG_ADVISORY_LOCK_SHARED",
        "PG_TRY_ADVISORY_LOCK_SHARED", "PG_ADVISORY_XACT_LOCK_SHARED", "PG_TRY_ADVISORY_XACT_LOCK_SHARED", "PG_STAT_FILE",           "SET_CONFIG",
        "PG_NOTIFY",                   "PG_CANCEL_BACKEND",            "PG_TERMINATE_BACKEND",             "PG_RELOAD_CONF",         "LO_WRITE",
        "LO_OPEN",                     "PG_WRITE_FILE",                "PG_FILE_WRITE",                    "PG_FILE_UNLINK",         "DBLINK_EXEC",
        "QUERY_TO_XML",                "PG_TRY_ADVISORY_UNLOCK",       "WRITEFILE",                        "DBLINK",                 "SQLITE_DBPAGE",
        "PG_LS_LOGDIR",                "PG_LS_WALDIR",                 "TABLE_TO_XML",                     "SCHEMA_TO_XML",          "DATABASE_TO_XML",
        "LO_READ",                     "PG_LS_TMPDIR",                 "PG_READ_SERVER_FILES",             "CURRENT_SETTING",        "PG_CURRENT_LOGFILE",
        "PG_LS_ARCHIVE_STATUSDIR",     "READFILE",                     "DBLINK_CONNECT",                   "DBLINK_CONNECT_U",       "PG_EXECUTE_SERVER_PROGRAM",
    };
    var i: usize = 0;
    while (i < trimmed.len) {
        const c = trimmed[i];
        if (std.ascii.isAlphabetic(c) or c == '_') {
            const start = i;
            i += 1;
            while (i < trimmed.len and (std.ascii.isAlphanumeric(trimmed[i]) or trimmed[i] == '_')) i += 1;
            const tok = trimmed[start..i];
            for (banned) |kw| {
                if (sqlTokenEq(tok, kw)) return error.ReadOnlyQueryRequired;
            }
        } else {
            i += 1;
        }
    }
}
