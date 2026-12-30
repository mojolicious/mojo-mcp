use Mojo::Base -strict, -signatures;

use Test::More;

BEGIN {
  plan skip_all => 'set TEST_STDIO to enable this test (developer only!)' unless $ENV{TEST_STDIO} || $ENV{TEST_ALL};
}

use MCP::Client;
use MCP::Constants qw(INVALID_PARAMS META_CLIENT_CAPABILITIES META_LOG_LEVEL META_PROTOCOL_VERSION),
  qw(META_SERVER_INFO META_SUBSCRIPTION_ID METHOD_NOT_FOUND PARSE_ERROR PROTOCOL_VERSION UNSUPPORTED_PROTOCOL_VERSION);
use Mojo::File qw(curfile);
use Mojo::JSON qw(decode_json encode_json false true);
use Mojo::Promise;

my @command = ($^X, curfile->sibling('apps', 'stdio.pl')->to_string);
my $client  = MCP::Client->new(command => \@command);

my @notifications;
$client->on(notification => sub ($client, $notification) { push @notifications, $notification });

sub echo ($msg) { $client->build_request('tools/call', {name => 'echo', arguments => {msg => $msg}}) }

sub request ($method, $params = {}) { $client->send_request($client->build_request($method, $params)) }

# For input a client would never send, returns everything the server has to say before it exits
sub raw (@lines) {
  my $stdio = MCP::Client->new(command => \@command)->transport;
  $stdio->_start;
  my ($pid, $stdin, $stdout) = @{delete $stdio->{process}}{qw(pid stdin stdout)};
  print {$stdin} @lines;
  close $stdin;
  my @responses = map { decode_json $_ } <$stdout>;
  waitpid $pid, 0;
  is $?, 0, 'server has exited normally';
  return @responses;
}

sub text ($result) { $result->{content}[0]{text} }

subtest 'Discovery' => sub {
  my $res = request('server/discover');
  is $res->{jsonrpc}, '2.0', 'JSON-RPC version';
  is_deeply $res->{result}{supportedVersions}, [PROTOCOL_VERSION], 'supported versions';
  is_deeply $res->{result}{capabilities}{extensions}, {}, 'no extensions';
  is $res->{result}{capabilities}{tools}{listChanged},   true,       'tools listChanged';
  is $res->{result}{capabilities}{prompts},              undef,      'no prompts capability';
  is $res->{result}{capabilities}{resources}{subscribe}, true,       'resources subscribe';
  is $res->{result}{instructions},                       undef,      'no instructions';
  is $res->{result}{resultType},                         'complete', 'result type';
  is $res->{result}{cacheScope},                         'public',   'cache scope';
  is $res->{result}{ttlMs},                              0,          'cache ttl';
  is_deeply $res->{result}{_meta}{+META_SERVER_INFO}, {name => 'PerlServer', version => '1.0.0'}, 'server info';
};

subtest 'Unsupported protocol version' => sub {
  my $req = $client->build_request('tools/list');
  $req->{params}{_meta}{+META_PROTOCOL_VERSION} = '2025-11-25';
  my $res = $client->send_request($req);
  is $res->{id},                     $req->{id},                   'request id';
  is $res->{error}{code},            UNSUPPORTED_PROTOCOL_VERSION, 'error code';
  is $res->{error}{data}{requested}, '2025-11-25',                 'requested version';
  is_deeply $res->{error}{data}{supported}, [PROTOCOL_VERSION], 'supported versions';
};

subtest 'Missing client capabilities' => sub {
  my $req = $client->build_request('tools/list');
  delete $req->{params}{_meta}{+META_CLIENT_CAPABILITIES};
  is $client->send_request($req)->{error}{code}, INVALID_PARAMS, 'error code';
};

subtest 'Unknown method' => sub {
  is request('ping')->{error}{code}, METHOD_NOT_FOUND, 'error code';
};

subtest 'List tools' => sub {
  my $request = $client->build_request('tools/list');
  my $res     = $client->send_request($request);
  is $res->{id},                                  $request->{id},        'request id';
  is $res->{jsonrpc},                             '2.0',                 'JSON-RPC version';
  is $res->{result}{tools}[0]{name},              'echo',                'tool name';
  is $res->{result}{tools}[0]{description},       'Echo the input text', 'tool description';
  is $res->{result}{tools}[0]{inputSchema}{type}, 'object',              'input schema type';
  is $res->{result}{cacheScope},                  'public',              'cache scope';
  is $res->{result}{ttlMs},                       0,                     'cache ttl';

  # Already answered
  my $params = {requestId => $request->{id}, reason => 'AbortError'};
  $client->send_request($client->build_notification('notifications/cancelled', $params));
};

subtest 'Tool call' => sub {
  my $result = $client->call_tool('echo', {msg => 'hello mojo'});
  is_deeply $result->{content}, [{text => 'Echo: hello mojo', type => 'text'}], 'tool call result';
  is $result->{isError},    false,      'not an error';
  is $result->{resultType}, 'complete', 'result type';
  is_deeply $result->{_meta}{+META_SERVER_INFO}, {name => 'PerlServer', version => '1.0.0'}, 'server info';

  is text($client->call_tool('echo',        {msg => 'i ♥ mcp'})), 'Echo: i ♥ mcp',       'Unicode';
  is text($client->call_tool('echo_async',  {msg => 'hello'})),   'Echo (async): hello', 'asynchronous';
  is text($client->call_tool('echo_scoped', {msg => 'hi'})),      'Echo: hi',            'no scope enforcement';
  is text($client->call_tool('wait')), 'settled', 'tool can block';
};

subtest 'Unknown tool' => sub {
  my $error = request('tools/call', {name => 'nope'})->{error};
  is $error->{code},    INVALID_PARAMS,          'error code';
  is $error->{message}, "Tool 'nope' not found", 'error message';
};

subtest 'Exception' => sub {
  my $result = $client->call_tool('boom');
  is $result->{isError},                              true,                 'is an error';
  is text($result),                                   "Tool 'boom' failed", 'exception is not leaked';
  is text($client->call_tool('echo', {msg => 'hi'})), 'Echo: hi',           'server survived';
};

subtest 'Log messages' => sub {
  @notifications = ();
  my $params = {name => 'echo_log', arguments => {msg => 'hi'}};
  is text(request('tools/call', $params)->{result}), 'Echo: hi', 'tool call result';
  is_deeply \@notifications, [], 'not requested';

  is text(request('tools/call', {%$params, _meta => {META_LOG_LEVEL() => 'info'}})->{result}), 'Echo: hi',
    'tool call result';
  is_deeply \@notifications,
    [{jsonrpc => '2.0', method => 'notifications/message', params => {level => 'info', data => 'hi'}}],
    'right notification';
};

subtest 'Progress' => sub {
  @notifications = ();
  my $params = {name => 'echo_progress', arguments => {msg => 'hi'}, _meta => {progressToken => 'p1'}};
  is text(request('tools/call', $params)->{result}), 'Echo: hi', 'tool call result';
  $params = {progressToken => 'p1', progress => 0.5, total => 1, message => 'half'};
  is_deeply \@notifications, [{jsonrpc => '2.0', method => 'notifications/progress', params => $params}],
    'right notification';
};

subtest 'Subscriptions' => sub {
  my $listen = sub ($filter) {
    my @messages;
    $client->listen(
      $filter,
      sub ($message) {
        push @messages, $message;
        $client->call_tool_p('reload') if @messages == 1;
        return @messages < 2;
      }
    );
    is $_->{jsonrpc}, '2.0', 'JSON-RPC version' for @messages;
    is $_->{id},      undef, 'no request id'    for @messages;
    ok my $id = $messages[0]{params}{_meta}{+META_SUBSCRIPTION_ID}, 'subscription id';
    is $messages[1]{params}{_meta}{+META_SUBSCRIPTION_ID}, $id,          'same subscription id';
    is $messages[0]{method}, 'notifications/subscriptions/acknowledged', 'acknowledged first';
    return @messages;
  };

  my $filter = {promptsListChanged => true, toolsListChanged => true};
  my ($ack, $changed) = $listen->($filter);
  is_deeply $ack->{params}{notifications}, $filter, 'honoured filter';
  is $changed->{method}, 'notifications/tools/list_changed', 'notification method';

  $filter = {resourceSubscriptions => ['file:///report']};
  ($ack, my $updated) = $listen->($filter);
  is_deeply $ack->{params}{notifications}, $filter, 'honoured filter';
  is $updated->{method},      'notifications/resources/updated', 'notification method';
  is $updated->{params}{uri}, 'file:///report',                  'resource URI';
};

subtest 'Notifications do not enable the legacy fallback' => sub {
  $client->send_request($client->build_notification('notifications/foo'));
  is text($client->call_tool('version')), PROTOCOL_VERSION, 'right version';
};

SKIP: {
  skip 'Promises block on Windows', 2 if $^O eq 'MSWin32';

  subtest 'Concurrent requests' => sub {
    my @order;
    my @promises = map {
      $client->call_tool_p($_, {msg => 'hi'})->then(sub ($result) {
        push @order, text($result);
      })
    } qw(echo_async echo);
    Mojo::Promise->all(@promises)->wait;
    is_deeply \@order, ['Echo: hi', 'Echo (async): hi'], 'fast response first';
  };

  subtest 'Cancellation' => sub {
    my $request = $client->build_request('tools/call', {name => 'forever'});
    my $is_settled;
    $client->send_request_p($request)->finally(sub { $is_settled++ });
    is text($client->call_tool('cancelled')), 0, 'still running';
    $client->send_request($client->build_notification('notifications/cancelled', {requestId => $request->{id}}));
    is text($client->call_tool('cancelled')), 1,     'cancelled';
    is $is_settled,                           undef, 'no response';
  };
}

subtest 'Line endings' => sub {
  my ($res) = raw(encode_json(echo('hello mojo')) . "\r\n");
  is text($res->{result}), 'Echo: hello mojo', 'CRLF';
};

subtest 'Malformed requests' => sub {
  my $notification = encode_json($client->build_notification('notifications/cancelled'));
  my @res          = raw("not json\n", "[]\n", "\n", "$notification\n", encode_json(echo('hi')) . "\n");
  is scalar @res,           3,           'empty lines and incomplete notifications are ignored';
  is $res[0]{error}{code},  PARSE_ERROR, 'not JSON';
  is $res[1]{error}{code},  PARSE_ERROR, 'not an object';
  is text($res[2]{result}), 'Echo: hi',  'server survived';
};

subtest 'Results after the end of input' => sub {
  my $request = $client->build_request('tools/call', {name => 'echo_async', arguments => {msg => 'last words'}});
  my ($res) = raw(encode_json($request) . "\n");
  is text($res->{result}), 'Echo (async): last words', 'response has been delivered';
};

done_testing;
