//! libpq C bindings - simple extern declarations using linked libpq library

pub const PGconn = opaque {};
pub const PGresult = opaque {};
/// Cancel-request handle from `PQgetCancel`: an opaque snapshot of the
/// backend's address/pid/cancel-key, deliberately *not* a reference to the
/// `PGconn` — that is what lets a cancel be dispatched while a query is in
/// flight (and from a signal handler / another thread; libpq does not require
/// the owning thread to be idle).
pub const PGcancel = opaque {};

pub const ConnStatusType = enum(c_int) {
    CONNECTION_OK = 0,
    CONNECTION_BAD = 1,
};

pub const ExecStatusType = enum(c_int) {
    PGRES_EMPTY_QUERY = 0,
    PGRES_COMMAND_OK = 1,
    PGRES_TUPLES_OK = 2,
    PGRES_COPY_OUT = 3,
    PGRES_COPY_IN = 4,
    PGRES_BAD_RESPONSE = 5,
    PGRES_NONFATAL_ERROR = 6,
    PGRES_FATAL_ERROR = 7,
    PGRES_COPY_BOTH = 8,
    PGRES_SINGLE_TUPLE = 9,
};

pub const Oid = c_uint;

pub extern "c" fn PQconnectdb(conninfo: [*c]const u8) ?*PGconn;
pub extern "c" fn PQfinish(conn: ?*PGconn) void;
pub extern "c" fn PQstatus(conn: ?*const PGconn) ConnStatusType;
pub extern "c" fn PQsocket(conn: ?*const PGconn) c_int;
pub extern "c" fn PQexec(conn: ?*PGconn, command: [*c]const u8) ?*PGresult;
pub extern "c" fn PQexecParams(
    conn: ?*PGconn,
    command: [*c]const u8,
    nParams: c_int,
    paramTypes: ?[*]const Oid,
    paramValues: ?[*]const ?[*]const u8,
    paramLengths: ?[*]const c_int,
    paramFormats: ?[*]const c_int,
    resultFormat: c_int,
) ?*PGresult;
pub extern "c" fn PQclear(res: ?*PGresult) void;
pub extern "c" fn PQresultStatus(res: ?*const PGresult) ExecStatusType;
pub extern "c" fn PQntuples(res: ?*const PGresult) c_int;
pub extern "c" fn PQnfields(res: ?*const PGresult) c_int;
pub extern "c" fn PQfname(res: ?*const PGresult, col: c_int) [*c]const u8;
pub extern "c" fn PQgetvalue(res: ?*const PGresult, row: c_int, col: c_int) [*c]const u8;
pub extern "c" fn PQgetisnull(res: ?*const PGresult, row: c_int, col: c_int) c_int;
pub extern "c" fn PQgetlength(res: ?*const PGresult, row: c_int, col: c_int) c_int;
pub extern "c" fn PQfformat(res: ?*const PGresult, col: c_int) c_int;
pub extern "c" fn PQftype(res: ?*const PGresult, col: c_int) Oid;
pub extern "c" fn PQcmdTuples(res: ?*const PGresult) [*c]const u8;
pub extern "c" fn PQoidValue(res: ?*const PGresult) Oid;
pub extern "c" fn PQerrorMessage(conn: ?*const PGconn) [*c]const u8;
pub extern "c" fn PQresultErrorField(res: ?*const PGresult, fieldcode: c_int) [*c]const u8;
pub extern "c" fn PQresultErrorMessage(res: ?*const PGresult) [*c]const u8;
pub extern "c" fn PQprepare(conn: ?*PGconn, stmtName: [*c]const u8, query: [*c]const u8, nParams: c_int, paramTypes: ?[*]const Oid) ?*PGresult;
pub extern "c" fn PQexecPrepared(
    conn: ?*PGconn,
    stmtName: [*c]const u8,
    nParams: c_int,
    paramValues: ?[*]const ?[*]const u8,
    paramLengths: ?[*]const c_int,
    paramFormats: ?[*]const c_int,
    resultFormat: c_int,
) ?*PGresult;
pub extern "c" fn PQsendQueryParams(
    conn: ?*PGconn,
    command: [*c]const u8,
    nParams: c_int,
    paramTypes: ?[*]const Oid,
    paramValues: ?[*]const ?[*]const u8,
    paramLengths: ?[*]const c_int,
    paramFormats: ?[*]const c_int,
    resultFormat: c_int,
) c_int;
pub extern "c" fn PQsetSingleRowMode(conn: ?*PGconn) c_int;
pub extern "c" fn PQgetResult(conn: ?*PGconn) ?*PGresult;
pub extern "c" fn PQconsumeInput(conn: ?*PGconn) c_int;
pub extern "c" fn PQisBusy(conn: ?*PGconn) c_int;
/// 1 = nonblocking (PQconsumeInput / PQflush / PQgetResult do not block).
/// 0 = blocking (libpq default). Returns 0 on success.
pub extern "c" fn PQsetnonblocking(conn: ?*PGconn, arg: c_int) c_int;
/// Drain outbound buffer in nonblocking mode: 0 = done, 1 = more to send,
/// -1 = error.
pub extern "c" fn PQflush(conn: ?*PGconn) c_int;

/// Snapshot `conn`'s cancel key. NULL when there is nothing to cancel with
/// (NULL connection, or a connection whose socket is already invalid).
pub extern "c" fn PQgetCancel(conn: ?*PGconn) ?*PGcancel;
/// Free a handle from `PQgetCancel` — libpq's implementation is a bare `free`.
pub extern "c" fn PQfreeCancel(cancel: ?*PGcancel) void;
/// Dispatch the cancel request: opens its own short-lived connection to the
/// postmaster and sends the key. Returns non-zero when the request was sent;
/// on failure the reason is written into `errbuf` (which "must be of size
/// errbufsize (recommended size is 256 bytes)" — fe-cancel.c) and is *not*
/// touched on success. Successful dispatch is not a guarantee of effect at the
/// backend: the caller still has to read the result stream to completion.
/// Signal-safe but not reentrant; only meaningful for an in-flight command.
pub extern "c" fn PQcancel(cancel: ?*PGcancel, errbuf: [*c]u8, errbufsize: c_int) c_int;
pub extern "c" fn PQputCopyData(conn: ?*PGconn, buffer: [*c]const u8, nbytes: c_int) c_int;
pub extern "c" fn PQputCopyEnd(conn: ?*PGconn, errormsg: [*c]const u8) c_int;
pub extern "c" fn PQsetdbLogin(
    pghost: [*c]const u8,
    pgport: [*c]const u8,
    login_options: [*c]const u8,
    pgtty: [*c]const u8,
    dbname: [*c]const u8,
    login: [*c]const u8,
    passwd: [*c]const u8,
) ?*PGconn;
