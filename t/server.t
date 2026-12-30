use Mojo::Base -strict, -signatures;

use Test::More;

use MCP::Client;
use MCP::Constants qw(INTERNAL_ERROR INVALID_PARAMS INVALID_REQUEST META_CLIENT_CAPABILITIES META_CLIENT_INFO),
  qw(META_SERVER_INFO PARSE_ERROR);
use MCP::Exception;
use MCP::Server;
use MCP::Server::Context;
use Mojo::JSON qw(encode_json true);
use Mojo::Promise;

package TestTransport {
  use Mojo::Base 'MCP::Server::Transport', -signatures;

  has log => sub { [] };

  sub can_notify ($self) {1}

  sub handle_error ($self, $err, $context) { push @{$self->log}, $err->code }

  sub handle_notification ($self, $notification, $context) { push @{$self->log}, $notification->{method} }

  sub prepare_request ($self, $request, $context) {
    push @{$self->log}, $request->{method};
    MCP::Exception->throw_error(-1, 'Rejected') if $request->{method} eq 'prompts/list';
  }

  sub validate_tool_call ($self, $tool, $args, $context) { push @{$self->log}, $tool->name }
}

package ErrorTransport {
  use Mojo::Base 'MCP::Server::Transport', -signatures;

  has 'err';

  sub handle_error ($self, $err, $context) { $self->err($err) }
}

sub handle ($server, $method, $params = {}, $context = MCP::Server::Context->new) {
  return $server->handle(MCP::Client->new->build_request($method, $params), $context);
}

subtest 'Metadata' => sub {
  my $icons  = [{src => 'https://example.com/icon.png', mimeType => 'image/png', sizes => ['48x48']}];
  my %common = (icons => $icons, meta => {'com.example/foo' => 'bar'}, name => 'test', title => 'Test');
  my $server = MCP::Server->new(extensions => {'com.example/test' => {foo => true}});
  $server->prompt(%common);
  $server->resource(%common, annotations => {priority => 0.8}, size => 23);
  $server->tool(%common);

  my $request = sub ($method) { handle($server, $method)->{result} };
  is_deeply $request->('server/discover')->{capabilities}{extensions}, {'com.example/test' => {foo => true}},
    'extensions';

  for my $type (qw(prompts resources tools)) {
    my $info = $request->("$type/list")->{$type}[0];
    is_deeply $info->{icons}, $icons, "icons for $type";
    is_deeply $info->{_meta}, {'com.example/foo' => 'bar'}, "metadata for $type";
    is $info->{title}, 'Test', "title for $type";
  }

  my $resource = $request->('resources/list')->{resources}[0];
  is_deeply $resource->{annotations}, {priority => 0.8}, 'resource annotations';
  is $resource->{size}, 23, 'resource size';
};

subtest 'Server info' => sub {
  my $info = sub ($server) { handle($server, 'tools/list')->{result}{_meta}{+META_SERVER_INFO} };
  is_deeply $info->(MCP::Server->new), {name => 'PerlServer', version => '1.0.0'}, 'only required values';

  my %values = (description => 'Test server', icons => [{src => 'https://example.com/a.png'}], title => 'Test');
  is_deeply $info->(MCP::Server->new(%values, name => 'test', version => '2.0', website_url => 'https://example.com')),
    {%values, name => 'test', version => '2.0', websiteUrl => 'https://example.com'}, 'all values';
};

subtest 'Capabilities' => sub {
  my $capabilities = sub ($server) { handle($server, 'server/discover')->{result}{capabilities} };
  is_deeply $capabilities->(MCP::Server->new), {extensions => {}}, 'no capabilities';

  my $server = MCP::Server->new;
  $server->resource_template;
  is_deeply $capabilities->($server), {extensions => {}, resources => {}}, 'templates are resources';
  $server->prompt;
  is_deeply $capabilities->($server), {extensions => {}, prompts => {}, resources => {}}, 'no completions';

  $server = MCP::Server->new;
  $server->on($_ => sub { }) for qw(prompts resources tools);
  is_deeply $capabilities->($server),
    {completions => {}, extensions => {}, prompts => {}, resources => {}, tools => {}}, 'primitives added by events';
  $server->on(skills => sub { });
  is_deeply $capabilities->($server)->{extensions}, {'io.modelcontextprotocol/skills' => {directoryRead => true}},
    'skills extension';
};

subtest 'Discovery' => sub {
  my $server = MCP::Server->new(cache_scope => 'private', cache_ttl => 5, instructions => 'Be nice');
  my $result = handle($server, 'server/discover')->{result};
  is $result->{instructions}, 'Be nice', 'instructions';
  is $result->{cacheScope},   'private', 'cache scope';
  is $result->{ttlMs},        5,         'cache ttl';
};

subtest 'Malformed requests' => sub {
  my $server = MCP::Server->new;
  my $error  = sub ($request) {
    my $transport = ErrorTransport->new;
    my $response  = $server->handle($request, MCP::Server::Context->new(transport => $transport));
    is $transport->err->status, 400, 'right status';
    return $response;
  };

  is_deeply $error->([]), {jsonrpc => '2.0', error => {code => PARSE_ERROR, message => 'Invalid JSON-RPC request'}},
    'no id';
  is_deeply $error->({id => 5}),
    {jsonrpc => '2.0', id => 5, error => {code => INVALID_REQUEST, message => 'Missing JSON-RPC method'}}, 'same id';

  my $request = MCP::Client->new->build_request('tools/list');
  my $meta    = $request->{params}{_meta};
  is $error->({%$request, id     => {}})->{error}{code},             INVALID_REQUEST, 'id';
  is $error->({%$request, method => ['tools/list']})->{error}{code}, INVALID_REQUEST, 'method';
  is $error->({%$request, params => []})->{error}{code},             INVALID_REQUEST, 'parameters';
  is $error->({%$request, params => {_meta => 'x'}})->{error}{code}, INVALID_PARAMS,  'metadata';
  is $error->({%$request, params => {_meta => {%$meta, META_CLIENT_INFO() => 'x'}}})->{error}{code}, INVALID_PARAMS,
    'client info';
};

subtest 'Exceptions' => sub {
  my $server = MCP::Server->new;
  my $throw  = sub { MCP::Exception->throw_error(-5, 'No such project', data => {id => 23}, status => 400) };
  $server->tool(name => 'sync', code => $throw);
  $server->tool(name => 'async', code => sub ($tool, $args) { Mojo::Promise->resolve->then($throw) });
  $server->prompt(name => 'die', code => sub ($prompt, $args) { die "secret\n" });
  $server->log->level('fatal');

  my $error     = {code => -5, message => 'No such project', data => {id => 23}};
  my $transport = ErrorTransport->new;
  my $context   = MCP::Server::Context->new(transport => $transport);
  my $response  = handle($server, 'tools/call', {name => 'sync'}, $context);
  is_deeply $response->{error}, $error, 'right error';
  is $transport->err->status, 400, 'transport has been told';

  $transport->err(undef);
  handle($server, 'tools/call', {name => 'async'}, $context)->then(sub ($result) {
    $response = $result;
  })->wait;
  is_deeply $response->{error}, $error, 'right error from promise';
  is $transport->err->status, 400, 'transport has been told';

  $transport->err(undef);
  is_deeply handle($server, 'prompts/get', {name => 'die'}, $context)->{error},
    {code => INTERNAL_ERROR, message => 'Internal error'}, 'other exceptions are not exposed';
  is $transport->err->message, 'Internal error', 'not even to the transport';
};

subtest 'Prompt arguments' => sub {
  my $server = MCP::Server->new;
  my $prompt = $server->prompt(name => 'greet', arguments => [{name => 'who', required => 1}, {name => 'how'}]);
  $prompt->code(sub ($prompt, $args) {"Hi $args->{who}"});
  is $prompt->validate_input({who => 'you'}), 1, 'optional argument is missing';
  is $prompt->validate_input({how => 'now'}), 0, 'required argument is missing';

  my $get = sub ($args) { handle($server, 'prompts/get', {name => 'greet', arguments => $args}) };
  is $get->({who => 'you'})->{result}{messages}[0]{content}{text}, 'Hi you',            'prompt called';
  is $get->({how => 'now'})->{error}{message},                     'Invalid arguments', 'right error';
};

subtest 'Plain data' => sub {
  my $server = MCP::Server->new;
  $server->prompt(name => 'data', code => sub ($prompt, $args) { {messages => 'x'} });
  $server->prompt(
    name => 'options',
    code => sub ($prompt, $args) {
      my $options = {annotations => {priority => 1}, description => 'Test', role => 'assistant'};
      return $prompt->text_prompt([1], $options);
    }
  );
  $server->prompt(name => 'old', code => sub ($prompt, $args) { $prompt->text_prompt('x', 'assistant') });
  $server->resource(uri => 'file:///data',   code => sub ($resource) { {contents => 'x'} });
  $server->resource(uri => 'file:///number', code => sub ($resource) {23});
  $server->log->level('fatal');

  my $prompt = sub ($name) { handle($server, 'prompts/get', {name => $name}) };
  is $prompt->('data')->{result}{messages}[0]{content}{text}, '{"messages":"x"}', 'prompt';
  my $result = $prompt->('options')->{result};
  is_deeply $result->{messages},
    [{role => 'assistant', content => {type => 'text', text => '[1]', annotations => {priority => 1}}}],
    'prompt with options';
  is $result->{description},          'Test',         'right description';
  is $prompt->('old')->{error}{code}, INTERNAL_ERROR, 'role is an option';

  my $resource = sub ($uri) { handle($server, 'resources/read', {uri => $uri})->{result}{contents}[0]{text} };
  is $resource->('file:///data'),                  '{"contents":"x"}', 'resource';
  is encode_json([$resource->('file:///number')]), '["23"]',           'text is always a string';
};

subtest 'No result' => sub {
  my $server = MCP::Server->new;
  $server->prompt(name => 'none', code => sub ($prompt, $args) {return}, completions => {a => sub { return [] }});
  $server->resource(uri => 'file:///none', code => sub ($resource) {return});
  is handle($server, 'resources/read', {uri => 'file:///none'})->{error}{message}, 'Resource not found', 'not found';
};

subtest 'Custom transport' => sub {
  my $server    = MCP::Server->new;
  my $transport = TestTransport->new(server => $server);
  my $context   = sub { MCP::Server::Context->new(transport => $transport) };
  $server->tool(name => 'echo', code => sub ($tool, $args) {'echo'});

  is handle($server, 'tools/call',   {name => 'echo'}, $context->())->{result}{content}[0]{text}, 'echo', 'tool called';
  is handle($server, 'prompts/list', {}, $context->())->{error}{message}, 'Rejected', 'rejected by transport';
  is $server->handle({jsonrpc => '2.0', method => 'notifications/foo'}, $context->()), undef, 'no response';
  is_deeply $transport->log, ['tools/call', 'echo', 'prompts/list', -1, 'notifications/foo'], 'right hooks';

  my @messages;
  my $subscription
    = handle($server, 'subscriptions/listen', {notifications => {toolsListChanged => true}}, $context->());
  isa_ok $subscription, 'MCP::Server::Subscription', 'right object';
  $server->add_subscription($subscription->stream(sub ($message) {
    push @messages, $message->{method};
  }));
  is $server->notify_list_changed('tools'),   1, 'notified';
  is $server->notify_list_changed('prompts'), 0, 'not notified';
  $server->remove_subscription($subscription);
  is $server->notify_list_changed('tools'), 0, 'subscription is gone';
  is_deeply \@messages, ['notifications/subscriptions/acknowledged', 'notifications/tools/list_changed'],
    'right notifications';
};

subtest 'Resource lookups for subscriptions' => sub {
  my $server = MCP::Server->new;
  my $events = 0;
  $server->on(resources => sub ($server, $resources, $context) { $events++ });
  my $context = MCP::Server::Context->new(transport => TestTransport->new);
  handle($server, 'subscriptions/listen', {notifications => {resourceSubscriptions => [1 .. 50]}}, $context);
  is $events, 1, 'one event for all resources';
};

done_testing;
