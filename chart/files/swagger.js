/**
 * @file Project-aware Swagger UI for /docs/<project>/<schema>/.
 *
 * Deployment and runtime inputs:
 * - configmap-swagger-ui.yaml embeds this file and prepends window.dataProxyApiUrl
 *   from postgrest.proxyUri, including its trailing slash.
 * - The Swagger deployment serves this script at /docs/swagger.js through Istio.
 * - swagger.conf serves nested documentation paths through index.html. Istio
 *   forwards /docs/ with a prefix match, without interpreting project names.
 * - /docs/schemas/schemas.js defines window.dataProxySchemas as an array of
 *   physical schema names, such as pic__app_pequenos_cariocas. The sync worker
 *   publishes that list independently of this script.
 * - The index page loads SwaggerUIBundle and SwaggerUIStandalonePreset first.
 *   Its absolute asset URLs let nested pages load without a <base> element,
 *   which would send operation anchors to another documentation URL.
 *
 * URL contract:
 * - /docs/pic/app_pequenos_cariocas/ displays the documentation page.
 * - /pic/app_pequenos_cariocas/ supplies its PostgREST OpenAPI document.
 * - The path selects the schema before the legacy ?schema=project__schema query.
 *   /docs/ selects the first available schema. Unknown selections show an error.
 * - Canonicalization preserves other query parameters and operation anchors.
 *   Selector changes navigate to another page and discard the old operation anchor.
 *
 * PostgREST describes paths within one schema. The response interceptor prefixes
 * those paths with /<project>/<schema>/ in the browser, so labels and requests
 * use the same public URLs. It does not change the document on the server.
 * The request interceptor accepts raw tokens and complete Bearer headers.
 * Istio and PostgREST enforce authentication and authorization.
 */

/**
 * Add linked Project and Schema controls after Swagger renders its toolbar.
 *
 * @param {string[]} schemas Physical schema names from the live schema list.
 * @param {string} selectedSchema The selected physical schema name.
 * @param {function(string): void} onChange Navigate to a physical schema name.
 */
window.createSchemaSelectors = function(schemas, selectedSchema, onChange) {
    var schemes = document.querySelector('.schemes-server-container');
    if (!schemes || document.getElementById('project-selector')) {
        return;
    }

    function addSelector(name, values, selected, onSelect) {
        var id = name.toLowerCase() + '-selector';
        var label = document.createElement('label');
        label.htmlFor = id;
        label.style.marginLeft = '2rem';

        var title = document.createElement('span');
        title.className = 'schemes-title';
        title.textContent = name;

        var select = document.createElement('select');
        select.id = id;
        select.style.textTransform = 'lowercase';
        values.forEach(function(value) {
            var option = document.createElement('option');
            option.value = value;
            option.textContent = value;
            option.selected = value === selected;
            select.appendChild(option);
        });
        select.addEventListener('change', function() {
            onSelect(select.value);
        });

        label.appendChild(title);
        label.appendChild(select);
        schemes.appendChild(label);
    }

    var project = selectedSchema.split('__')[0];
    var projects = Array.from(new Set(schemas.map(function(schema) {
        return schema.split('__')[0];
    })));
    var projectSchemas = schemas.filter(function(schema) {
        return schema.startsWith(project + '__');
    }).map(function(schema) {
        return schema.slice(project.length + 2);
    });

    addSelector('Project', projects, project, function(selectedProject) {
        onChange(schemas.find(function(schema) {
            return schema.startsWith(selectedProject + '__');
        }));
    });
    addSelector('Schema', projectSchemas, selectedSchema.slice(project.length + 2), function(schema) {
        onChange(project + '__' + schema);
    });
};

/**
 * Load the current schema list before requesting an OpenAPI document.
 * The timestamp prevents a cached list from hiding recent schema changes.
 */
window.onload = function() {
    var schemaScript = document.createElement('script');
    schemaScript.src = '/docs/schemas/schemas.js?t=' + Date.now();
    schemaScript.onload = initializeSwagger;
    document.head.appendChild(schemaScript);
};

/**
 * Validate the selection, normalize the page URL, and configure Swagger UI.
 * Empty or unknown selections never trigger an unscoped API request to /.
 */
function initializeSwagger() {
    var schemas = window.dataProxySchemas || [];
    if (schemas.length === 0) {
        document.getElementById('swagger-ui').textContent = 'No schemas yet. Reload after the next sync run.';
        return;
    }

    var url = new URL(window.location.href);
    var parts = url.pathname.split('/').filter(Boolean);
    var selectedSchema = null;
    if (parts.length === 1) {
        selectedSchema = url.searchParams.get('schema') || schemas[0];
    } else if (parts.length === 3) {
        selectedSchema = parts[1] + '__' + parts[2];
    }
    if (parts[0] !== 'docs' || !schemas.includes(selectedSchema)) {
        document.getElementById('swagger-ui').textContent = 'Unknown project or schema.';
        return;
    }

    var apiUrl = window.dataProxyApiUrl;
    var schemaPrefix = selectedSchema.replace('__', '/') + '/';
    var openapiUrl = apiUrl + schemaPrefix;

    url.pathname = '/docs/' + schemaPrefix;
    url.searchParams.delete('schema');
    window.history.replaceState(null, '', url.toString());

    var selectSchema = function(schema) {
        var url = new URL(window.location.href);
        url.pathname = '/docs/' + schema.replace('__', '/') + '/';
        url.searchParams.delete('schema');
        url.hash = '';
        window.location.href = url.toString();
    };

    window.ui = SwaggerUIBundle({
        url: openapiUrl,
        dom_id: '#swagger-ui',
        deepLinking: true,
        presets: [
            SwaggerUIBundle.presets.apis,
            SwaggerUIStandalonePreset
        ],
        plugins: [
            SwaggerUIBundle.plugins.DownloadUrl
        ],
        layout: "StandaloneLayout",
        onComplete: function() {
            window.createSchemaSelectors(schemas, selectedSchema, selectSchema);
        },
        responseInterceptor: function(response) {
            if (response.url === openapiUrl && response.obj && response.obj.paths) {
                var spec = response.obj;
                var paths = {};
                Object.keys(spec.paths).forEach(function(path) {
                    paths['/' + schemaPrefix + path.slice(1)] = spec.paths[path];
                });
                spec.paths = paths;
                // Swagger UI parses response.text, so changing response.obj alone is not enough.
                response.text = JSON.stringify(spec);
            }
            return response;
        },
        requestInterceptor: function(req) {
            var auth = req.headers.Authorization;
            if (auth && auth.indexOf('Bearer ') !== 0) {
                req.headers.Authorization = 'Bearer ' + auth;
            }
            return req;
        }
    });
};
