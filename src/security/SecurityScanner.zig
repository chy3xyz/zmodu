const std = @import("std");

/// Module security scanner
/// Static security analysis, vulnerability checking and best-practice validation
/// Medium-priority architecture improvement
pub const SecurityScanner = struct {
    const Self = @This();

    allocator: std.mem.Allocator,
    rules: std.array_list.Managed(SecurityRule),
    findings: std.array_list.Managed(SecurityFinding),
    config: Config,
    io: std.Io,

    /// Scanner configuration
    pub const Config = struct {
        /// Minimum severity a finding must have to be reported
        min_severity: Severity = .LOW,
        /// Whether to scan dependencies
        scan_dependencies: bool = true,
        /// Whether to check for leaked Info such as hardcoded secrets
        check_secrets: bool = true,
        /// Whether to check for unsafe API usage
        check_unsafe_apis: bool = true,
        /// Whether to check for missing Permission checks
        check_permissions: bool = true,
    };

    /// A single security rule and the check function backing it
    pub const SecurityRule = struct {
        id: []const u8,
        name: []const u8,
        description: []const u8,
        severity: Severity,
        category: Category,
        check_fn: *const fn ([]const u8) ?[]const u8,

        pub const Category = enum {
            SECRETS,
            INJECTION,
            PERMISSIONS,
            DEPENDENCIES,
            CONFIGURATION,
            CRYPTOGRAPHY,
        };
    };

    /// One issue reported by a rule for a specific file
    pub const SecurityFinding = struct {
        rule_id: []const u8,
        severity: Severity,
        message: []const u8,
        file_path: []const u8,
        line_number: ?usize,
        column: ?usize,
        suggestion: ?[]const u8,

        pub fn format(self: SecurityFinding, allocator: std.mem.Allocator) ![]const u8 {
            return allocator.print("[{s}] {s}: {s}", .{
                @tagName(self.severity),
                self.rule_id,
                self.message,
            });
        }
    };

    /// Severity level, ordered from CRITICAL (most severe) down to INFO
    pub const Severity = enum {
        CRITICAL,
        HIGH,
        MEDIUM,
        LOW,
        INFO,

        pub fn fromString(str: []const u8) ?Severity {
            const map = std.StaticStringMap(Severity).initComptime(.{
                .{ "CRITICAL", .CRITICAL },
                .{ "HIGH", .HIGH },
                .{ "MEDIUM", .MEDIUM },
                .{ "LOW", .LOW },
                .{ "INFO", .INFO },
            });
            return map.get(str);
        }

        pub fn isHigherOrEqual(self: Severity, other: Severity) bool {
            return @backingInt(self) <= @backingInt(other);
        }
    };

    /// Scan result
    pub const ScanResult = struct {
        total_files: usize,
        findings: std.ArrayList(SecurityFinding),
        critical_count: usize = 0,
        high_count: usize = 0,
        medium_count: usize = 0,
        low_count: usize = 0,
        info_count: usize = 0,

        pub fn hasCriticalOrHigh(self: *const ScanResult) bool {
            return self.critical_count > 0 or self.high_count > 0;
        }

        pub fn getTotalIssues(self: *const ScanResult) usize {
            return self.critical_count + self.high_count + self.medium_count + self.low_count + self.info_count;
        }
    };

    /// Initializes the scanner and registers the built-in rules
    pub fn init(allocator: std.mem.Allocator, io: std.Io, config: Config) Self {
        var scanner = Self{
            .allocator = allocator,
            .rules = std.array_list.Managed(SecurityRule).init(allocator),
            .findings = std.array_list.Managed(SecurityFinding).init(allocator),
            .config = config,
            .io = io,
        };

        // Register the default rules up front
        scanner.registerDefaultRules();

        return scanner;
    }

    /// Frees the rule list plus every allocation owned by the findings
    pub fn deinit(self: *Self) void {
        self.rules.deinit();

        for (self.findings.items) |*finding| {
            self.allocator.free(finding.message);
            self.allocator.free(finding.file_path);
            if (finding.suggestion) |suggestion| {
                self.allocator.free(suggestion);
            }
        }
        self.findings.deinit();
        self.* = undefined;
    }

    /// Appends a rule so it takes part in the next scan
    pub fn registerRule(self: *Self, rule: SecurityRule) !void {
        try self.rules.append(rule);
    }

    /// Registers the five built-in security rules
    fn registerDefaultRules(self: *Self) void {
        // Hardcoded secret detection
        self.registerRule(.{
            .id = "SEC001",
            .name = "Hardcoded Secret",
            .description = "Hardcoded key or password detected",
            .severity = .CRITICAL,
            .category = .SECRETS,
            .check_fn = checkHardcodedSecret,
        }) catch |err| std.log.err("[SecurityScanner] registerRule SEC001 failed: {}", .{err});

        // SQL injection detection
        self.registerRule(.{
            .id = "SEC002",
            .name = "SQL Injection Risk",
            .description = "Possible SQL injection vulnerability",
            .severity = .HIGH,
            .category = .INJECTION,
            .check_fn = checkSqlInjection,
        }) catch |err| std.log.err("[SecurityScanner] registerRule SEC002 failed: {}", .{err});

        // Insecure HTTP configuration
        self.registerRule(.{
            .id = "SEC003",
            .name = "Insecure HTTP Configuration",
            .description = "HTTPConfig may have security issues",
            .severity = .MEDIUM,
            .category = .CONFIGURATION,
            .check_fn = checkInsecureHttp,
        }) catch |err| std.log.err("[SecurityScanner] registerRule SEC003 failed: {}", .{err});

        // Weak encryption algorithm detection
        self.registerRule(.{
            .id = "SEC004",
            .name = "Weak Cryptography",
            .description = "Weak encryption algorithm used",
            .severity = .HIGH,
            .category = .CRYPTOGRAPHY,
            .check_fn = checkWeakCrypto,
        }) catch |err| std.log.err("[SecurityScanner] registerRule SEC004 failed: {}", .{err});

        // Permission bypass detection
        self.registerRule(.{
            .id = "SEC005",
            .name = "Missing Authorization",
            .description = "APIEndpoint may be missing auth check",
            .severity = .HIGH,
            .category = .PERMISSIONS,
            .check_fn = checkMissingAuth,
        }) catch |err| std.log.err("[SecurityScanner] registerRule SEC005 failed: {}", .{err});
    }

    /// Runs every rule at or above the configured min_severity against one source file
    pub fn scanSourceCode(self: *Self, file_path: []const u8, source_code: []const u8) !void {
        for (self.rules.items) |rule| {
            if (@backingInt(rule.severity) > @backingInt(self.config.min_severity)) {
                continue;
            }

            if (rule.check_fn(source_code)) |message| {
                const message_copy = try self.allocator.dupe(u8, message);
                errdefer self.allocator.free(message_copy);
                const file_path_copy = try self.allocator.dupe(u8, file_path);
                errdefer self.allocator.free(file_path_copy);
                try self.findings.append(.{
                    .rule_id = rule.id,
                    .severity = rule.severity,
                    .message = message_copy,
                    .file_path = file_path_copy,
                    .line_number = null,
                    .column = null,
                    .suggestion = null,
                });
            }
        }
    }

    /// Scans a module directory and returns the aggregated result
    pub fn scanModule(self: *Self, module_path: []const u8) !ScanResult {
        var result = ScanResult{
            .total_files = 0,
            .findings = std.ArrayList(SecurityFinding).empty,
        };
        errdefer result.findings.deinit(self.allocator);

        // Scan every .zig file in the module directory
        var dir = std.Io.Dir.cwd().openDir(self.io, module_path, .{ .iterate = true }) catch |err| {
            std.log.err("Cannot open module directory {s}: {}", .{ module_path, err });
            return result;
        };
        defer dir.close(self.io);

        var iter = dir.iterate();
        while (try iter.next(self.io)) |entry| {
            if (entry.kind == .file and std.mem.endsWith(u8, entry.name, ".zig")) {
                result.total_files += 1;

                const file_path = try std.fs.path.join(self.allocator, &.{ module_path, entry.name });
                defer self.allocator.free(file_path);

                const content = dir.readFileAlloc(self.io, entry.name, self.allocator, std.Io.Limit.limited(1024 * 1024)) catch |err| {
                    std.log.warn("Cannot read file {s}: {}", .{ entry.name, err });
                    continue;
                };
                defer self.allocator.free(content);

                try self.scanSourceCode(file_path, content);
            }
        }

        // Copy the collected findings into the result and tally them by severity
        for (self.findings.items) |finding| {
            try result.findings.append(self.allocator, finding);
            switch (finding.severity) {
                .CRITICAL => result.critical_count += 1,
                .HIGH => result.high_count += 1,
                .MEDIUM => result.medium_count += 1,
                .LOW => result.low_count += 1,
                .INFO => result.info_count += 1,
            }
        }

        return result;
    }

    /// Renders a Markdown report for a scan result
    pub fn generateReport(self: *Self, result: *const ScanResult) ![]const u8 {
        var buf = std.ArrayList(u8).empty;
        errdefer buf.deinit(self.allocator);

        try buf.appendSlice(self.allocator, "# Security Scan Report\n\n");
        try buf.print(self.allocator, "Total Files Scanned: {d}\n", .{result.total_files});
        try buf.print(self.allocator, "Total Issues Found: {d}\n\n", .{result.getTotalIssues()});

        try buf.appendSlice(self.allocator, "## Severity Summary\n\n");
        try buf.print(self.allocator, "- Critical: {d}\n", .{result.critical_count});
        try buf.print(self.allocator, "- High: {d}\n", .{result.high_count});
        try buf.print(self.allocator, "- Medium: {d}\n", .{result.medium_count});
        try buf.print(self.allocator, "- Low: {d}\n", .{result.low_count});
        try buf.print(self.allocator, "- Info: {d}\n\n", .{result.info_count});

        if (result.findings.items.len > 0) {
            try buf.appendSlice(self.allocator, "## Detailed Findings\n\n");
            for (result.findings.items) |finding| {
                const formatted = try finding.format(self.allocator);
                defer self.allocator.free(formatted);
                try buf.print(self.allocator, "- {s} ({s})\n", .{ formatted, finding.file_path });
            }
        }

        return buf.toOwnedSlice(self.allocator);
    }

    /// Check if a Security scan passed, i.e. no CRITICAL or HIGH findings
    pub fn isSecure(self: *Self, result: *const ScanResult) bool {
        _ = self;
        return !result.hasCriticalOrHigh();
    }

    // Rule check functions
    fn checkHardcodedSecret(source: []const u8) ?[]const u8 {
        const patterns = [_][]const u8{
            "password = \"",
            "secret = \"",
            "api_key = \"",
            "token = \"",
            "private_key",
        };

        for (patterns) |pattern| {
            if (std.mem.indexOf(u8, source, pattern) != null) {
                return "Possible hardcoded key detected";
            }
        }
        return null;
    }

    fn checkSqlInjection(source: []const u8) ?[]const u8 {
        const patterns = [_][]const u8{
            "EXECUTE IMMEDIATE",
            "sqlite3_exec",
            "query(\"",
        };

        for (patterns) |pattern| {
            if (std.mem.indexOf(u8, source, pattern) != null) {
                return "Possible SQL injection risk";
            }
        }
        return null;
    }

    fn checkInsecureHttp(source: []const u8) ?[]const u8 {
        if (std.mem.indexOf(u8, source, "http://") != null) {
            return "Insecure HTTP protocol used";
        }
        return null;
    }

    fn checkWeakCrypto(source: []const u8) ?[]const u8 {
        const patterns = [_][]const u8{
            "MD5",
            "SHA1",
            "DES",
        };

        for (patterns) |pattern| {
            if (std.mem.indexOf(u8, source, pattern) != null) {
                return "Weak encryption algorithm used";
            }
        }
        return null;
    }

    fn checkMissingAuth(source: []const u8) ?[]const u8 {
        // Simplified check: API definitions that declare neither authorize nor authenticate
        if (std.mem.indexOf(u8, source, "pub fn") != null and
            std.mem.indexOf(u8, source, "authorize") == null and
            std.mem.indexOf(u8, source, "authenticate") == null)
        {
            return "Public function may be missing auth check";
        }
        return null;
    }
};

/// Dependency vulnerability checker
pub const DependencyScanner = struct {
    const Self = @This();

    allocator: std.mem.Allocator,
    vulnerability_db: std.StringHashMap(Vulnerability),

    /// A known-vulnerability record.
    pub const Vulnerability = struct {
        id: []const u8,
        package_name: []const u8,
        affected_versions: []const u8,
        severity: SecurityScanner.Severity,
        description: []const u8,
        fix_version: ?[]const u8,
    };

    pub fn init(allocator: std.mem.Allocator) Self {
        return .{
            .allocator = allocator,
            .vulnerability_db = std.StringHashMap(Vulnerability).init(allocator),
        };
    }

    pub fn deinit(self: *Self) void {
        var iter = self.vulnerability_db.iterator();
        while (iter.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            self.allocator.free(entry.value_ptr.id);
            self.allocator.free(entry.value_ptr.package_name);
            self.allocator.free(entry.value_ptr.affected_versions);
            self.allocator.free(entry.value_ptr.description);
            if (entry.value_ptr.fix_version) |version| {
                self.allocator.free(version);
            }
        }
        self.vulnerability_db.deinit();
        self.* = undefined;
    }

    /// Adds one VulnerabilityInfo entry, keyed by package name and affected versions
    pub fn addVulnerability(self: *Self, vuln: Vulnerability) !void {
        const key = try self.allocator.print("{s}:{s}", .{
            vuln.package_name,
            vuln.affected_versions,
        });
        errdefer self.allocator.free(key);

        const id_copy = try self.allocator.dupe(u8, vuln.id);
        errdefer self.allocator.free(id_copy);
        const package_copy = try self.allocator.dupe(u8, vuln.package_name);
        errdefer self.allocator.free(package_copy);
        const affected_copy = try self.allocator.dupe(u8, vuln.affected_versions);
        errdefer self.allocator.free(affected_copy);
        const description_copy = try self.allocator.dupe(u8, vuln.description);
        errdefer self.allocator.free(description_copy);
        const fix_copy: ?[]const u8 = if (vuln.fix_version) |v| try self.allocator.dupe(u8, v) else null;
        errdefer if (fix_copy) |v| self.allocator.free(v);

        const gop = try self.vulnerability_db.getOrPut(key);
        if (gop.found_existing) {
            self.allocator.free(key);
            self.allocator.free(gop.value_ptr.id);
            self.allocator.free(gop.value_ptr.package_name);
            self.allocator.free(gop.value_ptr.affected_versions);
            self.allocator.free(gop.value_ptr.description);
            if (gop.value_ptr.fix_version) |old_fix| self.allocator.free(old_fix);
        }
        gop.value_ptr.* = .{
            .id = id_copy,
            .package_name = package_copy,
            .affected_versions = affected_copy,
            .severity = vuln.severity,
            .description = description_copy,
            .fix_version = fix_copy,
        };
    }

    /// Known vulnerability for `package_name`, or null. `version` is not consulted yet.
    pub fn checkDependency(self: *Self, package_name: []const u8, version: []const u8) ?Vulnerability {
        _ = version;
        var iter = self.vulnerability_db.iterator();
        while (iter.next()) |entry| {
            if (std.mem.eql(u8, entry.value_ptr.package_name, package_name)) {
                return entry.value_ptr.*;
            }
        }
        return null;
    }
};

/// Security configuration Validation
pub const SecurityConfigValidator = struct {
    const Self = @This();

    /// A single security configuration check
    pub const SecurityCheck = struct {
        name: []const u8,
        description: []const u8,
        validate_fn: *const fn () bool,
    };

    checks: std.array_list.Managed(SecurityCheck),

    pub fn init(allocator: std.mem.Allocator) Self {
        return .{
            .checks = std.array_list.Managed(SecurityCheck).init(allocator),
        };
    }

    pub fn deinit(self: *Self) void {
        self.checks.deinit();
        self.* = undefined;
    }

    /// Adds a security check to be run by validateAll
    pub fn addCheck(self: *Self, check: SecurityCheck) !void {
        try self.checks.append(check);
    }

    /// Runs every registered check; passed stays true only if all of them succeed
    pub fn validateAll(self: *Self) ValidationResult {
        var result = ValidationResult{
            .passed = true,
            .failed_checks = std.array_list.Managed([]const u8).init(self.checks.allocator),
        };

        for (self.checks.items) |check| {
            if (!check.validate_fn()) {
                result.passed = false;
                result.failed_checks.append(check.name) catch |err| std.log.err("[SecurityScanner] failed_checks append: {}", .{err});
            }
        }

        return result;
    }

    pub const ValidationResult = struct {
        passed: bool,
        failed_checks: std.array_list.Managed([]const u8),

        pub fn deinit(self: *ValidationResult) void {
            self.failed_checks.deinit();
            self.* = undefined;
        }
    };
};

// Tests
test "SecurityScanner basic" {
    const testing = std.testing;
    const allocator = testing.allocator;

    var scanner = SecurityScanner.init(allocator, std.testing.io, .{
        .min_severity = .LOW,
    });
    defer scanner.deinit();

    // Test code that is expected to be flagged
    const test_code =
        \\\const password = "secret123";
        \\\var api_key = "sk-1234567890";
    ;

    try scanner.scanSourceCode("test.zig", test_code);

    try testing.expect(scanner.findings.items.len > 0);
}

test "SecurityScanner Severity" {
    const testing = std.testing;

    try testing.expect(SecurityScanner.Severity.CRITICAL.isHigherOrEqual(.HIGH));
    try testing.expect(!SecurityScanner.Severity.LOW.isHigherOrEqual(.HIGH));

    const severity = SecurityScanner.Severity.fromString("HIGH");
    try testing.expectEqual(SecurityScanner.Severity.HIGH, severity.?);
}

test "DependencyScanner.addVulnerability releases partial copies when an allocation fails" {
    const Scan = struct {
        fn run(a: std.mem.Allocator) !void {
            var scanner = DependencyScanner.init(a);
            defer scanner.deinit();
            try scanner.addVulnerability(.{
                .id = "CVE-2026-0001",
                .package_name = "pkg",
                .affected_versions = "<1.0.0",
                .severity = .HIGH,
                .description = "demo",
                .fix_version = "1.0.0",
            });
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Scan.run, .{});
}

test "DependencyScanner" {
    const testing = std.testing;
    const allocator = testing.allocator;

    var scanner = DependencyScanner.init(allocator);
    defer scanner.deinit();

    const vuln = DependencyScanner.Vulnerability{
        .id = "CVE-2024-0001",
        .package_name = "vulnerable-pkg",
        .affected_versions = "<1.0.0",
        .severity = .HIGH,
        .description = "Test vulnerability",
        .fix_version = "1.0.1",
    };

    try scanner.addVulnerability(vuln);

    const found = scanner.checkDependency("vulnerable-pkg", "0.9.0");
    try testing.expect(found != null);
}

test "SecurityConfigValidator" {
    const testing = std.testing;
    const allocator = testing.allocator;

    var validator = SecurityConfigValidator.init(allocator);
    defer validator.deinit();

    try validator.addCheck(.{
        .name = "HTTPS_Enabled",
        .description = "HTTPS must be enabled",
        .validate_fn = struct {
            fn check() bool {
                return true;
            }
        }.check,
    });

    var result = validator.validateAll();
    defer result.deinit();

    try testing.expect(result.passed);
}

test "SecurityScanner scanModule" {
    const testing = std.testing;
    const allocator = testing.allocator;

    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    const f1 = try tmp_dir.dir.createFile(std.testing.io, "main.zig", .{});
    try f1.writeStreamingAll(std.testing.io, "const password = \"secret123\";\n");
    f1.close(std.testing.io);

    const f2 = try tmp_dir.dir.createFile(std.testing.io, "http.zig", .{});
    try f2.writeStreamingAll(std.testing.io, "const url = \"http://example.com\";\n");
    f2.close(std.testing.io);

    const f3 = try tmp_dir.dir.createFile(std.testing.io, "crypto.zig", .{});
    try f3.writeStreamingAll(std.testing.io, "const hash = MD5.init();\n");
    f3.close(std.testing.io);

    const base_path = try tmp_dir.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(base_path);

    var scanner = SecurityScanner.init(allocator, std.testing.io, .{
        .min_severity = .LOW,
    });
    defer scanner.deinit();

    var result = try scanner.scanModule(base_path);
    defer result.findings.deinit(allocator);

    try testing.expectEqual(@as(usize, 3), result.total_files);
    try testing.expect(result.findings.items.len >= 3);
    try testing.expect(result.getTotalIssues() >= 3);
    try testing.expect(result.hasCriticalOrHigh());
}

test "SecurityScanner generate report" {
    const testing = std.testing;
    const allocator = testing.allocator;

    var scanner = SecurityScanner.init(allocator, std.testing.io, .{});
    defer scanner.deinit();

    const test_code = "const password = \"secret\";\n";
    try scanner.scanSourceCode("test.zig", test_code);

    var dummy_result = SecurityScanner.ScanResult{
        .total_files = 1,
        .findings = std.ArrayList(SecurityScanner.SecurityFinding).empty,
    };
    defer dummy_result.findings.deinit(allocator);

    for (scanner.findings.items) |finding| {
        try dummy_result.findings.append(allocator, finding);
        switch (finding.severity) {
            .CRITICAL => dummy_result.critical_count += 1,
            .HIGH => dummy_result.high_count += 1,
            .MEDIUM => dummy_result.medium_count += 1,
            .LOW => dummy_result.low_count += 1,
            .INFO => dummy_result.info_count += 1,
        }
    }

    const report = try scanner.generateReport(&dummy_result);
    defer allocator.free(report);

    try testing.expect(std.mem.indexOf(u8, report, "Security Scan Report") != null);
    try testing.expect(std.mem.indexOf(u8, report, "Total Issues Found") != null);
}

test "SecurityScanner isSecure" {
    const testing = std.testing;
    const allocator = testing.allocator;

    var scanner = SecurityScanner.init(allocator, std.testing.io, .{});
    defer scanner.deinit();

    var secure_result = SecurityScanner.ScanResult{
        .total_files = 1,
        .findings = std.ArrayList(SecurityScanner.SecurityFinding).empty,
        .low_count = 1,
    };
    defer secure_result.findings.deinit(allocator);

    var insecure_result = SecurityScanner.ScanResult{
        .total_files = 1,
        .findings = std.ArrayList(SecurityScanner.SecurityFinding).empty,
        .high_count = 1,
    };
    defer insecure_result.findings.deinit(allocator);

    try testing.expect(scanner.isSecure(&secure_result));
    try testing.expect(!scanner.isSecure(&insecure_result));
}

test "DependencyScanner duplicate addVulnerability replaces cleanly without leaking" {
    const allocator = std.testing.allocator;
    var scanner = DependencyScanner.init(allocator);
    defer scanner.deinit();

    try scanner.addVulnerability(.{
        .id = "CVE-2026-0001",
        .package_name = "pkg",
        .affected_versions = "<1.0.0",
        .severity = .HIGH,
        .description = "first",
        .fix_version = "1.0.0",
    });
    try scanner.addVulnerability(.{
        .id = "CVE-2026-0002",
        .package_name = "pkg",
        .affected_versions = "<1.0.0",
        .severity = .CRITICAL,
        .description = "updated",
        .fix_version = "1.0.1",
    });

    const found = scanner.checkDependency("pkg", "0.5.0").?;
    try std.testing.expectEqualStrings("CVE-2026-0002", found.id);
    try std.testing.expectEqualStrings("updated", found.description);
}
