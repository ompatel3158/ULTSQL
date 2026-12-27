import '../cache/aes_crypt.dart';
import '../cache/crypto_security.dart';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:async';
import 'package:crypto/crypto.dart';
import '../parser/ast.dart';
import '../parser/lexer.dart';
import '../parser/parser.dart';

class ProcedureSchema {
  final String name;
  final String sql;
  late final List<Parameter> params;
  late final List<Stmt> body;

  ProcedureSchema({required this.name, required this.sql}) {
    _parse();
  }

  void _parse() {
    final lexer = Lexer(sql);
    final tokens = lexer.tokenize();
    final parser = Parser(tokens);
    final stmt = parser.parse();
    if (stmt is CreateProcedureStmt) {
      params = stmt.params;
      body = stmt.body;
    } else {
      throw Exception("Invalid procedure SQL stored in catalog");
    }
  }

  Map<String, dynamic> toJson() => {'name': name, 'sql': sql};

  factory ProcedureSchema.fromJson(Map<String, dynamic> json) {
    return ProcedureSchema(name: json['name'], sql: json['sql']);
  }
}

class FunctionSchema {
  final String name;
  final String sql;
  late final List<Parameter> params;
  late final DataType returnType;
  late final List<Stmt> body;

  FunctionSchema({required this.name, required this.sql}) {
    _parse();
  }

  void _parse() {
    final lexer = Lexer(sql);
    final tokens = lexer.tokenize();
    final parser = Parser(tokens);
    final stmt = parser.parse();
    if (stmt is CreateFunctionStmt) {
      params = stmt.params;
      returnType = stmt.returnType;
      body = stmt.body;
    } else {
      throw Exception("Invalid function SQL stored in catalog");
    }
  }

  Map<String, dynamic> toJson() => {'name': name, 'sql': sql};

  factory FunctionSchema.fromJson(Map<String, dynamic> json) {
    return FunctionSchema(name: json['name'], sql: json['sql']);
  }
}

class TriggerSchema {
  final String name;
  final String timing; // BEFORE, AFTER
  final String event; // INSERT, UPDATE, DELETE
  final String tableName;
  final bool forEachRow;
  final String sql;

  late final List<VarDeclare> declarations;
  late final List<Stmt> body;

  TriggerSchema({
    required this.name,
    required this.timing,
    required this.event,
    required this.tableName,
    required this.forEachRow,
    required this.sql,
  }) {
    _parse();
  }

  void _parse() {
    final lexer = Lexer(sql);
    final tokens = lexer.tokenize();
    final parser = Parser(tokens);
    final stmt = parser.parse();
    if (stmt is CreateTriggerStmt) {
      declarations = stmt.declarations;
      body = stmt.body;
    } else {
      throw Exception("Invalid trigger SQL stored in catalog");
    }
  }

  Map<String, dynamic> toJson() => {
    'name': name,
    'timing': timing,
    'event': event,
    'tableName': tableName,
    'forEachRow': forEachRow,
    'sql': sql,
  };

  factory TriggerSchema.fromJson(Map<String, dynamic> json) {
    return TriggerSchema(
      name: json['name'],
      timing: json['timing'],
      event: json['event'],
      tableName: json['tableName'],
      forEachRow: json['forEachRow'] ?? false,
      sql: json['sql'],
    );
  }
}

class PolicySchema {
  final String name;
  final Expression condition;

  PolicySchema({required this.name, required this.condition});

  Map<String, dynamic> toJson() => {
    'name': name,
    'condition': exprToSqlString(condition),
  };

  factory PolicySchema.fromJson(Map<String, dynamic> json) {
    final lexer = Lexer(json['condition']);
    final tokens = lexer.tokenize();
    final parser = Parser(tokens);
    final expr = parser.parseExpression();
    return PolicySchema(name: json['name'], condition: expr);
  }
}

/// Represents the relational or columnar schema of a table in UltSQL.
class TableSchema {
  final String name;
  final List<String> columnNames;
  final List<DataType> columnTypes;
  final bool isColumnar;

  final List<bool> columnPrimaryKey;
  final List<bool> columnUnique;
  final List<bool> columnNotNull;
  final List<String?> columnReferencesTable;
  final List<String?> columnReferencesColumn;
  final List<bool> columnOnDeleteCascade;
  final List<Expression?> columnDefaultValues;
  final List<Expression?> columnCheckExpressions;
  final List<PolicySchema> policies;
  final List<String?> columnMaskedWith;

  final bool isForeign;
  final String? foreignServer;
  final Map<String, String>? foreignOptions;

  final String? partitionByColumn;
  final String? partitionOfParent;
  final String? partitionFromValue;
  final String? partitionToValue;
  final List<String> partitionChildren;

  late final List<String> columnNamesLower;
  late final bool hasForeignKeys;

  late final bool hasUniqueOrPrimaryKey;

  TableSchema({
    required this.name,
    required this.columnNames,
    required this.columnTypes,
    this.isColumnar = false,
    List<bool>? columnPrimaryKey,
    List<bool>? columnUnique,
    List<bool>? columnNotNull,
    List<String?>? columnReferencesTable,
    List<String?>? columnReferencesColumn,
    List<bool>? columnOnDeleteCascade,
    List<Expression?>? columnDefaultValues,
    List<Expression?>? columnCheckExpressions,
    List<PolicySchema>? policies,
    List<String?>? columnMaskedWith,
    this.isForeign = false,
    this.foreignServer,
    this.foreignOptions,
    this.partitionByColumn,
    this.partitionOfParent,
    this.partitionFromValue,
    this.partitionToValue,
    List<String>? partitionChildren,
  }) : columnPrimaryKey =
           columnPrimaryKey ?? List.filled(columnNames.length, false),
       columnUnique = columnUnique ?? List.filled(columnNames.length, false),
       columnNotNull = columnNotNull ?? List.filled(columnNames.length, false),
       columnReferencesTable =
           columnReferencesTable ?? List.filled(columnNames.length, null),
       columnReferencesColumn =
           columnReferencesColumn ?? List.filled(columnNames.length, null),
       columnOnDeleteCascade =
           columnOnDeleteCascade ?? List.filled(columnNames.length, false),
       columnDefaultValues =
           columnDefaultValues ?? List.filled(columnNames.length, null),
       columnCheckExpressions =
           columnCheckExpressions ?? List.filled(columnNames.length, null),
       policies = policies ?? [],
       columnMaskedWith =
           columnMaskedWith ?? List.filled(columnNames.length, null),
       partitionChildren = partitionChildren ?? [] {
    final seen = <String>{};
    for (final col in columnNames) {
      if (!seen.add(col.toLowerCase())) {
        throw FormatException("Duplicate column name '$col' in table '$name'.");
      }
    }
    columnNamesLower = columnNames.map((c) => c.toLowerCase()).toList();
    columnIndexMap = {
      for (int i = 0; i < columnNamesLower.length; i++) columnNamesLower[i]: i,
    };
    hasForeignKeys = this.columnReferencesTable.any((t) => t != null);
    hasUniqueOrPrimaryKey =
        this.columnPrimaryKey.any((b) => b) || this.columnUnique.any((b) => b);
  }

  late final Map<String, int> columnIndexMap;
  int getColumnIndex(String colName) =>
      columnIndexMap[colName.toLowerCase()] ?? -1;

  TableSchema addColumn(ColumnDef col) {
    return TableSchema(
      name: name,
      columnNames: [...columnNames, col.name],
      columnTypes: [...columnTypes, col.type],
      isColumnar: isColumnar,
      columnPrimaryKey: [...columnPrimaryKey, col.isPrimaryKey],
      columnUnique: [...columnUnique, col.isUnique],
      columnNotNull: [...columnNotNull, col.isNotNull],
      columnReferencesTable: [...columnReferencesTable, col.referencesTable],
      columnReferencesColumn: [...columnReferencesColumn, col.referencesColumn],
      columnOnDeleteCascade: [...columnOnDeleteCascade, col.onDeleteCascade],
      columnDefaultValues: [...columnDefaultValues, col.defaultValue],
      columnCheckExpressions: [...columnCheckExpressions, col.checkExpression],
      policies: policies,
      columnMaskedWith: [...columnMaskedWith, col.maskedWith],
    );
  }

  TableSchema dropColumn(String colName) {
    final idx = columnNamesLower.indexOf(colName.toLowerCase());
    if (idx == -1) {
      throw Exception("Column '$colName' not found in table '$name'.");
    }
    final newNames = List<String>.from(columnNames)..removeAt(idx);
    final newTypes = List<DataType>.from(columnTypes)..removeAt(idx);
    final newPrimaryKey = List<bool>.from(columnPrimaryKey)..removeAt(idx);
    final newUnique = List<bool>.from(columnUnique)..removeAt(idx);
    final newNotNull = List<bool>.from(columnNotNull)..removeAt(idx);
    final newReferencesTable = List<String?>.from(columnReferencesTable)
      ..removeAt(idx);
    final newReferencesColumn = List<String?>.from(columnReferencesColumn)
      ..removeAt(idx);
    final newOnDeleteCascade = List<bool>.from(columnOnDeleteCascade)
      ..removeAt(idx);
    final newDefaultValues = List<Expression?>.from(columnDefaultValues)
      ..removeAt(idx);
    final newCheckExpressions = List<Expression?>.from(columnCheckExpressions)
      ..removeAt(idx);
    final newMaskedWith = List<String?>.from(columnMaskedWith)..removeAt(idx);

    return TableSchema(
      name: name,
      columnNames: newNames,
      columnTypes: newTypes,
      isColumnar: isColumnar,
      columnPrimaryKey: newPrimaryKey,
      columnUnique: newUnique,
      columnNotNull: newNotNull,
      columnReferencesTable: newReferencesTable,
      columnReferencesColumn: newReferencesColumn,
      columnOnDeleteCascade: newOnDeleteCascade,
      columnDefaultValues: newDefaultValues,
      columnCheckExpressions: newCheckExpressions,
      policies: policies,
      columnMaskedWith: newMaskedWith,
    );
  }

  TableSchema renameColumn(String oldName, String newName) {
    final idx = columnNamesLower.indexOf(oldName.toLowerCase());
    if (idx == -1) {
      throw Exception("Column '$oldName' not found in table '$name'.");
    }
    final newNames = List<String>.from(columnNames);
    newNames[idx] = newName;
    return TableSchema(
      name: name,
      columnNames: newNames,
      columnTypes: columnTypes,
      isColumnar: isColumnar,
      columnPrimaryKey: columnPrimaryKey,
      columnUnique: columnUnique,
      columnNotNull: columnNotNull,
      columnReferencesTable: columnReferencesTable,
      columnReferencesColumn: columnReferencesColumn,
      columnOnDeleteCascade: columnOnDeleteCascade,
      columnDefaultValues: columnDefaultValues,
      columnCheckExpressions: columnCheckExpressions,
      policies: policies,
      columnMaskedWith: columnMaskedWith,
      isForeign: isForeign,
      foreignServer: foreignServer,
      foreignOptions: foreignOptions,
      partitionByColumn: partitionByColumn,
      partitionOfParent: partitionOfParent,
      partitionFromValue: partitionFromValue,
      partitionToValue: partitionToValue,
      partitionChildren: partitionChildren,
    );
  }

  TableSchema alterColumnType(String colName, DataType newType) {
    final idx = columnNamesLower.indexOf(colName.toLowerCase());
    if (idx == -1) {
      throw Exception("Column '$colName' not found in table '$name'.");
    }
    final newTypes = List<DataType>.from(columnTypes);
    newTypes[idx] = newType;
    return TableSchema(
      name: name,
      columnNames: columnNames,
      columnTypes: newTypes,
      isColumnar: isColumnar,
      columnPrimaryKey: columnPrimaryKey,
      columnUnique: columnUnique,
      columnNotNull: columnNotNull,
      columnReferencesTable: columnReferencesTable,
      columnReferencesColumn: columnReferencesColumn,
      columnOnDeleteCascade: columnOnDeleteCascade,
      columnDefaultValues: columnDefaultValues,
      columnCheckExpressions: columnCheckExpressions,
      policies: policies,
      columnMaskedWith: columnMaskedWith,
      isForeign: isForeign,
      foreignServer: foreignServer,
      foreignOptions: foreignOptions,
      partitionByColumn: partitionByColumn,
      partitionOfParent: partitionOfParent,
      partitionFromValue: partitionFromValue,
      partitionToValue: partitionToValue,
      partitionChildren: partitionChildren,
    );
  }

  Map<String, dynamic> toJson() => {
    'name': name,
    'columnNames': columnNames,
    'columnTypes': columnTypes.map((t) => t.index).toList(),
    'isColumnar': isColumnar,
    'isForeign': isForeign,
    'foreignServer': foreignServer,
    'foreignOptions': foreignOptions,
    'columnPrimaryKey': columnPrimaryKey,
    'columnUnique': columnUnique,
    'columnNotNull': columnNotNull,
    'columnReferencesTable': columnReferencesTable,
    'columnReferencesColumn': columnReferencesColumn,
    'columnOnDeleteCascade': columnOnDeleteCascade,
    'columnDefaultValues': columnDefaultValues
        .map((e) => e != null ? exprToSqlString(e) : null)
        .toList(),
    'columnCheckExpressions': columnCheckExpressions
        .map((e) => e != null ? exprToSqlString(e) : null)
        .toList(),
    'policies': policies.map((p) => p.toJson()).toList(),
    'columnMaskedWith': columnMaskedWith,
    'partitionByColumn': partitionByColumn,
    'partitionOfParent': partitionOfParent,
    'partitionFromValue': partitionFromValue,
    'partitionToValue': partitionToValue,
    'partitionChildren': partitionChildren,
  };

  factory TableSchema.fromJson(Map<String, dynamic> json) {
    final names = List<String>.from(json['columnNames']);

    final defaultExprs = json.containsKey('columnDefaultValues')
        ? (json['columnDefaultValues'] as List).map((val) {
            if (val == null) return null;
            final lexer = Lexer(val as String);
            final tokens = lexer.tokenize();
            final parser = Parser(tokens);
            return parser.parseExpression();
          }).toList()
        : List<Expression?>.filled(names.length, null);

    final checkExprs = json.containsKey('columnCheckExpressions')
        ? (json['columnCheckExpressions'] as List).map((val) {
            if (val == null) return null;
            final lexer = Lexer(val as String);
            final tokens = lexer.tokenize();
            final parser = Parser(tokens);
            return parser.parseExpression();
          }).toList()
        : List<Expression?>.filled(names.length, null);

    return TableSchema(
      name: json['name'],
      columnNames: names,
      columnTypes: (json['columnTypes'] as List)
          .map((idx) => DataType.values[idx])
          .toList(),
      isColumnar: json['isColumnar'] ?? false,
      columnPrimaryKey: json.containsKey('columnPrimaryKey')
          ? List<bool>.from(json['columnPrimaryKey'])
          : null,
      columnUnique: json.containsKey('columnUnique')
          ? List<bool>.from(json['columnUnique'])
          : null,
      columnNotNull: json.containsKey('columnNotNull')
          ? List<bool>.from(json['columnNotNull'])
          : null,
      columnReferencesTable: json.containsKey('columnReferencesTable')
          ? List<String?>.from(json['columnReferencesTable'])
          : null,
      columnReferencesColumn: json.containsKey('columnReferencesColumn')
          ? List<String?>.from(json['columnReferencesColumn'])
          : null,
      columnOnDeleteCascade: json.containsKey('columnOnDeleteCascade')
          ? List<bool>.from(json['columnOnDeleteCascade'])
          : null,
      columnDefaultValues: defaultExprs,
      columnCheckExpressions: checkExprs,
      policies: json.containsKey('policies')
          ? (json['policies'] as List)
                .map((p) => PolicySchema.fromJson(p))
                .toList()
          : null,
      columnMaskedWith: json.containsKey('columnMaskedWith')
          ? List<String?>.from(json['columnMaskedWith'])
          : null,
      isForeign: json['isForeign'] ?? false,
      foreignServer: json['foreignServer'],
      foreignOptions: json['foreignOptions'] != null
          ? Map<String, String>.from(json['foreignOptions'])
          : null,
      partitionByColumn: json['partitionByColumn'],
      partitionOfParent: json['partitionOfParent'],
      partitionFromValue: json['partitionFromValue'],
      partitionToValue: json['partitionToValue'],
      partitionChildren: json['partitionChildren'] != null
          ? List<String>.from(json['partitionChildren'])
          : null,
    );
  }
}

class RelationshipSchema {
  final String name;
  final String fromTable;
  final String toTable;
  final String fromKey;
  final String toKey;

  RelationshipSchema({
    required this.name,
    required this.fromTable,
    required this.toTable,
    required this.fromKey,
    required this.toKey,
  });

  Map<String, dynamic> toJson() => {
    'name': name,
    'fromTable': fromTable,
    'toTable': toTable,
    'fromKey': fromKey,
    'toKey': toKey,
  };

  factory RelationshipSchema.fromJson(Map<String, dynamic> json) =>
      RelationshipSchema(
        name: json['name'],
        fromTable: json['fromTable'],
        toTable: json['toTable'],
        fromKey: json['fromKey'],
        toKey: json['toKey'],
      );
}

class IndexSchema {
  final String name;
  final String tableName;
  final String columnName;
  final String? usingMethod;

  IndexSchema({
    required this.name,
    required this.tableName,
    required this.columnName,
    this.usingMethod,
  });

  Map<String, dynamic> toJson() => {
    'name': name,
    'tableName': tableName,
    'columnName': columnName,
    'usingMethod': usingMethod,
  };

  factory IndexSchema.fromJson(Map<String, dynamic> json) => IndexSchema(
    name: json['name'],
    tableName: json['tableName'],
    columnName: json['columnName'],
    usingMethod: json['usingMethod'],
  );
}

/// System catalog maintaining metadata, schemas, indexes, and procedures for an UltSQL database.
class Catalog {
  final String basePath;
  bool enableCBO = true;
  final Map<String, TableSchema> _tables = {};
  final Map<String, RelationshipSchema> _relationships = {};
  final Map<String, IndexSchema> _indexes = {};
  final Map<String, TableStats> _stats = {};
  final Map<String, List<IndexSchema>> _tableIndexesCache = {};
  final Map<String, Map<String, List<String>>> _permissions = {};
  final Map<String, Map<String, dynamic>> _users = {};
  final Map<String, ProcedureSchema> _procedures = {};
  final Map<String, FunctionSchema> _functions = {};
  final Map<String, TriggerSchema> _triggers = {};
  final Map<String, String> _views = {};
  final Map<String, String> _materializedViews = {};
  bool readOnly = false;

  Catalog(this.basePath);

  String? getViewSql(String name) => _views[name.toLowerCase()];
  bool hasView(String name) => _views.containsKey(name.toLowerCase());
  void addView(String name, String selectSql, {bool saveToFile = true}) {
    _views[name.toLowerCase()] = selectSql;
    if (saveToFile) save();
  }
  void removeView(String name, {bool saveToFile = true}) {
    _views.remove(name.toLowerCase());
    if (saveToFile) save();
  }
  Map<String, String> get views => Map.unmodifiable(_views);

  String? getMaterializedViewSql(String name) =>
      _materializedViews[name.toLowerCase()];
  bool hasMaterializedView(String name) =>
      _materializedViews.containsKey(name.toLowerCase());
  void addMaterializedView(
    String name,
    String selectSql, {
    bool saveToFile = true,
  }) {
    _materializedViews[name.toLowerCase()] = selectSql;
    if (saveToFile) save();
  }
  void removeMaterializedView(String name, {bool saveToFile = true}) {
    _materializedViews.remove(name.toLowerCase());
    if (saveToFile) save();
  }
  Map<String, String> get materializedViews =>
      Map.unmodifiable(_materializedViews);

  ProcedureSchema? getProcedure(String name) => _procedures[name.toLowerCase()];
  bool hasProcedure(String name) => _procedures.containsKey(name.toLowerCase());

  void addProcedure(ProcedureSchema proc, {bool saveToFile = true}) {
    _procedures[proc.name.toLowerCase()] = proc;
    if (saveToFile) save();
  }

  FunctionSchema? getFunction(String name) => _functions[name.toLowerCase()];
  bool hasFunction(String name) => _functions.containsKey(name.toLowerCase());

  void addFunction(FunctionSchema func, {bool saveToFile = true}) {
    _functions[func.name.toLowerCase()] = func;
    if (saveToFile) save();
  }

  TriggerSchema? getTrigger(String name) => _triggers[name.toLowerCase()];
  bool hasTrigger(String name) => _triggers.containsKey(name.toLowerCase());

  void addTrigger(TriggerSchema trig, {bool saveToFile = true}) {
    _triggers[trig.name.toLowerCase()] = trig;
    if (saveToFile) save();
  }

  List<TriggerSchema> getTriggersForTable(
    String tableName,
    String timing,
    String event,
  ) {
    if (_triggers.isEmpty) return const <TriggerSchema>[];
    final tName = tableName.toLowerCase();
    final tim = timing.toUpperCase();
    final ev = event.toUpperCase();
    return _triggers.values
        .where(
          (trig) =>
              trig.tableName.toLowerCase() == tName &&
              trig.timing.toUpperCase() == tim &&
              trig.event.toUpperCase() == ev,
        )
        .toList();
  }

  void grantPrivilege(String user, String tableName, String privilege) {
    final u = user.toLowerCase();
    final t = tableName.toLowerCase();
    final p = privilege.toLowerCase();
    final userMap = _permissions.putIfAbsent(u, () => {});
    final tablePrivs = userMap.putIfAbsent(t, () => []);
    if (!tablePrivs.contains(p)) {
      tablePrivs.add(p);
    }
    save();
  }

  void revokePrivilege(String user, String tableName, String privilege) {
    final u = user.toLowerCase();
    final t = tableName.toLowerCase();
    final p = privilege.toLowerCase();
    final userMap = _permissions[u];
    if (userMap != null) {
      final tablePrivs = userMap[t];
      if (tablePrivs != null) {
        tablePrivs.remove(p);
        if (tablePrivs.isEmpty) {
          userMap.remove(t);
        }
        if (userMap.isEmpty) {
          _permissions.remove(u);
        }
        save();
      }
    }
  }

  bool hasUser(String username) => _users.containsKey(username.toLowerCase());
  bool hasAnyUsers() => _users.isNotEmpty;
  List<String> listUsers() => _users.keys.toList();

  bool isUserAdmin(String username) {
    final u = username.toLowerCase();
    if (u == 'admin' || u == 'sa') return true;
    final rec = _users[u];
    return rec != null && rec['role'] == 'admin';
  }

  void createUser(
    String username,
    String password, {
    bool isAdmin = false,
    bool saveToFile = true,
  }) {
    final u = username.toLowerCase().trim();
    if (u.isEmpty) throw ArgumentError('Username cannot be empty.');
    if (password.isEmpty) throw ArgumentError('Password cannot be empty.');
    if (_users.containsKey(u)) {
      throw Exception("User '$username' already exists.");
    }
    final salt = CryptoSecurity.generateSalt(16);
    final iterations = CryptoSecurity.defaultIterations;
    final derived = CryptoSecurity.pbkdf2DeriveKeys(
      password,
      salt,
      iterations: iterations,
    );
    try {
      _users[u] = {
        'salt': base64Encode(salt),
        'iterations': iterations,
        'hash': base64Encode(derived.authKey),
        'role': isAdmin || u == 'admin' || u == 'sa' ? 'admin' : 'user',
      };
    } finally {
      derived.wipe();
    }
    if (saveToFile) save();
  }

  void alterUserPassword(
    String username,
    String newPassword, {
    bool? isAdmin,
    bool saveToFile = true,
  }) {
    final u = username.toLowerCase().trim();
    final existing = _users[u];
    if (existing == null) {
      throw Exception("User '$username' does not exist.");
    }
    if (newPassword.isEmpty) throw ArgumentError('Password cannot be empty.');
    final salt = CryptoSecurity.generateSalt(16);
    final iterations = CryptoSecurity.defaultIterations;
    final derived = CryptoSecurity.pbkdf2DeriveKeys(
      newPassword,
      salt,
      iterations: iterations,
    );
    try {
      _users[u] = {
        'salt': base64Encode(salt),
        'iterations': iterations,
        'hash': base64Encode(derived.authKey),
        'role': isAdmin == null
            ? existing['role']
            : (isAdmin ? 'admin' : 'user'),
      };
    } finally {
      derived.wipe();
    }
    if (saveToFile) save();
  }

  bool dropUser(String username, {bool saveToFile = true}) {
    final removed = _users.remove(username.toLowerCase().trim()) != null;
    if (removed) {
      _permissions.remove(username.toLowerCase().trim());
      if (saveToFile) save();
    }
    return removed;
  }

  bool verifyUserPassword(String username, String password) {
    final u = username.toLowerCase().trim();
    final rec = _users[u];
    if (rec == null) return false;
    final salt = base64Decode(rec['salt'] as String);
    final iterations = (rec['iterations'] as num).toInt();
    final expectedHash = base64Decode(rec['hash'] as String);
    final derived = CryptoSecurity.pbkdf2DeriveKeys(
      password,
      salt,
      iterations: iterations,
    );
    try {
      return CryptoSecurity.constantTimeEquals(derived.authKey, expectedHash);
    } finally {
      derived.wipe();
    }
  }

  bool hasPrivilege(String user, String tableName, String privilege) {
    final u = user.toLowerCase();
    if (isUserAdmin(u)) return true;
    final t = tableName.toLowerCase();
    final p = privilege.toLowerCase();
    final userMap = _permissions[u];
    if (userMap == null) return false;
    final tablePrivs = userMap[t];
    if (tablePrivs == null) return false;
    return tablePrivs.contains(p) || tablePrivs.contains('all');
  }

  Map<String, dynamic> getBackupState() {
    return {
      'tables': Map<String, TableSchema>.from(_tables),
      'relationships': Map<String, RelationshipSchema>.from(_relationships),
      'indexes': Map<String, IndexSchema>.from(_indexes),
      'stats': _stats.map(
        (k, v) => MapEntry(k, TableStats.fromJson(v.toJson())),
      ),
      'procedures': Map<String, ProcedureSchema>.from(_procedures),
      'functions': Map<String, FunctionSchema>.from(_functions),
      'triggers': Map<String, TriggerSchema>.from(_triggers),
      'views': Map<String, String>.from(_views),
      'materializedViews': Map<String, String>.from(_materializedViews),
      'users': _users.map((k, v) => MapEntry(k, Map<String, dynamic>.from(v))),
    };
  }

  void restoreBackupState(Map<String, dynamic> state) {
    _tableIndexesCache.clear();
    _tables.clear();
    if (state['tables'] != null) {
      final rawTables = state['tables'] as Map;
      rawTables.forEach((k, v) {
        if (v is TableSchema) {
          _tables[k.toString()] = v;
        } else if (v is Map) {
          _tables[k.toString()] = TableSchema.fromJson(
            Map<String, dynamic>.from(v),
          );
        }
      });
    }

    _relationships.clear();
    if (state['relationships'] != null) {
      final rawRels = state['relationships'] as Map;
      rawRels.forEach((k, v) {
        if (v is RelationshipSchema) {
          _relationships[k.toString()] = v;
        } else if (v is Map) {
          _relationships[k.toString()] = RelationshipSchema.fromJson(
            Map<String, dynamic>.from(v),
          );
        }
      });
    }

    _indexes.clear();
    if (state['indexes'] != null) {
      final rawIdx = state['indexes'] as Map;
      rawIdx.forEach((k, v) {
        if (v is IndexSchema) {
          _indexes[k.toString()] = v;
        } else if (v is Map) {
          _indexes[k.toString()] = IndexSchema.fromJson(
            Map<String, dynamic>.from(v),
          );
        }
      });
    }

    _stats.clear();
    if (state['stats'] != null) {
      final rawStats = state['stats'] as Map;
      rawStats.forEach((k, v) {
        if (v is TableStats) {
          _stats[k.toString()] = v;
        } else if (v is Map) {
          _stats[k.toString()] = TableStats.fromJson(
            Map<String, dynamic>.from(v),
          );
        }
      });
    }

    _procedures.clear();
    if (state['procedures'] != null) {
      final rawProcs = state['procedures'] as Map;
      rawProcs.forEach((k, v) {
        if (v is ProcedureSchema) {
          _procedures[k.toString()] = v;
        } else if (v is Map) {
          _procedures[k.toString()] = ProcedureSchema.fromJson(
            Map<String, dynamic>.from(v),
          );
        }
      });
    }

    _functions.clear();
    if (state['functions'] != null) {
      final rawFuncs = state['functions'] as Map;
      rawFuncs.forEach((k, v) {
        if (v is FunctionSchema) {
          _functions[k.toString()] = v;
        } else if (v is Map) {
          _functions[k.toString()] = FunctionSchema.fromJson(
            Map<String, dynamic>.from(v),
          );
        }
      });
    }

    _triggers.clear();
    if (state['triggers'] != null) {
      final rawTrigs = state['triggers'] as Map;
      rawTrigs.forEach((k, v) {
        if (v is TriggerSchema) {
          _triggers[k.toString()] = v;
        } else if (v is Map) {
          _triggers[k.toString()] = TriggerSchema.fromJson(
            Map<String, dynamic>.from(v),
          );
        }
      });
    }
    _users.clear();
    if (state['users'] != null) {
      final rawUsers = state['users'] as Map;
      rawUsers.forEach((k, v) {
        if (v is Map) {
          _users[k.toString().toLowerCase()] = Map<String, dynamic>.from(v);
        }
      });
    }
  }

  TableStats? getTableStats(String name) => _stats[name.toLowerCase()];

  TableStats getOrCreateStats(String name) {
    return _stats.putIfAbsent(name.toLowerCase(), () => TableStats());
  }

  Map<String, TableSchema> get tables => _tables;
  Map<String, IndexSchema> get indexes => _indexes;
  Map<String, TableSchema> getTablesInternal() => _tables;
  void restoreTablesInternal(Map<String, TableSchema> backup) {
    _tables.clear();
    _tables.addAll(backup);
  }

  String get _catalogPath => '$basePath/catalog.db';
  Uint8List? encryptionKey;
  Uint8List? authKey;
  DateTime? _lastDiskModified;
  final Stopwatch _diskCheckWatch = Stopwatch();
  static const int _diskCheckIntervalMs = 250;

  static const List<int> _catalogMagic = [0x55, 0x4C, 0x54, 0x43, 0x41, 0x54, 0x32, 0x00]; // 'ULTCAT2\0'

  Uint8List _encryptCatalogBytes(Uint8List plaintext) {
    final encKey = CryptoSecurity.deriveSubkey(encryptionKey!, 'catalog_enc');
    final aes = AesCtr(encKey);
    final macKey = CryptoSecurity.deriveSubkey(authKey ?? encryptionKey!, 'catalog_auth');
    try {
      final iv = CryptoSecurity.generateIv(16);
      final ct = Uint8List.fromList(plaintext);
      aes.cryptWithIv(iv, ct);
      final macPayload = Uint8List(_catalogMagic.length + 16 + ct.length);
      macPayload.setRange(0, _catalogMagic.length, _catalogMagic);
      macPayload.setRange(_catalogMagic.length, _catalogMagic.length + 16, iv);
      macPayload.setRange(_catalogMagic.length + 16, macPayload.length, ct);
      final tag = Hmac(sha256, macKey).convert(macPayload).bytes;
      final out = Uint8List(_catalogMagic.length + 16 + 32 + ct.length);
      out.setRange(0, _catalogMagic.length, _catalogMagic);
      out.setRange(_catalogMagic.length, _catalogMagic.length + 16, iv);
      out.setRange(_catalogMagic.length + 16, _catalogMagic.length + 48, tag);
      out.setRange(_catalogMagic.length + 48, out.length, ct);
      return out;
    } finally {
      aes.wipe();
      CryptoSecurity.wipe(encKey);
      CryptoSecurity.wipe(macKey);
    }
  }

  Uint8List _decryptCatalogBytes(Uint8List rawBytes) {
    final headerLen = _catalogMagic.length + 16 + 32;
    if (rawBytes.length >= headerLen) {
      bool isV2 = true;
      for (int i = 0; i < _catalogMagic.length; i++) {
        if (rawBytes[i] != _catalogMagic[i]) {
          isV2 = false;
          break;
        }
      }
      if (isV2) {
        final iv = Uint8List.sublistView(rawBytes, _catalogMagic.length, _catalogMagic.length + 16);
        final expectedTag = Uint8List.sublistView(rawBytes, _catalogMagic.length + 16, headerLen);
        final ct = Uint8List.fromList(rawBytes.sublist(headerLen));
        final macKey = CryptoSecurity.deriveSubkey(authKey ?? encryptionKey!, 'catalog_auth');
        final encKey = CryptoSecurity.deriveSubkey(encryptionKey!, 'catalog_enc');
        final aes = AesCtr(encKey);
        try {
          final macPayload = Uint8List(_catalogMagic.length + 16 + ct.length);
          macPayload.setRange(0, _catalogMagic.length, _catalogMagic);
          macPayload.setRange(_catalogMagic.length, _catalogMagic.length + 16, iv);
          macPayload.setRange(_catalogMagic.length + 16, macPayload.length, ct);
          final computedTag = Hmac(sha256, macKey).convert(macPayload).bytes;
          if (!CryptoSecurity.constantTimeEquals(computedTag, expectedTag)) {
            throw DatabaseIntegrityException(
              'Catalog HMAC verification failed: catalog.db may have been tampered with.',
              filePath: _catalogPath,
            );
          }
          aes.cryptWithIv(iv, ct);
          return ct;
        } finally {
          aes.wipe();
          CryptoSecurity.wipe(encKey);
          CryptoSecurity.wipe(macKey);
        }
      }
    }
    throw DatabaseIntegrityException(
      'Catalog authentication envelope missing or invalid.',
      filePath: _catalogPath,
    );
  }

  void _reloadIfDiskModifiedSync({bool merge = false, bool force = false}) {
    if (basePath == ':memory:' || basePath.startsWith(':memory:') || identical(0, 0.0)) return;
    if (!force &&
        _diskCheckWatch.isRunning &&
        _diskCheckWatch.elapsedMilliseconds < _diskCheckIntervalMs) {
      return;
    }
    _diskCheckWatch
      ..reset()
      ..start();
    try {
      final file = File(_catalogPath);
      if (!file.existsSync()) return;
      final mod = file.lastModifiedSync();
      if (_lastDiskModified == null || mod.isAfter(_lastDiskModified!)) {
        _lastDiskModified = mod;
        final rawBytes = file.readAsBytesSync();
        if (rawBytes.isEmpty) return;
        Uint8List contentBytes = rawBytes;
        if (encryptionKey != null) {
          contentBytes = _decryptCatalogBytes(rawBytes);
        }
        final content = utf8.decode(contentBytes);
        final Map<String, dynamic> jsonMap = json.decode(content);
        if (!merge) {
          _tables.clear();
          _relationships.clear();
          _indexes.clear();
          _tableIndexesCache.clear();
        }
        if (jsonMap.containsKey('tables')) {
          final tablesMap = jsonMap['tables'] as Map<String, dynamic>;
          tablesMap.forEach((key, val) {
            if (!merge || !_tables.containsKey(key.toLowerCase())) {
              _tables[key.toLowerCase()] = TableSchema.fromJson(val);
            }
          });
        }
        if (jsonMap.containsKey('relationships')) {
          final relsMap = jsonMap['relationships'] as Map<String, dynamic>;
          relsMap.forEach((key, val) {
            if (!merge || !_relationships.containsKey(key.toLowerCase())) {
              _relationships[key.toLowerCase()] = RelationshipSchema.fromJson(val);
            }
          });
        }
        if (jsonMap.containsKey('indexes')) {
          final idxMap = jsonMap['indexes'] as Map<String, dynamic>;
          idxMap.forEach((key, val) {
            if (!merge || !_indexes.containsKey(key.toLowerCase())) {
              _indexes[key.toLowerCase()] = IndexSchema.fromJson(val);
            }
          });
        }
        if (jsonMap.containsKey('users')) {
          final usersMap = jsonMap['users'] as Map<String, dynamic>;
          usersMap.forEach((key, val) {
            if ((!merge || !_users.containsKey(key.toLowerCase())) &&
                val is Map) {
              _users[key.toLowerCase()] = Map<String, dynamic>.from(val);
            }
          });
        }
      }
    } catch (e) {
      if (e is DatabaseIntegrityException) rethrow;
      throw DatabaseIntegrityException('Corrupted catalog metadata: $e');
    }
  }

  TableSchema? getTableSchema(String name) {
    final key = name.toLowerCase();
    final cached = _tables[key];
    if (cached == null) {
      _reloadIfDiskModifiedSync(force: true);
      return _tables[key];
    }
    _reloadIfDiskModifiedSync();
    return _tables[key];
  }

  bool hasTable(String name) {
    final key = name.toLowerCase();
    if (!_tables.containsKey(key)) {
      _reloadIfDiskModifiedSync(force: true);
      return _tables.containsKey(key);
    }
    _reloadIfDiskModifiedSync();
    return _tables.containsKey(key);
  }

  void addTable(TableSchema schema, {bool saveToFile = true}) {
    _tables[schema.name.toLowerCase()] = schema;
    if (saveToFile) save();
  }

  void removeTable(String name, {bool saveToFile = true}) {
    _tables.remove(name.toLowerCase());
    if (saveToFile) save();
  }

  RelationshipSchema? getRelationship(String name) =>
      _relationships[name.toLowerCase()];
  bool hasRelationship(String name) =>
      _relationships.containsKey(name.toLowerCase());

  void addRelationship(RelationshipSchema rel, {bool saveToFile = true}) {
    _relationships[rel.name.toLowerCase()] = rel;
    if (saveToFile) save();
  }

  IndexSchema? getIndex(String name) => _indexes[name.toLowerCase()];
  bool hasIndex(String name) => _indexes.containsKey(name.toLowerCase());

  void addIndex(IndexSchema idx, {bool saveToFile = true}) {
    _indexes[idx.name.toLowerCase()] = idx;
    _tableIndexesCache.clear();
    if (saveToFile) save();
  }

  void removeIndex(String name, {bool saveToFile = true}) {
    _indexes.remove(name.toLowerCase());
    _tableIndexesCache.clear();
    if (saveToFile) save();
  }

  void removeIndexes(List<IndexSchema> indexes, {bool saveToFile = true}) {
    for (int i = 0; i < indexes.length; i++) {
      _indexes.remove(indexes[i].name.toLowerCase());
    }
    _tableIndexesCache.clear();
    if (saveToFile) save();
  }

  List<IndexSchema> getIndexesForTable(String tableName) {
    final tName = tableName.toLowerCase();
    return _tableIndexesCache.putIfAbsent(tName, () {
      return _indexes.values
          .where((idx) => idx.tableName.toLowerCase() == tName)
          .toList();
    });
  }

  List<IndexSchema> getAllIndexes() => _indexes.values.toList();

  IndexSchema? getIndexForColumn(String tableName, String columnName) {
    final tName = tableName.toLowerCase();
    final cName = columnName.toLowerCase();
    for (final idx in _indexes.values) {
      if (idx.tableName.toLowerCase() == tName &&
          idx.columnName.toLowerCase() == cName) {
        return idx;
      }
    }
    return null;
  }

  static final Map<String, Catalog> _dirtyCatalogsByPath = {};
  bool _hasUnsavedChanges = false;
  bool loadedFromDisk = false;
  Timer? _saveTimer;

  void _applyLoadedCatalogMap(Map<String, dynamic> jsonMap) {
    _tableIndexesCache.clear();
    _tables.clear();
    _relationships.clear();
    _indexes.clear();

    if (jsonMap.containsKey('tables')) {
      final tablesMap = jsonMap['tables'] as Map<String, dynamic>;
      tablesMap.forEach((key, val) {
        _tables[key.toLowerCase()] = TableSchema.fromJson(val);
      });
    } else {
      jsonMap.forEach((key, val) {
        _tables[key.toLowerCase()] = TableSchema.fromJson(val);
      });
    }

    if (jsonMap.containsKey('relationships')) {
      final relsMap = jsonMap['relationships'] as Map<String, dynamic>;
      relsMap.forEach((key, val) {
        _relationships[key.toLowerCase()] = RelationshipSchema.fromJson(val);
      });
    }

    if (jsonMap.containsKey('indexes')) {
      final indexesMap = jsonMap['indexes'] as Map<String, dynamic>;
      indexesMap.forEach((key, val) {
        _indexes[key.toLowerCase()] = IndexSchema.fromJson(val);
      });
    }
    if (jsonMap.containsKey('stats')) {
      final statsMap = jsonMap['stats'] as Map<String, dynamic>;
      statsMap.forEach((key, val) {
        _stats[key.toLowerCase()] = TableStats.fromJson(val);
      });
    }
    _permissions.clear();
    if (jsonMap.containsKey('permissions')) {
      final permMap = jsonMap['permissions'] as Map<String, dynamic>;
      permMap.forEach((user, tables) {
        final userMap = <String, List<String>>{};
        (tables as Map<String, dynamic>).forEach((table, privs) {
          userMap[table] = List<String>.from(privs);
        });
        _permissions[user.toLowerCase()] = userMap;
      });
    }
    _users.clear();
    if (jsonMap.containsKey('users')) {
      final usersMap = jsonMap['users'] as Map<String, dynamic>;
      usersMap.forEach((user, rec) {
        if (rec is Map) {
          _users[user.toLowerCase()] = Map<String, dynamic>.from(rec);
        }
      });
    }
    _procedures.clear();
    if (jsonMap.containsKey('procedures')) {
      final procsMap = jsonMap['procedures'] as Map<String, dynamic>;
      procsMap.forEach((key, val) {
        _procedures[key.toLowerCase()] = ProcedureSchema.fromJson(val);
      });
    }
    _functions.clear();
    if (jsonMap.containsKey('functions')) {
      final funcsMap = jsonMap['functions'] as Map<String, dynamic>;
      funcsMap.forEach((key, val) {
        _functions[key.toLowerCase()] = FunctionSchema.fromJson(val);
      });
    }
    _triggers.clear();
    if (jsonMap.containsKey('triggers')) {
      final trigsMap = jsonMap['triggers'] as Map<String, dynamic>;
      trigsMap.forEach((key, val) {
        _triggers[key.toLowerCase()] = TriggerSchema.fromJson(val);
      });
    }
    _views.clear();
    if (jsonMap.containsKey('views')) {
      final viewsMap = jsonMap['views'] as Map<String, dynamic>;
      viewsMap.forEach((key, val) {
        _views[key.toLowerCase()] = val.toString();
      });
    }
    _materializedViews.clear();
    if (jsonMap.containsKey('materializedViews')) {
      final mvsMap = jsonMap['materializedViews'] as Map<String, dynamic>;
      mvsMap.forEach((key, val) {
        _materializedViews[key.toLowerCase()] = val.toString();
      });
    }
  }

  void loadSync() {
    if (basePath == ':memory:' ||
        basePath.startsWith(':memory:') ||
        identical(0, 0.0)) return;
    try {
      final dirtyPrev = _dirtyCatalogsByPath[_catalogPath];
      if (dirtyPrev != null && dirtyPrev._hasUnsavedChanges) {
        dirtyPrev.save();
      }
      final file = File(_catalogPath);
      if (!file.existsSync()) return;
      loadedFromDisk = true;
      _lastDiskModified = file.lastModifiedSync();
      _diskCheckWatch
        ..reset()
        ..start();
      final rawBytes = file.readAsBytesSync();
      if (rawBytes.isEmpty) return;
      Uint8List contentBytes = rawBytes;
      if (encryptionKey != null) {
        contentBytes = _decryptCatalogBytes(rawBytes);
      }
      final content = utf8.decode(contentBytes);
      final Map<String, dynamic> jsonMap = json.decode(content);
      _applyLoadedCatalogMap(jsonMap);
    } catch (e) {
      if (e is DatabaseIntegrityException) rethrow;
      throw DatabaseIntegrityException('Corrupted catalog metadata: $e');
    }
  }

  Future<void> load() async {
    if (basePath == ':memory:' ||
        basePath.startsWith(':memory:') ||
        identical(0, 0.0)) return;
    try {
      final dirtyPrev = _dirtyCatalogsByPath[_catalogPath];
      if (dirtyPrev != null && dirtyPrev._hasUnsavedChanges) {
        dirtyPrev.save();
      }
      final file = File(_catalogPath);
      if (!await file.exists()) return;
      loadedFromDisk = true;
      _lastDiskModified = await file.lastModified();
      _diskCheckWatch
        ..reset()
        ..start();
      final rawBytes = await file.readAsBytes();
      if (rawBytes.isEmpty) return;
      Uint8List contentBytes = rawBytes;
      if (encryptionKey != null) {
        contentBytes = _decryptCatalogBytes(rawBytes);
      }
      final content = utf8.decode(contentBytes);
      final Map<String, dynamic> jsonMap = json.decode(content);
      _applyLoadedCatalogMap(jsonMap);
    } catch (e) {
      if (e is DatabaseIntegrityException) rethrow;
      throw DatabaseIntegrityException('Corrupted catalog metadata: $e');
    }
  }

  Map<String, dynamic> _buildCatalogMap() {
    final Map<String, dynamic> tablesMap = {};
    _tables.forEach((key, val) {
      tablesMap[key] = val.toJson();
    });
    final Map<String, dynamic> relsMap = {};
    _relationships.forEach((key, val) {
      relsMap[key] = val.toJson();
    });
    final Map<String, dynamic> indexesMap = {};
    _indexes.forEach((key, val) {
      indexesMap[key] = val.toJson();
    });
    final Map<String, dynamic> statsMap = {};
    _stats.forEach((key, val) {
      statsMap[key] = val.toJson();
    });
    final Map<String, dynamic> permissionsMap = {};
    _permissions.forEach((user, tables) {
      final Map<String, dynamic> userMap = {};
      tables.forEach((table, privs) {
        userMap[table] = privs;
      });
      permissionsMap[user] = userMap;
    });
    final Map<String, dynamic> proceduresMap = {};
    _procedures.forEach((key, val) {
      proceduresMap[key] = val.toJson();
    });
    final Map<String, dynamic> functionsMap = {};
    _functions.forEach((key, val) {
      functionsMap[key] = val.toJson();
    });
    final Map<String, dynamic> triggersMap = {};
    _triggers.forEach((key, val) {
      triggersMap[key] = val.toJson();
    });

    return {
      'tables': tablesMap,
      'relationships': relsMap,
      'indexes': indexesMap,
      'stats': statsMap,
      'permissions': permissionsMap,
      'procedures': proceduresMap,
      'functions': functionsMap,
      'triggers': triggersMap,
      'views': _views,
      'materializedViews': _materializedViews,
      'users': _users,
    };
  }

  void save() {
    _saveTimer?.cancel();
    _saveTimer = null;
    _hasUnsavedChanges = false;
    _dirtyCatalogsByPath.remove(_catalogPath);
    if (readOnly) return;
    if (basePath == ':memory:' ||
        basePath.startsWith(':memory:') ||
        identical(0, 0.0)) return;
    try {
      _reloadIfDiskModifiedSync(merge: true, force: true);
      final file = File(_catalogPath);
      if (!file.parent.existsSync()) {
        file.parent.createSync(recursive: true);
      }
      final outputMap = _buildCatalogMap();
      final content = json.encode(outputMap);
      Uint8List bytes = utf8.encode(content);
      if (encryptionKey != null) {
        bytes = _encryptCatalogBytes(bytes);
      }
      final tmpFile = File('$_catalogPath.tmp');
      tmpFile.writeAsBytesSync(bytes, flush: true);
      try {
        if (file.existsSync()) file.deleteSync();
        tmpFile.renameSync(_catalogPath);
      } catch (_) {
        file.writeAsBytesSync(bytes, flush: true);
      }
      _lastDiskModified = file.existsSync() ? file.lastModifiedSync() : null;
      _diskCheckWatch
        ..reset()
        ..start();
    } catch (_) {}
  }

  static Timer? _globalCatalogTimer;

  static void ensureGlobalCatalogTimer() {
    _globalCatalogTimer ??= Timer.periodic(
      const Duration(milliseconds: 1000),
      (_) {
        if (_dirtyCatalogsByPath.isNotEmpty) {
          final catalogs = _dirtyCatalogsByPath.values.toList();
          _dirtyCatalogsByPath.clear();
          for (final cat in catalogs) {
            cat.save();
          }
        }
      },
    );
  }

  static void stopGlobalCatalogTimerIfClean() {
    if (_dirtyCatalogsByPath.isEmpty) {
      _globalCatalogTimer?.cancel();
      _globalCatalogTimer = null;
    }
  }

  void scheduleSaveAsync() {
    if (basePath == ':memory:' ||
        basePath.startsWith(':memory:') ||
        identical(0, 0.0)) return;
    _hasUnsavedChanges = true;
    _dirtyCatalogsByPath[_catalogPath] = this;
    ensureGlobalCatalogTimer();
  }

  Future<void> flushPendingSave() async {
    save();
  }

  Future<void> saveAsync() async {
    scheduleSaveAsync();
  }
}

class MinMaxStats {
  dynamic min;
  dynamic max;
  int distinctCount;

  MinMaxStats({this.min, this.max, this.distinctCount = 0});

  Map<String, dynamic> toJson() => {
    'min': min,
    'max': max,
    'distinctCount': distinctCount,
  };

  factory MinMaxStats.fromJson(Map<String, dynamic> json) => MinMaxStats(
    min: json['min'],
    max: json['max'],
    distinctCount: json['distinctCount'] ?? 0,
  );
}

class ColumnHistogram {
  List<double> buckets = [];

  ColumnHistogram([List<double>? initialBuckets]) {
    if (initialBuckets != null) {
      buckets = List<double>.from(initialBuckets);
    }
  }

  void buildFromValues(List<double> values) {
    if (values.isEmpty) {
      buckets.clear();
      return;
    }
    values.sort();
    buckets.clear();
    int bucketCount = 100;
    if (values.length < bucketCount) {
      bucketCount = values.length;
    }
    double step = values.length / bucketCount;
    for (int i = 1; i <= bucketCount; i++) {
      int idx = (i * step).round() - 1;
      if (idx < 0) idx = 0;
      if (idx >= values.length) idx = values.length - 1;
      buckets.add(values[idx]);
    }
  }

  double calculateSelectivity(double val) {
    if (buckets.isEmpty) return 0.05;
    if (val < buckets.first) return 0.01;
    if (val > buckets.last) return 0.01;
    // equi-depth: each bucket has roughly 1/buckets.length of the data
    return 1.0 / buckets.length;
  }

  Map<String, dynamic> toJson() => {'buckets': buckets};

  factory ColumnHistogram.fromJson(Map<String, dynamic> json) {
    return ColumnHistogram(List<double>.from(json['buckets'] ?? []));
  }
}

class TableStats {
  int rowCount;
  final Map<String, MinMaxStats> columnStats;
  final Map<String, ColumnHistogram> histograms;

  TableStats({
    this.rowCount = 0,
    Map<String, MinMaxStats>? columnStats,
    Map<String, ColumnHistogram>? histograms,
  }) : columnStats = columnStats ?? {},
       histograms = histograms ?? {};

  Map<String, dynamic> toJson() => {
    'rowCount': rowCount,
    'columnStats': columnStats.map((k, v) => MapEntry(k, v.toJson())),
    'histograms': histograms.map((k, v) => MapEntry(k, v.toJson())),
  };

  factory TableStats.fromJson(Map<String, dynamic> json) {
    final stats = TableStats(rowCount: json['rowCount'] ?? 0);
    if (json.containsKey('columnStats')) {
      final colMap = json['columnStats'] as Map<String, dynamic>;
      colMap.forEach((k, v) {
        stats.columnStats[k] = MinMaxStats.fromJson(v);
      });
    }
    if (json.containsKey('histograms')) {
      final histMap = json['histograms'] as Map<String, dynamic>;
      histMap.forEach((k, v) {
        stats.histograms[k] = ColumnHistogram.fromJson(v);
      });
    }
    return stats;
  }
}
