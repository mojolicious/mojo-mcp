#
# This example demonstrates a tool with a user interface, for clients that support the Apps extension
#
# mcp.json:
# {
#   "mcpServers": {
#     "mojo": {
#       "url": "http://127.0.0.1:3000/mcp"
#     }
#   }
# }
#
use Mojolicious::Lite -signatures;

use MCP::Server;
use Mojo::JSON   qw(true);
use Mojo::Loader qw(data_section);

my $server = MCP::Server->new;
my $apps   = $server->extension('Apps');

$apps->resource(
  uri         => 'ui://clock',
  name        => 'clock',
  description => 'A clock with a button to update it',
  ui          => {prefersBorder => true},
  code        => sub ($resource) { data_section('main', 'clock.html') }
);

$apps->tool(
  name          => 'clock',
  description   => 'Get the current time of the server',
  output_schema => {type        => 'object', properties => {time => {type => 'string'}}, required => ['time']},
  ui            => {resourceUri => 'ui://clock'},
  code          => sub ($tool, $args) {
    return {time => scalar localtime};
  }
);

any '/mcp' => $server->to_action;

app->start;

__DATA__

@@ clock.html
<!DOCTYPE html>
<html lang="en">
  <head>
    <meta charset="utf-8">
    <title>Clock</title>
    <style>
      body { font: 1rem system-ui, sans-serif; margin: 1rem }
      output { display: block; font-size: 1.5rem; margin-bottom: 1rem }
    </style>
  </head>
  <body>
    <output id="time">...</output>
    <button id="update" type="button">Update</button>
    <script>
      const pending = new Map();
      let lastId = 0;

      function notify(method, params = {}) {
        window.parent.postMessage({jsonrpc: '2.0', method, params}, '*');
      }

      function request(method, params) {
        const id = ++lastId;
        window.parent.postMessage({jsonrpc: '2.0', id, method, params}, '*');
        return new Promise((resolve, reject) => pending.set(id, {resolve, reject}));
      }

      function show(result) {
        const text = result.content.map(content => content.text).join(' ');
        document.getElementById('time').textContent = result.structuredContent?.time ?? text;
      }

      window.addEventListener('message', event => {
        if (event.source !== window.parent) return;
        const {id, method, params, result, error} = event.data;
        if (method === 'ui/notifications/tool-result') return show(params);
        if (method !== undefined || !pending.has(id)) return;

        const {resolve, reject} = pending.get(id);
        pending.delete(id);
        if (error) reject(new Error(error.message));
        else resolve(result);
      });

      document.getElementById('update').addEventListener('click', async () => {
        try {
          show(await request('tools/call', {name: 'clock', arguments: {}}));
        } catch (error) {
          document.getElementById('time').textContent = error.message;
        }
      });

      const info = {appCapabilities: {}, appInfo: {name: 'Clock', version: '1.0.0'}, protocolVersion: '2026-01-26'};
      request('ui/initialize', info).then(() => {
        notify('ui/notifications/initialized');
        const {scrollWidth: width, scrollHeight: height} = document.documentElement;
        notify('ui/notifications/size-changed', {width, height});
      });
    </script>
  </body>
</html>
