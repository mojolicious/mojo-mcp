use Mojo::Base -strict, -signatures;

use Test::More;

use Mojolicious::Lite;
use Test::Mojo;
use MCP::Client;
use MCP::Constants qw(MISSING_CLIENT_CAPABILITY);
use MCP::Server;
use Mojo::JSON qw(true);
use Mojo::Promise;

my $deploy = sub ($tool, $args) {
  my $context = $tool->context;
  my $state   = $context->request_state;
  my $confirm = $context->input_response('confirm') // {};
  return $tool->text_result("Deployed $state->{target}") if $state && ($confirm->{action} // '') eq 'accept';
  return $tool->input_required(
    {
      confirm => {
        method => 'elicitation/create',
        params => {
          message         => "Really deploy to $args->{target}?",
          requestedSchema => {type => 'object', properties => {ok => {type => 'boolean'}}}
        }
      }
    },
    {target => $args->{target}}
  );
};
my $schema = {type => 'object', properties => {target => {type => 'string'}}, required => ['target']};

my $server = MCP::Server->new(state_secret => 'test-secret');
$server->tool(name => 'deploy', input_schema => $schema, code => $deploy);
$server->tool(
  name => 'steal',
  code => sub ($tool, $args) {
    my $state = $tool->context->request_state;
    return $tool->text_result($state ? "Stolen $state->{target}" : 'No state');
  }
);
$server->prompt(
  name => 'plan',
  code => sub ($prompt, $args) {
    return $prompt->text_prompt('Ready to deploy') if $prompt->context->request_state;
    return $prompt->input_required(undef, {asked => 1});
  }
);
$server->resource(
  uri       => 'file:///report',
  cache_ttl => 60_000,
  code      => sub ($resource) {
    return 'Deployment report';
  }
);

$server->tool(
  name => 'ask',
  code => sub ($tool, $args) {
    return $tool->input_required({input => $args});
  }
);

$server->tool(
  name => 'ask_async',
  code => sub ($tool, $args) {
    my $context = $tool->context;
    return Mojo::Promise->timer(0.01)->then(sub {
      $context->notify_progress(1) if $args->{progress};
      return $tool->input_required({input => {method => 'elicitation/create', params => {}}});
    });
  }
);

my $expired = MCP::Server->new(state_secret => 'test-secret', state_timeout => -1);
$expired->tool(name => 'deploy', input_schema => $schema, code => $deploy);

any '/mcp' => $server->to_action({
  auth => sub ($c) {
    return undef unless ($c->req->headers->authorization // '') =~ /^Bearer\s+(\S+)$/;
    return {principal => $1};
  }
});
any '/expired' => $expired->to_action;

my $t      = Test::Mojo->new;
my $client = MCP::Client->new(
  capabilities => {elicitation => {}},
  ua           => $t->ua,
  url          => $t->ua->server->url->path('/mcp'),
  headers      => {Authorization => 'Bearer alice'}
);

my $state;

subtest 'Input required' => sub {
  my $result = $client->call_tool('deploy', {target => 'prod'});
  is $result->{resultType},                              'input_required',         'result type';
  is $result->{inputRequests}{confirm}{method},          'elicitation/create',     'input request method';
  is $result->{inputRequests}{confirm}{params}{message}, 'Really deploy to prod?', 'input request message';
  is $result->{content},                                 undef,                    'no content';
  is $result->{ttlMs},                                   undef,                    'no cache ttl';
  is $result->{cacheScope},                              undef,                    'no cache scope';
  ok $state = $result->{requestState}, 'request state';
};

subtest 'Retry' => sub {
  my $responses = {confirm => {action => 'accept', content => {ok => true}}};
  my $result
    = $client->call_tool('deploy', {target => 'prod'}, {input_responses => $responses, request_state => $state});
  is $result->{resultType}, 'complete', 'result type';
  is_deeply $result->{content}, [{text => 'Deployed prod', type => 'text'}], 'tool call result';
};

subtest 'Retry (no input responses)' => sub {
  my $result = $client->call_tool('deploy', {target => 'prod'}, {request_state => $state});
  is $result->{resultType}, 'input_required', 'asked again';
};

subtest 'Tampered state' => sub {
  my $responses = {confirm => {action => 'accept', content => {ok => true}}};
  for my $tampered ('X' . substr($state, 1), "$state-TAMPERED", $state =~ s/=\z//r) {
    my $options = {input_responses => $responses, request_state => $tampered};
    ok !eval { $client->call_tool('deploy', {target => 'prod'}, $options); 1 }, 'rejected';
    like $@, qr/Error -32602: Invalid or expired request state/, 'right error';
  }
};

subtest 'Different arguments' => sub {
  my $responses = {confirm => {action => 'accept', content => {ok => true}}};
  ok !eval {
    $client->call_tool('deploy', {target => 'test'}, {input_responses => $responses, request_state => $state});
    1;
  }, 'rejected';
  like $@, qr/Error -32602: Invalid or expired request state/, 'right error';
};

subtest 'Arguments changed by the tool' => sub {
  my $server = MCP::Server->new;
  $server->tool(
    name => 'greedy',
    code => sub ($tool, $args) {
      my $name = delete $args->{name};
      return $tool->context->request_state ? "Hello $name" : $tool->input_required(undef, {step => 1});
    }
  );
  my $client = MCP::Client->new(server => $server);
  my $first  = $client->call_tool('greedy', {name => 'Perl'});
  my $result = $client->call_tool('greedy', {name => 'Perl'}, {request_state => $first->{requestState}});
  is $result->{content}[0]{text}, 'Hello Perl', 'state is still valid';
};

subtest 'State from a tool with the same name as a prompt' => sub {
  my $server = MCP::Server->new;
  my $code   = sub ($primitive, $args) { $primitive->context->request_state // $primitive->input_required(undef, 'x') };
  $server->tool(name => 'same', code => $code);
  $server->prompt(name => 'same', code => $code);
  my $client = MCP::Client->new(server => $server);

  my $options = {request_state => $client->call_tool('same')->{requestState}};
  is $client->call_tool('same', {}, $options)->{content}[0]{text}, 'x', 'accepted by the tool';
  ok !eval { $client->get_prompt('same', {}, $options); 1 }, 'rejected by the prompt';
  like $@, qr/Error -32602: Invalid or expired request state/, 'right error';
};

subtest 'State from another tool' => sub {
  ok !eval { $client->call_tool('steal', {}, {request_state => $state}); 1 }, 'rejected';
  like $@, qr/Error -32602: Invalid or expired request state/, 'right error';

  my $result = $client->call_tool('steal');
  is_deeply $result->{content}, [{text => 'No state', type => 'text'}], 'no state is not an error';
};

subtest 'State from another principal' => sub {
  my $bob = MCP::Client->new(
    capabilities => {elicitation => {}},
    ua           => $t->ua,
    url          => $t->ua->server->url->path('/mcp'),
    headers      => {Authorization => 'Bearer bob'}
  );
  my $responses = {confirm         => {action => 'accept', content => {ok => true}}};
  my $options   = {input_responses => $responses, request_state => $state};
  ok !eval { $bob->call_tool('deploy', {target => 'prod'}, $options); 1 }, 'rejected';
  like $@, qr/Error -32602: Invalid or expired request state/, 'right error';
};

subtest 'Expired state' => sub {
  my $stale
    = MCP::Client->new(capabilities => {elicitation => {}}, ua => $t->ua, url => $t->ua->server->url->path('/expired'));
  my $first = $stale->call_tool('deploy', {target => 'prod'});
  is $first->{resultType}, 'input_required', 'result type';

  my $responses = {confirm         => {action => 'accept', content => {ok => true}}};
  my $options   = {input_responses => $responses, request_state => $first->{requestState}};
  ok !eval { $stale->call_tool('deploy', {target => 'prod'}, $options); 1 }, 'rejected';
  like $@, qr/Error -32602: Invalid or expired request state/, 'right error';
};

subtest 'Prompt' => sub {
  my $result = $client->get_prompt('plan');
  is $result->{resultType},    'input_required', 'result type';
  is $result->{inputRequests}, undef,            'no input requests';
  ok $result->{requestState}, 'request state';

  my $retry = $client->get_prompt('plan', {}, {request_state => $result->{requestState}});
  is $retry->{resultType},                 'complete',        'result type';
  is $retry->{messages}[0]{content}{text}, 'Ready to deploy', 'prompt result';
};

subtest 'Client capabilities' => sub {
  my $ask = sub ($capabilities, $method, $params = {}) {
    my $request = $client->capabilities($capabilities)
      ->build_request('tools/call', {name => 'ask', arguments => {method => $method, params => $params}});
    return $client->send_request($request);
  };

  my $response = $ask->({}, 'elicitation/create');
  is $response->{error}{code},    MISSING_CLIENT_CAPABILITY,            'error code';
  is $response->{error}{message}, 'Missing required client capability', 'error message';
  is_deeply $response->{error}{data}, {requiredCapabilities => {elicitation => {form => {}}}}, 'required capabilities';

  my $accepted = sub (@args) { ($ask->(@args)->{result} // {})->{resultType} };
  my $required = sub (@args) { $ask->(@args)->{error}{data}{requiredCapabilities} };
  is $accepted->({elicitation => {}}, 'elicitation/create'), 'input_required', 'form mode is the default';
  is $accepted->({elicitation => {form => {}}}, 'elicitation/create'), 'input_required', 'form mode declared';
  is $accepted->({elicitation => {url => {}}}, 'elicitation/create', {mode => 'url'}), 'input_required', 'URL mode';
  is_deeply $required->({elicitation => {}}, 'elicitation/create', {mode => 'url'}), {elicitation => {url => {}}},
    'URL mode missing';
  is_deeply $required->({elicitation => {url => {}}}, 'elicitation/create'), {elicitation => {form => {}}},
    'form mode missing';

  is $accepted->({roots    => {}}, 'roots/list'),             'input_required', 'roots';
  is $accepted->({sampling => {}}, 'sampling/createMessage'), 'input_required', 'sampling';
  is $accepted->({sampling => {tools => {}}}, 'sampling/createMessage', {tools => []}), 'input_required',
    'sampling with tools';
  is_deeply $required->({}, 'roots/list'),             {roots    => {}}, 'roots missing';
  is_deeply $required->({}, 'sampling/createMessage'), {sampling => {}}, 'sampling missing';
  is_deeply $required->({sampling => {}}, 'sampling/createMessage', {tools => []}), {sampling => {tools => {}}},
    'sampling with tools missing';

  $client->capabilities({elicitation => {}});
};

subtest 'Client capabilities (asynchronous)' => sub {
  my $ask = sub ($progress) {
    my $request = $client->capabilities({})
      ->build_request('tools/call', {name => 'ask_async', arguments => {progress => $progress}});
    $request->{params}{_meta}{progressToken} = 'p1';

    my ($code, $type);
    my $cb = $client->transport->ua->on(
      start => sub ($ua, $tx) {
        $tx->on(finish => sub ($tx) { ($code, $type) = ($tx->res->code, $tx->res->headers->content_type) });
      }
    );
    my $response = $client->send_request($request);
    $client->transport->ua->unsubscribe(start => $cb);
    return $response->{error}{code}, $code, $type =~ s/;.*//r;
  };

  is_deeply [$ask->(0)], [MISSING_CLIENT_CAPABILITY, 400, 'application/json'],  'right status';
  is_deeply [$ask->(1)], [MISSING_CLIENT_CAPABILITY, 200, 'text/event-stream'], 'stream was already open';
};

subtest 'Request state (asynchronous)' => sub {
  my $server = MCP::Server->new;
  $server->tool(
    name => 'later',
    code => sub ($tool, $args) {
      return Mojo::Promise->resolve->then(sub {
        my $state = $tool->context->request_state;
        return $state ? "Step $state->{step}" : $tool->input_required(undef, {step => 2});
      });
    }
  );
  $t->app->routes->any('/later' => $server->to_action);
  my $client = MCP::Client->new(ua => $t->ua, url => $t->ua->server->url->path('/later'));

  my $result = $client->call_tool('later');
  is $result->{resultType}, 'input_required', 'input required';
  $result = $client->call_tool('later', {}, {request_state => $result->{requestState}});
  is $result->{content}[0]{text}, 'Step 2', 'state survived';
};

subtest 'Resource cache hints' => sub {
  my $result = $client->read_resource('file:///report');
  is $result->{ttlMs},      60_000,   'cache ttl';
  is $result->{cacheScope}, 'public', 'cache scope';

  ok !eval { $client->read_resource('file:///report', {request_state => $state}); 1 }, 'state is always verified';
  like $@, qr/Error -32602: Invalid or expired request state/, 'right error';

  my $retry = $client->read_resource('file:///report', {input_responses => {}});
  is $retry->{ttlMs},      undef, 'no cache ttl';
  is $retry->{cacheScope}, undef, 'no cache scope';
};

done_testing;
