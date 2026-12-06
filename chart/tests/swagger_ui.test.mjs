import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import test from 'node:test';
import { runInNewContext } from 'node:vm';

const initializer = readFileSync(0, 'utf8');
const schemas = ['crm__messages', 'pic__people', 'pic__people__archive'];

// Only the DOM operations that the initializer uses need a stand-in.
function load(names = schemas, search = '') {
  const elements = [];
  function element(tagName) {
    const node = {
      tagName,
      children: [],
      style: {},
      listeners: {},
      appendChild(child) { this.children.push(child); },
      addEventListener(event, listener) { this.listeners[event] = listener; }
    };
    elements.push(node);
    return node;
  }
  const container = element('div');
  const target = element('div');
  target.id = 'swagger-ui';
  const document = {
    head: element('head'),
    createElement: element,
    getElementById: id => elements.find(node => node.id === id),
    querySelector: selector => selector === '.schemes-server-container' ? container : null
  };
  const window = {
    dataProxySchemas: names,
    location: {
      href: `https://api.example.com/docs/${search}`,
      search: new URL(`https://api.example.com/docs/${search}`).search
    }
  };
  let options;
  function SwaggerUIBundle(config) {
    options = config;
    return {};
  }
  SwaggerUIBundle.presets = { apis: {} };
  SwaggerUIBundle.plugins = { DownloadUrl: {} };
  runInNewContext(initializer, {
    window, document, SwaggerUIBundle, SwaggerUIStandalonePreset: {}, URL, URLSearchParams
  });
  window.onload();
  document.head.children[0].onload();
  options?.onComplete();
  return { options, window, document, container, target, elements };
}

function selected(select) {
  return select.children.find(option => option.selected).value;
}

for (const [name, search, project, schema] of [
  ['default selection', '', 'crm', 'messages'],
  ['qualified schema link', '?schema=pic__people', 'pic', 'people'],
  ['unknown schema fallback', '?schema=missing__schema', 'crm', 'messages'],
  ['schema with double underscores', '?schema=pic__people__archive', 'pic', 'people__archive']
]) {
  test(name, () => {
    const { options, document } = load(schemas, search);
    assert.equal(options.url, `https://api.example.com/${project}/${schema}/`);
    assert.equal(selected(document.getElementById('project-selector')), project);
    assert.equal(selected(document.getElementById('schema-selector')), schema);
  });
}

test('projects are unique and schemas belong to the selected project', () => {
  const { document, container } = load(schemas, '?schema=pic__people');
  assert.deepEqual(document.getElementById('project-selector').children.map(o => o.textContent), ['crm', 'pic']);
  assert.deepEqual(document.getElementById('schema-selector').children.map(o => o.textContent), ['people', 'people__archive']);
  assert.deepEqual(container.children.map(label => label.children[0].textContent), ['Project', 'Schema']);
  for (const label of container.children) {
    assert.equal(label.htmlFor, label.children[1].id);
  }
});

test('changing project selects its first schema and clears the previous operation anchor', () => {
  const { document, window } = load(schemas, '?schema=crm__messages&extra=keep#/old-operation');
  const select = document.getElementById('project-selector');
  select.value = 'pic';
  select.listeners.change();
  const url = new URL(window.location.href);
  assert.equal(url.searchParams.get('schema'), 'pic__people');
  assert.equal(url.searchParams.get('extra'), 'keep');
  assert.equal(url.hash, '');
});

test('changing schema keeps the project', () => {
  const { document, window } = load(schemas, '?schema=pic__people');
  const select = document.getElementById('schema-selector');
  select.value = 'people__archive';
  select.listeners.change();
  assert.equal(new URL(window.location.href).searchParams.get('schema'), 'pic__people__archive');
});

test('projects with a common prefix stay separate', () => {
  const { document } = load(['sales__orders', 'salesforce__contacts'], '?schema=sales__orders');
  assert.deepEqual(document.getElementById('schema-selector').children.map(o => o.value), ['orders']);
});

test('completion does not duplicate the selectors', () => {
  const { options, elements } = load();
  options.onComplete();
  assert.equal(elements.filter(e => e.id === 'project-selector').length, 1);
  assert.equal(elements.filter(e => e.id === 'schema-selector').length, 1);
});

test('an empty list shows a message without requesting an unscoped document', () => {
  const { options, target } = load([]);
  assert.equal(options, undefined);
  assert.match(target.textContent, /No schemas yet/);
});

test('the displayed specification includes project and schema on tables and RPCs', () => {
  const { options } = load(schemas, '?schema=pic__people');
  const spec = {
    swagger: '2.0', host: 'api.example.com', basePath: '/',
    paths: {
      '/': { get: { tags: ['Introspection'] } },
      '/participants': { get: { tags: ['participants'], security: [{ JWT: [] }] } },
      '/rpc/agg': { get: { tags: ['(rpc) agg'] }, post: { tags: ['(rpc) agg'] } }
    },
    definitions: { participants: { type: 'object' } },
    securityDefinitions: { JWT: { type: 'apiKey', name: 'Authorization', in: 'header' } }
  };
  const response = { url: options.url, status: 200, obj: spec, text: JSON.stringify(spec) };
  options.responseInterceptor(response);
  const displayed = JSON.parse(response.text);
  assert.deepEqual(Object.keys(displayed.paths), [
    '/pic/people/', '/pic/people/participants', '/pic/people/rpc/agg'
  ]);
  assert.deepEqual(displayed.paths['/pic/people/participants'].get.security, [{ JWT: [] }]);
  assert.deepEqual(displayed.paths['/pic/people/rpc/agg'], {
    get: { tags: ['(rpc) agg'] }, post: { tags: ['(rpc) agg'] }
  });
  assert.deepEqual(displayed.definitions, spec.definitions);
  assert.deepEqual(displayed.securityDefinitions, spec.securityDefinitions);
});

test('responses from other requests remain unchanged', () => {
  const { options } = load();
  const response = { url: 'https://api.example.com/other/', obj: { paths: { '/': {} } }, text: '{}' };
  assert.equal(options.responseInterceptor(response), response);
  assert.equal(response.text, '{}');
});

test('a failed specification request retains its error response', () => {
  const { options } = load();
  const response = {
    url: options.url, status: 403, obj: { message: 'Forbidden' }, text: '{"message":"Forbidden"}'
  };
  assert.equal(options.responseInterceptor(response), response);
  assert.equal(response.status, 403);
  assert.equal(response.text, '{"message":"Forbidden"}');
});

for (const [name, authorization, expected] of [
  ['raw token', 'token', 'Bearer token'],
  ['Bearer token', 'Bearer token', 'Bearer token'],
  ['anonymous request', undefined, undefined]
]) {
  test(`requests preserve full paths and authorization: ${name}`, () => {
    const { options } = load(schemas, '?schema=pic__people');
    const request = { url: `${options.url}rpc/agg?table=participants`, headers: {} };
    if (authorization) request.headers.Authorization = authorization;
    assert.equal(options.requestInterceptor(request), request);
    assert.equal(request.url, 'https://api.example.com/pic/people/rpc/agg?table=participants');
    assert.equal(request.headers.Authorization, expected);
  });
}
