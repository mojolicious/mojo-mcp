use Mojo::Base -strict, -signatures;

use MCP::Server;
use Mojo::IOLoop;
use Mojo::Promise;

my $server = MCP::Server->new;
$server->tool(
  name         => 'echo',
  description  => 'Echo the input text',
  input_schema => {type => 'object', properties => {msg => {type => 'string'}}, required => ['msg']},
  code         => sub ($tool, $args) {
    return "Echo: $args->{msg}";
  }
);
$server->tool(
  name         => 'echo_async',
  description  => 'Echo the input text asynchronously',
  input_schema => {type => 'object', properties => {msg => {type => 'string'}}, required => ['msg']},
  code         => sub ($tool, $args) {
    my $promise = Mojo::Promise->new;
    Mojo::IOLoop->timer(0.5 => sub { $promise->resolve("Echo (async): $args->{msg}") });
    return $promise;
  }
);
$server->tool(
  name         => 'echo_log',
  description  => 'Echo the input text and log a notification',
  input_schema => {type => 'object', properties => {msg => {type => 'string'}}, required => ['msg']},
  code         => sub ($tool, $args) {
    $tool->context->notify_log(debug => 'too quiet');
    $tool->context->notify_log(info  => $args->{msg});
    return "Echo: $args->{msg}";
  }
);
$server->tool(
  name        => 'reload',
  description => 'Broadcast a tools list_changed notification',
  code        => sub ($tool, $args) {
    $server->notify_list_changed('tools');
    $server->notify_resource_updated('file:///report');
    return 'reloaded';
  }
);
$server->tool(
  name         => 'echo_progress',
  description  => 'Echo the input text and report progress',
  input_schema => {type => 'object', properties => {msg => {type => 'string'}}, required => ['msg']},
  code         => sub ($tool, $args) {
    $tool->context->notify_progress(0.5, 1, 'half');
    return "Echo: $args->{msg}";
  }
);
$server->tool(
  name         => 'echo_scoped',
  description  => 'Echo the input text, requires a scope',
  scopes       => ['mcp:read'],
  input_schema => {type => 'object', properties => {msg => {type => 'string'}}, required => ['msg']},
  code         => sub ($tool, $args) {
    return "Echo: $args->{msg}";
  }
);
$server->tool(
  name        => 'boom',
  description => 'Throw an exception',
  code        => sub ($tool, $args) {
    die "kaboom\n";
  }
);

$server->resource(
  uri  => 'file:///report',
  code => sub ($resource) {
    return 'report';
  }
);

$server->log->level('fatal');
$server->to_stdio;
