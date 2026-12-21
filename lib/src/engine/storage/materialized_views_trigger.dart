import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import '../cache/crypto_security.dart';

class MaterializedViewDef {
  final String viewName;
  final String sourceTable;
  final String selectQuery;

  MaterializedViewDef({
    required this.viewName,
    required this.sourceTable,
    required this.selectQuery,
  });

  Map<String, dynamic> toJson() => {
    'viewName': viewName,
    'sourceTable': sourceTable,
    'selectQuery': selectQuery,
  };

  factory MaterializedViewDef.fromJson(Map<String, dynamic> json) =>
      MaterializedViewDef(
        viewName: json['viewName'],
        sourceTable: json['sourceTable'],
        selectQuery: json['selectQuery'],
      );
}

class MaterializedViewManager {
  final String dbDirectory;
  final Uint8List? encryptionKey;
  final Uint8List? authKey;
  final Map<String, MaterializedViewDef> _views = {};

  MaterializedViewManager(
    this.dbDirectory, {
    this.encryptionKey,
    this.authKey,
  });

  String get _registryPath => '$dbDirectory/mv_registry.json';

  void initSync() {
    if (dbDirectory == ':memory:' || identical(0, 0.0)) return;
    final file = File(_registryPath);
    if (file.existsSync()) {
      final rawBytes = file.readAsBytesSync();
      Map<String, dynamic> jsonMap;
      if (encryptionKey != null && authKey != null) {
        final plain = CryptoSecurity.decryptEnvelopeBytes(
          rawBytes,
          encryptionKey!,
          authKey!,
          'aux:mv_registry',
          filePath: _registryPath,
        );
        jsonMap = json.decode(utf8.decode(plain)) as Map<String, dynamic>;
      } else {
        try {
          jsonMap = json.decode(utf8.decode(rawBytes)) as Map<String, dynamic>;
        } catch (_) {
          return;
        }
      }
      try {
        _views.clear();
        jsonMap.forEach((key, val) {
          _views[key.toLowerCase()] = MaterializedViewDef.fromJson(val);
        });
      } catch (_) {}
    }
  }

  void saveSync() {
    if (dbDirectory == ':memory:' || identical(0, 0.0)) return;
    final file = File(_registryPath);
    if (!file.parent.existsSync()) {
      file.parent.createSync(recursive: true);
    }
    final jsonMap = _views.map((k, v) => MapEntry(k, v.toJson()));
    final jsonBytes = Uint8List.fromList(utf8.encode(json.encode(jsonMap)));
    if (encryptionKey != null && authKey != null) {
      file.writeAsBytesSync(
        CryptoSecurity.encryptEnvelopeBytes(
          jsonBytes,
          encryptionKey!,
          authKey!,
          'aux:mv_registry',
        ),
      );
    } else {
      file.writeAsBytesSync(jsonBytes);
    }
  }

  void registerView(String viewName, String sourceTable, String selectQuery) {
    _views[viewName.toLowerCase()] = MaterializedViewDef(
      viewName: viewName,
      sourceTable: sourceTable,
      selectQuery: selectQuery,
    );
    saveSync();
  }

  List<MaterializedViewDef> getViewsForTable(String tableName) {
    final tName = tableName.toLowerCase();
    return _views.values
        .where((v) => v.sourceTable.toLowerCase() == tName)
        .toList();
  }
}
