import 'dart:io';
import 'dart:convert';
import '../parser/ast.dart';
import '../parser/lexer.dart';
import '../parser/parser.dart';
import '../storage/catalog.dart';
import '../storage/table_file.dart';
import '../storage/btree_index.dart';
import '../storage/hnsw_index.dart';
import '../storage/ivf_flat_index.dart';
import '../cache/page_cache.dart';
import 'plan_nodes.dart';
import 'value.dart';
import 'jit_compiler.dart';
import 'parallel_scan_nodes.dart';
import '../storage/universal_file_adapter.dart';

class QueryPlanner {
  final Catalog catalog;
  final PageCache cache;
  final String dbDirectory;
  final CreateMacroStmt? Function(String)? getMacro;
  Set<String> activeEnvNames = const {};

  final Map<String, BTreeIndex> _indexCache = {};
  final Map<String, RowTableFile> _rowTableCache = {};

  QueryPlanner({
    required this.catalog,
    required this.cache,
    required this.dbDirectory,
    this.getMacro,
  });

  BTreeIndex getOrInitIndexSync(String indexName, int keyColumns) {
    return _indexCache.putIfAbsent(indexName.toLowerCase(), () {
      final btree = BTreeIndex(
        cache: cache,
        indexPath: '$dbDirectory/$indexName.idx',
        keyColumns: keyColumns,
      );
      btree.initSync();
      return btree;
    });
  }

  RowTableFile getOrInitRowTableSync(String tableName) {
    return _rowTableCache.putIfAbsent(tableName.toLowerCase(), () {
      return RowTableFile(
        cache: cache,
        tableName: tableName,
        dbDirectory: dbDirectory,
      );
    });
  }

  void invalidateCaches() {
    if (_indexCache.isNotEmpty) _indexCache.clear();
    if (_rowTableCache.isNotEmpty) _rowTableCache.clear();
  }

  (TableSchema, PlanNode)? _tryResolveFileTable(String tableName) {
    final lower = tableName.toLowerCase();
    final rawPath = (tableName.startsWith('/') ||
            tableName.contains(':') ||
            (tableName.length > 2 && tableName[1] == ':'))
        ? tableName
        : (dbDirectory != ':memory:'
            ? '$dbDirectory/$tableName'
            : tableName);
    final file = File(rawPath);
    final exists = !identical(0, 0.0) && file.existsSync();

    if (lower.endsWith('.csv') ||
        lower.endsWith('.json') ||
        lower.endsWith('.log') ||
        exists) {
      final colNames = <String>[];
      final colTypes = <DataType>[];
      final rows = <Map<String, DbValue>>[];

      if (lower.endsWith('.csv') ||
          (exists && file.path.toLowerCase().endsWith('.csv'))) {
        if (exists) {
          final lines = file.readAsLinesSync();
          if (lines.isNotEmpty) {
            final headerCols = lines.first
                .split(',')
                .map((c) => c.trim().replaceAll('"', ''))
                .toList();
            colNames.addAll(headerCols);
            colTypes.addAll(List.filled(headerCols.length, DataType.text));
            final rawRows = UniversalFileAdapter.queryCsvFile(file.path, '');
            for (final r in rawRows) {
              final map = <String, DbValue>{};
              for (int i = 0; i < colNames.length && i < r.length; i++) {
                map[colNames[i]] = r[i];
                map['$tableName.${colNames[i]}'] = r[i];
              }
              rows.add(map);
            }
          }
        }
      } else if (lower.endsWith('.json') ||
          (exists && file.path.toLowerCase().endsWith('.json'))) {
        if (exists) {
          final content = file.readAsStringSync();
          final decoded = json.decode(content);
          if (decoded is List && decoded.isNotEmpty && decoded.first is Map) {
            final firstMap = decoded.first as Map<String, dynamic>;
            for (final k in firstMap.keys) {
              colNames.add(k.toString());
              colTypes.add(DataType.text);
            }
            for (final item in decoded) {
              if (item is Map) {
                final map = <String, DbValue>{};
                for (final col in colNames) {
                  final v = item[col];
                  final dbVal = v == null
                      ? DbNull()
                      : (v is int
                          ? DbInt(v)
                          : (v is double
                              ? DbDouble(v)
                              : (v is bool
                                  ? DbInt(v ? 1 : 0)
                                  : DbText(v.toString()))));
                  map[col] = dbVal;
                  map['$tableName.$col'] = dbVal;
                }
                rows.add(map);
              }
            }
          }
        }
      } else if (lower.endsWith('.log') ||
          (exists && file.path.toLowerCase().endsWith('.log'))) {
        colNames.addAll(['line', 'message']);
        colTypes.addAll([DataType.integer, DataType.text]);
        if (exists) {
          final rawRows = UniversalFileAdapter.queryLogFile(file.path, '');
          for (final r in rawRows) {
            rows.add({
              'line': r[0],
              '$tableName.line': r[0],
              'message': r[1],
              '$tableName.message': r[1],
            });
          }
        }
      }

      if (colNames.isEmpty) {
        colNames.add('content');
        colTypes.add(DataType.text);
      }

      final schema = TableSchema(
        name: tableName,
        columnNames: colNames,
        columnTypes: colTypes,
      );
      final scanNode = MemoryScanNode(rows);
      return (schema, scanNode);
    }
    return null;
  }

  Expression _expandMacro(CreateMacroStmt macro, List<Expression> args) {
    final paramMap = <String, Expression>{};
    for (int i = 0; i < macro.params.length && i < args.length; i++) {
      paramMap[macro.params[i].toLowerCase()] = args[i];
    }
    Expression substitute(Expression e) {
      if (e is VariableExpr) {
        if (e.path.length == 1) {
          final pName = e.path.first.toLowerCase();
          if (paramMap.containsKey(pName)) {
            return paramMap[pName]!;
          }
        }
        return e;
      }
      if (e is BinaryExpr) {
        return BinaryExpr(e.operator, substitute(e.left), substitute(e.right));
      }
      if (e is FunctionCallExpr) {
        return FunctionCallExpr(e.name, e.arguments.map(substitute).toList());
      }
      if (e is JsonExtractExpr) {
        return JsonExtractExpr(substitute(e.expr), e.path, e.asText);
      }
      return e;
    }

    return substitute(macro.bodyExpr);
  }

  static final RegExp _wsCollapseRegex = RegExp(r'\s+');

  String _normalizeExprString(String sql, String tableName) {
    String s = sql.trim();

    bool hasOuterParens(String str) {
      if (!str.startsWith('(') || !str.endsWith(')')) return false;
      int depth = 0;
      for (int i = 0; i < str.length - 1; i++) {
        if (str[i] == '(')
          depth++;
        else if (str[i] == ')')
          depth--;
        if (depth == 0) return false;
      }
      return depth == 1;
    }

    while (hasOuterParens(s)) {
      s = s.substring(1, s.length - 1).trim();
    }

    s = s.replaceAll(_wsCollapseRegex, '');

    final lowerSql = s.toLowerCase();
    final lowerTable = tableName.toLowerCase();
    final prefix = '$lowerTable.';
    if (lowerSql.startsWith(prefix)) {
      return lowerSql.substring(prefix.length);
    }
    return lowerSql;
  }

  int _getKeyColumnsCount(IndexSchema idxSchema) {
    final schema = catalog.getTableSchema(idxSchema.tableName.toLowerCase());
    if (schema == null) return 1;
    final bool isSimple = idxSchema.columnName
        .split(',')
        .every(
          (col) => schema.columnNamesLower.contains(col.trim().toLowerCase()),
        );
    return isSimple ? idxSchema.columnName.split(',').length : 1;
  }

  void _validateSelectColumns(SelectStmt stmt, TableSchema schema) {
    final validCols = schema.columnNamesLower.toSet();
    final tableLower = schema.name.toLowerCase();
    final aliasLower = stmt.tableAlias?.toLowerCase();
    final projAliases = <String>{};
    for (final p in stmt.projections) {
      if (p.alias != null) {
        projAliases.add(p.alias!.toLowerCase());
      }
    }
    final envLower = activeEnvNames.map((e) => e.toLowerCase()).toSet();

    void checkExpr(Expression expr, {bool allowAliases = false}) {
      if (expr is VariableExpr) {
        if (expr.path.isEmpty) return;
        final first = expr.path.first.toLowerCase();
        if (first == '*' || first == 'true' || first == 'false' || first == 'null') return;
        if (first == 'new' || first == 'old') return;
        if (expr.path.length == 1) {
          if (validCols.contains(first)) return;
          if (allowAliases && projAliases.contains(first)) return;
          if (envLower.contains(first)) return;
          if (SubqueryContext.lookup(expr.fullName) != null) return;
          throw Exception(
            "Column '${expr.fullName}' does not exist in table '${schema.name}'.",
          );
        } else {
          // Dotted path: table.col[.json] or alias.col[.json] or col.json_path
          if (first == tableLower || (aliasLower != null && first == aliasLower)) {
            final second = expr.path[1].toLowerCase();
            if (validCols.contains(second) || second == '*') return;
            throw Exception(
              "Column '${expr.fullName}' does not exist in table '${schema.name}'.",
            );
          }
          if (validCols.contains(first)) return; // JSON dotted path
          if (envLower.contains(first)) return; // record/cursor field
          if (SubqueryContext.lookup(expr.fullName) != null) return;
          throw Exception(
            "Column '${expr.fullName}' does not exist in table '${schema.name}'.",
          );
        }
      } else if (expr is BinaryExpr) {
        checkExpr(expr.left, allowAliases: allowAliases);
        checkExpr(expr.right, allowAliases: allowAliases);
      } else if (expr is FunctionCallExpr) {
        for (final arg in expr.arguments) {
          checkExpr(arg, allowAliases: allowAliases);
        }
      } else if (expr is WindowFunctionExpr) {
        for (final arg in expr.arguments) {
          checkExpr(arg, allowAliases: allowAliases);
        }
        for (final p in expr.partitionBy) {
          checkExpr(p, allowAliases: allowAliases);
        }
        if (expr.orderBy != null) {
          checkExpr(expr.orderBy!.expr, allowAliases: allowAliases);
        }
      } else if (expr is JsonExtractExpr) {
        checkExpr(expr.expr, allowAliases: allowAliases);
      } else if (expr is CastExpr) {
        checkExpr(expr.expr, allowAliases: allowAliases);
      } else if (expr is CaseExpr) {
        for (final w in expr.whenBranches) {
          checkExpr(w.condition, allowAliases: allowAliases);
          checkExpr(w.thenExpr, allowAliases: allowAliases);
        }
        if (expr.elseBranch != null) {
          checkExpr(expr.elseBranch!, allowAliases: allowAliases);
        }
      }
      // Intentionally skip SubqueryExpr / ExistsExpr (validated under their own schema/context)
    }

    for (final p in stmt.projections) {
      checkExpr(p.expr);
    }
    if (stmt.whereCondition != null) {
      checkExpr(stmt.whereCondition!);
    }
    if (stmt.groupBy != null) {
      checkExpr(stmt.groupBy!, allowAliases: true);
    }
    if (stmt.havingCondition != null) {
      checkExpr(stmt.havingCondition!, allowAliases: true);
    }
    if (stmt.orderBy != null) {
      checkExpr(stmt.orderBy!.expr, allowAliases: true);
    }
  }

  PlanNode buildPlan(Stmt stmt) {
    if (stmt is UnionStmt) return planUnion(stmt);
    if (stmt is IntersectStmt) return planIntersect(stmt);
    if (stmt is ExceptStmt) return planExcept(stmt);
    if (stmt is SelectStmt) return planSelect(stmt);
    throw Exception(
      "Unsupported statement type for query planner: ${stmt.runtimeType}",
    );
  }

  PlanNode planUnion(UnionStmt stmt) {
    final children = stmt.selectStmts.map((s) => planSelect(s)).toList();
    return UnionNode(children, stmt.isAllFlags);
  }

  PlanNode planIntersect(IntersectStmt stmt) {
    final children = stmt.selectStmts.map((s) => planSelect(s)).toList();
    return IntersectNode(children);
  }

  PlanNode planExcept(ExceptStmt stmt) {
    final children = stmt.selectStmts.map((s) => planSelect(s)).toList();
    return ExceptNode(children);
  }

  PlanNode planSelect(SelectStmt stmt) {
    if (stmt is CteSelectStmt) {
      if (stmt.isRecursive) {
        final cteName = stmt.ctes.keys.first;
        final cteStmt = stmt.ctes[cteName]!;
        SelectStmt anchorStmt;
        SelectStmt recursiveStmt;
        if (cteStmt is UnionStmt) {
          anchorStmt = cteStmt.selectStmts.first;
          recursiveStmt = cteStmt.selectStmts.last;
        } else if (cteStmt is SelectStmt) {
          anchorStmt = cteStmt;
          recursiveStmt = cteStmt;
        } else {
          final rewritten = _substituteCtes(stmt.mainSelect, stmt.ctes);
          return planSelect(rewritten);
        }
        return _planWithRecursiveCte(stmt, anchorStmt, recursiveStmt, cteName);
      } else {
        final rewritten = _substituteCtes(stmt.mainSelect, stmt.ctes);
        return planSelect(rewritten);
      }
    }
    stmt = _rewriteSelectStmt(stmt);

    TableSchema schema;
    PlanNode? scanNode;
    bool isParallelScan = false;
    List<Projection> projections = stmt.projections;

    IndexSchema? targetIndexSchema;
    List<double>? lowKeys;
    List<double>? highKeys;
    bool useIndexScan = false;
    bool needFilterNode = false;

    if (stmt.fromSubquery != null) {
      final subPlan = planSelect(stmt.fromSubquery!);
      final List<String> colNames = [];
      final List<DataType> colTypes = [];
      for (final proj in stmt.fromSubquery!.projections) {
        if (proj.alias != null) {
          colNames.add(proj.alias!);
        } else if (proj.expr is VariableExpr) {
          colNames.add((proj.expr as VariableExpr).path.last);
        } else {
          colNames.add(exprToSqlString(proj.expr));
        }
        colTypes.add(DataType.text);
      }
      final subqueryAlias = stmt.tableAlias ?? 'subquery';
      schema = TableSchema(
        name: subqueryAlias,
        columnNames: colNames,
        columnTypes: colTypes,
      );
      scanNode = SubqueryScanNode(
        subPlan,
        alias: stmt.tableAlias,
        selectColumns: colNames,
      );
      projections = stmt.projections;
      if (projections.length == 1 &&
          projections[0].expr is VariableExpr &&
          (projections[0].expr as VariableExpr).path.first == '*') {
        final list = <Projection>[];
        for (final col in schema.columnNames) {
          list.add(Projection(VariableExpr([col]), null));
        }
        for (final join in stmt.joins) {
          final joinTable = join.tableName.toLowerCase();
          final joinSchema = catalog.getTableSchema(joinTable);
          if (joinSchema != null) {
            for (final col in joinSchema.columnNames) {
              list.add(Projection(VariableExpr([joinSchema.name, col]), null));
            }
          }
        }
        projections = list;
      }
    } else if (stmt.fromFunction != null) {
      final colNames = <String>[];
      final colTypes = <DataType>[];
      try {
        final val = evaluateExpression(stmt.fromFunction!, {});
        List<dynamic> elements = [];
        if (val is DbList) {
          elements = val.elements;
        } else if (val is DbJson && val.value is List) {
          elements = val.value as List;
        } else if (val is DbText) {
          try {
            final decoded = json.decode(val.value);
            if (decoded is List) elements = decoded;
          } catch (_) {}
        }
        if (elements.isNotEmpty) {
          final first = elements.first;
          if (first is Map) {
            for (final k in first.keys) {
              colNames.add(k.toString());
              colTypes.add(DataType.text);
            }
          } else if (first is List) {
            for (int i = 0; i < first.length; i++) {
              colNames.add('col$i');
              colTypes.add(DataType.text);
            }
          } else if (first is DbJson && first.value is Map) {
            final map = first.value as Map;
            for (final k in map.keys) {
              colNames.add(k.toString());
              colTypes.add(DataType.text);
            }
          } else if (first is DbList) {
            for (int i = 0; i < first.elements.length; i++) {
              colNames.add('col$i');
              colTypes.add(first.elements[i].type);
            }
          } else if (first is DbJson && first.value is List) {
            final list = first.value as List;
            for (int i = 0; i < list.length; i++) {
              colNames.add('col$i');
              colTypes.add(DataType.text);
            }
          } else {
            colNames.add('value');
            colTypes.add(first is DbValue ? first.type : DataType.text);
          }
        }
      } catch (_) {}
      if (colNames.isEmpty) {
        colNames.add('value');
        colTypes.add(DataType.text);
      }
      final funcAlias = stmt.tableAlias ?? stmt.fromFunction!.name;
      schema = TableSchema(
        name: funcAlias,
        columnNames: colNames,
        columnTypes: colTypes,
      );
      scanNode = FunctionScanNode(stmt.fromFunction!, alias: stmt.tableAlias);
      projections = stmt.projections;
      if (projections.length == 1 &&
          projections[0].expr is VariableExpr &&
          (projections[0].expr as VariableExpr).path.first == '*') {
        final list = <Projection>[];
        for (final col in schema.columnNames) {
          list.add(Projection(VariableExpr([col]), null));
        }
        if (stmt.join != null) {
          final joinTable = stmt.join!.tableName.toLowerCase();
          final joinSchema = catalog.getTableSchema(joinTable);
          if (joinSchema != null) {
            for (final col in joinSchema.columnNames) {
              list.add(Projection(VariableExpr([joinSchema.name, col]), null));
            }
          }
        }
        projections = list;
      }
    } else {
      final tableName = stmt.tableName.toLowerCase();
      TableSchema? loadedSchema = catalog.getTableSchema(tableName);
      if (loadedSchema == null && catalog.hasMaterializedView(tableName)) {
        loadedSchema = catalog.getTableSchema('_mv_$tableName');
        if (loadedSchema != null) {
          stmt = SelectStmt(
            projections: stmt.projections,
            tableName: '_mv_$tableName',
            fromFunction: stmt.fromFunction,
            tableAlias: stmt.tableAlias ?? tableName,
            joins: stmt.joins,
            whereCondition: stmt.whereCondition,
            groupBy: stmt.groupBy,
            havingCondition: stmt.havingCondition,
            orderBy: stmt.orderBy,
            limit: stmt.limit,
            offset: stmt.offset,
            withRelationship: stmt.withRelationship,
            isDistinct: stmt.isDistinct,
            asOfClause: stmt.asOfClause,
          );
        }
      }
      if (loadedSchema == null && catalog.hasView(tableName)) {
        final viewSql = catalog.getViewSql(tableName)!;
        final vTokens = Lexer(viewSql).tokenize();
        final vStmt = Parser(vTokens).parseScript().first;
        if (vStmt is SelectStmt) {
          final rewritten = SelectStmt(
            projections: stmt.projections,
            tableName: tableName,
            fromSubquery: vStmt,
            tableAlias: stmt.tableAlias ?? tableName,
            joins: stmt.joins,
            whereCondition: stmt.whereCondition,
            groupBy: stmt.groupBy,
            havingCondition: stmt.havingCondition,
            orderBy: stmt.orderBy,
            limit: stmt.limit,
            offset: stmt.offset,
            withRelationship: stmt.withRelationship,
            isDistinct: stmt.isDistinct,
            asOfClause: stmt.asOfClause,
          );
          return planSelect(rewritten);
        }
      }
      if (loadedSchema == null) {
        if (tableName.isEmpty) {
          final colNames = <String>[];
          final colTypes = <DataType>[];
          for (final proj in stmt.projections) {
            if (proj.alias != null) {
              colNames.add(proj.alias!);
            } else if (proj.expr is VariableExpr) {
              colNames.add((proj.expr as VariableExpr).path.last);
            } else {
              colNames.add(exprToSqlString(proj.expr));
            }
            colTypes.add(DataType.text);
          }
          if (colNames.isEmpty) {
            colNames.add('dual');
            colTypes.add(DataType.text);
          }
          schema = TableSchema(
            name: 'dual',
            columnNames: colNames,
            columnTypes: colTypes,
          );
          scanNode = MemoryScanNode([<String, DbValue>{}]);
        } else {
          final fileTable = _tryResolveFileTable(stmt.tableName);
          if (fileTable != null) {
            schema = fileTable.$1;
            scanNode = fileTable.$2;
          } else {
            throw Exception("Table '$tableName' does not exist in catalog.");
          }
        }
      } else {
        schema = loadedSchema;
      }

      projections = stmt.projections;
      if (stmt.fromSubquery == null &&
          stmt.fromFunction == null &&
          stmt.joins.isEmpty &&
          stmt.withRelationship == null &&
          stmt.tableName.isNotEmpty &&
          schema.name != 'dual' &&
          !SubqueryContext.hasActiveContext) {
        _validateSelectColumns(stmt, schema);
      }
      if (projections.length == 1 &&
          projections[0].expr is VariableExpr &&
          (projections[0].expr as VariableExpr).path.first == '*') {
        final list = <Projection>[];
        for (final col in schema.columnNames) {
          list.add(Projection(VariableExpr([col]), null));
        }
        for (final join in stmt.joins) {
          final joinTable = join.tableName.toLowerCase();
          final joinSchema = catalog.getTableSchema(joinTable);
          if (joinSchema != null) {
            for (final col in joinSchema.columnNames) {
              list.add(Projection(VariableExpr([joinSchema.name, col]), null));
            }
          }
        }
        projections = list;
      }

      if (schema.partitionChildren.isNotEmpty) {
        final childrenNodes = <PlanNode>[];
        for (final child in schema.partitionChildren) {
          final childStmt = SelectStmt(
            projections: [
              Projection(VariableExpr(['*']), null),
            ],
            tableName: child,
          );
          PlanNode childNode = planSelect(childStmt);
          final parentAlias = stmt.tableAlias ?? stmt.tableName;
          childNode = SubqueryScanNode(
            childNode,
            alias: parentAlias,
            selectColumns: schema.columnNames,
          );
          childrenNodes.add(childNode);
        }
        if (childrenNodes.isEmpty) {
          scanNode = MemoryScanNode([]);
        } else if (childrenNodes.length == 1) {
          scanNode = childrenNodes.first;
        } else {
          scanNode = UnionNode(
            childrenNodes,
            List.filled(childrenNodes.length - 1, true),
          );
        }
      } else {
        // Check if we can use HNSW index scan for ORDER BY vector_distance
        if (stmt.orderBy != null) {
          final orderExpr = stmt.orderBy!.expr;
          FunctionCallExpr? vectorDistExpr;
          if (orderExpr is FunctionCallExpr &&
              orderExpr.name.toLowerCase() == 'vector_distance') {
            vectorDistExpr = orderExpr;
          } else if (orderExpr is VariableExpr) {
            final alias = orderExpr.path.last.toLowerCase();
            for (final proj in stmt.projections) {
              if (proj.alias?.toLowerCase() == alias &&
                  proj.expr is FunctionCallExpr) {
                final func = proj.expr as FunctionCallExpr;
                if (func.name.toLowerCase() == 'vector_distance') {
                  vectorDistExpr = func;
                  break;
                }
              }
            }
          }

          if (vectorDistExpr != null &&
              (vectorDistExpr.arguments.length == 2 ||
                  vectorDistExpr.arguments.length == 3)) {
            final firstArg = vectorDistExpr.arguments[0];
            if (firstArg is VariableExpr) {
              final colName = firstArg.path.last.toLowerCase();
              final idx = catalog.getIndexForColumn(tableName, colName);
              if (idx != null &&
                  (idx.usingMethod == 'hnsw' ||
                      idx.usingMethod == 'ivf_flat')) {
                var queryVecVal = evaluateExpression(
                  vectorDistExpr.arguments[1],
                  {},
                );
                if (queryVecVal is DbText) {
                  final text = queryVecVal.value.trim();
                  if (text.startsWith('[') && text.endsWith(']')) {
                    try {
                      final elements = text
                          .substring(1, text.length - 1)
                          .split(',')
                          .map((e) => double.parse(e.trim()))
                          .toList();
                      queryVecVal = DbVector(elements);
                    } catch (_) {}
                  }
                }
                if (queryVecVal is DbVector) {
                  String metric = 'euclidean';
                  if (vectorDistExpr.arguments.length == 3) {
                    final metricVal = evaluateExpression(
                      vectorDistExpr.arguments[2],
                      {},
                    );
                    if (metricVal is DbText) {
                      metric = metricVal.value.toLowerCase();
                    }
                  }
                  final limit = stmt.limit ?? 10;
                  final rowTableFile = RowTableFile(
                    cache: cache,
                    tableName: schema.name,
                    dbDirectory: dbDirectory,
                  );
                  final isIvf = idx.usingMethod == 'ivf_flat';
                  final indexFile =
                      '$dbDirectory/${idx.name.toLowerCase()}.${isIvf ? 'ivf_flat' : 'hnsw'}';

                  PlanNode plan;
                  if (isIvf) {
                    final ivfIndex = IvfFlatIndex(
                      indexPath: indexFile,
                      autoSave: false,
                      metric: metric,
                      encryptionKey: cache.encryptionKey,
                      authKey: cache.authKey,
                    );
                    plan = IvfFlatScanNode(
                      tableFile: rowTableFile,
                      schema: schema,
                      index: ivfIndex,
                      queryVector: queryVecVal,
                      limit: limit,
                      filterCondition: stmt.whereCondition,
                    );
                  } else {
                    final hnswIndex = HnswIndex(
                      indexPath: indexFile,
                      autoSave: false,
                      metric: metric,
                      encryptionKey: cache.encryptionKey,
                      authKey: cache.authKey,
                    );
                    plan = HnswScanNode(
                      tableFile: rowTableFile,
                      schema: schema,
                      index: hnswIndex,
                      queryVector: queryVecVal,
                      limit: limit,
                      filterCondition: stmt.whereCondition,
                    );
                  }

                  if (schema.policies.isNotEmpty) {
                    Expression combinedPolicy = schema.policies.first.condition;
                    for (int i = 1; i < schema.policies.length; i++) {
                      combinedPolicy = BinaryExpr(
                        'OR',
                        combinedPolicy,
                        schema.policies[i].condition,
                      );
                    }
                    plan = FilterNode(plan, combinedPolicy);
                  }

                  var projections = stmt.projections;
                  if (projections.length == 1 &&
                      projections[0].expr is VariableExpr &&
                      (projections[0].expr as VariableExpr).path.first == '*') {
                    final list = <Projection>[];
                    for (final col in schema.columnNames) {
                      list.add(Projection(VariableExpr([col]), null));
                    }
                    projections = list;
                  }

                  plan = ProjectNode(plan, projections);
                  return plan;
                }
              }
            }
          }
        }

        isParallelScan = false;

        targetIndexSchema = null;
        lowKeys = null;
        highKeys = null;
        useIndexScan = false;
        needFilterNode = false;

        if (!schema.isColumnar && stmt.whereCondition != null) {
          final matchExpr = _findMatchExpr(stmt.whereCondition!);
          final trigramMatch = _findTrigramMatch(
            stmt.whereCondition!,
            tableName,
            catalog,
          );
          if (matchExpr != null) {
            scanNode = FtsScanNode(
              tableName: tableName,
              columnName: matchExpr.columnName,
              searchQuery: matchExpr.searchQuery,
              dbDirectory: dbDirectory,
              cache: cache,
              catalog: catalog,
            );
            useIndexScan = true;
          } else if (trigramMatch != null) {
            scanNode = TrigramScanNode(
              tableName: tableName,
              columnName: trigramMatch.columnName,
              pattern: trigramMatch.pattern,
              dbDirectory: dbDirectory,
              cache: cache,
              catalog: catalog,
              isCaseInsensitive: trigramMatch.isCaseInsensitive,
            );
            useIndexScan = true;
            needFilterNode = _hasExtraConditions(
              stmt.whereCondition!,
              trigramMatch.targetExpr,
            );
          } else {
            final indexes = catalog.getIndexesForTable(tableName);
            IndexSchema? bestIndex;
            List<double>? bestLowKeys;
            List<double>? bestHighKeys;
            int bestMatchCount = -1;

            for (final idx in indexes) {
              final idxCols = idx.columnName
                  .split(',')
                  .map((c) => c.trim().toLowerCase())
                  .toList();
              if (idxCols.isEmpty) continue;

              final keys = _extractCompositeKeys(
                stmt.whereCondition!,
                tableName,
                idxCols,
              );
              if (keys != null) {
                final matchCount = keys[0].length;
                if (matchCount > bestMatchCount) {
                  bestIndex = idx;
                  bestLowKeys = keys[0];
                  bestHighKeys = keys[1];
                  bestMatchCount = matchCount;
                }
              }
            }

            if (bestIndex != null) {
              targetIndexSchema = bestIndex;
              lowKeys = bestLowKeys;
              highKeys = bestHighKeys;

              final stats = catalog.getTableStats(tableName);
              final rowCount = stats?.rowCount ?? 1000;

              bool isPoint = true;
              if (lowKeys == null ||
                  highKeys == null ||
                  lowKeys.isEmpty ||
                  lowKeys.length != highKeys.length) {
                isPoint = false;
              } else {
                for (int i = 0; i < lowKeys.length; i++) {
                  if (lowKeys[i] != highKeys[i]) {
                    isPoint = false;
                    break;
                  }
                }
              }

              double selectivity = 0.05;
              if (isPoint) {
                final colStats =
                    stats?.columnStats[bestIndex.columnName
                        .split(',')
                        .first
                        .trim()
                        .toLowerCase()];
                final distinctCount = colStats?.distinctCount ?? 10;
                selectivity = distinctCount > 0 ? 1.0 / distinctCount : 0.01;
              } else {
                final firstCol = bestIndex.columnName
                    .split(',')
                    .first
                    .trim()
                    .toLowerCase();
                final colStats = stats?.columnStats[firstCol];
                final minVal = colStats?.min;
                final maxVal = colStats?.max;
                final rangeLow = (lowKeys != null && lowKeys.isNotEmpty)
                    ? lowKeys[0]
                    : null;
                final rangeHigh = (highKeys != null && highKeys.isNotEmpty)
                    ? highKeys[0]
                    : null;
                if (minVal is num && maxVal is num && maxVal > minVal) {
                  final low = rangeLow ?? minVal.toDouble();
                  final high = rangeHigh ?? maxVal.toDouble();
                  selectivity = (high - low) / (maxVal - minVal);
                } else {
                  selectivity = 0.1;
                }
              }
              selectivity = selectivity.clamp(0.0, 1.0);
              final indexScanCost = selectivity * rowCount;
              final tableScanCost = rowCount.toDouble();

              if (isPoint || indexScanCost < 0.4 * tableScanCost) {
                useIndexScan = true;

                final condVars = <String>{};
                _collectVariables(stmt.whereCondition!, condVars);
                final indexColsSet = targetIndexSchema.columnName
                    .split(',')
                    .map((c) => c.trim().toLowerCase())
                    .toSet();
                bool isCoveredByIndex = false;
                if (stmt.whereCondition is BinaryExpr) {
                  final bin = stmt.whereCondition as BinaryExpr;
                  if (bin.operator == '=' && bin.left is VariableExpr) {
                    final varCol = (bin.left as VariableExpr).path.last
                        .toLowerCase()
                        .trim();
                    if (indexColsSet.contains(varCol)) {
                      isCoveredByIndex = true;
                    }
                  } else {
                    final rangeCond = _tryExtractRange(stmt.whereCondition!, schema.name);
                    if (rangeCond != null &&
                        indexColsSet.contains(rangeCond.colName.toLowerCase().trim())) {
                      isCoveredByIndex = true;
                    }
                  }
                }
                bool hasHashedCol = false;
                for (final idxCol in indexColsSet) {
                  final ci = schema.columnNamesLower.indexOf(idxCol);
                  if (ci != -1 &&
                      schema.columnTypes[ci] != DataType.integer &&
                      schema.columnTypes[ci] != DataType.double) {
                    hasHashedCol = true;
                    break;
                  }
                }
                if (!isCoveredByIndex || hasHashedCol) {
                  needFilterNode = true;
                } else {
                  for (final v in condVars) {
                    final vClean = v.toLowerCase().trim();
                    final vParts = vClean.split('.');
                    final colName = vParts.last;
                    if (!indexColsSet.contains(colName)) {
                      needFilterNode = true;
                      break;
                    }
                  }
                }
              }
            }
          }
        }

        int? resolvedAsOfTxId;
        if (stmt.asOfClause != null) {
          final val = evaluateExpression(stmt.asOfClause!.expr, {});
          if (val is DbInt) {
            resolvedAsOfTxId = val.value;
          } else if (val is DbDouble) {
            resolvedAsOfTxId = val.value.toInt();
          } else {
            resolvedAsOfTxId = int.tryParse(val.toString());
          }
        }

        if (schema.isColumnar) {
          // Columnar Projection Push-down Optimization
          final neededColIndexes = _getReferencedColumnIndexes(stmt, schema);
          final colTableFile = ColumnTableFile(
            cache: cache,
            tableName: schema.name,
            dbDirectory: dbDirectory,
            schema: schema,
          );
          scanNode = ColumnScanNode(colTableFile, schema, neededColIndexes);
        } else if (useIndexScan && targetIndexSchema != null) {
          final indexName = targetIndexSchema.name.toLowerCase();
          final btreeIndex = getOrInitIndexSync(
            indexName,
            _getKeyColumnsCount(targetIndexSchema),
          );
          final rowTableFile = getOrInitRowTableSync(schema.name);
          final skipWhere = useIndexScan && !needFilterNode;
          final neededColIndexes = _getReferencedColumnIndexes(
            stmt,
            schema,
            skipWhere,
          );
          scanNode = IndexScanNode(
            tableFile: rowTableFile,
            schema: schema,
            index: btreeIndex,
            low: lowKeys,
            high: highKeys,
            projectedColIndexes: neededColIndexes,
            asOfTxId: resolvedAsOfTxId,
          );
        } else if (scanNode != null) {
          // Already resolved (e.g., dual or file table)
        } else if (!useIndexScan &&
            stmt.fromSubquery == null &&
            stmt.fromFunction == null &&
            stmt.tableName.isNotEmpty) {
          final rowTableFile = getOrInitRowTableSync(schema.name);
          if (schema.isForeign) {
            final dummyStmt = CreateForeignTableStmt(
              schema.name,
              List.generate(
                schema.columnNames.length,
                (i) => ColumnDef(schema.columnNames[i], schema.columnTypes[i]),
              ),
              schema.foreignServer!,
              schema.foreignOptions!,
            );
            scanNode = ForeignScanNode(dummyStmt);
          } else {
            final pager = cache.getOrCreatePager(rowTableFile.filePath);
            final pageCount = pager.getPageCountSync();
            final neededColIndexes = _getReferencedColumnIndexes(stmt, schema);

            final isMemory = rowTableFile.filePath.startsWith(':memory:') ||
                cache.dbDirectory == null ||
                cache.dbDirectory == ':memory:' ||
                identical(0, 0.0);

            // If table is large and not inside an active transaction, run in parallel using workers
            final parallelThreshold = (stmt.groupBy != null || _hasAggregate(stmt.projections)) ? 10000 : 5000;
            if (!isMemory &&
                pageCount > parallelThreshold &&
                !cache.isTransactionActive &&
                stmt.join == null &&
                stmt.withRelationship == null) {
              scanNode = ParallelScanNode(
                filePath: rowTableFile.filePath,
                schema: schema,
                encryptionKey: cache.encryptionKey,
                condition: stmt.whereCondition,
                projections:
                    stmt.groupBy == null && !_hasAggregate(stmt.projections)
                    ? projections
                    : null,
                pageCount: pageCount,
                numWorkers: Platform.numberOfProcessors,
                groupByExpr: stmt.groupBy,
                aggProjections:
                    stmt.groupBy != null || _hasAggregate(stmt.projections)
                    ? projections
                    : null,
              );
              isParallelScan = true;
            } else {
              scanNode = RowScanNode(
                rowTableFile,
                schema,
                neededColIndexes,
                resolvedAsOfTxId,
              );
            }
          }
        }
      }
    }

    if (schema.policies.isNotEmpty) {
      Expression combinedPolicy = schema.policies.first.condition;
      for (int i = 1; i < schema.policies.length; i++) {
        combinedPolicy = BinaryExpr(
          'OR',
          combinedPolicy,
          schema.policies[i].condition,
        );
      }
      scanNode = FilterNode(scanNode!, combinedPolicy);
    }

    PlanNode currentPlan = scanNode!;

    final List<String> leftColumns = [];
    for (final col in schema.columnNames) {
      leftColumns.add(col);
      leftColumns.add('${schema.name}.$col');
    }

    if (stmt.joins.length > 1 && catalog.enableCBO) {
      stmt.joins.sort((a, b) {
        double getCost(Join j) {
          final table = j.tableName.toLowerCase();
          final stats = catalog.getTableStats(table);
          if (stats == null) return 10000.0;

          double selectivity = 0.1;
          String joinCol = '';
          if (j.onCondition is BinaryExpr &&
              (j.onCondition as BinaryExpr).operator == '=') {
            final bin = j.onCondition as BinaryExpr;
            if (bin.left is VariableExpr &&
                (bin.left as VariableExpr).path.first.toLowerCase() == table) {
              joinCol = (bin.left as VariableExpr).path.last.toLowerCase();
            } else if (bin.right is VariableExpr &&
                (bin.right as VariableExpr).path.first.toLowerCase() == table) {
              joinCol = (bin.right as VariableExpr).path.last.toLowerCase();
            }
          }
          if (joinCol.isNotEmpty && stats.histograms.containsKey(joinCol)) {
            selectivity = stats.histograms[joinCol]!.calculateSelectivity(0.0);
          } else if (joinCol.isNotEmpty &&
              stats.columnStats.containsKey(joinCol)) {
            final dist = stats.columnStats[joinCol]!.distinctCount;
            if (dist > 0) selectivity = 1.0 / dist;
          }
          return stats.rowCount * selectivity;
        }

        return getCost(a).compareTo(getCost(b));
      });
    }

    // 1. Handle JOIN
    for (final join in stmt.joins) {
      PlanNode? joinScan;
      TableSchema joinSchema;
      String joinTable = '';
      if (join.fromSubquery != null) {
        final subPlan = planSelect(join.fromSubquery!);
        final List<String> colNames = [];
        final List<DataType> colTypes = [];
        for (final proj in join.fromSubquery!.projections) {
          if (proj.alias != null) {
            colNames.add(proj.alias!);
          } else if (proj.expr is VariableExpr) {
            colNames.add((proj.expr as VariableExpr).path.last);
          } else {
            colNames.add(exprToSqlString(proj.expr));
          }
          colTypes.add(DataType.text);
        }
        final joinAlias = join.alias ?? 'join_subquery';
        joinSchema = TableSchema(
          name: joinAlias,
          columnNames: colNames,
          columnTypes: colTypes,
        );
        joinScan = SubqueryScanNode(
          subPlan,
          alias: join.alias,
          selectColumns: colNames,
        );
        joinTable = joinAlias;
      } else {
        joinTable = join.tableName.toLowerCase();
        var loadedJoinSchema = catalog.getTableSchema(joinTable);
        if (loadedJoinSchema == null) {
          final fileTable = _tryResolveFileTable(join.tableName);
          if (fileTable != null) {
            loadedJoinSchema = fileTable.$1;
            joinScan = fileTable.$2;
          } else {
            throw Exception("Join table '$joinTable' does not exist.");
          }
        }
        joinSchema = loadedJoinSchema;
        if (joinScan == null) {
          if (joinSchema.isColumnar) {
            // Collect all column indexes needed for join table
            final neededJoinColIndexes = _getReferencedColumnIndexesForJoin(
              stmt,
              join,
              joinSchema,
            );
            final colTableFile = ColumnTableFile(
              cache: cache,
              tableName: joinSchema.name,
              dbDirectory: dbDirectory,
              schema: joinSchema,
            );
            joinScan = ColumnScanNode(
              colTableFile,
              joinSchema,
              neededJoinColIndexes,
            );
          } else {
            final rowTableFile = RowTableFile(
              cache: cache,
              tableName: joinSchema.name,
              dbDirectory: dbDirectory,
            );
            final neededJoinColIndexes = _getReferencedColumnIndexesForJoin(
              stmt,
              join,
              joinSchema,
            );
            joinScan = RowScanNode(
              rowTableFile,
              joinSchema,
              neededJoinColIndexes,
            );
          }
        }
      }

      if (joinSchema.policies.isNotEmpty) {
        Expression combinedJoinPolicy = joinSchema.policies.first.condition;
        for (int i = 1; i < joinSchema.policies.length; i++) {
          combinedJoinPolicy = BinaryExpr(
            'OR',
            combinedJoinPolicy,
            joinSchema.policies[i].condition,
          );
        }
        joinScan = FilterNode(joinScan, combinedJoinPolicy);
      }

      // Extract join columns from condition (e.g. users.dept_id = depts.id)
      final joinCond = join.onCondition;
      String leftJoinCol = '';
      String rightJoinCol = '';

      if (joinCond is BinaryExpr && joinCond.operator == '=') {
        if (joinCond.left is VariableExpr && joinCond.right is VariableExpr) {
          final leftVar = joinCond.left as VariableExpr;
          final rightVar = joinCond.right as VariableExpr;

          final tName = joinTable.toLowerCase();
          final tAlias = join.alias?.toLowerCase();

          final leftTable = leftVar.path[0].toLowerCase();
          final rightTable = rightVar.path[0].toLowerCase();

          if (rightTable == tName || (tAlias != null && rightTable == tAlias)) {
            leftJoinCol = leftVar.path.sublist(1).join('.');
            rightJoinCol = rightVar.path.sublist(1).join('.');
          } else if (leftTable == tName ||
              (tAlias != null && leftTable == tAlias)) {
            leftJoinCol = rightVar.path.sublist(1).join('.');
            rightJoinCol = leftVar.path.sublist(1).join('.');
          }
        }
      }

      if (leftJoinCol.isEmpty || rightJoinCol.isEmpty) {
        currentPlan = NestedLoopJoinNode(
          left: currentPlan,
          right: joinScan,
          onCondition: joinCond,
          isLeftJoin: join.isLeftJoin,
          isRightJoin: join.isRightJoin,
          isFullJoin: join.isFullJoin,
          leftColumns: List<String>.from(leftColumns),
          rightSchema: joinSchema,
        );
      } else {
        final idx = catalog.getIndexForColumn(joinTable, rightJoinCol);
        final indexName = idx?.name.toLowerCase();
        final indexFile = indexName != null
            ? '$dbDirectory/$indexName.idx'
            : null;
        final hasIndex = !joinSchema.isColumnar && indexFile != null;

        if (hasIndex) {
          final rightTableFile = RowTableFile(
            cache: cache,
            tableName: joinSchema.name,
            dbDirectory: dbDirectory,
          );
          final rightIndex = BTreeIndex(
            cache: cache,
            indexPath: indexFile,
            keyColumns: _getKeyColumnsCount(idx!),
          );
          currentPlan = IndexJoinNode(
            left: currentPlan,
            rightTable: rightTableFile,
            rightIndex: rightIndex,
            leftJoinCol: leftJoinCol,
            rightSchema: joinSchema,
            isLeftJoin: join.isLeftJoin,
            isRightJoin: join.isRightJoin,
            isFullJoin: join.isFullJoin,
            leftColumns: List<String>.from(leftColumns),
          );
        } else {
          currentPlan = HashJoinNode(
            left: currentPlan,
            right: joinScan,
            leftJoinCol: leftJoinCol,
            rightJoinCol: rightJoinCol,
            isLeftJoin: join.isLeftJoin,
            isRightJoin: join.isRightJoin,
            isFullJoin: join.isFullJoin,
            leftColumns: List<String>.from(leftColumns),
            rightSchema: joinSchema,
          );
        }
      }

      for (final col in joinSchema.columnNames) {
        leftColumns.add(col);
        leftColumns.add('${joinSchema.name}.$col');
      }
    }

    // 1.1 Handle WITH RELATIONSHIP (Graph Query Traversal)
    if (stmt.withRelationship != null) {
      final relName = stmt.withRelationship!.toLowerCase();
      final rel = catalog.getRelationship(relName);
      if (rel == null) {
        throw Exception("Relationship '$relName' does not exist in catalog.");
      }

      final targetTable = rel.toTable.toLowerCase();
      final targetSchema = catalog.getTableSchema(targetTable);
      if (targetSchema == null) {
        throw Exception(
          "Target table '$targetTable' of relationship '$relName' does not exist.",
        );
      }

      RowTableFile? targetRowTable;
      ColumnTableFile? targetColumnTable;

      if (targetSchema.isColumnar) {
        targetColumnTable = ColumnTableFile(
          cache: cache,
          tableName: targetSchema.name,
          dbDirectory: dbDirectory,
          schema: targetSchema,
        );
      } else {
        targetRowTable = RowTableFile(
          cache: cache,
          tableName: targetSchema.name,
          dbDirectory: dbDirectory,
        );
      }

      final idx = catalog.getIndexForColumn(targetTable, rel.toKey);
      final indexName = idx?.name.toLowerCase();
      final indexFile = indexName != null
          ? '$dbDirectory/$indexName.idx'
          : null;
      final hasIndex = !targetSchema.isColumnar && indexFile != null;

      BTreeIndex? targetIndex;
      if (hasIndex) {
        targetIndex = BTreeIndex(
          cache: cache,
          indexPath: indexFile,
          keyColumns: _getKeyColumnsCount(idx!),
        );
      }

      currentPlan = GraphJoinNode(
        left: currentPlan,
        rightTable: targetRowTable,
        rightColumnTable: targetColumnTable,
        rightIndex: targetIndex,
        leftJoinCol: rel.fromKey,
        rightJoinCol: rel.toKey,
        rightSchema: targetSchema,
      );
    }

    // 2. Handle WHERE Clause
    if (stmt.whereCondition != null &&
        (!useIndexScan || needFilterNode) &&
        !isParallelScan) {
      currentPlan = FilterNode(currentPlan, stmt.whereCondition!);
    }

    // 2.5 Handle GROUP BY and Window Functions
    final windowExprs = _findWindowExpressions(projections);
    bool sortedBeforeProject = false;
    bool shouldSortBeforeProject() {
      if (stmt.orderBy == null ||
          stmt.isDistinct ||
          stmt.groupBy != null ||
          windowExprs.isNotEmpty ||
          _hasAggregate(projections) ||
          isParallelScan) {
        return false;
      }
      final aliases = <String>{
        for (final p in projections)
          if (p.alias != null) p.alias!.toLowerCase(),
      };
      if (aliases.isEmpty) return true;
      final orderVars = <String>{};
      _collectVariables(stmt.orderBy!.expr, orderVars);
      for (final extra in stmt.orderBy!.additional) {
        _collectVariables(extra.expr, orderVars);
      }
      return !orderVars.any((v) => aliases.contains(v.toLowerCase()));
    }

    if (windowExprs.isNotEmpty) {
      if (stmt.groupBy != null && !isParallelScan) {
        currentPlan = GroupByNode(
          currentPlan,
          stmt.groupBy!,
          projections,
          havingCondition: stmt.havingCondition,
        );
      } else if (_hasAggregate(projections) && !isParallelScan) {
        currentPlan = GroupByNode(
          currentPlan,
          LiteralExpr(1),
          projections,
          havingCondition: stmt.havingCondition,
        );
      }

      for (final windowExpr in windowExprs) {
        currentPlan = WindowNode(currentPlan, windowExpr);
      }

      if (stmt.groupBy == null &&
          !_hasAggregate(projections) &&
          !isParallelScan) {
        currentPlan = ProjectNode(currentPlan, projections);
      }
    } else {
      if (stmt.groupBy != null && !isParallelScan) {
        currentPlan = GroupByNode(
          currentPlan,
          stmt.groupBy!,
          projections,
          havingCondition: stmt.havingCondition,
        );
      } else if (_hasAggregate(projections) && !isParallelScan) {
        currentPlan = GroupByNode(
          currentPlan,
          LiteralExpr(1),
          projections,
          havingCondition: stmt.havingCondition,
        );
      } else if (!isParallelScan) {
        if (shouldSortBeforeProject()) {
          currentPlan = SortNode(
            currentPlan,
            stmt.orderBy!.expr,
            stmt.orderBy!.ascending,
            additional: stmt.orderBy!.additional,
          );
          sortedBeforeProject = true;
        }
        // 4. Handle Projection (if not grouped)
        currentPlan = ProjectNode(currentPlan, projections);
      }
    }

    // For parallel scan with having condition, filter using a filter node post-aggregation
    if (isParallelScan && stmt.havingCondition != null) {
      currentPlan = FilterNode(currentPlan, stmt.havingCondition!);
    }

    if (stmt.isDistinct) {
      currentPlan = DistinctNode(currentPlan);
    }

    // 3. Handle ORDER BY Clause
    if (stmt.orderBy != null && !sortedBeforeProject) {
      currentPlan = SortNode(
        currentPlan,
        stmt.orderBy!.expr,
        stmt.orderBy!.ascending,
        additional: stmt.orderBy!.additional,
      );
    }

    // 5. Handle LIMIT Clause
    if (stmt.limit != null) {
      currentPlan = LimitNode(currentPlan, stmt.limit!, stmt.offset ?? 0);
    }

    return currentPlan;
  }

  List<int> _getReferencedColumnIndexes(
    SelectStmt stmt,
    TableSchema schema, [
    bool useIndexScan = false,
  ]) {
    // If selecting *, we need all columns
    if (stmt.projections.length == 1 &&
        stmt.projections[0].expr is VariableExpr &&
        (stmt.projections[0].expr as VariableExpr).path.first == '*') {
      return List<int>.generate(schema.columnNames.length, (i) => i);
    }

    final referencedNames = <String>{};

    // Projections
    for (final proj in stmt.projections) {
      _collectVariables(proj.expr, referencedNames);
    }

    // Where
    if (stmt.whereCondition != null && !useIndexScan) {
      _collectVariables(stmt.whereCondition!, referencedNames);
    }

    // Join Condition
    for (final join in stmt.joins) {
      _collectVariables(join.onCondition, referencedNames);
    }

    // Order By
    if (stmt.orderBy != null) {
      _collectVariables(stmt.orderBy!.expr, referencedNames);
      for (final extra in stmt.orderBy!.additional) {
        _collectVariables(extra.expr, referencedNames);
      }
    }

    // Relationship key
    if (stmt.withRelationship != null) {
      final rel = catalog.getRelationship(stmt.withRelationship!.toLowerCase());
      if (rel != null &&
          rel.fromTable.toLowerCase() == schema.name.toLowerCase()) {
        referencedNames.add(rel.fromKey);
      }
    }

    // Row-Level Security (RLS) policy columns
    for (final policy in schema.policies) {
      _collectVariables(policy.condition, referencedNames);
    }

    final tableAlias = stmt.tableAlias?.toLowerCase();
    final indexes = <int>{};
    for (final name in referencedNames) {
      final nameLower = name.toLowerCase();
      // Match column with or without table prefix or alias
      for (int i = 0; i < schema.columnNames.length; i++) {
        final colName = schema.columnNames[i].toLowerCase();
        if (nameLower == colName ||
            nameLower == '${schema.name.toLowerCase()}.$colName' ||
            (tableAlias != null &&
                (nameLower == '$tableAlias.$colName' ||
                    nameLower.startsWith('$tableAlias.$colName.'))) ||
            nameLower.startsWith('$colName.') ||
            nameLower.startsWith('${schema.name.toLowerCase()}.$colName.')) {
          indexes.add(i);
        }
      }
    }

    if (indexes.isEmpty) {
      if (useIndexScan) {
        return [];
      }
      // Must load at least one column (e.g. if we do SELECT 1 FROM table)
      return [0];
    }

    final sorted = indexes.toList()..sort();
    return sorted;
  }

  List<int> _getReferencedColumnIndexesForJoin(
    SelectStmt stmt,
    Join join,
    TableSchema joinSchema,
  ) {
    final referencedNames = <String>{};
    _collectVariables(join.onCondition, referencedNames);
    for (final proj in stmt.projections) {
      _collectVariables(proj.expr, referencedNames);
    }
    if (stmt.whereCondition != null) {
      _collectVariables(stmt.whereCondition!, referencedNames);
    }
    if (stmt.groupBy != null) {
      _collectVariables(stmt.groupBy!, referencedNames);
    }
    if (stmt.orderBy != null) {
      _collectVariables(stmt.orderBy!.expr, referencedNames);
      for (final extra in stmt.orderBy!.additional) {
        _collectVariables(extra.expr, referencedNames);
      }
    }
    if (stmt.havingCondition != null) {
      _collectVariables(stmt.havingCondition!, referencedNames);
    }
    for (final policy in joinSchema.policies) {
      _collectVariables(policy.condition, referencedNames);
    }

    final joinAlias = join.alias?.toLowerCase();
    final indexes = <int>{};
    for (final name in referencedNames) {
      final nameLower = name.toLowerCase();
      for (int i = 0; i < joinSchema.columnNames.length; i++) {
        final colName = joinSchema.columnNames[i].toLowerCase();
        if (nameLower == colName ||
            nameLower == '${joinSchema.name.toLowerCase()}.$colName' ||
            (joinAlias != null &&
                (nameLower == '$joinAlias.$colName' ||
                    nameLower.startsWith('$joinAlias.$colName.'))) ||
            nameLower.startsWith('$colName.') ||
            nameLower.startsWith(
              '${joinSchema.name.toLowerCase()}.$colName.',
            )) {
          indexes.add(i);
        }
      }
    }
    if (indexes.isEmpty) return [0];
    return indexes.toList()..sort();
  }

  void _collectVariables(Expression expr, Set<String> collected) {
    if (expr is VariableExpr) {
      collected.add(expr.fullName);
    } else if (expr is JsonExtractExpr) {
      _collectVariables(expr.expr, collected);
    } else if (expr is BinaryExpr) {
      _collectVariables(expr.left, collected);
      _collectVariables(expr.right, collected);
    } else if (expr is FunctionCallExpr) {
      for (final arg in expr.arguments) {
        _collectVariables(arg, collected);
      }
    } else if (expr is WindowFunctionExpr) {
      for (final arg in expr.arguments) {
        _collectVariables(arg, collected);
      }
      for (final partition in expr.partitionBy) {
        _collectVariables(partition, collected);
      }
      if (expr.orderBy != null) {
        _collectVariables(expr.orderBy!.expr, collected);
      }
    } else if (expr is CaseExpr) {
      for (final b in expr.whenBranches) {
        _collectVariables(b.condition, collected);
        _collectVariables(b.thenExpr, collected);
      }
      if (expr.elseBranch != null) {
        _collectVariables(expr.elseBranch!, collected);
      }
    }
  }

  bool _hasAggregate(List<Projection> projections) {
    for (final proj in projections) {
      if (_hasAggregateExpr(proj.expr)) return true;
    }
    return false;
  }

  bool _hasAggregateExpr(Expression expr) {
    if (expr is FunctionCallExpr) {
      final name = expr.name.toLowerCase();
      if (name == 'count' ||
          name == 'sum' ||
          name == 'avg' ||
          name == 'min' ||
          name == 'max') {
        return true;
      }
    }
    if (expr is JsonExtractExpr) {
      return _hasAggregateExpr(expr.expr);
    }
    if (expr is BinaryExpr) {
      return _hasAggregateExpr(expr.left) || _hasAggregateExpr(expr.right);
    }
    return false;
  }

  RangeCondition? _tryExtractRange(Expression cond, String tableName) {
    if (cond is BinaryExpr) {
      final op = cond.operator.toUpperCase();
      if (op == 'AND') {
        final leftRange = _tryExtractSimpleRange(cond.left, tableName);
        final rightRange = _tryExtractSimpleRange(cond.right, tableName);
        if (leftRange != null &&
            rightRange != null &&
            leftRange.colName == rightRange.colName) {
          return RangeCondition(
            colName: leftRange.colName,
            low: leftRange.low ?? rightRange.low,
            high: leftRange.high ?? rightRange.high,
          );
        }
      } else {
        return _tryExtractSimpleRange(cond, tableName);
      }
    }
    return null;
  }

  dynamic _resolveValue(Expression expr) {
    if (expr is LiteralExpr) {
      return expr.value;
    }
    if (expr is PlaceholderExpr) {
      final idx = expr.index;
      if (idx != null) {
        final params = JitCompiler.currentParams;
        if (params != null && idx < params.length) {
          return params[idx].value;
        }
      }
    }
    return null;
  }

  RangeCondition? _tryExtractSimpleRange(Expression expr, String tableName) {
    if (expr is BinaryExpr) {
      final op = expr.operator;
      final left = expr.left;
      final right = expr.right;
      if (right is LiteralExpr || right is PlaceholderExpr) {
        final leftSql = exprToSqlString(left);
        final colName = _normalizeExprString(leftSql, tableName);
        final val = _resolveValue(right);
        if (val is num) {
          final valD = val.toDouble();
          if (op == '=')
            return RangeCondition(colName: colName, low: valD, high: valD);
          if (op == '>=')
            return RangeCondition(colName: colName, low: valD, high: null);
          if (op == '>')
            return RangeCondition(
              colName: colName,
              low: valD + 0.000001,
              high: null,
            );
          if (op == '<=')
            return RangeCondition(colName: colName, low: null, high: valD);
          if (op == '<')
            return RangeCondition(
              colName: colName,
              low: null,
              high: valD - 0.000001,
            );
        }
      } else if (left is LiteralExpr || left is PlaceholderExpr) {
        final rightSql = exprToSqlString(right);
        final colName = _normalizeExprString(rightSql, tableName);
        final val = _resolveValue(left);
        if (val is num) {
          final valD = val.toDouble();
          if (op == '=')
            return RangeCondition(colName: colName, low: valD, high: valD);
          if (op == '<=')
            return RangeCondition(colName: colName, low: valD, high: null);
          if (op == '<')
            return RangeCondition(
              colName: colName,
              low: valD + 0.000001,
              high: null,
            );
          if (op == '>=')
            return RangeCondition(colName: colName, low: null, high: valD);
          if (op == '>')
            return RangeCondition(
              colName: colName,
              low: null,
              high: valD - 0.000001,
            );
        }
      }
    }
    return null;
  }

  SelectStmt _rewriteSelectStmt(SelectStmt stmt) {
    final mainAlias = stmt.tableAlias?.toLowerCase();
    final joinAliases = <String, String>{};
    for (final j in stmt.joins) {
      if (j.alias != null) {
        joinAliases[j.alias!.toLowerCase()] = j.tableName;
      }
    }
    if (stmt.join?.alias != null) {
      joinAliases[stmt.join!.alias!.toLowerCase()] = stmt.join!.tableName;
    }

    Expression rewriteExpr(Expression expr) {
      if (expr is VariableExpr) {
        if (expr.path.isNotEmpty) {
          final first = expr.path.first.toLowerCase();
          if (mainAlias != null && first == mainAlias) {
            return VariableExpr([stmt.tableName, ...expr.path.sublist(1)]);
          }
          if (joinAliases.containsKey(first)) {
            return VariableExpr([
              joinAliases[first]!,
              ...expr.path.sublist(1),
            ]);
          }
        }
        return expr;
      }
      if (expr is JsonExtractExpr) {
        return JsonExtractExpr(rewriteExpr(expr.expr), expr.path, expr.asText);
      }
      if (expr is BinaryExpr) {
        return BinaryExpr(
          expr.operator,
          rewriteExpr(expr.left),
          rewriteExpr(expr.right),
        );
      }
      if (expr is FunctionCallExpr) {
        final macro = getMacro?.call(expr.name);
        if (macro != null) {
          final expanded = _expandMacro(
            macro,
            expr.arguments.map(rewriteExpr).toList(),
          );
          return rewriteExpr(expanded);
        }
        return FunctionCallExpr(
          expr.name,
          expr.arguments.map(rewriteExpr).toList(),
        );
      }
      if (expr is WindowFunctionExpr) {
        return WindowFunctionExpr(
          functionName: expr.functionName,
          arguments: expr.arguments.map(rewriteExpr).toList(),
          partitionBy: expr.partitionBy.map(rewriteExpr).toList(),
          orderBy: expr.orderBy != null
              ? OrderBy(
                  rewriteExpr(expr.orderBy!.expr),
                  expr.orderBy!.ascending,
                )
              : null,
        );
      }
      return expr;
    }

    final newProjections = stmt.projections
        .map((p) => Projection(rewriteExpr(p.expr), p.alias))
        .toList();
    final newJoin = stmt.join != null
        ? Join(
            stmt.join!.tableName,
            rewriteExpr(stmt.join!.onCondition),
            fromSubquery: stmt.join!.fromSubquery != null ? _rewriteSelectStmt(stmt.join!.fromSubquery!) : null,
            alias: stmt.join!.alias,
            isLeftJoin: stmt.join!.isLeftJoin,
            isRightJoin: stmt.join!.isRightJoin,
            isFullJoin: stmt.join!.isFullJoin,
          )
        : null;
    final newJoins = stmt.joins
        .map(
          (j) => Join(
            j.tableName,
            rewriteExpr(j.onCondition),
            fromSubquery: j.fromSubquery != null ? _rewriteSelectStmt(j.fromSubquery!) : null,
            alias: j.alias,
            isLeftJoin: j.isLeftJoin,
            isRightJoin: j.isRightJoin,
            isFullJoin: j.isFullJoin,
          ),
        )
        .toList();
    final newWhere = stmt.whereCondition != null
        ? rewriteExpr(stmt.whereCondition!)
        : null;
    final newGroupBy = stmt.groupBy != null ? rewriteExpr(stmt.groupBy!) : null;
    final newHaving = stmt.havingCondition != null
        ? rewriteExpr(stmt.havingCondition!)
        : null;
    final newOrderBy = stmt.orderBy != null
        ? OrderBy(
            rewriteExpr(stmt.orderBy!.expr),
            stmt.orderBy!.ascending,
            additional: stmt.orderBy!.additional
                .map((o) => OrderBy(rewriteExpr(o.expr), o.ascending))
                .toList(),
          )
        : null;

    return SelectStmt(
      projections: newProjections,
      tableName: stmt.tableName,
      fromSubquery: stmt.fromSubquery != null ? _rewriteSelectStmt(stmt.fromSubquery!) : null,
      fromFunction: stmt.fromFunction,
      tableAlias: stmt.tableAlias,
      join: newJoin,
      joins: newJoins,
      whereCondition: newWhere,
      groupBy: newGroupBy,
      havingCondition: newHaving,
      orderBy: newOrderBy,
      limit: stmt.limit,
      offset: stmt.offset,
      isDistinct: stmt.isDistinct,
      withRelationship: stmt.withRelationship,
      asOfClause: stmt.asOfClause,
    );
  }

  IndexRange? planIndexRange(String tableName, Expression condition) {
    final schema = catalog.getTableSchema(tableName);
    if (schema == null) return null;

    if (condition is BinaryExpr && condition.operator == '=') {
      VariableExpr? varExpr;
      Expression? valExpr;
      if (condition.left is VariableExpr &&
          (condition.right is LiteralExpr || condition.right is PlaceholderExpr)) {
        varExpr = condition.left as VariableExpr;
        valExpr = condition.right;
      } else if (condition.right is VariableExpr &&
          (condition.left is LiteralExpr || condition.left is PlaceholderExpr)) {
        varExpr = condition.right as VariableExpr;
        valExpr = condition.left;
      }
      if (varExpr != null && valExpr != null && varExpr.path.isNotEmpty) {
        final rawVal = _resolveValue(valExpr);
        final k = _dbValueToDouble(rawVal);
        if (k != null) {
          final colName = varExpr.path.last.toLowerCase();
          final idx = catalog.getIndexForColumn(tableName, colName);
          if (idx != null) {
            return IndexRange(idx, [k], [k]);
          }
        }
      }
    }

    final indexes = catalog.getIndexesForTable(tableName);
    IndexSchema? bestIndex;
    List<double>? bestLowKeys;
    List<double>? bestHighKeys;
    int bestMatchCount = -1;

    for (final idx in indexes) {
      final bool isSimple = idx.columnName
          .split(',')
          .every(
            (col) => schema.columnNamesLower.contains(col.trim().toLowerCase()),
          );
      final List<String> idxCols = isSimple
          ? idx.columnName
                .split(',')
                .map((c) => c.trim().toLowerCase())
                .toList()
          : [idx.columnName.toLowerCase()];
      if (idxCols.isEmpty) continue;

      final keys = _extractCompositeKeys(condition, tableName, idxCols);
      if (keys != null) {
        final matchCount = keys[0].length;
        if (matchCount > bestMatchCount) {
          bestIndex = idx;
          bestLowKeys = keys[0];
          bestHighKeys = keys[1];
          bestMatchCount = matchCount;
        }
      }
    }
    if (bestIndex != null) {
      return IndexRange(bestIndex, bestLowKeys, bestHighKeys);
    }
    return null;
  }

  List<List<double>>? _extractCompositeKeys(
    Expression cond,
    String tableName,
    List<String> indexCols,
  ) {
    final lowKeys = <double>[];
    final highKeys = <double>[];

    for (int i = 0; i < indexCols.length; i++) {
      final colName = indexCols[i].trim().toLowerCase();
      final eqVal = _findEqualityValue(cond, tableName, colName);
      if (eqVal != null) {
        lowKeys.add(eqVal);
        highKeys.add(eqVal);
      } else if (i == 0) {
        final rangeCond = _tryExtractRange(cond, tableName);
        if (rangeCond != null && rangeCond.colName == colName) {
          if (rangeCond.low != null) lowKeys.add(rangeCond.low!);
          if (rangeCond.high != null) highKeys.add(rangeCond.high!);
          break;
        } else {
          return null;
        }
      } else {
        break;
      }
    }

    return [lowKeys, highKeys];
  }

  double? _findEqualityValue(
    Expression cond,
    String tableName,
    String colName,
  ) {
    if (cond is BinaryExpr) {
      final op = cond.operator.toUpperCase();
      if (op == 'AND') {
        final leftVal = _findEqualityValue(cond.left, tableName, colName);
        if (leftVal != null) return leftVal;
        return _findEqualityValue(cond.right, tableName, colName);
      } else if (op == '=') {
        final left = cond.left;
        final right = cond.right;
        final targetNorm = _normalizeExprString(colName, tableName);
        if (right is LiteralExpr || right is PlaceholderExpr) {
          final leftSql = exprToSqlString(left);
          final leftNorm = _normalizeExprString(leftSql, tableName);
          if (leftNorm == targetNorm) {
            return _dbValueToDouble(_resolveValue(right));
          }
        }
        if (left is LiteralExpr || left is PlaceholderExpr) {
          final rightSql = exprToSqlString(right);
          final rightNorm = _normalizeExprString(rightSql, tableName);
          if (rightNorm == targetNorm) {
            return _dbValueToDouble(_resolveValue(left));
          }
        }
      }
    }
    return null;
  }

  double? _dbValueToDouble(dynamic val) {
    if (val is num) return val.toDouble();
    if (val is String) {
      return BTreeIndex.stringToKey(val);
    }
    return null;
  }

  List<WindowFunctionExpr> _findWindowExpressions(
    List<Projection> projections,
  ) {
    final list = <WindowFunctionExpr>[];
    for (final proj in projections) {
      _collectWindowExpressions(proj.expr, list);
    }
    return list;
  }

  void _collectWindowExpressions(
    Expression expr,
    List<WindowFunctionExpr> list,
  ) {
    if (expr is WindowFunctionExpr) {
      list.add(expr);
    } else if (expr is BinaryExpr) {
      _collectWindowExpressions(expr.left, list);
      _collectWindowExpressions(expr.right, list);
    } else if (expr is FunctionCallExpr) {
      for (final arg in expr.arguments) {
        _collectWindowExpressions(arg, list);
      }
    }
  }

  SelectStmt _substituteCtes(SelectStmt stmt, Map<String, dynamic> ctes) {
    final lowerTableName = stmt.tableName.toLowerCase();
    SelectStmt? fromSubquery = stmt.fromSubquery;
    String tableName = stmt.tableName;

    if (ctes.containsKey(lowerTableName)) {
      fromSubquery = ctes[lowerTableName];
      tableName = stmt.tableAlias ?? stmt.tableName;
    }

    if (fromSubquery != null) {
      fromSubquery = _substituteCtes(fromSubquery, ctes);
    }

    final newJoins = <Join>[];
    for (final join in stmt.joins) {
      final lowerJoinTable = join.tableName.toLowerCase();
      SelectStmt? joinSubquery = join.fromSubquery;
      String joinTable = join.tableName;

      if (ctes.containsKey(lowerJoinTable)) {
        joinSubquery = ctes[lowerJoinTable];
        joinTable = join.alias ?? join.tableName;
      }

      if (joinSubquery != null) {
        joinSubquery = _substituteCtes(joinSubquery, ctes);
      }

      newJoins.add(
        Join(
          joinTable,
          join.onCondition,
          fromSubquery: joinSubquery,
          alias: join.alias,
          isLeftJoin: join.isLeftJoin,
          isRightJoin: join.isRightJoin,
          isFullJoin: join.isFullJoin,
        ),
      );
    }

    return SelectStmt(
      projections: stmt.projections,
      tableName: tableName,
      fromSubquery: fromSubquery,
      fromFunction: stmt.fromFunction,
      tableAlias: stmt.tableAlias,
      joins: newJoins,
      whereCondition: stmt.whereCondition,
      groupBy: stmt.groupBy,
      havingCondition: stmt.havingCondition,
      orderBy: stmt.orderBy,
      limit: stmt.limit,
      offset: stmt.offset,
      withRelationship: stmt.withRelationship,
      isDistinct: stmt.isDistinct,
    );
  }

  PlanNode _planWithRecursiveCte(
    CteSelectStmt stmt,
    SelectStmt anchorStmt,
    SelectStmt recursiveStmt,
    String cteName,
  ) {
    final colAliases = stmt.cteColumnAliases[cteName.toLowerCase()];
    if (colAliases != null && colAliases.isNotEmpty) {
      for (int i = 0; i < anchorStmt.projections.length && i < colAliases.length; i++) {
        final proj = anchorStmt.projections[i];
        if (proj.alias == null) {
          anchorStmt.projections[i] = Projection(proj.expr, colAliases[i]);
        }
      }
    }
    final anchorPlan = planSelect(anchorStmt);
    final recursiveNode = RecursiveCteNode(anchorPlan, (workingChild) {
      return _planRecursiveQuery(recursiveStmt, cteName, workingChild);
    });

    PlanNode currentPlan = recursiveNode;
    final mainSelect = stmt.mainSelect;

    if (mainSelect.whereCondition != null) {
      currentPlan = FilterNode(currentPlan, mainSelect.whereCondition!);
    }
    if (mainSelect.projections.isNotEmpty) {
      currentPlan = ProjectNode(currentPlan, mainSelect.projections);
    }
    if (mainSelect.orderBy != null) {
      currentPlan = SortNode(
        currentPlan,
        mainSelect.orderBy!.expr,
        mainSelect.orderBy!.ascending,
        additional: mainSelect.orderBy!.additional,
      );
    }
    if (mainSelect.limit != null || mainSelect.offset != null) {
      currentPlan = LimitNode(
        currentPlan,
        mainSelect.limit ?? -1,
        mainSelect.offset ?? 0,
      );
    }
    return currentPlan;
  }
}

class RangeCondition {
  final String colName;
  final double? low;
  final double? high;
  RangeCondition({required this.colName, this.low, this.high});
}

class IndexRange {
  final IndexSchema indexSchema;
  final List<double>? low;
  final List<double>? high;
  IndexRange(this.indexSchema, this.low, this.high);
}

MatchExpr? _findMatchExpr(Expression expr) {
  if (expr is MatchExpr) return expr;
  if (expr is BinaryExpr) {
    return _findMatchExpr(expr.left) ?? _findMatchExpr(expr.right);
  }
  return null;
}

class _TrigramMatchInfo {
  final String columnName;
  final String pattern;
  final bool isCaseInsensitive;
  final Expression targetExpr;

  _TrigramMatchInfo({
    required this.columnName,
    required this.pattern,
    required this.isCaseInsensitive,
    required this.targetExpr,
  });
}

_TrigramMatchInfo? _findTrigramMatch(
  Expression expr,
  String tableName,
  Catalog catalog,
) {
  if (expr is BinaryExpr) {
    final op = expr.operator.toLowerCase();
    if (op == 'like' || op == 'ilike') {
      String? colName;
      String? pattern;
      if (expr.left is VariableExpr && expr.right is LiteralExpr) {
        colName = (expr.left as VariableExpr).fullName;
        final rawVal = (expr.right as LiteralExpr).value;
        if (rawVal != null) pattern = rawVal.toString();
      } else if (expr.right is VariableExpr && expr.left is LiteralExpr) {
        colName = (expr.right as VariableExpr).fullName;
        final rawVal = (expr.left as LiteralExpr).value;
        if (rawVal != null) pattern = rawVal.toString();
      }
      if (colName != null && pattern != null) {
        if (colName.contains('.')) {
          final parts = colName.split('.');
          if (parts[0].toLowerCase() == tableName.toLowerCase()) {
            colName = parts[1];
          }
        }
        final indexes = catalog.getIndexesForTable(tableName);
        final hasTrigram = indexes.any(
          (idx) =>
              (idx.usingMethod?.toLowerCase() ?? '') == 'trigram' &&
              idx.columnName.toLowerCase() == colName!.toLowerCase(),
        );
        if (hasTrigram) {
          final clean = pattern.replaceAll("'", "").replaceAll('"', '');
          final segments = clean
              .toLowerCase()
              .split(RegExp(r'[%_]'))
              .where((s) => s.length >= 3);
          if (segments.isNotEmpty) {
            return _TrigramMatchInfo(
              columnName: colName,
              pattern: clean,
              isCaseInsensitive: op == 'ilike' || true,
              targetExpr: expr,
            );
          }
        }
      }
    } else if (op == 'and') {
      return _findTrigramMatch(expr.left, tableName, catalog) ??
          _findTrigramMatch(expr.right, tableName, catalog);
    }
  }
  return null;
}

bool _hasExtraConditions(Expression root, Expression matched) {
  if (identical(root, matched)) return false;
  return true;
}

PlanNode _planRecursiveQuery(
  SelectStmt stmt,
  String cteName,
  PlanNode workingChild,
) {
  PlanNode current = workingChild;
  if (stmt.whereCondition != null) {
    current = FilterNode(current, stmt.whereCondition!);
  }
  if (stmt.projections.isNotEmpty) {
    current = ProjectNode(current, stmt.projections);
  }
  return current;
}
