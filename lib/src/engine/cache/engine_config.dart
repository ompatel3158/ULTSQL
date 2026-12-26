class EngineConfig {
  bool enableBlockCompression;
  bool enableAutovacuum;
  bool enableAuditLogging;
  bool auditSelectQueries;
  int slowQueryThresholdMs;
  void Function(String sql, Duration elapsed)? onSlowQuery;
  bool enableDataMasking;
  bool enableCostBasedOptimizer;
  bool enableTlsEncryption;

  EngineConfig({
    required this.enableBlockCompression,
    required this.enableAutovacuum,
    required this.enableAuditLogging,
    this.auditSelectQueries = false,
    this.slowQueryThresholdMs = 0,
    this.onSlowQuery,
    required this.enableDataMasking,
    required this.enableCostBasedOptimizer,
    required this.enableTlsEncryption,
  });

  factory EngineConfig.defaultConfig() {
    return EngineConfig(
      enableBlockCompression: true,
      enableAutovacuum: true,
      enableAuditLogging: true,
      auditSelectQueries: false,
      slowQueryThresholdMs: 0,
      enableDataMasking: true,
      enableCostBasedOptimizer: true,
      enableTlsEncryption: false,
    );
  }

  factory EngineConfig.allDisabled() {
    return EngineConfig(
      enableBlockCompression: false,
      enableAutovacuum: false,
      enableAuditLogging: false,
      auditSelectQueries: false,
      slowQueryThresholdMs: 0,
      enableDataMasking: false,
      enableCostBasedOptimizer: false,
      enableTlsEncryption: false,
    );
  }
}
