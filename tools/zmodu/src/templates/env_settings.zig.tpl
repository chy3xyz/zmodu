//! App-local config surface. Core bind-to-struct lives in the framework:
//! `zmodu.AppSettings` / `zmodu.app_settings` — see docs/guide/APP_CONFIG.md.
//!
//! Extend here without forking framework types:
//!   const Settings = struct {
//!       base: zmodu.AppSettings,
//!       shop_theme: []const u8,
//!   };

const zmodu = @import("zmodu");

pub const EnvMap = zmodu.app_settings.EnvMap;
pub const get = zmodu.app_settings.get;
pub const first = zmodu.app_settings.first;
pub const parseU16 = zmodu.app_settings.parseU16;
pub const parseU32 = zmodu.app_settings.parseU32;
pub const parseUsize = zmodu.app_settings.parseUsize;
pub const parseBool = zmodu.app_settings.parseBool;
pub const parseHex32Optional = zmodu.app_settings.parseHex32Optional;
pub const DriverKind = zmodu.app_settings.DriverKind;
pub const parseDriverKind = zmodu.app_settings.parseDriverKind;
pub const isMemorySqlite = zmodu.app_settings.isMemorySqlite;
pub const PoolSize = zmodu.app_settings.PoolSize;
pub const effectivePool = zmodu.app_settings.effectivePool;
pub const Database = zmodu.app_settings.Database;
pub const SqlxFields = zmodu.app_settings.SqlxFields;
pub const toSqlxFields = zmodu.app_settings.toSqlxFields;
pub const loadDatabase = zmodu.app_settings.loadDatabase;
pub const ZentPool = zmodu.app_settings.ZentPool;
pub const loadZentPool = zmodu.app_settings.loadZentPool;
pub const loadReplicaDsn = zmodu.app_settings.loadReplicaDsn;
pub const Redis = zmodu.app_settings.Redis;
pub const RedisFields = zmodu.app_settings.RedisFields;
pub const ParsedRedisUrl = zmodu.app_settings.ParsedRedisUrl;
pub const parseRedisUrl = zmodu.app_settings.parseRedisUrl;
pub const loadRedis = zmodu.app_settings.loadRedis;
pub const Cache = zmodu.app_settings.Cache;
pub const loadCache = zmodu.app_settings.loadCache;
pub const Http = zmodu.app_settings.Http;
pub const loadHttp = zmodu.app_settings.loadHttp;
pub const ApplyHttpOpts = zmodu.app_settings.ApplyHttpOpts;
pub const applyHttpToServer = zmodu.app_settings.applyHttpToServer;
pub const Jwt = zmodu.app_settings.Jwt;
pub const loadJwt = zmodu.app_settings.loadJwt;
pub const Ai = zmodu.app_settings.Ai;
pub const loadAi = zmodu.app_settings.loadAi;
pub const Otlp = zmodu.app_settings.Otlp;
pub const OtlpHeader = zmodu.app_settings.OtlpHeader;
pub const loadOtlp = zmodu.app_settings.loadOtlp;
pub const parseOtlpHeadersCsv = zmodu.app_settings.parseOtlpHeadersCsv;
pub const OutboundOverflow = zmodu.app_settings.OutboundOverflow;
pub const parseOutboundOverflow = zmodu.app_settings.parseOutboundOverflow;
pub const Cluster = zmodu.app_settings.Cluster;
pub const ClusterBootstrapView = zmodu.app_settings.ClusterBootstrapView;
pub const OwnedPeerKey = zmodu.app_settings.OwnedPeerKey;
pub const freeOwnedPeerKeys = zmodu.app_settings.freeOwnedPeerKeys;
pub const parsePeerKeysContent = zmodu.app_settings.parsePeerKeysContent;
pub const loadPeerKeysFile = zmodu.app_settings.loadPeerKeysFile;
pub const loadCluster = zmodu.app_settings.loadCluster;
pub const splitPeersCsv = zmodu.app_settings.splitPeersCsv;
pub const LoadOpts = zmodu.app_settings.LoadOpts;
pub const AppSettings = zmodu.AppSettings;
