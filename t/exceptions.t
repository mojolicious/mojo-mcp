use Mojo::Base -strict, -signatures;

use Test::More;

use Mojolicious::Lite;
use Test::Mojo;
use MCP::Client;
use MCP::Constants qw(INTERNAL_ERROR INVALID_PARAMS INVALID_REQUEST META_CLIENT_CAPABILITIES),
  qw(META_PROTOCOL_VERSION MISSING_CLIENT_CAPABILITY PROTOCOL_VERSION);
use MCP::Server;
use Mojo::JSON qw(true);
use Mojo::Promise;

my $server = MCP::Server->new;
$server->tool(name => 'boom',        code => sub ($tool, $args) { die "kaboom in /secret/path.pm line 23\n" });
$server->tool(name => 'boom_async',  code => sub ($tool, $args) { Mojo::Promise->reject('async kaboom') });
$server->tool(name => 'boom_silent', code => sub ($tool, $args) { Mojo::Promise->reject });
$server->tool(
  name => 'boom_late',
  code => sub ($tool, $args) {
    Mojo::Promise->resolve->then(sub { die "late\n" });
  }
);
$server->tool(name => 'fine', code => sub ($tool, $args) {'still here'});
$server->tool(
  name         => 'bad_dialect',
  input_schema => {'$schema' => 'https://example.com/nope', type => 'object'},
  code         => sub ($tool, $args) {'unreachable'}
);
$server->prompt(name => 'boom', code => sub ($prompt, $args) { die "prompt kaboom\n" });
$server->resource(uri => 'file:///boom', name => 'boom', code => sub ($resource) { die "resource kaboom\n" });

$server->on(tools =>
    sub ($server, $tools, $context) { die "hook kaboom\n" if (($context->client_info // {})->{name} // '') eq 'Boom' });

app->log->level('fatal');
any '/mcp' => $server->to_action;

my $strict = MCP::Server->new;
$strict->prompt(name => 'greet', arguments => [{name => 'who', required => 1}], code => sub ($prompt, $args) {'Hi'});
$strict->tool(
  name => 'ask',
  code => sub ($tool, $args) {
    return $tool->input_required({name => {method => 'elicitation/create', params => {message => 'Name?'}}});
  }
);
any '/strict' => $strict->to_action({streaming => 1});

my $t      = Test::Mojo->new;
my $client = MCP::Client->new(ua => $t->ua, url => $t->ua->server->url->path('/mcp'));

subtest 'Tool exceptions' => sub {
  for my $name (qw(boom boom_async boom_late boom_silent)) {
    my $result = $client->call_tool($name);
    is_deeply $result->{content}, [{type => 'text', text => "Tool '$name' failed"}], "right message from $name";
    ok $result->{isError}, 'is an error';
  }
};

subtest 'Exceptions outside the primitive' => sub {
  eval { $client->call_tool('bad_dialect') };
  like $@, qr/^Error -32603: Internal error/, 'unsupported schema dialect';

  my $boom = MCP::Client->new(ua => $t->ua, url => $t->ua->server->url->path('/mcp'), name => 'Boom');
  eval { $boom->list_tools };
  like $@, qr/^Error -32603: Internal error/, 'dying event handler';

  is scalar @{$client->list_tools->{tools}}, 6, 'other callers are unaffected';
};

subtest 'Prompt and resource exceptions' => sub {
  eval { $client->get_prompt('boom') };
  like $@, qr/^Error -32603: Internal error/, 'prompt internal error';

  eval { $client->read_resource('file:///boom') };
  like $@, qr/^Error -32603: Internal error/, 'resource internal error';
};

subtest 'Nothing is leaked' => sub {
  my $meta = {META_PROTOCOL_VERSION() => PROTOCOL_VERSION, 'io.modelcontextprotocol/clientCapabilities' => {}};
  my $post = sub ($method) {
    my $params  = {name => 'boom', arguments => {}, _meta => $meta};
    my $headers = {'MCP-Protocol-Version' => PROTOCOL_VERSION, 'Mcp-Method' => $method, 'Mcp-Name' => 'boom'};
    $t->post_ok('/mcp' => $headers => json => {jsonrpc => '2.0', id => 1, method => $method, params => $params});
  };

  $post->('tools/call')->status_is(200)->json_is('/result/isError' => true)->content_unlike(qr/kaboom|secret/);
  $post->('prompts/get')
    ->status_is(500)
    ->json_is('/error/code'    => INTERNAL_ERROR)
    ->json_is('/error/message' => 'Internal error')
    ->json_hasnt('/error/data')
    ->content_unlike(qr/kaboom|secret/);
};

subtest 'Malformed requests' => sub {
  my $meta = {META_PROTOCOL_VERSION() => PROTOCOL_VERSION, META_CLIENT_CAPABILITIES() => {}};
  my $test = sub ($name, $code, $status, %request) {
    my $method  = ref $request{method} ? 'x' : $request{method};
    my $headers = {'MCP-Protocol-Version' => PROTOCOL_VERSION, 'Mcp-Method' => $method, 'Mcp-Name' => 'greet'};
    $headers->{'Mcp-Name'} = 'ask' if $method eq 'tools/call';
    $t->post_ok('/strict' => $headers => json => {jsonrpc => '2.0', id => 1, %request})
      ->status_is($status, $name)
      ->json_is('/error/code' => $code);
  };

  $test->('parameters', INVALID_REQUEST, 400, method => 'tools/list', params => []);
  $test->('parameters', INVALID_REQUEST, 400, method => 'initialize', params => 'x');
  $test->(
    'prompt arguments', INVALID_PARAMS, 200,
    method => 'prompts/get',
    params => {name => 'greet', arguments => ['x'], _meta => $meta}
  );
  $test->(
    'notifications', INVALID_PARAMS, 200,
    method => 'subscriptions/listen',
    params => {notifications => ['x'], _meta => $meta}
  );
  $test->(
    'client capability', MISSING_CLIENT_CAPABILITY, 400,
    method => 'tools/call',
    params => {name => 'ask', _meta => {%$meta, META_CLIENT_CAPABILITIES() => {elicitation => 'x'}}}
  );
};

subtest 'Server survives' => sub {
  is $client->call_tool('fine')->{content}[0]{text}, 'still here', 'still serving requests';
};

subtest 'Exceptions go to the application log' => sub {
  is $server->log, app->log, 'application log adopted';

  my $messages = app->log->capture('error');
  $client->call_tool('boom');
  eval { $client->get_prompt('boom') };
  like $messages,       qr/\[error\].*Tool "boom" failed: kaboom in \/secret\/path\.pm/, 'tool exception logged';
  like $messages->[-1], qr/MCP request failed: prompt kaboom/,                           'prompt exception logged';
  undef $messages;

  $messages = app->log->capture('error');
  is $client->call_tool('fine')->{content}[0]{text}, 'still here', 'tool called';
  is_deeply [@$messages], [], 'nothing logged for a successful call';
  undef $messages;
};

done_testing;
