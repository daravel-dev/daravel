// The regions between `// #region name` and `// #endregion name` are copied
// into docs/guide/mcp.md by `dart run tool/docs/generate.dart`: they compile
// and run here, so the guide never shows code that does not work.
import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_mcp/daravel_mcp.dart';
import 'package:daravel_mcp/testing.dart';
import 'package:daravel_test/daravel_test.dart';
import 'package:test/test.dart';

/// A product of the guide's catalog.
typedef Product = ({String sku, String name, int stock});

const List<Product> _products = [
  (sku: 'TEA-01', name: 'Green tea', stock: 12),
  (sku: 'TEA-02', name: 'Black tea', stock: 0),
];

final List<String> _restocked = [];

// #region mcp-tool
final class SearchProducts extends McpServerTool {
  @override
  String get name => 'search_products';

  @override
  String get description => 'Finds products by name.';

  @override
  Map<String, Object> get rules => {
    'query': Rules.required().string().max(100),
    'in_stock': Rules.boolean(),
  };

  @override
  McpToolAnnotations get annotations =>
      const McpToolAnnotations(readOnlyHint: true, idempotentHint: true);

  @override
  Object? handle(ValidatedData input, McpContext context) {
    final query = input.string('query').toLowerCase();
    final inStock = input.maybeBoolean('in_stock') ?? false;
    return {
      'products': [
        for (final p in _products)
          if (p.name.toLowerCase().contains(query) && (!inStock || p.stock > 0))
            {'sku': p.sku, 'name': p.name},
      ],
    };
  }
}
// #endregion mcp-tool

// #region mcp-progress
final class RestockAll extends McpServerTool {
  @override
  String get name => 'restock_all';

  @override
  String get description => 'Orders stock for every empty product.';

  // Hidden from the users who may not restock.
  @override
  Future<bool> authorize(McpContext context) => Gate.allows('restock');

  @override
  Future<Object?> handle(ValidatedData input, McpContext context) async {
    final empty = [
      for (final p in _products)
        if (p.stock == 0) p,
    ];
    context.log(McpLogLevel.info, 'Restocking ${empty.length} products.');
    for (final (index, product) in empty.indexed) {
      context.throwIfCancelled(); // notifications/cancelled
      _restocked.add(product.sku);
      context.progress(index + 1, total: empty.length, message: product.sku);
    }
    return McpToolResult.text('Ordered ${empty.length} products.');
  }
}
// #endregion mcp-progress

// #region mcp-resources
final class CatalogOverview extends McpServerResource {
  @override
  String get uri => 'catalog://overview';

  @override
  String get name => 'overview';

  @override
  String get mimeType => 'text/markdown';

  @override
  Object? read(McpContext context) =>
      '# Catalog\n\n${_products.length} products.';
}

final class ProductPage extends McpServerResourceTemplate {
  @override
  String get uriTemplate => 'catalog://products/{sku}';

  @override
  String get name => 'product';

  @override
  String get mimeType => 'application/json';

  @override
  Map<String, Object> get rules => {'sku': Rules.required().alphaDash()};

  @override
  Object? read(String uri, ValidatedData params, McpContext context) {
    for (final p in _products) {
      if (p.sku == params.string('sku')) {
        return {'sku': p.sku, 'name': p.name, 'stock': p.stock};
      }
    }
    throw McpError.resourceNotFound(uri);
  }
}
// #endregion mcp-resources

// #region mcp-prompt
final class DescribeProduct extends McpServerPrompt {
  @override
  String get name => 'describe_product';

  @override
  String get description => 'Writes a product description.';

  @override
  Map<String, Object> get rules => {
    'sku': Rules.required().alphaDash(),
    'tone': Rules.inList(const ['playful', 'formal']),
  };

  @override
  Object? handle(ValidatedData arguments, McpContext context) => [
    McpPromptMessage.user(
      'Write a ${arguments.maybeString('tone') ?? 'formal'} description of '
      'the product catalog://products/${arguments.string('sku')}.',
    ),
  ];
}
// #endregion mcp-prompt

// #region mcp-server
final McpServerDefinition shop = McpServerDefinition(
  name: 'shop',
  version: '1.0.0',
  instructions: 'Search the catalog before answering questions about it.',
  tools: [SearchProducts(), RestockAll()],
  resources: [CatalogOverview()],
  resourceTemplates: [ProductPage()],
  prompts: [DescribeProduct()],
);

Application createShopApp() => Application.configure(basePath: '.')
    .withMcp(servers: [shop]) // also `dartisan mcp:app shop`
    .withPolicies((gate) => gate.define('restock', (user, _) => user != null))
    .withRouting(
      api: (router) {
        router.mcp('/mcp/catalog', server: shop, stateless: true);
        router.mcp('/mcp', server: shop).middleware([
          Mw.auth(['token']),
        ]);
      },
    )
    .create();
// #endregion mcp-server

void main() {
  late Application app;

  setUp(() async {
    _restocked.clear();
    app = Application.configure(basePath: Directory.current.path)
        .withEnv({'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
        .withLogLevel(LogLevel.critical)
        .withMcp(servers: [shop])
        .withPolicies(
          (gate) => gate.define('restock', (user, _) => user != null),
        )
        .withRouting(
          api: (router) =>
              router.mcp('/mcp/catalog', server: shop, stateless: true),
        )
        .create();
    await app.boot();
  });

  tearDown(() => app.shutdown());

  test('the guide builds its application', () {
    expect(createShopApp, returnsNormally);
  });

  test('the guide examples answer as the guide says', () async {
    // #region mcp-test
    final mcp = McpTestClient(TestClient(app), path: '/api/mcp/catalog');
    await mcp.initialize();

    (await mcp.listTools())
      ..assertToolExists('search_products')
      ..assertToolHidden('restock_all'); // a guest may not restock

    (await mcp.callTool('search_products', {'query': 'tea', 'in_stock': true}))
      ..assertToolSucceeded()
      ..assertStructured({
        'products': [
          {'sku': 'TEA-01', 'name': 'Green tea'},
        ],
      });

    (await mcp.callTool(
      'search_products',
      {},
    )).assertToolValidationErrors(['query']);
    // #endregion mcp-test

    // The tool besides: without `in_stock` every match, a query in any
    // case, and one of 100 characters at most.
    (await mcp.callTool('search_products', {'query': 'TEA'}))
      ..assertToolSucceeded()
      ..assertStructured({
        'products': [
          {'sku': 'TEA-01', 'name': 'Green tea'},
          {'sku': 'TEA-02', 'name': 'Black tea'},
        ],
      });
    (await mcp.callTool('search_products', {
      'query': 'x' * 101,
    })).assertToolValidationErrors(['query']);
    (await mcp.callTool('search_products', {'query': 'x' * 100}))
      ..assertToolSucceeded()
      ..assertStructured({'products': <Object?>[]});
    // The name of a product in any case too.
    (await mcp.callTool('search_products', {'query': 'green'}))
      ..assertToolSucceeded()
      ..assertStructured({
        'products': [
          {'sku': 'TEA-01', 'name': 'Green tea'},
        ],
      });
    // What the tool says of itself.
    final listed = jsonEncode((await mcp.listTools()).result);
    expect(listed, contains('"description":"Finds products by name."'));
    expect(listed, contains('"readOnlyHint":true'));
    expect(listed, contains('"idempotentHint":true'));

    final product = await mcp.readResource('catalog://products/TEA-02');
    expect(product.result.toString(), contains('Black tea'));
    final prompt = await mcp.getPrompt('describe_product', {'sku': 'TEA-01'});
    expect(prompt.result.toString(), contains('formal description'));
  });
}
