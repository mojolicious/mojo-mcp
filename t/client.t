use Mojo::Base -strict, -signatures;

use Test::More;

use Mojolicious::Lite;
use Test::Mojo;
use MCP::Client;
use MCP::Constants qw(META_CLIENT_CAPABILITIES META_CLIENT_INFO PROTOCOL_VERSION);
use MCP::Server;
use Mojo::IOLoop;
use Mojo::IOLoop::Server;
use Mojo::JSON qw(true);
use Mojo::Promise;

my $server = MCP::Server->new;
$server->tool(name => 'version', code => sub ($tool, $args) { $tool->context->protocol_version });

any '/mcp'  => $server->to_action;
any '/auth' => $server->to_action({auth => sub ($c) {undef}});
any '/html' => {text => 'Bad gateway', status => 502};
any '/none' => {text => ''};

# Serves the given pages, with a cursor pointing to the next one
my @pages;
any '/pages' => sub ($c) {
  my $request = $c->req->json;
  my $cursor  = $request->{params}{cursor};
  my $page    = $pages[!defined $cursor ? 0 : $cursor eq '' ? 1 : $cursor]
    // {error => {code => -32602, message => 'Oops'}};
  $c->render(json => {jsonrpc => '2.0', id => $request->{id}, %$page});
};

app->log->level('fatal');

my $t = Test::Mojo->new;

sub client ($path, %args) {
  return MCP::Client->new(ua => $t->ua, url => $t->ua->server->url->path($path), %args);
}

subtest 'Version negotiation' => sub {
  my $client = client('/mcp', protocol_version => '2025-11-25');
  is $client->call_tool('version')->{content}[0]{text}, PROTOCOL_VERSION, 'version of the server';
  is $client->protocol_version,                         PROTOCOL_VERSION, 'version has been remembered';
};

subtest 'Notification' => sub {
  my $notification = client('/mcp')->build_notification('notifications/foo');
  is client('/mcp')->send_request($notification), undef, 'no response';
  is_deeply $notification->{params}, {}, 'notification has not been changed';
};

subtest 'Client info' => sub {
  my $info = sub ($client) { $client->build_request('foo')->{params}{_meta}{+META_CLIENT_INFO} };
  is_deeply $info->(MCP::Client->new), {name => 'PerlClient', version => '1.0.0'}, 'only required values';

  my %values = (description => 'Test client', icons => [{src => 'https://example.com/a.png'}], title => 'Test');
  is_deeply $info->(MCP::Client->new(%values, name => 'test', version => '2.0', website_url => 'https://example.com')),
    {%values, name => 'test', version => '2.0', websiteUrl => 'https://example.com'}, 'all values';
};

subtest 'Pagination' => sub {
  my $client = client('/pages');
  my $page   = sub ($field, $names, %extra) { {result => {$field => [map { {name => $_} } @$names], %extra}} };

  my %methods = (
    list_prompts            => 'prompts',
    list_resource_templates => 'resourceTemplates',
    list_resources          => 'resources',
    list_skills             => 'skills',
    list_tools              => 'tools',
    read_directory          => 'resources'
  );
  for my $method (sort keys %methods) {
    my $field = $methods{$method};
    @pages = (
      $page->($field, ['a', 'b'], nextCursor => '',    ttlMs => 5000, cacheScope => 'private'),
      $page->($field, [],         nextCursor => '2',   ttlMs => 1000, cacheScope => 'private'),
      $page->($field, ['c'],      nextCursor => undef, ttlMs => 3000, cacheScope => 'private')
    );
    my $result = $client->$method($method eq 'read_directory' ? 'skill://foo' : ());
    is_deeply $result,
      {$field => [{name => 'a'}, {name => 'b'}, {name => 'c'}], ttlMs => 1000, cacheScope => 'private'},
      "all pages for $method";
  }

  @pages = ($page->('prompts', ['a'], nextCursor => '1'));
  eval { $client->list_prompts };
  like $@, qr/^Error -32602: Oops/, 'no partial list';

  @pages = ($page->('prompts', ['a'], nextCursor => '0'));
  eval { $client->list_prompts };
  like $@, qr/^More than 1000 pages/, 'endless list';
};

subtest 'Unexpected responses' => sub {
  for my $method (qw(discover list_tools)) {
    eval { client('/auth')->$method };
    like $@, qr/^401 response: Unauthorized/, "unauthorized $method";
  }
  eval { client('/html')->discover };
  like $@, qr/^502 response: Bad Gateway/, 'not JSON';
  is $@->status, 502,   'right status';
  is $@->code,   undef, 'no code';
  eval { client('/none')->discover };
  like $@, qr/^No response/, 'empty response';
};

subtest 'Failed subscriptions' => sub {
  my $listen = sub ($client) {
    eval {
      $client->listen({}, sub ($message) {1});
    } ? undef : $@;
  };
  like $listen->(client('/auth')), qr/^401 response: Unauthorized/, 'unauthorized';
  like $listen->(client('/mcp')),  qr/^Error -32601: /,             'not supported';
};

subtest 'Transports' => sub {
  my $http = MCP::Client->new(headers => {'X-Test' => 1}, name => 'test');
  isa_ok $http->transport, 'MCP::Client::Transport::HTTP', 'default';
  is $http->transport->url, 'http://localhost:3000/mcp', 'right URL';
  is_deeply $http->transport->headers, {'X-Test' => 1}, 'right headers';
  is $http->name,                              'test', 'right name';
  is $http->transport->ua->inactivity_timeout, 0,      'only the request timeout applies';

  my $transport = MCP::Client::Transport->new;
  my $client    = MCP::Client->new({transport => $transport});
  is $client->transport, $transport, 'custom transport';
  eval { $client->discover };
  like $@, qr/^Method "send_p" not implemented by subclass/, 'right error';
};

subtest 'Exceptions' => sub {
  my $client = MCP::Client->new(server => $server);
  eval { $client->read_resource('file:///missing') };
  my $err = $@;
  isa_ok $err, 'MCP::Client::Exception', 'right exception';
  ok !$err->isa('MCP::Exception'), 'not an exception of the server';
  is $err->code,    -32602,                                 "right code";
  is $err->status,  undef,                                  'no status';
  is $err->message, "Resource 'file:///missing' not found", 'right message';
  like "$err", qr/^Error -32602: Resource 'file:\/\/\/missing' not found at \Q@{[__FILE__]}\E line \d+\.$/,
    'right string';

  # Errors of other servers are none of the caller's business
  my $proxy = MCP::Server->new;
  $proxy->log->level('fatal');
  $proxy->tool(name => 'proxy',   code => sub ($tool, $args) { $client->read_resource('file:///secret') });
  $proxy->tool(name => 'proxy_p', code => sub ($tool, $args) { $client->read_resource_p('file:///secret') });
  for my $name (qw(proxy proxy_p)) {
    my $result = MCP::Client->new(server => $proxy)->call_tool($name);
    is $result->{content}[0]{text}, "Tool '$name' failed", "nothing revealed by $name";
  }
};

subtest 'Running event loop' => sub {
  my $client = MCP::Client->new(server => $server);
  my ($blocking, $result);
  Mojo::IOLoop->next_tick(sub {
    eval { $client->call_tool('version') };
    $blocking = $@;
    $client->call_tool_p('version')->then(sub ($value) {
      $result = $value;
    })->finally(sub { Mojo::IOLoop->stop });
  });
  Mojo::IOLoop->start;
  like $blocking, qr/^Blocking calls are not possible inside a running event loop, use "call_tool_p" instead at/,
    'right error';
  is $result->{content}[0]{text}, PROTOCOL_VERSION, 'non-blocking call';
};

subtest 'Elicitation' => sub {
  my $request = sub ($message) { {method => 'elicitation/create', params => {message => $message}} };
  my $server  = MCP::Server->new;
  $server->log->level('fatal');
  $server->tool(
    name => 'both',
    code => sub ($tool, $args) {
      return join ' ', map { $tool->context->input_response($_)->{content}{value} } qw(a b)
        if $tool->context->input_responses;
      return $tool->input_required({b => $request->('B?'), a => $request->('A?')});
    }
  );
  $server->prompt(
    name => 'again',
    code => sub ($prompt, $args) {
      my $state = $prompt->context->request_state // 0;
      return "Asked $state times" if $state == ($args->{times} // 0);
      return $prompt->input_required({more => $request->("More $state?")}, $state + 1);
    }
  );
  $server->resource(
    uri  => 'file:///later',
    code => sub ($resource) { $resource->context->request_state ? 'Now' : $resource->input_required(undef, {a => 1}) }
  );
  $server->tool(
    name => 'slow',
    code => sub ($tool, $args) {
      return $tool->input_required({a => $request->('A?')}) unless $tool->context->input_responses;
      return Mojo::Promise->timer(5 => 'done');
    }
  );
  $server->tool(name => 'roots', code => sub ($tool, $args) { $tool->input_required({a => {method => 'roots/list'}}) });

  my @questions;
  my $client = MCP::Client->new(
    server      => $server,
    elicitation => sub ($client, $params) {
      push @questions, $params->{message};
      return Mojo::Promise->timer(0.01 => {action => 'accept', content => {value => lc $params->{message}}});
    }
  );
  is $client->call_tool('both')->{content}[0]{text}, 'a? b?', 'promises are supported';
  is_deeply \@questions, ['A?', 'B?'], 'one after another';
  is $client->read_resource('file:///later')->{contents}[0]{text}, 'Now', 'only state';

  eval { $client->call_tool('slow', {}, {timeout => 0.2}) };
  like $@, qr/^Request timeout/, 'timeout applies to repeated requests';

  my $again = sub ($times) { $client->get_prompt('again', {times => $times})->{messages}[0]{content}{text} };
  @questions = ();
  is $again->(10),      'Asked 10 times', 'ten rounds';
  is scalar @questions, 10,               'ten questions';
  eval { $again->(11) };
  like $@, qr/^More than 10 rounds of input requests/, 'too many rounds';

  $client->elicitation(sub ($client, $params) { die "Oops\n" });
  eval { $client->call_tool('both') };
  is $@, "Oops\n", 'exception in callback';

  $client->capabilities({roots => {}});
  is $client->call_tool('roots')->{resultType}, 'input_required', 'other requests are left to the caller';
  my $declared = sub { $client->build_request('foo')->{params}{_meta}{+META_CLIENT_CAPABILITIES} };
  is_deeply $declared->(),         {elicitation => {}, roots => {}}, 'capability declared';
  is_deeply $client->capabilities, {roots       => {}},              'attribute has not been changed';
  $client->capabilities({elicitation => {url => {}}});
  is_deeply $declared->(), {elicitation => {url => {}}}, 'explicit modes';
};

subtest 'Output validation' => sub {
  my $server = MCP::Server->new;
  my $schema = {type => 'object', properties => {count => {type => 'integer'}}, required => ['count']};
  my %tools  = (
    error   => {content => [], isError           => true},
    invalid => {content => [], structuredContent => {count => 'x'}},
    missing => {content => []},
    valid   => {content => [], structuredContent => {count => 1}}
  );
  for my $name (keys %tools) {
    $server->tool(name => $name, output_schema => $schema, code => sub ($tool, $args) { $tools{$name} });
  }

  my $client = MCP::Client->new(server => $server);
  is $client->call_tool('invalid')->{structuredContent}{count}, 'x', 'schema is unknown';
  $client->list_tools;
  is $client->call_tool('valid')->{structuredContent}{count}, 1, 'valid content';
  ok $client->call_tool('error')->{isError}, 'errors are not validated';
  for my $name (qw(invalid missing)) {
    eval { $client->call_tool($name) };
    like $@, qr/^Structured content of tool "$name" does not match the output schema at/, "$name content";
  }
  my $response = $client->send_request($client->build_request('tools/call', {name => 'invalid'}));
  is $response->{result}{structuredContent}{count}, 'x', 'raw response';
};

subtest 'Connection refused' => sub {
  my @warnings;
  local $SIG{__WARN__} = sub { push @warnings, shift };
  my $port = Mojo::IOLoop::Server->generate_port;
  eval { MCP::Client->new(url => "http://127.0.0.1:$port/mcp")->discover };
  like $@, qr/^Connection error: /, 'right error';
  is_deeply \@warnings, [], 'no warnings';
};

done_testing;
